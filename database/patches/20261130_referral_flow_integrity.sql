-- Atomically synchronize the member's canonical upline and referral row.
create or replace function public.admin_set_member_upline(p_user_id uuid, p_upline_id uuid)
returns void language plpgsql security definer set search_path = ''
as $function$
declare v_cursor uuid; v_seen uuid[] := array[]::uuid[]; v_depth integer := 0;
begin
 if p_user_id is null then raise exception 'A member ID is required.'; end if;
 if p_user_id=p_upline_id then raise exception 'A member cannot be their own upline.'; end if;
 perform 1 from public.profiles p where p.id=p_user_id for update;
 if not found then raise exception 'Member profile not found.'; end if;
 if p_upline_id is not null then
  if not exists(select 1 from public.profiles p where p.id=p_upline_id) then raise exception 'The selected upline does not exist.'; end if;
  v_cursor:=p_upline_id;
  while v_cursor is not null loop
   if v_cursor=p_user_id then raise exception 'This upline would create a referral cycle.'; end if;
   if v_cursor=any(v_seen) then raise exception 'The existing upline chain contains a cycle.'; end if;
   v_seen:=array_append(v_seen,v_cursor);v_depth:=v_depth+1;
   if v_depth>100 then raise exception 'The selected upline chain is too deep.'; end if;
   select p.referred_by into v_cursor from public.profiles p where p.id=v_cursor;
  end loop;
 end if;
 update public.profiles set referred_by=p_upline_id,updated_at=now() where id=p_user_id;
 if p_upline_id is null then
  delete from public.referrals where referred_user_id=p_user_id;
 else
  insert into public.referrals(referrer_id,referred_user_id,status,created_at,qualified_at)
  values(p_upline_id,p_user_id,'pending',now(),null)
  on conflict(referred_user_id) do update set
   referrer_id=excluded.referrer_id,
   status=case when public.referrals.referrer_id is distinct from excluded.referrer_id then 'pending' else public.referrals.status end,
   qualified_at=case when public.referrals.referrer_id is distinct from excluded.referrer_id then null else public.referrals.qualified_at end,
   created_at=case when public.referrals.referrer_id is distinct from excluded.referrer_id then now() else public.referrals.created_at end;
 end if;
end;
$function$;
revoke all on function public.admin_set_member_upline(uuid,uuid) from public,anon,authenticated;
grant execute on function public.admin_set_member_upline(uuid,uuid) to service_role;
