-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 1: review/recall/return/
-- reopen workflow. Builds on the EXISTING state machine rather than
-- replacing it -- day_records.status already has exactly the four values
-- the spec's "day_status" column wants (OPEN/MANAGER_SUBMITTED/
-- CASHIER_SUBMITTED/APPROVED), and can_manager_edit()/can_cashier_edit()
-- already gate every draft table's RLS purely off that one column. So
-- moving status is *sufficient* to re-open the right tables for editing --
-- nothing in 0020-0029's RLS needs to change for recall/return/reopen to
-- work. What's missing, and what this migration adds, is:
--   1. self-service recall for the manager/cashier (status moves exactly
--      like a director return, but the authorisation and the cascading
--      notification rule are role-specific, not admin-only);
--   2. a "return to cashier only" transition, alongside the existing
--      "return to manager" (which is the pre-existing RETURNED target --
--      already correct, including the APPROVED-day "reopen" case, per
--      0033's comment -- so it is extended, not replaced);
--   3. a day_record_events log so the *other* role can be told WHY their
--      own submission just reset, which the generic audit_row() trigger
--      (unchanged, still fires on every status UPDATE) cannot express --
--      it has no idea who else needs telling;
--   4. a director-only safe-count unlock, since 0021's UPDATE policy
--      hard-codes "locked_at is null" with no admin bypass at all;
--   5. an explicit, reason-bearing audit_log entry for every one of
--      these actions, because CLAUDE.md's ground rule 2 asks for "the
--      reason" as its own field, and the generic whole-row trigger has
--      nowhere to put one.
--
-- Rollback: drop day_record_events, unlock_safe_count(),
-- recall_manager_submission(), recall_cashier_submission(), restore
-- transition_day_record() to 0033's version, drop audit_log.reason,
-- restore audit_log's original action CHECK.

-- ---------------------------------------------------------------------------
-- audit_log: a reason column, and room for the new action names. The
-- generic insert/update/delete rows from audit_row() are untouched --
-- this only widens what's ALLOWED, nothing existing changes shape.
-- ---------------------------------------------------------------------------

alter table audit_log add column reason text;

alter table audit_log drop constraint audit_log_action_check;
alter table audit_log add constraint audit_log_action_check
  check (action in ('insert', 'update', 'delete', 'recall', 'return', 'reopen', 'unlock'));

-- ---------------------------------------------------------------------------
-- day_record_events: who needs telling, and why. Nothing client-writable --
-- every row comes from a SECURITY DEFINER function below, same pattern as
-- day_records itself (0018: "no UPDATE policy ... every status change
-- goes through transition_day_record()").
-- ---------------------------------------------------------------------------

create table day_record_events (
  id bigserial primary key,
  trading_date date not null references day_records(trading_date) on delete cascade,
  action text not null check (action in (
    'manager_recalled', 'cashier_recalled',
    'director_returned_to_manager', 'director_returned_to_cashier',
    'director_reopened_to_manager', 'director_reopened_to_cashier'
  )),
  target_role text not null check (target_role in ('manager', 'cashier')),
  reason text not null,
  actor uuid references profiles(id),
  created_at timestamptz not null default now(),
  resolved_at timestamptz
);

create index day_record_events_date_idx on day_record_events (trading_date);
create index day_record_events_open_idx on day_record_events (target_role, resolved_at) where resolved_at is null;

alter table day_record_events enable row level security;

create policy day_record_events_select on day_record_events
  for select
  using (
    is_admin()
    or (target_role = 'manager' and is_manager_for(trading_date))
    or (target_role = 'cashier' and is_cashier_for(trading_date))
  );

-- No insert/update/delete policy for anyone, admin included: every row is
-- written by a SECURITY DEFINER function, which runs as the table owner
-- regardless of RLS, exactly like day_records' own transition function.

-- ---------------------------------------------------------------------------
-- unlock_safe_count(): the one gap in 0021's RLS. safe_counts_update
-- requires "locked_at is null" with no admin branch at all, so there is no
-- plain client call a director could make here -- this function is the
-- only path, and it is the only place locked_at is ever cleared.
-- ---------------------------------------------------------------------------

create function unlock_safe_count(p_trading_date date, p_shift text, p_reason text)
returns safe_counts
language plpgsql
security definer
set search_path = public
as $$
declare
  rec safe_counts;
begin
  if not is_admin() then
    raise exception 'only a director can unlock a safe count';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'a reason is required to unlock a safe count';
  end if;

  select * into rec from safe_counts where trading_date = p_trading_date and shift = p_shift for update;
  if rec is null then
    raise exception 'no % safe count recorded for %', p_shift, p_trading_date;
  end if;
  if rec.locked_at is null then
    raise exception '% safe count for % is not locked', p_shift, p_trading_date;
  end if;

  update safe_counts set locked_at = null where trading_date = p_trading_date and shift = p_shift;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
  values ('safe_counts', p_trading_date || ':' || p_shift, 'unlock',
    jsonb_build_object('locked_at', rec.locked_at), jsonb_build_object('locked_at', null),
    auth.uid(), p_reason);

  select * into rec from safe_counts where trading_date = p_trading_date and shift = p_shift;
  return rec;
end;
$$;

-- ---------------------------------------------------------------------------
-- Self-recall. Same mechanics as a director return (status moves exactly
-- the way transition_day_record() already moves it), but:
--   - the caller authorises themselves, as the role holder, not as admin;
--   - an approved day is refused outright ("staff cannot recall an
--     approved day" -- spec 1.3), which is NOT merely a UI restriction:
--     there is no other write path to day_records.status, so this
--     check IS the enforcement (acceptance check 3).
--   - the cascading cashier-draft-reset carries its OWN reason text to
--     the cashier (the manager's reason, relabelled, not the generic
--     "returned_reason" column -- that column is reserved for an actual
--     director return, kept exactly as every existing caller reads it).
-- ---------------------------------------------------------------------------

create function recall_manager_submission(p_trading_date date, p_reason text)
returns day_records
language plpgsql
security definer
set search_path = public
as $$
declare
  rec day_records;
begin
  select * into rec from day_records where trading_date = p_trading_date for update;
  if rec is null then
    raise exception 'day_records row for % does not exist yet', p_trading_date;
  end if;
  if not (is_manager_for(p_trading_date) or is_admin()) then
    raise exception 'not authorised to recall the manager part for %', p_trading_date;
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'a reason is required to recall a submission';
  end if;
  if rec.status = 'OPEN' then
    raise exception 'day % has nothing submitted yet to recall', p_trading_date;
  end if;
  if rec.status = 'APPROVED' then
    raise exception 'an approved day cannot be recalled -- ask a director to reopen it';
  end if;

  if rec.status = 'CASHIER_SUBMITTED' then
    insert into day_record_events (trading_date, action, target_role, reason, actor)
    values (p_trading_date, 'manager_recalled', 'cashier', p_reason, auth.uid());
  end if;

  update day_records set
    status = 'OPEN',
    manager_submitted_at = null,
    manager_submitted_by = null,
    cashier_submitted_at = null,
    cashier_submitted_by = null
  where trading_date = p_trading_date;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
  values ('day_records', p_trading_date::text, 'recall',
    jsonb_build_object('status', rec.status), jsonb_build_object('status', 'OPEN'),
    auth.uid(), p_reason);

  select * into rec from day_records where trading_date = p_trading_date;
  return rec;
end;
$$;

create function recall_cashier_submission(p_trading_date date, p_reason text)
returns day_records
language plpgsql
security definer
set search_path = public
as $$
declare
  rec day_records;
begin
  select * into rec from day_records where trading_date = p_trading_date for update;
  if rec is null then
    raise exception 'day_records row for % does not exist yet', p_trading_date;
  end if;
  if not (is_cashier_for(p_trading_date) or is_admin()) then
    raise exception 'not authorised to recall the cashier part for %', p_trading_date;
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'a reason is required to recall a submission';
  end if;
  if rec.status <> 'CASHIER_SUBMITTED' then
    raise exception 'cannot recall the cashier part for %: status is %, not CASHIER_SUBMITTED', p_trading_date, rec.status;
  end if;

  -- Manager part is untouched (acceptance check 2) -- only the cashier
  -- half of the status/cascade moves.
  update day_records set
    status = 'MANAGER_SUBMITTED',
    cashier_submitted_at = null,
    cashier_submitted_by = null
  where trading_date = p_trading_date;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
  values ('day_records', p_trading_date::text, 'recall',
    jsonb_build_object('status', 'CASHIER_SUBMITTED'), jsonb_build_object('status', 'MANAGER_SUBMITTED'),
    auth.uid(), p_reason);

  select * into rec from day_records where trading_date = p_trading_date;
  return rec;
end;
$$;

-- ---------------------------------------------------------------------------
-- transition_day_record(): CREATE OR REPLACE, same signature as 0033's
-- version, every existing call site unaffected.
--
--   - MANAGER_SUBMITTED / CASHIER_SUBMITTED branches gain one line each:
--     resolving any open day_record_events for that role on that date,
--     since a fresh submission IS how a recalled/returned day gets
--     "dealt with" -- there is no separate acknowledge button.
--   - RETURNED (unchanged target name, unchanged "-> OPEN" behaviour,
--     unchanged edited_after_submit rule) now also emits the events a
--     director's return needs: a manager-facing one always (so "N days
--     returned to you" can be counted the same way for director returns
--     and self-recalls), and -- "by the same rule as in 1.3" -- a
--     cashier-facing one too whenever the cashier had actually submitted
--     (CASHIER_SUBMITTED) or the day was already APPROVED (reopening an
--     approved day resets both sides, so both get told).
--   - RETURNED_TO_CASHIER is new: the director's other button, and also
--     how an approved day is reopened "cashier only" (spec 1.5) -- same
--     target status (MANAGER_SUBMITTED) either way, since can_cashier_edit()
--     already treats that status as editable and can_manager_edit() does
--     not, so the manager's approved figures simply stay locked.
-- ---------------------------------------------------------------------------

create or replace function transition_day_record(p_trading_date date, p_target text, p_reason text default null)
returns day_records
language plpgsql
security definer
set search_path = public
as $$
declare
  rec day_records;
  kampala_now timestamp;
  deadline timestamp;
begin
  select * into rec from day_records where trading_date = p_trading_date for update;
  if rec is null then
    raise exception 'day_records row for % does not exist yet', p_trading_date;
  end if;

  kampala_now := now() at time zone 'Africa/Kampala';

  if p_target = 'MANAGER_SUBMITTED' then
    if rec.status <> 'OPEN' then
      raise exception 'cannot submit the manager part for %: status is %, not OPEN', p_trading_date, rec.status;
    end if;
    if not (is_manager_for(p_trading_date) or is_admin()) then
      raise exception 'not authorised to submit the manager part for %', p_trading_date;
    end if;
    deadline := (p_trading_date + 1) + time '10:00';
    update day_records set
      status = 'MANAGER_SUBMITTED',
      manager_submitted_at = now(),
      manager_submitted_by = auth.uid(),
      late_manager = (kampala_now > deadline)
    where trading_date = p_trading_date;
    update day_record_events set resolved_at = now()
      where trading_date = p_trading_date and target_role = 'manager' and resolved_at is null;

  elsif p_target = 'CASHIER_SUBMITTED' then
    if rec.status <> 'MANAGER_SUBMITTED' then
      raise exception 'cannot submit the cashier part for %: status is %, not MANAGER_SUBMITTED', p_trading_date, rec.status;
    end if;
    if not (is_cashier_for(p_trading_date) or is_admin()) then
      raise exception 'not authorised to submit the cashier part for %', p_trading_date;
    end if;
    deadline := (p_trading_date + 1) + time '12:00';
    update day_records set
      status = 'CASHIER_SUBMITTED',
      cashier_submitted_at = now(),
      cashier_submitted_by = auth.uid(),
      late_cashier = (kampala_now > deadline)
    where trading_date = p_trading_date;
    update day_record_events set resolved_at = now()
      where trading_date = p_trading_date and target_role = 'cashier' and resolved_at is null;

  elsif p_target = 'APPROVED' then
    perform approve_day_record(p_trading_date);

  elsif p_target = 'RETURNED' then
    if not is_admin() then
      raise exception 'only a director can return a day for correction';
    end if;
    if rec.status = 'OPEN' then
      raise exception 'day % has nothing submitted yet to return', p_trading_date;
    end if;
    if p_reason is null or btrim(p_reason) = '' then
      raise exception 'a reason is required to return %', p_trading_date;
    end if;

    insert into day_record_events (trading_date, action, target_role, reason, actor)
    values (p_trading_date, case when rec.status = 'APPROVED' then 'director_reopened_to_manager' else 'director_returned_to_manager' end,
      'manager', p_reason, auth.uid());
    if rec.status in ('CASHIER_SUBMITTED', 'APPROVED') then
      insert into day_record_events (trading_date, action, target_role, reason, actor)
      values (p_trading_date, case when rec.status = 'APPROVED' then 'director_reopened_to_manager' else 'director_returned_to_manager' end,
        'cashier', p_reason, auth.uid());
    end if;

    -- Nulled here (unlike 0033's version) so the review/inbox "Submitted"
    -- displays reflect the live status rather than a stale timestamp from
    -- before the return -- records.js is updated in this same phase to
    -- read status first, but there is no reason to leave a dangling
    -- "submitted at" sitting on a day that is, right now, OPEN.
    update day_records set
      status = 'OPEN',
      returned_reason = p_reason,
      returned_by = auth.uid(),
      returned_at = now(),
      manager_submitted_at = null,
      manager_submitted_by = null,
      cashier_submitted_at = null,
      cashier_submitted_by = null,
      edited_after_submit = (edited_after_submit or rec.status = 'APPROVED')
    where trading_date = p_trading_date;

    insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
    values ('day_records', p_trading_date::text, case when rec.status = 'APPROVED' then 'reopen' else 'return' end,
      jsonb_build_object('status', rec.status), jsonb_build_object('status', 'OPEN'), auth.uid(), p_reason);

  elsif p_target = 'RETURNED_TO_CASHIER' then
    if not is_admin() then
      raise exception 'only a director can return a day for correction';
    end if;
    if rec.status not in ('CASHIER_SUBMITTED', 'APPROVED') then
      raise exception 'cannot return the cashier part for %: status is %', p_trading_date, rec.status;
    end if;
    if p_reason is null or btrim(p_reason) = '' then
      raise exception 'a reason is required to return %', p_trading_date;
    end if;

    insert into day_record_events (trading_date, action, target_role, reason, actor)
    values (p_trading_date, case when rec.status = 'APPROVED' then 'director_reopened_to_cashier' else 'director_returned_to_cashier' end,
      'cashier', p_reason, auth.uid());

    update day_records set
      status = 'MANAGER_SUBMITTED',
      returned_reason = p_reason,
      returned_by = auth.uid(),
      returned_at = now(),
      cashier_submitted_at = null,
      cashier_submitted_by = null,
      edited_after_submit = (edited_after_submit or rec.status = 'APPROVED')
    where trading_date = p_trading_date;

    insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
    values ('day_records', p_trading_date::text, case when rec.status = 'APPROVED' then 'reopen' else 'return' end,
      jsonb_build_object('status', rec.status), jsonb_build_object('status', 'MANAGER_SUBMITTED'), auth.uid(), p_reason);

  else
    raise exception 'unknown or not-yet-supported transition target: %', p_target;
  end if;

  select * into rec from day_records where trading_date = p_trading_date;
  return rec;
end;
$$;

-- ---------------------------------------------------------------------------
-- v_daily_report: append the "Corrected after approval" marker (spec 1.5).
-- day_records carries edited_after_submit/returned_reason but, per 0018's
-- own comment, has deliberately NO foreign key to daily_entries -- this
-- view is the first place that needs both in the same row, so it gets its
-- own left join here rather than one being added onto daily_entries
-- itself. CREATE OR REPLACE VIEW can only append columns, never insert
-- one mid-list (learned the hard way in 0039), so these two go strictly
-- last, same as 0039's own deliveries_missing_dips.
-- ---------------------------------------------------------------------------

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
  f.stock_gain_loss_at_cost,
  (f.fuel_gp + nf.nf_gp + f.stock_gain_loss_at_cost) as gp_after_stock_loss,
  f.delivery_shortfall_litres, f.delivery_shortfall_at_cost,
  f.own_use_at_cost,
  coalesce(e.expenses, 0) as expenses_stored,
  coalesce(e.expenses, 0) + f.own_use_at_cost as expenses_total,
  coalesce(oi.other_income_total, 0) as other_income_total,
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
  e.pay_shell_card, e.pay_visa, e.pay_airtel, e.pay_momo_mtn, e.pay_absa,
  e.bank_centenary, e.bank_exim,
  coalesce(md.deliveries_missing_dips, 0) as deliveries_missing_dips,
  -- Phase 1 (controls/dashboard spec, 1.5): appended last, same
  -- CREATE OR REPLACE VIEW rule as 0039's own deliveries_missing_dips.
  coalesce(dr.edited_after_submit, false) as corrected_after_approval,
  case when coalesce(dr.edited_after_submit, false) then dr.returned_reason end as correction_reason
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
  select count(*) as deliveries_missing_dips
  from deliveries del
  where del.trading_date = e.trading_date
    and (del.dip_before is null or del.dip_after is null)
) as md on true
left join day_records dr on dr.trading_date = e.trading_date;
