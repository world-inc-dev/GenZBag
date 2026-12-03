-- GenZBag task-scoped earnings attribution and separate withdrawals.
-- Existing task-specific withdrawal RPCs/UI are retained; this repairs missing task IDs
-- in immediate and scheduled task reward credits and keeps the 21,000 referral minimum.

alter table public.reward_ledger add column if not exists task_id uuid references public.tasks(id) on delete set null;
create index if not exists reward_ledger_user_task_currency_idx
  on public.reward_ledger(user_id, task_id, currency, created_at desc)
  where task_id is not null;

-- Backfill approved submission rewards from their submission reference.
update public.reward_ledger rl
set task_id = ts.task_id
from public.task_submissions ts
where rl.task_id is null
  and rl.entry_type = 'task_reward'
  and rl.reference_type = 'task_submission'
  and rl.reference_id = ts.id;

-- Backfill ad/video/music task rewards where reference_id is the task ID itself.
update public.reward_ledger rl
set task_id = t.id
from public.tasks t
where rl.task_id is null
  and rl.entry_type = 'task_reward'
  and rl.reference_type in ('video_view','music_listen','sponsored_ad_view')
  and rl.reference_id = t.id;

create or replace function private.queue_scheduled_task_credit(
  p_user_id uuid, p_task_id uuid, p_amount numeric, p_currency text,
  p_reference_type text, p_reference_id uuid, p_idempotency_key text,
  p_note text, p_weekday integer
) returns jsonb
language plpgsql security definer set search_path to ''
as $function$
declare
  v_today date := (now() at time zone 'Africa/Kampala')::date;
  v_today_idx integer := extract(isodow from (now() at time zone 'Africa/Kampala'))::integer-1;
  v_eligible date;
  v_existing private.scheduled_task_credits%rowtype;
begin
  if p_weekday is null or p_weekday not between 0 and 6 then
    raise exception 'A valid scheduled weekday is required.';
  end if;
  v_eligible := v_today + ((p_weekday-v_today_idx+7)%7);
  if v_eligible=v_today then
    insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
    values(p_user_id,'task_reward','credit',p_amount,p_currency,p_task_id,p_reference_type,p_reference_id,p_idempotency_key,p_note)
    on conflict(idempotency_key) do nothing;
    return jsonb_build_object('credited',true,'credit_day',v_eligible,'message','Reward credited to Net Profits.');
  end if;
  insert into private.scheduled_task_credits(user_id,task_id,amount,currency,entry_type,reference_type,reference_id,idempotency_key,note,scheduled_weekday,eligible_on)
  values(p_user_id,p_task_id,p_amount,p_currency,'task_reward',p_reference_type,p_reference_id,p_idempotency_key,p_note,p_weekday,v_eligible)
  on conflict(idempotency_key) do nothing;
  select * into v_existing from private.scheduled_task_credits where idempotency_key=p_idempotency_key;
  if v_existing.credited_at is not null then
    return jsonb_build_object('credited',true,'credit_day',v_existing.eligible_on,'message','Reward already credited.');
  end if;
  return jsonb_build_object('credited',false,'credit_day',coalesce(v_existing.eligible_on,v_eligible),'message','Task completed. Reward will be credited on its scheduled day.');
end;
$function$;

create or replace function public.admin_review_task_submission(
  p_submission_id uuid, p_decision text, p_review_note text default null
) returns jsonb
language plpgsql security definer set search_path to ''
as $function$
declare
  v_submission public.task_submissions%rowtype;
  v_task public.tasks%rowtype;
  v_admin uuid := auth.uid();
  v_reward numeric;
  v_session_id uuid;
  v_credit jsonb;
  v_weekday integer;
