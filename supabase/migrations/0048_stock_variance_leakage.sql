-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 5, section 5.7:
-- stock variance and leakage. Section 5.8 (non-fuel) needs no new
-- backend at all -- dashboard.js computes it client-side from the
-- shop/lpg/lubes/filters sales fn_dashboard_days() already returns,
-- applying calc.js's own nonFuelMarginFor() per day, the same helper
-- the rest of the app already uses for this lookup.
--
-- Scoped to APPROVED days only, unlike most of this phase. Stock
-- variance is inherently a dip-chain fact (v_stock_chain's cumulative
-- run depends on knowing every prior day's place in it), not a single
-- day's own numbers the way fn_provisional_day_summary() could preview
-- -- there is no well-defined "provisional" stock variance before a
-- day's dip chain is finalised at approval, same reasoning as the
-- stock-related fields fn_provisional_day_summary() already leaves out
-- (0045's header comment).
--
-- Rollback: drop the three functions and their composite types.
-- Nothing stored is touched either way.

create type stock_variance_summary_row as (
  product text,
  delivery_days_variance_l numeric, delivery_days_variance_cost numeric,
  non_delivery_days_variance_l numeric, non_delivery_days_variance_cost numeric,
  cum_since_delivery_l numeric, cum_since_delivery_pct numeric, cum_since_date date, cum_days integer
);

create function fn_stock_variance_summary(p_from date, p_to date)
returns setof stock_variance_summary_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  prod text;
  r stock_variance_summary_row;
begin
  if not is_admin() then
    return;
  end if;

  foreach prod in array array['PMS', 'AGO', 'VP'] loop
    r := null::stock_variance_summary_row;
    r.product := prod;

    select
      coalesce(sum(case when pf.deliv > 0 then pf.total_variance end), 0),
      coalesce(sum(case when pf.deliv > 0 then pf.total_variance * pf.cost end), 0),
      coalesce(sum(case when pf.deliv = 0 then pf.total_variance end), 0),
      coalesce(sum(case when pf.deliv = 0 then pf.total_variance * pf.cost end), 0)
    into r.delivery_days_variance_l, r.delivery_days_variance_cost, r.non_delivery_days_variance_l, r.non_delivery_days_variance_cost
    from v_fuel_by_product pf
    join day_records dr on dr.trading_date = pf.trading_date
    where pf.product = prod and dr.status = 'APPROVED' and pf.trading_date between p_from and p_to;

    select sc.cum_var, sc.cum_pct, sc.since, sc.days
      into r.cum_since_delivery_l, r.cum_since_delivery_pct, r.cum_since_date, r.cum_days
    from v_stock_chain sc
    join day_records dr2 on dr2.trading_date = sc.trading_date
    where sc.product = prod and dr2.status = 'APPROVED' and sc.trading_date <= p_to and not sc.is_reset
    order by sc.trading_date desc limit 1;

    return next r;
  end loop;
end;
$$;

create type delivery_shortfall_claim_row as (
  delivery_id bigint, trading_date date, product text, invoiced_litres numeric,
  shortfall_litres numeric, shortfall_pct numeric, shortfall_at_cost numeric, truck_reg text
);

create function fn_delivery_shortfall_claims(p_from date, p_to date)
returns setof delivery_shortfall_claim_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  dev_pct numeric;
begin
  if not is_admin() then
    return;
  end if;
  select delivery_variance_pct into dev_pct from settings where id = 1;
  return query
    select s.delivery_id, s.trading_date, s.product, s.invoiced_litres,
      s.shortfall_litres, (s.shortfall_litres / s.invoiced_litres * 100), s.shortfall_at_cost, d.truck_reg
    from v_delivery_shortfall s
    join deliveries d on d.id = s.delivery_id
    where s.trading_date between p_from and p_to
      and abs(s.shortfall_litres) / s.invoiced_litres * 100 > dev_pct
    order by s.shortfall_at_cost desc;
end;
$$;

create type top_loss_day_row as (trading_date date, loss_at_cost numeric);

create function fn_top_loss_days(p_from date, p_to date, p_limit integer default 5)
returns setof top_loss_day_row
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
    select pf.trading_date, sum(pf.total_variance * pf.cost)
    from v_fuel_by_product pf
    join day_records dr on dr.trading_date = pf.trading_date
    where dr.status = 'APPROVED' and pf.trading_date between p_from and p_to
    group by pf.trading_date
    order by sum(pf.total_variance * pf.cost) asc
    limit p_limit;
end;
$$;
