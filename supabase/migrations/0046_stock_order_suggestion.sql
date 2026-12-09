-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 5, section 5.4:
-- stock status per product and today's order suggestion.
--
-- Scope note: "make every number below an admin setting" is read as
-- the NUMERIC parameters (tank capacity, load size, the worst-case
-- delivery offset, the buffer, the three target-cover tiers and their
-- fuel-money breakpoints) -- all seven are real settings columns
-- below. "Order days: Monday-Saturday; no delivery on Sunday" is a
-- calendar fact about this station's trucks, not a number, and is
-- fixed in fn_is_order_day() rather than built out as a configurable
-- weekly calendar -- a materially bigger feature the spec doesn't
-- give parameters for.
--
-- Depletion model: every projection here uses ONE pooled number,
-- current_stock + ordered_not_delivered, depleted at the 30-day
-- average -- exactly how "Days of cover" is itself defined in the
-- spec. It does NOT model exactly when an already-open order arrives
-- (fuel_orders doesn't promise a delivery date, only "paid" or
-- "dispatched"), so a projection already carries whatever's on order
-- as stock on hand from day one. Depletion runs by CALENDAR day,
-- including Sunday -- rule 6 ("a Saturday suggestion must also cover
-- Sunday's sales") falls out of that for free; only the DELIVERY-DAY
-- count (fn_worst_case_delivery_date) skips Sunday.
--
-- Rollback: drop the three new functions, the two composite types,
-- fuel_money_entries, and the settings columns. Nothing stored by the
-- rest of the app is touched either way.

alter table settings
  add column tank_capacity_pms numeric not null default 31500,
  add column tank_capacity_ago numeric not null default 31500,
  add column tank_capacity_vp numeric not null default 31500,
  add column order_load_litres numeric not null default 5000,
  add column worst_case_delivery_days integer not null default 3,
  add column stock_buffer_days numeric not null default 3,
  add column target_cover_days_low numeric not null default 5,
  add column target_cover_days_mid numeric not null default 6,
  add column target_cover_days_high numeric not null default 8,
  add column fuel_money_tier1_max numeric not null default 250000000,
  add column fuel_money_tier2_max numeric not null default 300000000;

-- Director-entered, defaulting to the last value entered (the
-- frontend reads the latest row to prefill the input; a re-save of
-- the same figure just adds another row, harmless and cheap).
create table fuel_money_entries (
  id bigserial primary key,
  amount numeric not null,
  entered_by uuid references profiles(id),
  entered_at timestamptz not null default now()
);

alter table fuel_money_entries enable row level security;
alter table fuel_money_entries force row level security;
create policy fuel_money_entries_admin on fuel_money_entries
  for all using (is_admin()) with check (is_admin());

create trigger fuel_money_entries_audit
  after insert or update or delete on fuel_money_entries
  for each row execute function audit_row();

create function fn_is_order_day(d date)
returns boolean
language sql immutable
as $$
  select extract(dow from d) <> 0; -- Sunday is dow 0
$$;

create function fn_worst_case_delivery_date(p_order_date date, p_n integer)
returns date
language plpgsql
immutable
as $$
declare
  d date := p_order_date;
  counted integer := 0;
begin
  while counted < p_n loop
    d := d + 1;
    if fn_is_order_day(d) then
      counted := counted + 1;
    end if;
  end loop;
  return d;
end;
$$;

create function fn_avg30_litres(p_product text)
returns numeric
language sql
stable
security definer
set search_path = public
as $$
  select avg(case p_product when 'PMS' then v.litres_pms when 'AGO' then v.litres_ago when 'VP' then v.litres_vp end)
  from v_daily_report v
  join day_records dr on dr.trading_date = v.trading_date
  where dr.status = 'APPROVED' and v.trading_date between current_date - 30 and current_date - 1;
$$;

create type stock_status_row as (
  product text,
  current_stock numeric, stock_date date, stock_is_provisional boolean,
  avg30 numeric, ordered_not_delivered numeric, pooled_stock numeric, days_cover numeric,
  target_cover_days numeric, tank_capacity numeric,
  worst_case_delivery_date date, projected_stock_at_delivery numeric, projected_cover_at_delivery numeric,
  latest_safe_order_date date, status_label text
);

create function fn_stock_status()
returns setof stock_status_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  prod text;
  r stock_status_row;
  st settings;
  fuel_money numeric;
  target_cover numeric;
  approved_dip numeric; approved_date date;
  submitted_dip numeric; submitted_date date;
  i integer;
  candidate_date date;
  candidate_delivery date;
  projected numeric;
  safe_date date;
begin
  if not is_admin() then
    return;
  end if;

  select * into st from settings where id = 1;
  fuel_money := coalesce((select amount from fuel_money_entries order by entered_at desc limit 1), 0);
  target_cover := case
    when fuel_money < st.fuel_money_tier1_max then st.target_cover_days_low
    when fuel_money < st.fuel_money_tier2_max then st.target_cover_days_mid
    else st.target_cover_days_high
  end;

  foreach prod in array array['PMS', 'AGO', 'VP'] loop
    r := null::stock_status_row;
    r.product := prod;
    r.target_cover_days := target_cover;
    r.tank_capacity := case prod when 'PMS' then st.tank_capacity_pms when 'AGO' then st.tank_capacity_ago else st.tank_capacity_vp end;

    select de.trading_date, case prod when 'PMS' then de.dip_pms when 'AGO' then de.dip_ago else de.dip_vp end
      into approved_date, approved_dip
    from daily_entries de
    join day_records dr on dr.trading_date = de.trading_date
    where dr.status = 'APPROVED'
      and (case prod when 'PMS' then de.dip_pms when 'AGO' then de.dip_ago else de.dip_vp end) is not null
    order by de.trading_date desc limit 1;

    select dr.trading_date, case prod when 'PMS' then m.dip_pms when 'AGO' then m.dip_ago else m.dip_vp end
      into submitted_date, submitted_dip
    from day_records dr
    join manager_day_entries m on m.trading_date = dr.trading_date
    where dr.status in ('MANAGER_SUBMITTED', 'CASHIER_SUBMITTED')
      and (case prod when 'PMS' then m.dip_pms when 'AGO' then m.dip_ago else m.dip_vp end) is not null
    order by dr.trading_date desc limit 1;

    if submitted_date is not null and (approved_date is null or submitted_date > approved_date) then
      r.current_stock := submitted_dip; r.stock_date := submitted_date; r.stock_is_provisional := true;
    else
      r.current_stock := approved_dip; r.stock_date := approved_date; r.stock_is_provisional := false;
    end if;

    r.avg30 := fn_avg30_litres(prod);
    select coalesce(sum(litres), 0) into r.ordered_not_delivered from fuel_orders where product = prod and status in ('paid', 'dispatched');

    if r.current_stock is null then
      r.status_label := 'No data';
      return next r;
      continue;
    end if;

    r.pooled_stock := r.current_stock + r.ordered_not_delivered;
    r.days_cover := case when r.avg30 > 0 then r.pooled_stock / r.avg30 end;
    r.worst_case_delivery_date := fn_worst_case_delivery_date(current_date, st.worst_case_delivery_days);

    if r.avg30 > 0 then
      r.projected_stock_at_delivery := r.pooled_stock - r.avg30 * (r.worst_case_delivery_date - r.stock_date);
      r.projected_cover_at_delivery := r.projected_stock_at_delivery / r.avg30;

      safe_date := null;
      for i in 0..30 loop
        candidate_date := current_date + i;
        if fn_is_order_day(candidate_date) then
          candidate_delivery := fn_worst_case_delivery_date(candidate_date, st.worst_case_delivery_days);
          projected := r.pooled_stock - r.avg30 * (candidate_delivery - r.stock_date);
          if projected / r.avg30 >= 1 then
            safe_date := candidate_date;
          else
            exit;
          end if;
        end if;
      end loop;
      r.latest_safe_order_date := safe_date;
    end if;

    r.status_label := case
      when r.days_cover is null then 'No data'
      when r.days_cover < 1 then 'Risk of stock-out on ' || to_char(r.stock_date + floor(r.days_cover)::integer, 'DD/MM/YYYY')
      when r.days_cover <= st.stock_buffer_days then 'Order today'
      when r.days_cover <= target_cover then 'Order soon — ' || round(r.days_cover, 1) || ' days'
      else 'OK — ' || round(r.days_cover, 1) || ' days'
    end;

    return next r;
  end loop;
end;
$$;

create type order_suggestion_row as (
  for_date date, is_order_day_today boolean, product text, suggested_litres numeric, reason text, is_second_load boolean
);

-- Rules 1-5 below are spec 5.4's own numbering. Rule 6 (Saturday must
-- cover Sunday) and rule 7 (V-Power not scheduled weekly) need no code
-- of their own -- see the depletion-model note above.
create function fn_order_today_suggestion()
returns setof order_suggestion_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  st settings;
  load_size numeric;
  order_date date;
  is_today_order_day boolean;