begin
  if coalesce(auth.jwt()->'app_metadata'->>'role','') <> 'admin' then
    raise exception 'Administrator access required' using errcode='42501';
  end if;
  if p_decision not in ('approved','rejected') then raise exception 'Decision must be approved or rejected'; end if;
  select * into v_submission from public.task_submissions where id=p_submission_id for update;
  if not found then raise exception 'Submission not found'; end if;
  if v_submission.status <> 'pending' then raise exception 'This submission has already been reviewed'; end if;
  select * into v_task from public.tasks where id=v_submission.task_id;
  if not found then raise exception 'Task not found'; end if;

  if p_decision='approved' and lower(v_task.title) in ('trivia challenge','math challenge','colour challenge','color challenge') then
    if coalesce(v_submission.proof_text,'') !~ 'Score: 10/10'
       or coalesce(v_submission.proof_text,'') !~ 'Verification: SERVER_VALIDATED' then
      raise exception 'This challenge requires a server-verified perfect score of 10/10.';
    end if;
    v_session_id := substring(v_submission.proof_text from 'Session: ([0-9a-fA-F-]{36})')::uuid;
    if v_session_id is null or not exists(
      select 1 from private.challenge_sessions cs
      where cs.id=v_session_id and cs.user_id=v_submission.user_id
        and cs.task_id=v_submission.task_id and cs.submitted_at is not null
        and cs.score=10 and cs.challenge_key in ('trivia','math','colour')
    ) then
      raise exception 'No matching server-verified perfect challenge session was found. Payment approval blocked.';
    end if;
  end if;

  if p_decision='approved' then
    v_reward := greatest(coalesce(v_task.reward_amount,0),0);
    update public.task_submissions
    set status='approved',reviewer_id=v_admin,
        review_note=nullif(left(coalesce(p_review_note,''),2000),''),
        reviewed_at=now()
    where id=p_submission_id;
    if v_reward>0 then
      v_weekday := private.gen_zbag_task_weekday(v_task.id);
      if v_weekday is null then
        insert into public.reward_ledger(
          user_id,entry_type,direction,amount,currency,task_id,
          reference_type,reference_id,idempotency_key,note
        )
        values(
          v_submission.user_id,'task_reward','credit',v_reward,v_task.currency,v_task.id,
          'task_submission',v_submission.id,'task_submission:'||v_submission.id::text,
          'Approved task reward: '||v_task.title
        )
        on conflict(idempotency_key) do nothing;
        v_credit := jsonb_build_object('credited',true);
      else
        v_credit := private.queue_scheduled_task_credit(
          v_submission.user_id,v_task.id,v_reward,v_task.currency,
          'task_submission',v_submission.id,'task_submission:'||v_submission.id::text,
          'Approved task reward: '||v_task.title,v_weekday
        );
      end if;
    end if;
  else
    update public.task_submissions
    set status='rejected',reviewer_id=v_admin,
        review_note=nullif(left(coalesce(p_review_note,''),2000),''),
        reviewed_at=now()
    where id=p_submission_id;
  end if;

  insert into public.admin_audit_logs(admin_id,action,target_type,target_id,details)
  values(v_admin,'task_submission_'||p_decision,'task_submission',p_submission_id,
    jsonb_build_object(
      'task_id',v_submission.task_id,'user_id',v_submission.user_id,
      'reward_amount',case when p_decision='approved' then coalesce(v_task.reward_amount,0) else 0 end,
      'credit',v_credit
    )
  );
  return jsonb_build_object('success',true,'decision',p_decision,'credit',v_credit);
end;
$function$;

create or replace function public.release_scheduled_task_credits()
returns jsonb
language plpgsql security definer set search_path to ''
as $function$
declare
  v_uid uuid := auth.uid();
  r record;
  v_count integer := 0;
  v_today date := (now() at time zone 'Africa/Kampala')::date;
begin
  if v_uid is null then raise exception 'Please sign in.' using errcode='42501'; end if;
  for r in
    select * from private.scheduled_task_credits
    where user_id=v_uid and credited_at is null and eligible_on<=v_today
    order by eligible_on,created_at
    for update
  loop
    insert into public.reward_ledger(
      user_id,entry_type,direction,amount,currency,task_id,
      reference_type,reference_id,idempotency_key,note
    )
    values(
      r.user_id,r.entry_type,'credit',r.amount,r.currency,r.task_id,
      r.reference_type,r.reference_id,r.idempotency_key,r.note
    )
    on conflict(idempotency_key) do nothing;
    update private.scheduled_task_credits set credited_at=now()
    where id=r.id and credited_at is null;
    v_count := v_count+1;
  end loop;
  return jsonb_build_object('released',v_count);
end;
$function$;

-- Preserve task-level isolation even if a caller tries to submit a mixed balance.
-- The existing RPC calculates the amount and fee against this one task_id only.
grant execute on function public.get_my_task_withdrawal_balances() to authenticated;
grant execute on function public.create_task_withdrawal_request(uuid,numeric,text,text) to authenticated;
