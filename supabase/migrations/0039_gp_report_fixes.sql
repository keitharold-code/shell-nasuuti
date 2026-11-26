-- GP report fixes (01/11-26/11/2026 v1/v2 comparison). Calculation and
-- view-layer only — no daily_entries/deliveries/etc. row is touched by
-- this migration, and nothing here changes what the app accepts or
-- stores as input.
--
-- Fix 1 — v_stock_chain's cumulative variance wrongly included the
-- litres sold ON the anchor/delivery day itself. running_sold is a
-- window SUM over every row in the run's partition ordered by date; with
-- no explicit frame, Postgres defaults that to RANGE UNBOUNDED PRECEDING
-- which includes the reset row — the reset (delivery) day's own `sold`
-- was silently included in every subsequent day's cumulative total in
-- that run. Fixed by zeroing out `sold` for the reset row before
-- summing, so the window only ever accumulates the days *after* the
-- anchor (days_in_run already correctly starts counting at 1 for the
-- first day after the anchor — only the sold-litres sum had the bug).
--
-- Fix 3a — v_delivery_shortfall used (received - invoiced), negative
-- when a delivery was short. The app and every report consumer expect
-- "shortfall" to read positive when a delivery came up short, so the
-- sign is flipped to (invoiced - received) here, at the one place this
-- number originates, rather than negating it at every call site.
--
-- Fix 3b — net_profit separately subtracted delivery_shortfall_at_cost
-- on top of stock_gain_loss_at_cost, which already implicitly contained
-- it (stock_gain_loss_at_cost was built from operational_variance =
-- total_variance with the delivery-explained portion carved out) --
-- double-deducting the same litres' cost twice. stock_gain_loss_at_cost
-- is redefined here as the FULL dip-based total_variance at cost (not
-- just the operational residual), so it is the one true stock-loss
-- figure; delivery_shortfall_at_cost remains exposed as a breakdown
-- line ("of which"), not a second subtraction, and net_profit's own
-- formula drops the separate delivery-shortfall term entirely.
--
-- Fix 3c — missing dip_before/dip_after on a delivery made that
-- delivery's shortfall silently read as "not counted" (correctly
-- excluded by v_delivery_shortfall's own WHERE clause), but the daily
-- aggregate then COALESCEs the whole day's shortfall to a plain 0,
-- indistinguishable from a delivery that genuinely had zero shortfall.
-- deliveries_missing_dips surfaces the count so the UI can show "dips
-- not recorded" instead of a false 0 for an affected day.
--
-- Fix 4 — pay_shell_card/pay_visa/pay_airtel/pay_momo_mtn/pay_absa/
-- bank_centenary/bank_exim were computed INTO electronic_paid/banked
-- but never exposed as their own columns, so the report had no way to
-- show per-channel or per-account figures even though the data existed.
-- Added as plain passthrough columns -- e is already joined in the FROM
-- clause, so this is a zero-risk addition, not new arithmetic.
--
-- v_fuel_by_product's own operational_variance (total_variance minus
-- the delivery-explained portion) is carried along here too, flipped to
-- match Fix 3a's new sign: it was `total_variance - shortfall_litres`
-- under the old (negative-when-short) convention, which correctly added
-- the shortfall back when a delivery was short. Left as a subtraction
-- against the new (positive-when-short) shortfall_litres, it would do
-- the opposite -- worsen the apparent loss instead of explaining it
-- away. Nothing in calc.js/reports.js/the exports reads
-- operational_variance today (stock_gain_loss_at_cost now comes from
-- total_variance directly, Fix 3b), so this isn't visibly broken yet --
-- but an inconsistent formula sitting unused is still wrong, and
-- correct now is cheaper than correct later once something does read it.
--
-- Rollback: CREATE OR REPLACE each of the five views back to 0035's
-- (v_daily_report) / 0017's (v_stock_chain, v_delivery_shortfall,
-- v_fuel_by_product) definitions. Nothing stored is affected either way.

