-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 4: fuel orders and the
-- delivery-matching suggestion.
--
-- delivery_id references draft_deliveries(id), not deliveries(id) real
-- table's own id: draft_deliveries.id is the ONE identifier stable
-- across a delivery's whole life (the manager records it there first;
-- deliveries.draft_delivery_id links back to that same id once the day
-- is approved, and the draft row is never deleted, per 0033's "nothing
-- wiped" rule). Matching against the real table would mean waiting for
-- approval before an order could ever be matched, when the spec's own
-- wording ("when the manager records a delivery, suggest matching it")
-- is about the moment it's first entered, long before approval.
--
-- Rollback: drop fuel_orders. Nothing else references it.

create table fuel_orders (
  id bigserial primary key,
  order_date date not null default current_date,
  product text not null check (product in ('PMS', 'AGO', 'VP')),
  litres numeric not null check (litres > 0 and litres % 5000 = 0),
  amount_paid numeric,
  vivo_ref text,
  status text not null default 'paid' check (status in ('paid', 'dispatched', 'delivered', 'cancelled')),
  delivered_on date,
  delivery_id bigint references draft_deliveries(id),
  notes text,
  created_by uuid references profiles(id),
  updated_by uuid references profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index fuel_orders_status_idx on fuel_orders (status);
create index fuel_orders_product_idx on fuel_orders (product);

create trigger fuel_orders_set_created_by
  before insert on fuel_orders
  for each row execute function set_created_by();

create trigger fuel_orders_set_updated_meta
  before update on fuel_orders
  for each row execute function set_updated_meta();

create trigger fuel_orders_audit
  after insert or update or delete on fuel_orders
  for each row execute function audit_row();

alter table fuel_orders enable row level security;

-- Director-plane only, full stop — a station role role never needs to
-- see what's on order or what was paid Vivo, same reasoning as
-- vivo_invoices (0007) staying admin-only ("station roles never see
-- cost", 4.2). The matching SUGGESTION a manager's delivery entry might
-- imply is surfaced to the director on this screen, not to the manager
-- — nothing here needs a station-role grant at all.
create policy fuel_orders_admin on fuel_orders
  for all
  using (is_admin())
  with check (is_admin());

-- fn_unmatched_deliveries(): every draft_deliveries row (any date, not
-- just today) with no fuel_orders row pointing at it yet, each paired
-- with the oldest still-open, same-product, unmatched order (FIFO) if
-- one exists — the suggestion the director confirms or ignores. Also
-- flags a delivery sitting unmatched more than 3 days.
create function fn_unmatched_deliveries()
returns table(
  delivery_id bigint, trading_date date, product text, invoiced_litres numeric, truck_reg text,
  suggested_order_id bigint, suggested_order_date date, days_open integer, flagged boolean
)
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  if not is_admin() then
    return;
  end if;
  return query
    select
      d.id, d.trading_date, d.product, d.invoiced_litres, d.truck_reg,
      o.id, o.order_date,
      (current_date - d.trading_date)::integer,
      (current_date - d.trading_date) > 3
    from draft_deliveries d
    left join lateral (
      select fo.id, fo.order_date
      from fuel_orders fo
      where fo.product = d.product and fo.status in ('paid', 'dispatched')
        and fo.delivery_id is null
      order by fo.order_date
      limit 1
    ) o on true
    where not exists (select 1 from fuel_orders fo2 where fo2.delivery_id = d.id)
    order by d.trading_date;
end;
$$;

-- fn_open_fuel_orders(): every open (paid/dispatched) order, with how
-- long it's been open and whether that crosses the 3-day flag — the
-- list the Fuel orders screen shows by default.
create function fn_open_fuel_orders()
returns table(
  id bigint, order_date date, product text, litres numeric, amount_paid numeric,
  vivo_ref text, status text, days_open integer, flagged boolean, notes text
)
language plpgsql
security definer
set search_path = public
stable
as $$
begin
  if not is_admin() then
    return;
  end if;
  return query
    select
      fo.id, fo.order_date, fo.product, fo.litres, fo.amount_paid, fo.vivo_ref, fo.status,
      (current_date - fo.order_date)::integer,
      (current_date - fo.order_date) > 3,
      fo.notes
    from fuel_orders fo
    where fo.status in ('paid', 'dispatched')
    order by fo.order_date;
end;
$$;

-- confirm_fuel_order_match(): the director's one confirming action —
-- links the order to the delivery and marks it delivered, using the
-- delivery's own trading_date as delivered_on (the delivery having
-- physically arrived that day IS what "delivered" means here, not a
-- separately-typed date that could disagree with it).
create function confirm_fuel_order_match(p_order_id bigint, p_delivery_id bigint)
returns fuel_orders
language plpgsql
security definer
set search_path = public
as $$
declare
  rec fuel_orders;
  d draft_deliveries;
begin
  if not is_admin() then
    raise exception 'only a director can confirm a fuel order match';
  end if;
  select * into rec from fuel_orders where id = p_order_id for update;
  if rec is null then
    raise exception 'fuel order % does not exist', p_order_id;
  end if;
  if rec.status not in ('paid', 'dispatched') then
    raise exception 'fuel order % is %, not open', p_order_id, rec.status;
  end if;
  select * into d from draft_deliveries where id = p_delivery_id;
  if d is null then
    raise exception 'delivery % does not exist', p_delivery_id;
  end if;
  if d.product <> rec.product then
    raise exception 'delivery % is % but order % is for %', p_delivery_id, d.product, p_order_id, rec.product;
  end if;
  if exists (select 1 from fuel_orders where delivery_id = p_delivery_id) then
    raise exception 'delivery % is already matched to another order', p_delivery_id;
  end if;

  update fuel_orders set
    delivery_id = p_delivery_id,
    status = 'delivered',
    delivered_on = d.trading_date
  where id = p_order_id;

  select * into rec from fuel_orders where id = p_order_id;
  return rec;
end;
$$;
