create or replace function public.inventory_prepare_order(
 p_order_id bigint, p_expected_book text
) returns bigint language plpgsql security invoker set search_path=public as $$
declare r public.orders%rowtype; available integer; reserved integer; name text;
begin
 select * into r from public.orders where id=p_order_id for update;
 if not found then raise exception '订单不存在：#%',p_order_id; end if;
 name := trim(r.book_name);
 if name is distinct from trim(p_expected_book) then raise exception '订单书款已变动，请刷新'; end if;
 if r.status='已到货' and r.taken_at is null then return r.id; end if;
 if r.status is distinct from '买家已下单' or r.taken_at is not null then
   raise exception '订单状态已变动，请刷新'; end if;
 perform pg_advisory_xact_lock(hashtextextended(name,4242));
 select quantity into available from public.inventory_stock
  where book_name=name and location='发货地';
 if coalesce(available,0)<1 then raise exception '发货地暂无这款书：%',name; end if;
 select count(*) into reserved from public.orders
  where book_name=name and status='已到货' and taken_at is null;
 if reserved>=available then raise exception '发货地库存已被其他待发订单占用：%',name; end if;
 update public.orders set status='已到货',
   allocation_note=concat_ws('；',nullif(trim(r.allocation_note),''),'使用发货地现货安排发货')
  where id=p_order_id;
 return p_order_id;
end; $$;
revoke all on function public.inventory_prepare_order(bigint,text) from public,anon,authenticated;
grant execute on function public.inventory_prepare_order(bigint,text) to service_role;
notify pgrst,'reload schema';