create or replace view v_stock_chain with (security_invoker = true) as
with base as (
  select
    pd.trading_date, pd.product, pd.sold, pd.dip, pd.deliv,
    (pd.deliv > 0 or pd.dip is null or pd.prev_dip is null) as is_reset
  from v_product_days pd
),
runs as (
  select b.*,
    sum(case when b.is_reset then 1 else 0 end) over (partition by b.product order by b.trading_date) as run_id
  from base b
),
run_start as (
  select product, run_id, min(trading_date) as since, (array_agg(dip order by trading_date))[1] as start_dip
  from runs
  where not is_reset or trading_date = (select min(trading_date) from runs r2 where r2.product = runs.product and r2.run_id = runs.run_id)
  group by product, run_id
),
numbered as (
  select r.*,
    row_number() over (partition by r.product, r.run_id order by r.trading_date) - 1 as days_in_run,
    -- Fix 1: the reset (anchor) row's own sold litres must never enter
    -- this sum -- only the days strictly after the anchor count.
    sum(case when r.is_reset then 0 else r.sold end) over (partition by r.product, r.run_id order by r.trading_date) as running_sold
  from runs r
)
select
  n.trading_date,
  n.product,
  n.is_reset,
  n.deliv > 0 as is_delivery,
  case when not n.is_reset then rs.since end as since,
  case when not n.is_reset then n.days_in_run end as days,
  case when not n.is_reset then n.running_sold end as cum_sold,
  case when not n.is_reset then rs.start_dip - n.running_sold end as cum_book,
  case when not n.is_reset then n.dip - (rs.start_dip - n.running_sold) end as cum_var,
  case when not n.is_reset then
    (n.dip - (rs.start_dip - n.running_sold))
      / (case when n.running_sold = 0 then 1 else n.running_sold end) * 100
  end as cum_pct,
  case when not n.is_reset then
    abs((n.dip - (rs.start_dip - n.running_sold))
      / (case when n.running_sold = 0 then 1 else n.running_sold end) * 100) > st.stock_tolerance_pct
    and abs(n.dip - (rs.start_dip - n.running_sold)) >= 0.5
  else false
  end as cum_flag
from numbered n
join run_start rs on rs.product = n.product and rs.run_id = n.run_id
cross join (select stock_tolerance_pct from settings where id = 1) st;

create or replace view v_delivery_shortfall with (security_invoker = true) as
select
  d.id as delivery_id,
  d.trading_date,
  d.product,
  d.invoice_no,
  d.invoiced_litres,
  d.dip_before,
  d.dip_after,
  d.litres_sold_during_offload,
  (d.dip_after - d.dip_before + d.litres_sold_during_offload) as actual_received,
  -- Fix 3a: positive now means the delivery came up short.
  d.invoiced_litres - (d.dip_after - d.dip_before + d.litres_sold_during_offload) as shortfall_litres,
  (uc.rec).cost as unit_cost,
  (d.invoiced_litres - (d.dip_after - d.dip_before + d.litres_sold_during_offload)) * (uc.rec).cost as shortfall_at_cost
from deliveries d
cross join lateral (select fn_unit_cost(d.trading_date, d.product) as rec) as uc
where d.dip_before is not null and d.dip_after is not null;

create or replace view v_fuel_by_product with (security_invoker = true) as
select
  pd.trading_date,
  pd.product,
  pd.sold,
  pd.own_use,
  pd.pumptest_returned,
  pd.deliv,
  pd.dip,
  pd.prev_dip,
  prm.price,
  prm.margin,
  uc.cost,
  uc.is_fallback as cost_is_fallback,
  uc.mode_used as cost_mode_used,
  pd.sold * prm.price as fuel_value,
  pd.sold * (prm.price - uc.cost) as fuel_gp,
  case when pd.prev_dip is not null
    then pd.prev_dip + pd.deliv - pd.sold - pd.own_use
  end as book_closing_stock,
  case when pd.prev_dip is not null and pd.dip is not null
    then pd.dip - (pd.prev_dip + pd.deliv - pd.sold - pd.own_use)
  end as total_variance,
  case when pd.prev_dip is not null and pd.dip is not null
    then (pd.dip - (pd.prev_dip + pd.deliv - pd.sold - pd.own_use)) / (case when pd.sold = 0 then 1 else pd.sold end) * 100
  end as day_pct,
  case when pd.prev_dip is not null and pd.dip is not null
    then abs((pd.dip - (pd.prev_dip + pd.deliv - pd.sold - pd.own_use)) / (case when pd.sold = 0 then 1 else pd.sold end) * 100) > st.stock_tolerance_pct
      and abs(pd.dip - (pd.prev_dip + pd.deliv - pd.sold - pd.own_use)) >= 0.5
    else false
  end as day_flag,
  coalesce(ds.shortfall_litres_sum, 0) as delivery_shortfall_litres,
  coalesce(ds.shortfall_at_cost_sum, 0) as delivery_shortfall_at_cost,
  -- Fix 3a follow-through: shortfall_litres is now positive when short,
  -- so explaining it away means ADDING it back, not subtracting.
  case when pd.prev_dip is not null and pd.dip is not null
    then (pd.dip - (pd.prev_dip + pd.deliv - pd.sold - pd.own_use)) + coalesce(ds.shortfall_litres_sum, 0)
  end as operational_variance
