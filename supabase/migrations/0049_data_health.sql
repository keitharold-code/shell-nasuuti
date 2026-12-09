-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 5, section 5.9:
-- data health.
--
-- manager_status/cashier_status are derived straight from day_records.
-- status, which already fully encodes both parts' progress -- there is
-- no separate manager_part_status/cashier_part_status column (0040's
-- RETURNED/RETURNED_TO_CASHIER targets set status back to OPEN or
-- MANAGER_SUBMITTED respectively, they never write a literal
-- "RETURNED" status value, per that migration's own comments). A day
-- once returned keeps returned_reason set forever (nothing nulls it on
-- a later resubmit), so it is surfaced here as "has ever been
-- returned", not "is currently in a returned state" -- there is no
-- live signal for the latter beyond status itself.
--
-- Timeliness needs no new tracking: late_manager/late_cashier are
-- already stamped on day_records at submission time (0041/0040), so
-- this is a plain aggregate over columns that already exist.
--
-- Rollback: drop the three functions and their composite types.
-- Nothing stored is touched either way.

create type day_health_row as (
  trading_date date, manager_status text, cashier_status text, day_status text,
  exceptions_count integer, has_been_returned boolean
);

create function fn_data_health_days(p_from date, p_to date)
returns setof day_health_row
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
      dr.trading_date,
      case when dr.status = 'OPEN' then 'Draft' else 'Submitted' end,
      case when dr.status in ('CASHIER_SUBMITTED', 'APPROVED') then 'Submitted'
           when dr.status = 'MANAGER_SUBMITTED' then 'Draft'
           else '—' end,
      dr.status,
      (select count(*) from fn_day_exceptions(dr.trading_date))::integer,
      dr.returned_reason is not null
    from day_records dr
    where dr.trading_date between p_from and p_to
    order by dr.trading_date;
end;
$$;

create type timeliness_summary_row as (
  manager_on_time_pct numeric, manager_submitted_count integer,
  cashier_on_time_pct numeric, cashier_submitted_count integer
);

create function fn_timeliness_summary(p_from date, p_to date)
returns timeliness_summary_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  r timeliness_summary_row;
  mgr_total integer; mgr_ontime integer;
  csh_total integer; csh_ontime integer;
begin
  if not is_admin() then
    return null;
  end if;

  select count(*), count(*) filter (where not late_manager) into mgr_total, mgr_ontime
  from day_records where manager_submitted_at is not null and trading_date between p_from and p_to;

  select count(*), count(*) filter (where not late_cashier) into csh_total, csh_ontime
  from day_records where cashier_submitted_at is not null and trading_date between p_from and p_to;

  r.manager_submitted_count := mgr_total;
  r.manager_on_time_pct := case when mgr_total > 0 then mgr_ontime::numeric / mgr_total * 100 end;
  r.cashier_submitted_count := csh_total;
  r.cashier_on_time_pct := case when csh_total > 0 then csh_ontime::numeric / csh_total * 100 end;

  return r;
end;
$$;

create type recall_return_row as (action text, trading_date date, reason text, occurred_at timestamptz);

create function fn_recalls_and_returns(p_from date, p_to date)
returns setof recall_return_row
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
    select action, trading_date, reason, created_at
    from day_record_events
    where created_at::date between p_from and p_to
    order by created_at desc;
end;
$$;
