create table if not exists public.inventory_arrivals (
  order_id bigint primary key,
  book_name text not null,
  package_id text not null,
  arrived_at timestamptz not null default now(),
  request_id uuid
);
alter table public.inventory_arrivals enable row level security;
revoke all on public.inventory_arrivals from anon, authenticated;
grant select, insert on public.inventory_arrivals to service_role;

create or replace function public.receive_shipping_package(
  p_request uuid, p_package_id text, p_expected jsonb
) returns integer language plpgsql security invoker set search_path=public as $$
declare
  ids bigint[]; n integer; expected jsonb; r public.orders%rowtype;
  book text;
begin
  if p_request is null or nullif(trim(p_package_id),'') is null
     or jsonb_typeof(p_expected) is distinct from 'array'
     or jsonb_array_length(p_expected)=0 then raise exception '请选择有效的在途包裹'; end if;
  select array_agg(distinct (x->>'id')::bigint) into ids from jsonb_array_elements(p_expected) x;
  if cardinality(ids)<>jsonb_array_length(p_expected) then raise exception '订单编号重复'; end if;
  perform id from public.orders where id=any(ids) order by id for update;
  select count(*) into n from public.orders where id=any(ids);
  if n<>cardinality(ids) then raise exception '部分订单已不存在'; end if;
  -- A repeated click returns the same count without adding stock again.
  if not exists (
    select 1 from public.orders o left join public.inventory_arrivals a on a.order_id=o.id
    where o.id=any(ids) and
      (o.status is distinct from '已到货' or a.order_id is null
       or a.package_id is distinct from p_package_id or a.book_name is distinct from trim(o.book_name))
  ) then return n; end if;
  for expected in select value from jsonb_array_elements(p_expected) loop
    select * into r from public.orders where id=(expected->>'id')::bigint;
    if not (to_jsonb(r) @> expected) then raise exception '订单 #% 已变动，请刷新后重试',r.id; end if;
    if r.status is distinct from '在途' or r.package_id is distinct from p_package_id
       or r.shipping_fee is null or r.taken_at is not null then
      raise exception '订单 #% 不是此包裹可签收的在途件',r.id;
    end if;
    if nullif(trim(r.book_name),'') is null then raise exception '订单 #% 缺少书名',r.id; end if;
    if exists(select 1 from public.inventory_arrivals where order_id=r.id)
       then raise exception '订单 #% 已入库，请刷新',r.id; end if;
  end loop;
  for r in select * from public.orders where id=any(ids) order by book_name,id loop
    book:=trim(r.book_name);
    perform pg_advisory_xact_lock(hashtextextended(book,4242));
    insert into public.inventory_stock(book_name,location,quantity)
      values(book,'仓库',1)
      on conflict (book_name,location) do update
        set quantity=public.inventory_stock.quantity+1,updated_at=now();
    insert into public.inventory_stock(book_name,location,quantity)
      values(book,'发货地',0)
      on conflict (book_name,location) do nothing;
    insert into public.inventory_arrivals(order_id,book_name,package_id,request_id)
      values(r.id,book,p_package_id,p_request);
    insert into public.inventory_events(event_id,action,book_name,to_location,quantity,note)
      values(gen_random_uuid(),'receive',book,'仓库',1,
             '物流签收：订单 #'||r.id||'，包裹 '||p_package_id);
    update public.orders set status='已到货' where id=r.id;
  end loop;
  return n;
end; $$;
revoke all on function public.receive_shipping_package(uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.receive_shipping_package(uuid,text,jsonb) to service_role;
notify pgrst,'reload schema';