from v_product_days pd
cross join (select stock_tolerance_pct from settings where id = 1) st
cross join lateral (select fn_price_in_force(pd.trading_date) as rec) as pf
cross join lateral (select (pf.rec).* ) as ps
cross join lateral (select
    case pd.product when 'PMS' then ps.pms_price when 'AGO' then ps.ago_price when 'VP' then ps.vp_price end as price,
    case pd.product when 'PMS' then ps.pms_margin when 'AGO' then ps.ago_margin when 'VP' then ps.vp_margin end as margin
  ) as prm
cross join lateral (select fn_unit_cost(pd.trading_date, pd.product) as rec) as ucf
cross join lateral (select (ucf.rec).*) as uc
left join lateral (
  select sum(shortfall_litres) as shortfall_litres_sum, sum(shortfall_at_cost) as shortfall_at_cost_sum
  from v_delivery_shortfall s
  where s.trading_date = pd.trading_date and s.product = pd.product
) as ds on true;

create or replace view v_daily_report with (security_invoker = true) as
select
  e.trading_date,
  f.litres_pms, f.litres_ago, f.litres_vp, f.litres_total,
  f.forecourt_sales,
  f.fuel_gp,
  f.cost_fallback_used,
  nf.shop_sales, nf.lpg_sales, nf.lubes_sales, nf.nf_sales, nf.nf_gp,
  (f.fuel_gp + nf.nf_gp) as total_gp,
  (f.forecourt_sales + nf.nf_sales) as total_sales,
  f.stock_var_pms, f.stock_var_ago, f.stock_var_vp, f.stock_var_total,
  f.operational_var_total,
  -- Fix 3b: the FULL dip-based variance at cost -- total_variance, not
  -- just the operational residual -- so this is the one true stock-loss
  -- figure and nothing else needs to be subtracted alongside it.
  f.stock_gain_loss_at_cost,
  (f.fuel_gp + nf.nf_gp + f.stock_gain_loss_at_cost) as gp_after_stock_loss,
  f.delivery_shortfall_litres, f.delivery_shortfall_at_cost,
  f.own_use_at_cost,
  coalesce(e.expenses, 0) as expenses_stored,
  coalesce(e.expenses, 0) + f.own_use_at_cost as expenses_total,
  coalesce(oi.other_income_total, 0) as other_income_total,
  -- Fix 3b: no separate "- f.delivery_shortfall_at_cost" term -- it's
  -- already inside stock_gain_loss_at_cost above, not an extra cost.
  (f.fuel_gp + nf.nf_gp + f.stock_gain_loss_at_cost)
    + coalesce(oi.other_income_total, 0)
    - (coalesce(e.expenses, 0) + f.own_use_at_cost) as net_profit,
  e.pay_cash as cash_collected,
  (coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0) + coalesce(e.pay_credit, 0)
    + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0)) as electronic_paid,
  (coalesce(e.pay_cash, 0) + coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
    + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0)) as total_paid,
  (f.forecourt_sales - (coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
    + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0))) as cash_expected,
  e.forecourt_cash_drop as cash_drop,
  (e.forecourt_cash_drop is not null) as cash_drop_entered,
  case when e.forecourt_cash_drop is not null then
    e.forecourt_cash_drop - (f.forecourt_sales - (coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
      + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0)))
  end as cash_over_short,
  (coalesce(e.bank_centenary, 0) + coalesce(e.bank_exim, 0)) as banked,
  e.non_fuel_cash_banked_with_forecourt as banking_applicable,
  case when e.non_fuel_cash_banked_with_forecourt
    and not (s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date) then
    (f.forecourt_sales + nf.nf_sales)
      - (coalesce(e.pay_cash, 0) + coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
         + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0))
  end as unaccounted_sales,
  case when e.non_fuel_cash_banked_with_forecourt
    and not (s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date) then
    coalesce(e.pay_cash, 0) - coalesce(e.expenses, 0) - (coalesce(e.bank_centenary, 0) + coalesce(e.bank_exim, 0))
  end as cash_not_banked,
  (s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date) as records_live,
  case when s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date then
    (f.forecourt_sales + nf.nf_sales) + coalesce(oi.other_income_total, 0)
      - (coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0) + coalesce(e.pay_airtel, 0)
         + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_credit, 0))
  end as records_expected_cash,
  case when s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date then
    coalesce(e.pay_cash, 0) - (
      (f.forecourt_sales + nf.nf_sales) + coalesce(oi.other_income_total, 0)
      - (coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0) + coalesce(e.pay_airtel, 0)
         + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_credit, 0))
    )
  end as records_over_short,
  case when s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date then
    coalesce(e.pay_cash, 0) - (coalesce(e.bank_centenary, 0) + coalesce(e.bank_exim, 0))
  end as records_not_banked,
  -- Fix 4: per-channel / per-account figures, exposed plainly for the
  -- first time -- e is already joined below, so this is a passthrough,
  -- not new arithmetic.
  e.pay_shell_card, e.pay_visa, e.pay_airtel, e.pay_momo_mtn, e.pay_absa,
  e.bank_centenary, e.bank_exim,
  -- Fix 3c: appended last, same reason -- CREATE OR REPLACE VIEW can
  -- only add columns at the end, never insert one mid-list.
  coalesce(md.deliveries_missing_dips, 0) as deliveries_missing_dips
