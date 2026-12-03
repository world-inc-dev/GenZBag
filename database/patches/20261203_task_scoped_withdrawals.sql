begin;

alter table public.reward_ledger
  add column if not exists task_id uuid references public.tasks(id) on delete restrict;

alter table public.reward_ledger
  drop constraint if exists reward_ledger_entry_type_check;
alter table public.reward_ledger
  add constraint reward_ledger_entry_type_check
  check (entry_type = any (array[
    'task_reward','task_withdrawal_debit','task_withdrawal_reversal',
    'referral_commission','welcome_bonus','adjustment','withdrawal_debit',
    'withdrawal_reversal','voucher_purchase','client_activation_debit','wallet_topup'
  ]::text[]));

create index if not exists reward_ledger_user_task_currency_idx
  on public.reward_ledger(user_id, task_id, currency, created_at)
  where task_id is not null;

-- Backfill existing approved task rewards using their task submission reference.
update public.reward_ledger rl
set task_id = ts.task_id
from public.task_submissions ts
where rl.task_id is null
  and rl.entry_type = 'task_reward'
  and rl.reference_type = 'task_submission'
  and rl.reference_id = ts.id;

-- Keep all future task credits linked, including scheduled credits when they are released.
create or replace function private.attach_task_context_to_reward_ledger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_details jsonb;
begin
  if new.entry_type = 'task_reward' and new.task_id is null
     and new.reference_type = 'task_submission' and new.reference_id is not null then
    select task_id into new.task_id
      from public.task_submissions
     where id = new.reference_id;
  end if;

  -- Existing payout failure handling writes a generic withdrawal_reversal.
  -- Convert task-specific reversals so they never reduce the referral wallet.
  if new.entry_type = 'withdrawal_reversal'
     and new.reference_type = 'withdrawal_request'
     and new.reference_id is not null then
    select payout_details into v_details
      from public.withdrawal_requests
     where id = new.reference_id;
    if coalesce(v_details->>'withdrawal_type','') = 'task' then
      new.entry_type := 'task_withdrawal_reversal';
      begin
        new.task_id := (v_details->>'task_id')::uuid;
      exception when others then
        raise exception 'Task withdrawal reversal has invalid task metadata';
      end;
    end if;
  end if;
  return new;
end;
$function$;

revoke all on function private.attach_task_context_to_reward_ledger() from public, anon, authenticated;
drop trigger if exists attach_task_context_to_reward_ledger on public.reward_ledger;
create trigger attach_task_context_to_reward_ledger
before insert on public.reward_ledger
for each row execute function private.attach_task_context_to_reward_ledger();

create or replace function public.get_my_task_withdrawal_balances()
returns table (
  task_id uuid,
  task_title text,
  currency text,
  earned_amount numeric,
  withdrawable_amount numeric,
  eligible boolean
)
language plpgsql
security definer
set search_path = ''
as $function$
declare v_user uuid := auth.uid();
begin
  if v_user is null then
    raise exception 'Sign in is required' using errcode = '42501';
  end if;

  return query
  select t.id, t.title, t.currency,
    coalesce(sum(case
      when rl.entry_type = 'task_reward' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_reward' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'debit' then -rl.amount
      else 0 end),0)::numeric as earned_amount,
    coalesce(sum(case
      when rl.entry_type = 'task_reward' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_reward' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'debit' then -rl.amount
      else 0 end),0)::numeric as withdrawable_amount,
    (t.currency = 'UGX' and coalesce(sum(case
      when rl.entry_type = 'task_reward' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_reward' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'debit' then -rl.amount
      else 0 end),0) >= 230000) as eligible
  from public.tasks t
  left join public.reward_ledger rl on rl.user_id = v_user and rl.task_id = t.id and rl.currency = t.currency
  where exists (select 1 from public.task_submissions ts where ts.task_id=t.id and ts.user_id=v_user and ts.status='approved')
  group by t.id, t.title, t.currency
  having coalesce(sum(case
      when rl.entry_type = 'task_reward' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_reward' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'debit' then -rl.amount
      when rl.entry_type = 'task_withdrawal_debit' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'credit' then rl.amount
      when rl.entry_type = 'task_withdrawal_reversal' and rl.direction = 'debit' then -rl.amount
      else 0 end),0) > 0
  order by t.title;
