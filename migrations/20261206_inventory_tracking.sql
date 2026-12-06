create table if not exists public.inventory_stock (
  book_name text not null check (length(trim(book_name)) > 0),
  location text not null check (location in ('仓库','发货地')),
  quantity integer not null default 0 check (quantity >= 0),
  updated_at timestamptz not null default now(),
  primary key (book_name, location)
);
alter table public.inventory_stock enable row level security;
revoke all on public.inventory_stock from anon, authenticated;
grant select, insert, update on public.inventory_stock to service_role;

create table if not exists public.inventory_events (
  event_id uuid primary key,
  created_at timestamptz not null default now(),
  action text not null check (action in ('receive','transfer','adjust_up','adjust_down','dispatch','untracked_dispatch')),
  book_name text not null,
  from_location text,
  to_location text,
  quantity integer not null check (quantity > 0),
  order_id bigint,
  note text not null default ''
);
create unique index if not exists inventory_events_one_dispatch_per_order
  on public.inventory_events(order_id) where order_id is not null;
create index if not exists inventory_events_recent on public.inventory_events(created_at desc);
alter table public.inventory_events enable row level security;
revoke all on public.inventory_events from anon, authenticated;
grant select, insert on public.inventory_events to service_role;

create or replace function public.inventory_change(
  p_request uuid, p_action text, p_book_name text, p_from_location text,
  p_to_location text, p_quantity integer, p_note text default ''
) returns uuid language plpgsql security invoker set search_path=public as $$
declare name text := trim(p_book_name); changed integer;
begin
  if exists(select 1 from public.inventory_events where event_id=p_request) then return p_request; end if;
  if p_request is null or name is null or name='' or p_quantity is null or p_quantity<=0 or p_quantity>10000
  then raise exception '请输入有效书名和正整数本数'; end if;
  if p_action not in ('receive','transfer','adjust_up','adjust_down') or p_action is null
  then raise exception '未知库存操作'; end if;
  if (p_action in ('receive','adjust_up') and coalesce(p_to_location,'') not in ('仓库','发货地'))
     or (p_action='adjust_down' and coalesce(p_from_location,'') not in ('仓库','发货地'))
     or (p_action='transfer' and (coalesce(p_from_location,'') not in ('仓库','发货地') or coalesce(p_to_location,'') not in ('仓库','发货地') or p_from_location=p_to_location))
  then raise exception '请核对库存地点'; end if;
  if p_action in ('adjust_up','adjust_down') and nullif(trim(p_note),'') is null
  then raise exception '盘点调整须填写原因'; end if;
  perform pg_advisory_xact_lock(hashtextextended(name,4242));
  insert into public.inventory_stock(book_name,location,quantity)
    values(name,'仓库',0),(name,'发货地',0)
    on conflict (book_name,location) do nothing;
  if p_action in ('transfer','adjust_down') then
    update public.inventory_stock set quantity=quantity-p_quantity,updated_at=now()
     where book_name=name and location=p_from_location and quantity>=p_quantity;
    get diagnostics changed=row_count;
    if changed<>1 then raise exception '来源地点库存不足：% / %',name,p_from_location; end if;
  end if;
  if p_action in ('receive','transfer','adjust_up') then
    update public.inventory_stock set quantity=quantity+p_quantity,updated_at=now()
     where book_name=name and location=p_to_location;
  end if;
  insert into public.inventory_events(event_id,action,book_name,from_location,to_location,quantity,note)
    values(p_request,p_action,name,
      case when p_action in ('transfer','adjust_down') then p_from_location else null end,
      case when p_action in ('transfer','receive','adjust_up') then p_to_location else null end,
      p_quantity,coalesce(p_note,''));
  return p_request;
end; $$;
revoke all on function public.inventory_change(uuid,text,text,text,text,integer,text) from public,anon,authenticated;
grant execute on function public.inventory_change(uuid,text,text,text,text,integer,text) to service_role;

create or replace function public.inventory_deduct_on_dispatch()
returns trigger language plpgsql security definer set search_path=public as $$
declare changed integer; name text := trim(new.book_name);
begin
  if new.status is distinct from old.status
     and new.status in ('卖家已发货','已完结')
     and old.status is distinct from '卖家已发货' and old.status is distinct from '已完结' then
    if name is null or name='' then raise exception '订单 #% 缺少书名',new.id; end if;
    if exists(select 1 from public.inventory_events where order_id=new.id) then return new; end if;
    perform pg_advisory_xact_lock(hashtextextended(name,4242));
    if exists(select 1 from public.inventory_stock where book_name=name) then
      update public.inventory_stock set quantity=quantity-1,updated_at=now()
       where book_name=name and location='发货地' and quantity>=1;
      get diagnostics changed=row_count;
      if changed<>1 then raise exception '发货地库存不足：#% %，请先入库或从仓库移库',new.id,name; end if;
      insert into public.inventory_events(event_id,action,book_name,from_location,quantity,order_id,note)
        values(gen_random_uuid(),'dispatch',name,'发货地',1,new.id,'发货自动扣减');
    else
      insert into public.inventory_events(event_id,action,book_name,quantity,order_id,note)
        values(gen_random_uuid(),'untracked_dispatch',name,1,new.id,'历史书款未建库存，未扣减');
    end if;
  end if;
  return new;
end; $$;
revoke all on function public.inventory_deduct_on_dispatch() from public,anon,authenticated;
drop trigger if exists inventory_order_dispatch on public.orders;
create trigger inventory_order_dispatch after update of status on public.orders
 for each row execute function public.inventory_deduct_on_dispatch();
notify pgrst,'reload schema';