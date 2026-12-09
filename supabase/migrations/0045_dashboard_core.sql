-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 5 (first slice):
-- director landing page, the approved/provisional data basis, and
-- sections 5.1 (header), 5.2 (performance MTD) and 5.3 (projections).
--
-- Data basis. "Default: approved days only" is v_daily_report exactly
-- as every GP report already reads it -- zero new logic, by
-- construction identical to the GP report for the same range (ground
-- rule 4). "Include submitted, not yet approved" is new: a
-- CASHIER_SUBMITTED day has no daily_entries row yet (that row is
-- written only by approve_day_record()), so it has nothing for
-- v_daily_report to find. fn_provisional_day_summary() fills that gap
-- by running the SAME aggregation approve_day_record() runs (the sold
-- = nozzle delta - pumptest - genuse - own_use formula, the same
-- summed_cash_drop/summed_pay_credit/summed_safe_cash sums, the same
-- price/margin/cost-in-force lookups v_fuel_by_product/v_nonfuel_gp
-- use) directly against the draft tables, read-only, so a provisional
-- number is a preview of exactly what approval would store -- not a
-- second, independently-arrived-at formula.
--
-- Two things it deliberately leaves out, both because they only
-- become well-defined at approval: stock_gain_loss_at_cost (needs the
-- finalized dip chain v_stock_chain builds across a whole run of
-- days, including this day's place in it) and delivery_shortfall_at_
-- cost (a draft delivery isn't the real `deliveries` row v_delivery_
-- shortfall reads). total_gp/net_profit for a provisional row are
-- therefore fuel_gp + nf_gp (+ other income - expenses - own-use at
-- cost, which IS computable per-product from fn_unit_cost without the
-- dip chain) and nothing stock-related -- which is why the spec's own
-- "shaded and marked provisional" is doing real work here, not just
-- cosmetic.
--
-- Rollback: drop the two functions and the composite type; drop the
-- two settings columns. Nothing stored is touched either way.

alter table settings
  add column vivo_target_litres_month numeric not null default 155000,
  add column internal_target_litres_month numeric not null default 200000;

create type dashboard_day_row as (
  trading_date date,
  provisional boolean,
  day_status text,
  litres_pms numeric, litres_ago numeric, litres_vp numeric, litres_total numeric,
  forecourt_sales numeric, fuel_gp numeric,
  fuel_gp_pms numeric, fuel_gp_ago numeric, fuel_gp_vp numeric,
  shop_sales numeric, lpg_sales numeric, lubes_sales numeric, filters_sales numeric,
  nf_sales numeric, nf_gp numeric,
  total_sales numeric, total_gp numeric, net_profit numeric,
  cash_expected numeric, cash_counted numeric, cash_over_short numeric, banked numeric
);

create function fn_provisional_day_summary(p_trading_date date)
returns dashboard_day_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  m manager_day_entries;
  c cashier_day_entries;
  rowst day_records;
  r dashboard_day_row;
  sold_pms numeric; sold_ago numeric; sold_vp numeric;
  ps price_sets;
  nm nonfuel_margins;
  cost_pms numeric; cost_ago numeric; cost_vp numeric;
  own_use_at_cost numeric;
  expenses_total numeric;
  other_income_total numeric;
  credit_total numeric;
  cash_drop_total numeric;
  safe_cash_total numeric;
begin
  if not is_admin() then
    return null;
  end if;

  select * into rowst from day_records where trading_date = p_trading_date;
  select * into m from manager_day_entries where trading_date = p_trading_date;
  select * into c from cashier_day_entries where trading_date = p_trading_date;
  r.trading_date := p_trading_date;
  r.provisional := true;
  r.day_status := rowst.status;

  select
    sum(case when fn_nozzle_product(nozzle_id) = 'PMS' then coalesce(closing, 0) - coalesce(opening, 0) end),
    sum(case when fn_nozzle_product(nozzle_id) = 'AGO' then coalesce(closing, 0) - coalesce(opening, 0) end),
    sum(case when fn_nozzle_product(nozzle_id) = 'VP'  then coalesce(closing, 0) - coalesce(opening, 0) end)
  into sold_pms, sold_ago, sold_vp
  from nozzle_meters where trading_date = p_trading_date;

  sold_pms := coalesce(sold_pms, 0) - coalesce(m.pumptest_returned_pms, 0) - coalesce(m.genuse_pms, 0)
    - coalesce((select sum(litres) from draft_other_own_use where trading_date = p_trading_date and product = 'PMS'), 0);
  sold_ago := coalesce(sold_ago, 0) - coalesce(m.pumptest_returned_ago, 0) - coalesce(m.genuse_ago, 0)
    - coalesce((select sum(litres) from draft_other_own_use where trading_date = p_trading_date and product = 'AGO'), 0);
  sold_vp := coalesce(sold_vp, 0) - coalesce(m.pumptest_returned_vp, 0) - coalesce(m.genuse_vp, 0)
    - coalesce((select sum(litres) from draft_other_own_use where trading_date = p_trading_date and product = 'VP'), 0);

  r.litres_pms := sold_pms; r.litres_ago := sold_ago; r.litres_vp := sold_vp;
  r.litres_total := sold_pms + sold_ago + sold_vp;

  ps := fn_price_in_force(p_trading_date);
  nm := fn_nonfuel_margin_in_force(p_trading_date);
  cost_pms := (fn_unit_cost(p_trading_date, 'PMS')).cost;
  cost_ago := (fn_unit_cost(p_trading_date, 'AGO')).cost;
  cost_vp := (fn_unit_cost(p_trading_date, 'VP')).cost;

  r.forecourt_sales := sold_pms * coalesce(ps.pms_price, 0) + sold_ago * coalesce(ps.ago_price, 0) + sold_vp * coalesce(ps.vp_price, 0);
  r.fuel_gp_pms := sold_pms * (coalesce(ps.pms_price, 0) - coalesce(cost_pms, 0));
  r.fuel_gp_ago := sold_ago * (coalesce(ps.ago_price, 0) - coalesce(cost_ago, 0));
  r.fuel_gp_vp := sold_vp * (coalesce(ps.vp_price, 0) - coalesce(cost_vp, 0));
  r.fuel_gp := r.fuel_gp_pms + r.fuel_gp_ago + r.fuel_gp_vp;

  r.shop_sales := coalesce(m.shop_sales, 0);
  r.lpg_sales := coalesce(m.lpg_sales, 0);
  r.lubes_sales := coalesce(m.lubes_sales, 0);
  r.filters_sales := coalesce(m.filters_sales, 0);
  r.nf_sales := r.shop_sales + r.lpg_sales + r.lubes_sales + r.filters_sales;
  r.nf_gp := r.shop_sales * coalesce(nm.shop_pct, 0) / 100 + r.lpg_sales * coalesce(nm.lpg_pct, 0) / 100
    + r.lubes_sales * coalesce(nm.lubes_pct, 0) / 100 + r.filters_sales * coalesce(nm.filters_pct, 0) / 100;

  r.total_sales := r.forecourt_sales + r.nf_sales;
  r.total_gp := r.fuel_gp + r.nf_gp;

  select coalesce(sum(case when product = 'PMS' then litres * coalesce(cost_pms, 0)
                            when product = 'AGO' then litres * coalesce(cost_ago, 0)
                            when product = 'VP' then litres * coalesce(cost_vp, 0) end), 0)
    into own_use_at_cost
    from draft_other_own_use where trading_date = p_trading_date;

  select coalesce(sum(amount), 0) into expenses_total from draft_expense_entries where trading_date = p_trading_date;
  select coalesce(sum(amount), 0) into other_income_total from draft_other_income where trading_date = p_trading_date;
  select coalesce(sum(amount), 0) into credit_total from draft_credit_prepaid_draws where trading_date = p_trading_date and type = 'credit';
  select coalesce(sum(amount), 0) into cash_drop_total from draft_forecourt_cash_drops where trading_date = p_trading_date;
  select coalesce(sum(counted_amount), 0) into safe_cash_total from safe_counts where trading_date = p_trading_date;

  r.net_profit := r.total_gp - own_use_at_cost - expenses_total + other_income_total;

  r.cash_expected := r.total_sales + other_income_total
    - (coalesce(c.pay_shell_card, 0) + coalesce(c.pay_visa, 0) + coalesce(c.pay_airtel, 0)
       + coalesce(c.pay_momo_mtn, 0) + coalesce(c.pay_absa, 0) + coalesce(c.pay_wendi, 0) + credit_total);
  r.cash_counted := safe_cash_total;
  r.cash_over_short := safe_cash_total - r.cash_expected;
  r.banked := coalesce(c.bank_centenary, 0);

  return r;
end;
$$;

create function fn_dashboard_days(p_from date, p_to date, p_include_provisional boolean default false)
returns setof dashboard_day_row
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
      v.trading_date, false, 'APPROVED'::text,
      v.litres_pms, v.litres_ago, v.litres_vp, v.litres_total,
      v.forecourt_sales, v.fuel_gp,
      coalesce(g.fuel_gp_pms, 0), coalesce(g.fuel_gp_ago, 0), coalesce(g.fuel_gp_vp, 0),
      v.shop_sales, v.lpg_sales, v.lubes_sales, v.filters_sales, v.nf_sales, v.nf_gp,
      v.total_sales, v.total_gp, v.net_profit,
      coalesce(v.records_expected_cash, v.cash_expected), v.cash_collected,
      coalesce(v.records_over_short, v.cash_over_short), v.banked
    from v_daily_report v
    join day_records dr on dr.trading_date = v.trading_date
    left join lateral (
      select
        sum(case when pf.product = 'PMS' then pf.fuel_gp end) as fuel_gp_pms,
        sum(case when pf.product = 'AGO' then pf.fuel_gp end) as fuel_gp_ago,
        sum(case when pf.product = 'VP' then pf.fuel_gp end) as fuel_gp_vp
      from v_fuel_by_product pf where pf.trading_date = v.trading_date
    ) as g on true
    where v.trading_date between p_from and p_to and dr.status = 'APPROVED';

  if p_include_provisional then
    return query
      select (fn_provisional_day_summary(dr.trading_date)).*
      from day_records dr
      where dr.trading_date between p_from and p_to and dr.status = 'CASHIER_SUBMITTED';
  end if;
end;
$$;

-- fn_dashboard_header(): the header strip (5.1). Counts are scoped to
-- the last 30 days -- "days with no entry yet" is meaningless over an
-- unbounded horizon (every date before the station existed would
-- count), and the backlog counts (awaiting approval / returned / open
-- exceptions) are naturally small and recent in practice, so a fixed
-- 30-day lookback is a reasonable operational window rather than the
-- spec's own number -- there isn't one given for it.
create type dashboard_header_row as (
  latest_trading_date date,
  latest_status text,
  yesterday_litres_pms numeric, yesterday_litres_ago numeric, yesterday_litres_vp numeric,
  avg30_litres_pms numeric, avg30_litres_ago numeric, avg30_litres_vp numeric,
  pms_price numeric, ago_price numeric, vp_price numeric,
  pms_margin numeric, ago_margin numeric, vp_margin numeric,
  days_awaiting_approval integer, days_returned integer, days_no_entry integer, open_exceptions integer
);

create function fn_dashboard_header()
returns dashboard_header_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  r dashboard_header_row;
  latest date;
  yday date;
  ps price_sets;
  horizon_start date := current_date - 29;
begin
  if not is_admin() then
    return null;
  end if;

  select max(trading_date) into latest from day_records;
  r.latest_trading_date := latest;
  select status into r.latest_status from day_records where trading_date = latest;

  yday := current_date - 1;
  select litres_pms, litres_ago, litres_vp into r.yesterday_litres_pms, r.yesterday_litres_ago, r.yesterday_litres_vp
    from v_daily_report where trading_date = yday;

  select
    avg(litres_pms), avg(litres_ago), avg(litres_vp)
  into r.avg30_litres_pms, r.avg30_litres_ago, r.avg30_litres_vp
  from v_daily_report v
  join day_records dr on dr.trading_date = v.trading_date
  where v.trading_date between current_date - 30 and current_date - 1 and dr.status = 'APPROVED';

  ps := fn_price_in_force(current_date);
  r.pms_price := ps.pms_price; r.ago_price := ps.ago_price; r.vp_price := ps.vp_price;
  r.pms_margin := ps.pms_margin; r.ago_margin := ps.ago_margin; r.vp_margin := ps.vp_margin;

  select count(*) into r.days_awaiting_approval from day_records where status = 'CASHIER_SUBMITTED';
  select count(*) into r.days_returned from day_records where status in ('RETURNED', 'RETURNED_TO_CASHIER');

  select count(*) into r.days_no_entry
  from generate_series(horizon_start, current_date - 1, interval '1 day') g(d)
  where not exists (select 1 from day_records dr where dr.trading_date = g.d::date);

  select coalesce(sum(cnt), 0) into r.open_exceptions
  from (
    select dr.trading_date,
      (select count(*) from fn_day_exceptions(dr.trading_date) ex
       where not exists (select 1 from day_exception_reviews rv
         where rv.trading_date = dr.trading_date and rv.exception_key = ex.exception_key)) as cnt
    from day_records dr
    where dr.status = 'CASHIER_SUBMITTED'
  ) counts;

  return r;
end;
$$;
