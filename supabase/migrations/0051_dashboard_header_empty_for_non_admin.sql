-- Acceptance check 12 caught fn_dashboard_header() (0045) returning a
-- single all-null row for a non-admin session, not zero rows like
-- every other dashboard function -- it was declared to return ONE
-- dashboard_header_row and used `return null;` to refuse a non-admin,
-- which still hands back a row (every field null, so nothing is
-- actually exposed, but the SHAPE is inconsistent: count(*) reads 1,
-- not 0, and a caller checking "did I get a row back" would be misled).
--
-- Fixed by widening the return type to `setof dashboard_header_row`
-- and using `return;` (no rows) for the refusal, same pattern as
-- every other function here. The frontend's fetchDashboardHeader()
-- already does `Array.isArray(data) ? data[0] : data`, so this needs
-- no frontend change: the admin path still gets its one row, just now
-- wrapped in a one-element array rather than a bare object.
--
-- Rollback: CREATE OR REPLACE back to a function returning plain
-- dashboard_header_row with `return null;` for the refusal.

drop function fn_dashboard_header();

create function fn_dashboard_header()
returns setof dashboard_header_row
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
    return;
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

  return next r;
end;
$$;
