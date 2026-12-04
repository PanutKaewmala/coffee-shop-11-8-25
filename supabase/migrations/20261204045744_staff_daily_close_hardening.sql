-- Preserve atomic business-day lock and snapshot. Only the authenticated RPC finalizes a day.
-- Existing records have no known opening-cash reporter; do not invent attribution.
alter table public.daily_closes add column if not exists opening_cash_reported_by uuid;
revoke insert, update, delete, truncate, references, trigger on public.daily_closes from public, anon, authenticated;
drop policy if exists daily_closes_insert_staff on public.daily_closes;
drop policy if exists daily_closes_update_owner on public.daily_closes;

create or replace function public.finalize_daily_close_atomic(
 p_shop_id uuid,p_branch_id uuid,p_business_date date,p_close_id uuid,
 p_counted_cash numeric,p_notes text
) returns public.daily_closes
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_actor uuid:=auth.uid(); v_role text; v_close public.daily_closes; v_gross numeric; v_cash numeric; v_promptpay numeric; v_unknown numeric; v_paid_count integer; v_cancelled integer; v_cash_in numeric; v_cash_out numeric; v_expected numeric; v_difference numeric;
begin
 select sm.role into v_role from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=v_actor;
 if v_actor is null or v_role is null or v_role not in ('owner','staff') then raise exception 'OWNER_OR_STAFF_REQUIRED' using errcode='42501'; end if;
 if p_business_date is null or p_business_date > (clock_timestamp() at time zone 'Asia/Bangkok')::date then raise exception 'INVALID_BUSINESS_DATE' using errcode='22023'; end if;
 if not exists(select 1 from public.branch b where b.id=p_branch_id and b.shop_id=p_shop_id) then raise exception 'INVALID_BRANCH' using errcode='22023'; end if;
 -- Lock before reading any value used by the final snapshot.
 perform public.lock_business_day(p_shop_id,p_branch_id,p_business_date);
 select * into v_close from public.daily_closes d where d.id=p_close_id and d.shop_id=p_shop_id and d.branch_id=p_branch_id and d.business_date=p_business_date and d.status='draft' for update;
 if not found then raise exception 'DAILY_CLOSE_NOT_DRAFT' using errcode='P0001'; end if;
 select coalesce(sum(o.total),0),coalesce(sum(o.total) filter(where o.payment_method='cash'),0),coalesce(sum(o.total) filter(where o.payment_method='promptpay'),0),coalesce(sum(o.total) filter(where o.payment_method not in ('cash','promptpay') or o.payment_method is null),0),count(*)::integer
 into v_gross,v_cash,v_promptpay,v_unknown,v_paid_count from public.orders o
 where o.shop_id=p_shop_id and o.branch_id=p_branch_id and o.status='paid' and (coalesce(o.paid_at,o.created_at) at time zone 'Asia/Bangkok')::date=p_business_date;
 select count(*)::integer into v_cancelled from public.orders o where o.shop_id=p_shop_id and o.branch_id=p_branch_id and o.status='cancelled' and (coalesce(o.paid_at,o.created_at) at time zone 'Asia/Bangkok')::date=p_business_date;
 select coalesce(sum(cm.amount) filter(where cm.type='cash_in'),0),coalesce(sum(cm.amount) filter(where cm.type='cash_out'),0) into v_cash_in,v_cash_out from public.cash_movements cm where cm.shop_id=p_shop_id and cm.branch_id=p_branch_id and cm.business_date=p_business_date;
 v_expected:=v_close.opening_cash_float+v_cash+v_cash_in-v_cash_out; v_difference:=p_counted_cash-v_expected;
 if p_counted_cash is null or p_counted_cash::text in ('NaN','Infinity','-Infinity') or p_counted_cash<0 then raise exception 'INVALID_COUNTED_CASH' using errcode='22023'; end if;
 if pg_catalog.abs(v_difference)>=0.01 and NULLIF(pg_catalog.btrim(p_notes),'') is null then raise exception 'CASH_DIFFERENCE_REASON_REQUIRED' using errcode='22023'; end if;
 update public.daily_closes set status='closed',counted_cash=p_counted_cash,expected_cash=v_expected,cash_difference=v_difference,notes=p_notes,closed_by=v_actor,closed_at=pg_catalog.now(),gross_sales=v_gross,net_sales=v_gross,cash_sales=v_cash,promptpay_sales=v_promptpay,unknown_payment_sales=v_unknown,paid_order_count=v_paid_count,cancelled_order_count=v_cancelled,refunded_order_count=0,void_order_count=0 where id=p_close_id returning * into v_close;
 return v_close;
