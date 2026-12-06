create or replace function public.dispatch_update(
 p_request uuid, p_expected jsonb, p_action text,
 p_value text default '', p_reason text default ''
) returns uuid language plpgsql security invoker set search_path=public as $$
declare
 ids bigint[]; n integer; r public.orders%rowtype; expected jsonb;
 before_rows jsonb; after_rows jsonb; stamp timestamptz:=now(); ref text;
begin
 perform pg_advisory_xact_lock(hashtextextended(p_request::text,0));
 if exists(select 1 from public.dispatch_events where event_id=p_request) then return p_request; end if;
 if jsonb_typeof(p_expected) is distinct from 'array' or jsonb_array_length(p_expected)=0 then raise exception '请选择订单'; end if;
 select array_agg(distinct (x->>'id')::bigint) into ids from jsonb_array_elements(p_expected) x;
 if cardinality(ids)<>jsonb_array_length(p_expected) then raise exception '订单编号重复'; end if;
 perform id from public.orders where id=any(ids) order by id for update;
 select count(*) into n from public.orders where id=any(ids);
 if n<>cardinality(ids) then raise exception '部分订单已不存在'; end if;
 for expected in select value from jsonb_array_elements(p_expected) loop
  select * into r from public.orders where id=(expected->>'id')::bigint;
  if not (to_jsonb(r) @> expected) then raise exception '订单 #% 已变动，请刷新后重试',r.id; end if;
  if r.taken_at is not null or r.status in ('卖家已发货','已完结') then raise exception '订单 #% 已带走或已发货，不可修改分配',r.id; end if;
  if p_action in ('notify','unnotify','pack','unpack','take') and r.status is distinct from '已到货' then raise exception '订单 #% 尚未签收',r.id; end if;
  if p_action='take' then
   if r.postage_paid_at is null or nullif(trim(r.recipient_name),'') is null then
    raise exception '订单 #% 发货前须已补邮、填写收件人',r.id;
   end if;
   if r.packed_at is null and not exists(
    select 1 from public.inventory_stock
     where book_name=trim(r.book_name) and location='发货地' and quantity>0
   ) then
    raise exception '订单 #% 未确认打包，且发货地无这款库存',r.id;
   end if;
  end if;
 end loop;
 select jsonb_agg(to_jsonb(o) order by id) into before_rows from public.orders o where id=any(ids);
 case p_action
 when 'purchase_date' then
  if nullif(trim(p_value),'') is null or p_value::date > (now() at time zone 'Asia/Hong_Kong')::date then raise exception '请填写真实采购日期，不可晚于今天'; end if;
  if exists(select 1 from public.orders where id=any(ids) and (stock_type is null or stock_type not in ('预售','預售') or status is null or status not in ('我方已下单','官方已发货','已合包','在途','已到达我方仓库','已到货'))) then raise exception '仅能给已采购的预售订单补填采购日期'; end if;
  update public.orders set purchase_order_date=p_value::date,deadline=p_value::date+15 where id=any(ids);
 when 'recipient' then
  if nullif(trim(p_value),'') is null then raise exception '请填写收件人姓名'; end if;
  update public.orders set
   packed_at=case when recipient_name is distinct from trim(p_value) then null else packed_at end,
   packing_ref=case when recipient_name is distinct from trim(p_value) then null else packing_ref end,
   recipient_name=trim(p_value) where id=any(ids);
 when 'notify' then update public.orders set shipping_notified_at=coalesce(shipping_notified_at,stamp) where id=any(ids);
 when 'unnotify' then update public.orders set shipping_notified_at=null where id=any(ids);
 when 'pay' then update public.orders set postage_paid_at=coalesce(postage_paid_at,stamp) where id=any(ids);
 when 'unpay' then update public.orders set postage_paid_at=null where id=any(ids);
 when 'pack' then
  ref:=coalesce(nullif(trim(p_value),''),'打包-'||substr(p_request::text,1,8));
  update public.orders set packed_at=stamp,packing_ref=ref where id=any(ids);
 when 'unpack' then update public.orders set packed_at=null,packing_ref=null where id=any(ids);
 when 'take' then update public.orders set taken_at=stamp,status='卖家已发货' where id=any(ids);
 else raise exception '不支持的操作';
 end case;
 select jsonb_agg(to_jsonb(o) order by id) into after_rows from public.orders o where id=any(ids);
 insert into public.dispatch_events(event_id,kind,order_ids,reason,before_data,after_data)
 values(p_request,p_action,ids,coalesce(p_reason,''),before_rows,after_rows);
 return p_request;
end; $$;
revoke all on function public.dispatch_update(uuid,jsonb,text,text,text) from public,anon,authenticated;
grant execute on function public.dispatch_update(uuid,jsonb,text,text,text) to service_role;

notify pgrst,'reload schema';