from daily_entries e
join lateral (
  select
    sum(case when pf.product = 'PMS' then pf.sold end) as litres_pms,
    sum(case when pf.product = 'AGO' then pf.sold end) as litres_ago,
    sum(case when pf.product = 'VP' then pf.sold end) as litres_vp,
    sum(pf.sold) as litres_total,
    sum(pf.fuel_value) as forecourt_sales,
    sum(pf.fuel_gp) as fuel_gp,
    bool_or(pf.cost_is_fallback) as cost_fallback_used,
    sum(case when pf.product = 'PMS' then pf.total_variance end) as stock_var_pms,
    sum(case when pf.product = 'AGO' then pf.total_variance end) as stock_var_ago,
    sum(case when pf.product = 'VP' then pf.total_variance end) as stock_var_vp,
    sum(pf.total_variance) as stock_var_total,
    sum(pf.operational_variance) as operational_var_total,
    -- Fix 3b: total_variance * cost (the full figure), not
    -- operational_variance * cost.
    sum(pf.total_variance * pf.cost) as stock_gain_loss_at_cost,
    sum(pf.delivery_shortfall_litres) as delivery_shortfall_litres,
    sum(pf.delivery_shortfall_at_cost) as delivery_shortfall_at_cost,
    sum(pf.own_use * pf.cost) as own_use_at_cost
  from v_fuel_by_product pf
  where pf.trading_date = e.trading_date
) as f on true
join lateral (select nf0.nf_sales, nf0.nf_gp, nf0.shop_sales, nf0.lpg_sales, nf0.lubes_sales
  from v_nonfuel_gp nf0 where nf0.trading_date = e.trading_date) as nf on true
left join lateral (select sum(amount) as other_income_total from other_income oi0
  where oi0.trading_date = e.trading_date) as oi on true
cross join (select records_go_live_date from settings where id = 1) s
left join lateral (
  -- Fix 3c: count, not amount -- lets the UI say "dips not recorded"
  -- for a day instead of a false 0 when a delivery that day has no
  -- dip_before/dip_after yet.
  select count(*) as deliveries_missing_dips
  from deliveries del
  where del.trading_date = e.trading_date
    and (del.dip_before is null or del.dip_after is null)
) as md on true;