end; $$;
revoke all on function public.finalize_daily_close_atomic(uuid,uuid,date,uuid,numeric,text) from public,anon,service_role;
grant execute on function public.finalize_daily_close_atomic(uuid,uuid,date,uuid,numeric,text) to authenticated;

-- No direct cash-movement writes: the existing atomic RPC enforces membership, reason, actor, and closed-day locks.
revoke insert, update, delete, truncate, references, trigger on public.cash_movements from public, anon, authenticated;
drop policy if exists cash_movements_insert_staff on public.cash_movements;
create or replace function public.create_cash_movement_atomic(
 p_shop_id uuid,p_branch_id uuid,p_business_date date,p_type text,p_reason text,p_amount numeric,p_note text
) returns public.cash_movements
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_actor uuid:=auth.uid(); v_role text; v_row public.cash_movements; v_requires_note boolean; v_owner_only boolean;
begin
 select sm.role into v_role from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=v_actor;
 if v_actor is null or v_role is null or v_role not in ('owner','staff') then raise exception 'OWNER_OR_STAFF_REQUIRED' using errcode='42501'; end if;
 if p_business_date is null or p_business_date > (clock_timestamp() at time zone 'Asia/Bangkok')::date then raise exception 'INVALID_BUSINESS_DATE' using errcode='22023'; end if;
 if not exists(select 1 from public.branch b where b.id=p_branch_id and b.shop_id=p_shop_id) then raise exception 'INVALID_BRANCH' using errcode='22023'; end if;
 select x.requires_note,x.owner_only into v_requires_note,v_owner_only from (values
  ('cash_in','เติมเงินทอน',false,false),('cash_in','เงินคืน / รับเงินสดอื่น',true,false),('cash_in','ปรับยอดเงินสด',true,true),
  ('cash_out','ซื้อวัตถุดิบเข้าร้าน',false,false),('cash_out','ซื้อบรรจุภัณฑ์ / ของใช้ร้าน',true,false),
  ('cash_out','ค่าใช้จ่ายร้าน',true,false),('cash_out','ฝากธนาคาร',false,false),('cash_out','เจ้าของถอนเงิน',true,true),
  ('cash_out','ปรับยอดเงินสด',true,true)
 ) as x(kind,reason,requires_note,owner_only) where x.kind=p_type and x.reason=p_reason;
 if not found then raise exception 'INVALID_CASH_MOVEMENT_REASON_FOR_TYPE' using errcode='22023'; end if;
 if v_owner_only and v_role<>'owner' then raise exception 'OWNER_REQUIRED_FOR_CASH_MOVEMENT_REASON' using errcode='42501'; end if;
 if v_requires_note and NULLIF(pg_catalog.btrim(p_note),'') is null then raise exception 'CASH_MOVEMENT_NOTE_REQUIRED' using errcode='22023'; end if;
 if p_amount is null or p_amount::text in ('NaN','Infinity','-Infinity') or p_amount<=0 then raise exception 'INVALID_CASH_MOVEMENT_AMOUNT' using errcode='22023'; end if;
 perform public.assert_business_day_open(p_shop_id,p_branch_id,p_business_date);
 insert into public.cash_movements(shop_id,branch_id,business_date,type,reason,amount,note,created_by)
 values(p_shop_id,p_branch_id,p_business_date,p_type,p_reason,p_amount,p_note,v_actor) returning * into v_row;
 return v_row;
end; $$;
revoke all on function public.create_cash_movement_atomic(uuid,uuid,date,text,text,numeric,text) from public,anon,service_role;
grant execute on function public.create_cash_movement_atomic(uuid,uuid,date,text,text,numeric,text) to authenticated;