end;
$function$;

revoke all on function public.get_my_task_withdrawal_balances() from public, anon;
grant execute on function public.get_my_task_withdrawal_balances() to authenticated;

create or replace function public.create_task_withdrawal_request(
  p_task_id uuid,
  p_amount numeric,
  p_network text,
  p_mobile_number text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user uuid := auth.uid();
  v_task public.tasks%rowtype;
  v_network text := lower(trim(coalesce(p_network,'')));
  v_mobile text := regexp_replace(coalesce(p_mobile_number,''),'[^0-9+]','','g');
  v_balance numeric(14,2);
  v_fee numeric(14,2);
  v_total numeric(14,2);
  v_request uuid;
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before requesting a withdrawal'; end if;
  if p_task_id is null then raise exception 'Choose a task'; end if;
  if p_amount is null or p_amount < 230000 or p_amount <> trunc(p_amount) then
    raise exception 'Each task must independently have a withdrawal amount of at least UGX 230,000';
  end if;
  if v_network not in ('mtn','airtel') then raise exception 'Choose MTN or Airtel Mobile Money'; end if;
  if length(v_mobile) < 9 or length(v_mobile) > 16 then raise exception 'Enter a valid mobile money number'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text || ':' || p_task_id::text, 0));

  select * into v_task from public.tasks where id=p_task_id;
  if not found or v_task.currency <> 'UGX' then raise exception 'This task is not eligible for UGX withdrawal'; end if;
  if not exists (
    select 1 from public.task_submissions
     where task_id=p_task_id and user_id=v_user and status='approved'
  ) then raise exception 'You have no approved earnings for this task'; end if;

  select coalesce(sum(case
    when entry_type='task_reward' and direction='credit' then amount
    when entry_type='task_reward' and direction='debit' then -amount
    when entry_type='task_withdrawal_debit' and direction='debit' then -amount
    when entry_type='task_withdrawal_debit' and direction='credit' then amount
    when entry_type='task_withdrawal_reversal' and direction='credit' then amount
    when entry_type='task_withdrawal_reversal' and direction='debit' then -amount
    else 0 end),0)
  into v_balance
  from public.reward_ledger
  where user_id=v_user and task_id=p_task_id and currency='UGX';

  v_fee := round(p_amount * 0.008,0);
  v_total := p_amount + v_fee;
  if v_total > v_balance then
    raise exception 'This task has UGX % available; the amount plus 0.80%% fee exceeds that task balance',
      to_char(greatest(v_balance,0),'FM999,999,999');
  end if;
  if exists (
    select 1 from public.withdrawal_requests
     where user_id=v_user and currency='UGX'
       and status in ('pending','under_review','approved','processing')
       and payout_details->>'withdrawal_type'='task'
       and payout_details->>'task_id'=p_task_id::text
  ) then raise exception 'This task already has a withdrawal request being processed'; end if;

  insert into public.withdrawal_requests(user_id,amount,currency,payout_method,payout_details,status)
  values(v_user,p_amount,'UGX','mobile_money',
    jsonb_build_object(
      'withdrawal_type','task','task_id',p_task_id,'task_title',v_task.title,
      'network',v_network,'mobile_number',v_mobile,
      'service_fee',v_fee,'fee_rate_percent',0.80,
      'net_receive',p_amount,'total_deducted',v_total
    ),'pending')
  returning id into v_request;

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
  values(v_user,'task_withdrawal_debit','debit',v_total,'UGX',p_task_id,
    'withdrawal_request',v_request,'task-withdrawal-debit:'||v_request::text,
    'Task-specific withdrawal and 0.80% fee reserved for '||v_task.title);

  return jsonb_build_object('success',true,'request_id',v_request,'task_id',p_task_id,
    'amount',p_amount,'service_fee',v_fee,'total_deducted',v_total,'status','pending');
end;
$function$;

revoke all on function public.create_task_withdrawal_request(uuid,numeric,text,text) from public, anon;
grant execute on function public.create_task_withdrawal_request(uuid,numeric,text,text) to authenticated;

commit;