begin
  if not is_admin() then
    return;
  end if;

  select * into st from settings where id = 1;
  load_size := st.order_load_litres;

  -- Rule 1: not an order day -> suggest for the next one that is.
  is_today_order_day := fn_is_order_day(current_date);
  order_date := current_date;
  if not is_today_order_day then
    order_date := current_date + 1;
    while not fn_is_order_day(order_date) loop
      order_date := order_date + 1;
    end loop;
  end if;

  return query
  with cand as (
    select
      s.product, s.days_cover, s.avg30, s.pooled_stock, s.stock_date, s.tank_capacity, s.target_cover_days,
      fn_worst_case_delivery_date(order_date, st.worst_case_delivery_days) as delivery_date,
      s.pooled_stock - s.avg30 * (fn_worst_case_delivery_date(order_date, st.worst_case_delivery_days) - s.stock_date) as projected_at_delivery
    from fn_stock_status() s
    where s.avg30 > 0 and s.current_stock is not null
  ),
  -- Rule 5: never a load that would overflow the tank at the delivery date.
  eligible as (
    select *, (projected_at_delivery / avg30) as projected_cover
    from cand
    where projected_at_delivery + load_size <= tank_capacity
  ),
  -- Rule 2 + 3: candidates are today's cover below target (the spec's
  -- own worked example checks the flat cover number against the
  -- target at each step, not a delivery-date projection); take the
  -- lowest-cover one.
  first_pick as (
    select * from eligible where days_cover < target_cover_days order by days_cover asc limit 1
  ),
  -- Rule 4: a second load only if another product would fall below 1 day of sales by ITS delivery.
  second_pick as (
    select e.* from eligible e, first_pick f
    where e.product <> f.product and e.projected_cover < 1
    order by e.days_cover asc limit 1
  )
  select order_date, is_today_order_day, product, load_size,
    product || ': ' || round(days_cover, 1) || ' days cover incl. open orders; falls below ' || round(target_cover_days, 1)
      || '-day target by ' || to_char(delivery_date, 'DD/MM/YYYY') || ' → order ' || load_size || ' L today.',
    false
  from first_pick
  union all
  select order_date, is_today_order_day, product, load_size,
    product || ': projected under 1 day of sales by its delivery date — second load, needs cash check.',
    true
  from second_pick;
end;
$$;

create type projected_stock_point as (product text, day_date date, projected_stock numeric, pct_of_capacity numeric, tank_capacity numeric);

create function fn_projected_stock_series()
returns setof projected_stock_point
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_admin() then
    return;
  end if;
  return query
  select
    s.product, d.day_date::date,
    greatest(s.pooled_stock - s.avg30 * (d.day_date::date - s.stock_date), 0),
    case when s.tank_capacity > 0 then greatest(s.pooled_stock - s.avg30 * (d.day_date::date - s.stock_date), 0) / s.tank_capacity * 100 end,
    s.tank_capacity
  from fn_stock_status() s
  cross join lateral generate_series(current_date, current_date + 6, interval '1 day') as d(day_date)
  where s.current_stock is not null and s.avg30 > 0;
end;
$$;