-- Record the real authenticated actor for cancellations, including legacy orders.
alter table public.orders add column if not exists cancelled_by_user_id uuid;
create or replace function talvo.protect_sale_snapshot() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if tg_table_name = 'orders' then
    if tg_op = 'UPDATE' then
      if old.status is distinct from 'cancelled' and new.status = 'cancelled' then
        new.cancelled_by_user_id := auth.uid();
      elsif new.cancelled_by_user_id is distinct from old.cancelled_by_user_id then
        raise exception 'CANCELLATION_ACTOR_IMMUTABLE' using errcode = '55000';
      end if;
    end if;
    if old.inventory_snapshot is null then
      if tg_op = 'DELETE' then return old; end if;
      return new;
    end if;
    if tg_op = 'DELETE' then raise exception 'SALE_HISTORY_IMMUTABLE' using errcode = '55000'; end if;
    if (to_jsonb(new) - array['status','note','cancel_reason','cancel_note','cancelled_at','cancelled_by','cancelled_by_user_id','stock_refunded','stock_refunded_at'])
       is distinct from
       (to_jsonb(old) - array['status','note','cancel_reason','cancel_note','cancelled_at','cancelled_by','cancelled_by_user_id','stock_refunded','stock_refunded_at']) then
      raise exception 'SALE_HISTORY_IMMUTABLE' using errcode = '55000';
    end if;
  elsif tg_table_name = 'order_items' then
    if old.recipe_snapshot is not null then
      raise exception 'SALE_HISTORY_IMMUTABLE' using errcode = '55000';
    end if;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;
revoke all on function talvo.protect_sale_snapshot() from public, anon, authenticated, service_role;

-- An independent owner check is optional and append-only. It never changes the closed sales snapshot.
create table public.daily_close_verifications (
  id uuid primary key default gen_random_uuid(),
  daily_close_id uuid not null references public.daily_closes(id) on delete restrict,
  verified_cash numeric,
  verified_promptpay numeric,
  note text,
  verified_by uuid not null,
  verified_at timestamptz not null default clock_timestamp(),
  check (verified_cash is not null or verified_promptpay is not null),
  check (verified_cash is null or (verified_cash >= 0 and verified_cash::text not in ('NaN','Infinity','-Infinity'))),
  check (verified_promptpay is null or (verified_promptpay >= 0 and verified_promptpay::text not in ('NaN','Infinity','-Infinity')))
);
create index daily_close_verifications_close_time_idx on public.daily_close_verifications(daily_close_id,verified_at desc,id);
alter table public.daily_close_verifications enable row level security;
revoke all on public.daily_close_verifications from public,anon,authenticated;
grant select on public.daily_close_verifications to service_role;

