create table if not exists public.marketplace_disputes (
 id uuid primary key default gen_random_uuid(),
 order_id uuid not null references public.marketplace_orders(id) on delete restrict,
 order_item_id uuid not null references public.marketplace_order_items(id) on delete restrict,
 opened_by uuid not null references auth.users(id) on delete restrict,
 seller_id uuid not null references public.marketplace_sellers(user_id) on delete restrict,
 reason text not null check(reason in ('not_received','not_as_described','damaged','wrong_item','digital_access','service_issue','other')),
 description text not null check(char_length(description) between 10 and 2000),
 previous_fulfilment_status text not null,
 status text not null default 'open' check(status in ('open','under_review','resolved_customer','resolved_seller','closed')),
 seller_response text,seller_responded_at timestamptz,resolution_note text,
 reviewed_by uuid references auth.users(id),reviewed_at timestamptz,
 created_at timestamptz not null default now(),updated_at timestamptz not null default now()
);
create index if not exists marketplace_disputes_order_idx on public.marketplace_disputes(order_id,created_at desc);
create index if not exists marketplace_disputes_seller_idx on public.marketplace_disputes(seller_id,status,created_at desc);
create unique index if not exists marketplace_disputes_one_open_item_idx on public.marketplace_disputes(order_item_id) where status in ('open','under_review');
alter table public.marketplace_disputes enable row level security;
drop policy if exists marketplace_disputes_read_participant on public.marketplace_disputes;
create policy marketplace_disputes_read_participant on public.marketplace_disputes for select to authenticated using (
 opened_by=(select auth.uid()) or seller_id=(select auth.uid())
 or exists(select 1 from public.marketplace_orders o where o.id=marketplace_disputes.order_id and o.customer_id=(select auth.uid()))
 or coalesce(((select auth.jwt())->'app_metadata'->>'role'),'')='admin'
);
revoke all on public.marketplace_disputes from anon,authenticated;
grant select on public.marketplace_disputes to authenticated;

create or replace function public.marketplace_open_dispute(p_actor_id uuid,p_order_item_id uuid,p_reason text,p_description text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_item public.marketplace_order_items%rowtype; v_order public.marketplace_orders%rowtype; v_id uuid; v_reason text:=lower(trim(coalesce(p_reason,''))); v_description text:=trim(coalesce(p_description,''));
begin
 if p_actor_id is null then raise exception 'Authenticated member identity is required'; end if;
 if v_reason not in ('not_received','not_as_described','damaged','wrong_item','digital_access','service_issue','other') then raise exception 'Choose a valid dispute reason'; end if;
 if char_length(v_description)<10 or char_length(v_description)>2000 then raise exception 'Describe the issue in 10 to 2000 characters'; end if;
 select i.* into v_item from public.marketplace_order_items i where i.id=p_order_item_id for update;
 if not found then raise exception 'Marketplace item not found'; end if;
 select o.* into v_order from public.marketplace_orders o where o.id=v_item.order_id for update;
 if p_actor_id<>v_order.customer_id and p_actor_id<>v_item.seller_id then raise exception 'Only the buyer or seller involved in this order can open a dispute'; end if;
 if v_order.payment_status<>'verified' or v_order.status not in ('paid','processing') then raise exception 'Only paid orders can be disputed'; end if;
 if v_item.fulfilment_status in ('accepted','disputed','cancelled','refunded') then raise exception 'This item cannot be disputed in its current state'; end if;
 insert into public.marketplace_disputes(order_id,order_item_id,opened_by,seller_id,reason,description,previous_fulfilment_status,status)
 values(v_order.id,v_item.id,p_actor_id,v_item.seller_id,v_reason,v_description,v_item.fulfilment_status,'open') returning id into v_id;
 update public.marketplace_order_items set fulfilment_status='disputed' where id=v_item.id;
 update public.marketplace_orders set status='disputed',updated_at=now() where id=v_order.id;
 return jsonb_build_object('success',true,'dispute_id',v_id,'status','open');
end; $$;

create or replace function public.marketplace_seller_respond_dispute(p_actor_id uuid,p_dispute_id uuid,p_response text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_dispute public.marketplace_disputes%rowtype; v_response text:=trim(coalesce(p_response,''));
begin
 if p_actor_id is null then raise exception 'Authenticated member identity is required'; end if;
 if char_length(v_response)<10 or char_length(v_response)>2000 then raise exception 'Response must be 10 to 2000 characters'; end if;
 select * into v_dispute from public.marketplace_disputes where id=p_dispute_id for update;
 if not found then raise exception 'Dispute not found'; end if;
 if v_dispute.seller_id<>p_actor_id then raise exception 'Only the seller can respond to this dispute'; end if;
 if v_dispute.status not in ('open','under_review') then raise exception 'This dispute is no longer accepting responses'; end if;
 update public.marketplace_disputes set seller_response=v_response,seller_responded_at=now(),status='under_review',updated_at=now() where id=p_dispute_id;
 return jsonb_build_object('success',true,'status','under_review');
end; $$;

create or replace function public.admin_resolve_marketplace_dispute(p_dispute_id uuid,p_resolution text,p_note text,p_admin_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_dispute public.marketplace_disputes%rowtype; v_resolution text:=lower(trim(coalesce(p_resolution,''))); v_note text:=nullif(left(trim(coalesce(p_note,'')),1000),''); v_other_open boolean;
begin
 if p_admin_id is null then raise exception 'Administrator identity is required'; end if;
 if v_resolution not in ('seller_complete','customer_refund','close_no_action') then raise exception 'Invalid dispute resolution'; end if;
 if v_note is null or char_length(v_note)<5 then raise exception 'Provide an audit note of at least five characters'; end if;
 select * into v_dispute from public.marketplace_disputes where id=p_dispute_id for update;
 if not found then raise exception 'Dispute not found'; end if;
 if v_dispute.status not in ('open','under_review') then raise exception 'This dispute has already been resolved'; end if;
 if v_resolution='customer_refund' then
  update public.marketplace_disputes set status='resolved_customer',resolution_note=v_note,reviewed_by=p_admin_id,reviewed_at=now(),updated_at=now() where id=p_dispute_id;
  return jsonb_build_object('success',true,'status','resolved_customer','refund_required',true);
 end if;
 update public.marketplace_disputes set status=case when v_resolution='seller_complete' then 'resolved_seller' else 'closed' end,resolution_note=v_note,reviewed_by=p_admin_id,reviewed_at=now(),updated_at=now() where id=p_dispute_id;
 update public.marketplace_order_items set fulfilment_status=v_dispute.previous_fulfilment_status where id=v_dispute.order_item_id and fulfilment_status='disputed';
 select exists(select 1 from public.marketplace_disputes d where d.order_id=v_dispute.order_id and d.status in ('open','under_review')) into v_other_open;
 if not v_other_open then update public.marketplace_orders set status='processing',updated_at=now() where id=v_dispute.order_id and status='disputed'; end if;
 return jsonb_build_object('success',true,'status',case when v_resolution='seller_complete' then 'resolved_seller' else 'closed' end,'refund_required',false);
end; $$;

revoke all on function public.marketplace_open_dispute(uuid,uuid,text,text) from public,anon,authenticated;
grant execute on function public.marketplace_open_dispute(uuid,uuid,text,text) to service_role;
revoke all on function public.marketplace_seller_respond_dispute(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.marketplace_seller_respond_dispute(uuid,uuid,text) to service_role;
revoke all on function public.admin_resolve_marketplace_dispute(uuid,text,text,uuid) from public,anon,authenticated;
grant execute on function public.admin_resolve_marketplace_dispute(uuid,text,text,uuid) to service_role;