create or replace function public.record_daily_close_verification(
 p_shop_id uuid,p_branch_id uuid,p_business_date date,p_cash numeric,p_promptpay numeric,p_note text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_actor uuid:=auth.uid(); v_close public.daily_closes; v_verification public.daily_close_verifications;
begin
 if v_actor is null or not exists(select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=v_actor and m.role='owner') then
   raise exception 'OWNER_REQUIRED' using errcode='42501';
 end if;
 if not exists(select 1 from public.branch b where b.shop_id=p_shop_id and b.id=p_branch_id) then
   raise exception 'INVALID_BRANCH' using errcode='22023';
 end if;
 if (p_cash is null and p_promptpay is null) or
    (p_cash is not null and (p_cash<0 or p_cash::text in ('NaN','Infinity','-Infinity'))) or
    (p_promptpay is not null and (p_promptpay<0 or p_promptpay::text in ('NaN','Infinity','-Infinity'))) then
   raise exception 'INVALID_VERIFIED_AMOUNTS' using errcode='22023';
 end if;
 select * into v_close from public.daily_closes where shop_id=p_shop_id and branch_id=p_branch_id
  and business_date=p_business_date and status in ('closed','approved') for share;
 if not found then raise exception 'DAILY_CLOSE_NOT_FINALIZED' using errcode='P0001'; end if;
 if ((p_cash is not null and (round(p_cash,2) <> round(v_close.expected_cash,2) or round(p_cash,2) <> round(v_close.counted_cash,2))) or
     (p_promptpay is not null and round(p_promptpay,2) <> round(v_close.promptpay_sales,2)))
    and nullif(btrim(p_note),'') is null then
   raise exception 'VERIFICATION_DIFFERENCE_REASON_REQUIRED' using errcode='22023';
 end if;
 insert into public.daily_close_verifications(daily_close_id,verified_cash,verified_promptpay,note,verified_by)
 values(v_close.id,round(p_cash,2),round(p_promptpay,2),nullif(left(btrim(p_note),500),''),v_actor)
 returning * into v_verification;
 return to_jsonb(v_verification);
end $$;
revoke all on function public.record_daily_close_verification(uuid,uuid,date,numeric,numeric,text) from public,anon,authenticated,service_role;
grant execute on function public.record_daily_close_verification(uuid,uuid,date,numeric,numeric,text) to authenticated;

-- Manual adjustments must update stock and its audit row in the same transaction.
alter table public.stock_logs add column if not exists actor_user_id uuid;
alter table public.stock_logs add column if not exists adjustment_reason text;
revoke insert, update, delete, truncate, references, trigger on public.stock_logs from public,anon,authenticated;
revoke insert, update, delete, truncate, references, trigger on public.ingredients from public,anon,authenticated;

create or replace function talvo.capture_stock_log_actor() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
 if auth.uid() is not null then new.actor_user_id := auth.uid(); end if;
 return new;
end $$;
create trigger stock_logs_capture_actor before insert on public.stock_logs
for each row execute function talvo.capture_stock_log_actor();
revoke all on function talvo.capture_stock_log_actor() from public,anon,authenticated,service_role;

create or replace function public.adjust_legacy_stock_atomic(
 p_shop_id uuid,p_branch_id uuid,p_ingredient_id uuid,p_mode text,p_quantity numeric,p_reason text,p_note text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_actor uuid:=auth.uid(); v_ing public.ingredients; v_before numeric; v_after numeric; v_type text; v_note text;
begin
 if v_actor is null or not exists(select 1 from public.shop_members m where m.shop_id=p_shop_id and m.user_id=v_actor and m.role in ('owner','staff')) then
   raise exception 'OWNER_OR_STAFF_REQUIRED' using errcode='42501';
 end if;
 if not exists(select 1 from public.branch b where b.shop_id=p_shop_id and b.id=p_branch_id) then
   raise exception 'INVALID_BRANCH' using errcode='22023';
 end if;
 if p_quantity is null or p_quantity::text in ('NaN','Infinity','-Infinity') or p_reason is null or p_mode is null
   or not ((p_reason='count' and p_mode='set' and p_quantity>=0)
     or (p_reason='in' and p_mode='delta' and p_quantity>0)
     or (p_reason in ('waste','deduct') and p_mode='delta' and p_quantity<0)) then
   raise exception 'INVALID_STOCK_ADJUSTMENT' using errcode='22023';
 end if;
 if p_reason<>'in' and nullif(btrim(p_note),'') is null then
   raise exception 'STOCK_ADJUSTMENT_REASON_REQUIRED' using errcode='22023';
 end if;
 perform public.assert_business_day_open(p_shop_id,p_branch_id,(clock_timestamp() at time zone 'Asia/Bangkok')::date);
 perform id from public.shops where id=p_shop_id for update;
 perform id from public.branch where shop_id=p_shop_id and id=p_branch_id for update;
 select * into v_ing from public.ingredients where id=p_ingredient_id and shop_id=p_shop_id and branch_id=p_branch_id
  and is_active and archived_at is null for update;
 if not found then raise exception 'INGREDIENT_NOT_FOUND' using errcode='P0001'; end if;
 v_before := v_ing.stock;
 v_after := case when p_mode='set' then p_quantity else v_before+p_quantity end;
 if v_after<0 then raise exception 'INSUFFICIENT_STOCK' using errcode='22023'; end if;
 if v_after=v_before and p_reason<>'count' then raise exception 'NO_STOCK_CHANGE' using errcode='22023'; end if;
 v_type := case p_reason when 'in' then 'add' when 'waste' then 'waste' when 'deduct' then 'deduct' else 'adjust' end;
 v_note := nullif(left(btrim(p_note),500),'');
 update public.ingredients set stock=v_after,updated_at=clock_timestamp() where id=v_ing.id returning * into v_ing;
 insert into public.stock_logs(ingredient_id,order_id,amount,type,note,before_stock,after_stock,shop_id,branch_id,actor_user_id,adjustment_reason)
 values(v_ing.id,null,abs(v_ing.stock-v_before),v_type,v_note,v_before,v_ing.stock,p_shop_id,p_branch_id,v_actor,p_reason);
 return jsonb_build_object('ok',true,'ingredient_id',v_ing.id,'type',v_type,'before_stock',v_before,'after_stock',v_ing.stock,
  'amount',abs(v_ing.stock-v_before),'note',v_note,'ingredient',jsonb_build_object('id',v_ing.id,'name',v_ing.name,'stock',v_ing.stock,'unit',v_ing.unit));
end $$;
revoke all on function public.adjust_legacy_stock_atomic(uuid,uuid,uuid,text,numeric,text,text) from public,anon,authenticated,service_role;
grant execute on function public.adjust_legacy_stock_atomic(uuid,uuid,uuid,text,numeric,text,text) to authenticated;
