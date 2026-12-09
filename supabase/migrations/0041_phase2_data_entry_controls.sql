-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 2: data-entry controls.
-- Scope actually built here, and why: see the report-back message for
-- this phase. Briefly — 2.1 (carry-forward, both fields), 2.2 (blocking
-- errors), 2.3 (warnings, minus credit_limit and recovery_channel, which
-- need 2.5's customer.credit_limit column and a normalised payment-mode
-- vocabulary that don't exist yet), and 2.6 (safe-count auto-lock) are
-- in this migration. 2.5 (Filters, customer admin, merge tool) and 2.7
-- (Wendi) are their own follow-up phase.
--
-- Also fixes a real regression from this branch's own Phase 1 commit:
-- 0040's CREATE OR REPLACE of transition_day_record() was written by
-- re-reading 0033's version and didn't account for 0037 having ALREADY
-- replaced the same function to read manager_deadline_time/
-- cashier_deadline_time from settings instead of hardcoding 10:00/12:00
-- — so 0040 silently undid 0037's configurable-deadlines feature. Fixed
-- in this migration's own CREATE OR REPLACE, which is needed anyway for
-- the blocking-check gate.
--
-- Rollback: drop day_flag_explanations, fn_day_flags(), the opening-lock
-- trigger and seed-function changes (restore 0020's blank-seed version),
-- the petty-cash unique index, drop the settings columns and
-- cashier_day_entries.no_night_shift, restore transition_day_record()
-- to 0040's version (losing the deadline fix along with it, so don't —
-- fix forward instead if anything here needs undoing).

-- ---------------------------------------------------------------------------
-- Settings: admin-configurable thresholds this phase's checks read.
-- ---------------------------------------------------------------------------

alter table settings
  add column meter_ceiling_pms numeric not null default 5000,
  add column meter_ceiling_ago numeric not null default 5000,
  add column meter_ceiling_vp numeric not null default 5000,
  add column unusual_nozzle_multiplier numeric not null default 2,
  add column delivery_variance_pct numeric not null default 0.5,
  add column stock_variance_pct numeric not null default 0.5,
  add column cash_over_short_threshold numeric not null default 50000;

-- ---------------------------------------------------------------------------
-- 2.1a: nozzle opening carry-forward, reset-events-override. Reverses
-- 0020's deliberate "seed blank, manager types both" decision now that
-- the spec has answered the judgment call that decision was waiting on:
-- a logged meter_reset_events row (any time after the previous day's
-- closing was last saved) wins over the carried-forward value, so a
-- genuine physical reset is never silently overwritten by yesterday's
-- stale closing — that was the whole reason 0020 held off.
-- ---------------------------------------------------------------------------

-- SECURITY DEFINER (0020's original version didn't need to be — it just
-- inserted ten blank rows): this one now READS meter_reset_events, which
-- is admin-only RLS (0020: "for all using (is_admin())"), and the row
-- doing the inserting is the MANAGER's own day_records insert, not an
-- admin's. Without bypassing RLS here, the manager's session simply
-- can't see the director's reset log at all and carry-forward silently
-- falls through to "no data" instead of the reset value — caught by
-- testing this against a real non-superuser role before relying on it.
create or replace function seed_nozzle_meters()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  nz text;
  prev nozzle_meters;
  reset meter_reset_events;
  seeded_opening numeric;
  seeded_locked boolean;
begin
  foreach nz in array array['PMS1', 'PMS2', 'PMS3', 'PMS4', 'AGO1', 'AGO2', 'AGO3', 'AGO4', 'VP1', 'VP2']
  loop
    select * into prev from nozzle_meters
      where trading_date = new.trading_date - 1 and nozzle_id = nz;
    select * into reset from meter_reset_events
      where nozzle_id = nz order by set_at desc limit 1;

    if reset.id is not null and (prev is null or reset.set_at > prev.updated_at) then
      seeded_opening := reset.new_opening;
      seeded_locked := true;
    elsif prev is not null and prev.closing is not null then
      seeded_opening := prev.closing;
      seeded_locked := true;
    else
      seeded_opening := null;
      seeded_locked := false;
    end if;

    insert into nozzle_meters (trading_date, nozzle_id, opening, opening_locked)
    values (new.trading_date, nz, seeded_opening, seeded_locked);
  end loop;
  return new;
end;
$$;

alter table nozzle_meters add column opening_locked boolean not null default false;

-- Enforcement (ground rule 3: RLS/trigger, not a disabled input) — a
-- locked opening can only change once this day has been through a
-- return/recall/reopen cycle (day_records.returned_at gets set by every
-- one of those, per the Phase 1 migration), which is exactly the
-- "director override through reopen" path 2.1 describes. A fresh,
-- never-returned day cannot have its carried opening typed over.
create function enforce_nozzle_opening_lock()
returns trigger
language plpgsql
as $$
declare
  was_returned boolean;
begin
  if new.opening is distinct from old.opening and old.opening_locked then
    select (returned_at is not null) into was_returned from day_records where trading_date = new.trading_date;
    if not coalesce(was_returned, false) then
      raise exception 'opening for % on % is carried forward from the previous day and cannot be changed — ask a director to log a meter reset or reopen the day', new.nozzle_id, new.trading_date;
    end if;
  end if;
  return new;
end;
$$;

create trigger nozzle_meters_enforce_opening_lock
  before update on nozzle_meters
  for each row execute function enforce_nozzle_opening_lock();

-- ---------------------------------------------------------------------------
-- 2.1b: petty cash opening carry-forward. Same seed-on-day_records-insert
-- timing as nozzle_meters, so both carry-forwards happen together the
-- moment a manager starts the day — and a unique partial index makes
-- "more than one opening row" (23/29 Nov, 1 Dec in the real backlog)
-- structurally impossible from here on, not merely flagged.
-- ---------------------------------------------------------------------------

create unique index petty_cash_ledger_one_opening_per_day
  on petty_cash_ledger (trading_date) where event_type = 'opening';

-- SECURITY DEFINER for the same reason as seed_nozzle_meters() just
-- above: petty_cash_ledger's SELECT policy is is_cashier_for(), and this
-- trigger fires off the MANAGER's day_records insert — without this,
-- the manager's session can't see yesterday's cashier-written closing
-- row to carry it forward.
create function seed_petty_cash_opening()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  prev_closing numeric;
begin
  select amount into prev_closing from petty_cash_ledger
    where trading_date = new.trading_date - 1 and event_type = 'closing'
    order by created_at desc limit 1;
  if prev_closing is not null then
    insert into petty_cash_ledger (trading_date, event_type, amount, note)
    values (new.trading_date, 'opening', prev_closing, 'Carried forward from previous day''s closing float.');
  end if;
  -- No previous closing: no row is seeded. The cashier's own first
  -- 'opening' row for this date is then a normal, manual insert — the
  -- unique index still allows exactly one.
  return new;
end;
$$;

create trigger day_records_seed_petty_cash_opening
  after insert on day_records
  for each row execute function seed_petty_cash_opening();

-- ---------------------------------------------------------------------------
-- 2.6: safe count auto-lock on cashier submit, plus the explicit
-- "no night shift" opt-out the safe-count blocking check (below) needs.
-- ---------------------------------------------------------------------------

alter table cashier_day_entries add column no_night_shift boolean not null default false;

-- ---------------------------------------------------------------------------
-- day_flag_explanations: "each warning needs a tick plus a one-line
-- explanation, which is saved with the day" (1.2). One row per
-- (date, role, flag), upserted by the role it belongs to while their
-- part is still editable — same can_manager_edit()/can_cashier_edit()
-- gating as every other draft table.
-- ---------------------------------------------------------------------------

create table day_flag_explanations (
  id bigserial primary key,
  trading_date date not null references day_records(trading_date) on delete cascade,
  role text not null check (role in ('manager', 'cashier')),
  flag_code text not null,
  explanation text not null check (btrim(explanation) <> ''),
  acknowledged_by uuid references profiles(id),
  acknowledged_at timestamptz not null default now(),
  unique (trading_date, role, flag_code)
);

create index day_flag_explanations_date_idx on day_flag_explanations (trading_date);

create trigger day_flag_explanations_audit
  after insert or update or delete on day_flag_explanations
  for each row execute function audit_row();

alter table day_flag_explanations enable row level security;

create policy day_flag_explanations_select on day_flag_explanations
  for select
  using (is_admin() or is_manager_for(trading_date) or is_cashier_for(trading_date));

create policy day_flag_explanations_write_manager on day_flag_explanations
  for insert
  with check (role = 'manager' and can_manager_edit(trading_date));

create policy day_flag_explanations_update_manager on day_flag_explanations
  for update
  using (role = 'manager' and can_manager_edit(trading_date))
  with check (role = 'manager' and can_manager_edit(trading_date));

create policy day_flag_explanations_write_cashier on day_flag_explanations
  for insert
  with check (role = 'cashier' and can_cashier_edit(trading_date));

create policy day_flag_explanations_update_cashier on day_flag_explanations
  for update
  using (role = 'cashier' and can_cashier_edit(trading_date))
  with check (role = 'cashier' and can_cashier_edit(trading_date));

-- ---------------------------------------------------------------------------
-- fn_day_flags(): every blocking error and warning for a date, computed
-- once, read by the review screen for display AND by transition_day_record
-- below for actual enforcement — one definition, not two, per ground rule
-- 4 ("same numbers everywhere"). SECURITY DEFINER so it can read every
-- draft table regardless of whose RLS context is calling it; the
-- authorisation check inside is what stands in for RLS here.
--
-- Returns one row per fired flag: (role, code, severity, message).
-- severity is 'error' (blocks submit outright) or 'warning' (blocks
-- submit only until a matching day_flag_explanations row exists).
-- No row for a check = that check didn't fire, same convention as every
-- view already in this codebase.
-- ---------------------------------------------------------------------------

create function fn_day_flags(p_trading_date date)
returns table(role text, code text, severity text, message text)
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  s settings;
  prices record;
begin
  if not (is_manager_for(p_trading_date) or is_cashier_for(p_trading_date) or is_admin()) then
    return;
  end if;
  select * into s from settings where id = 1;

  -- Manager — blocking: meter direction.
  return query
    select 'manager', 'meter_direction', 'error',
      format('%s: closing (%s) is less than opening (%s)', n.nozzle_id, n.closing, n.opening)
    from nozzle_meters n
    where n.trading_date = p_trading_date and n.opening is not null and n.closing is not null and n.closing < n.opening;

  -- Manager — blocking: meter ceiling (admin-configurable per product;
  -- catches a dropped or added digit, same shape as the real incidents).
  return query
    select 'manager', 'meter_ceiling', 'error',
      format('%s sold %s L today — above the %s L/day ceiling', n.nozzle_id, (n.closing - n.opening),
        case fn_nozzle_product(n.nozzle_id) when 'PMS' then s.meter_ceiling_pms when 'AGO' then s.meter_ceiling_ago else s.meter_ceiling_vp end)
    from nozzle_meters n
    where n.trading_date = p_trading_date and n.opening is not null and n.closing is not null
      and (n.closing - n.opening) > case fn_nozzle_product(n.nozzle_id) when 'PMS' then s.meter_ceiling_pms when 'AGO' then s.meter_ceiling_ago else s.meter_ceiling_vp end;

  -- Manager — blocking: duplicate delivery (same product + truck reg).
  return query
    select 'manager', 'duplicate_delivery', 'error',
      format('%s deliveries logged for %s / %s — edit the existing line instead of adding another', count(*), d.product, d.truck_reg)
    from draft_deliveries d
    where d.trading_date = p_trading_date and d.truck_reg is not null
    group by d.product, d.truck_reg
    having count(*) > 1;

  -- Manager — blocking: day/night cash drop left blank (0 must be
  -- typed). want_shift, not "shift" — an unqualified "shift" here would
  -- resolve to draft_forecourt_cash_drops' OWN shift column inside the
  -- correlated subquery (local FROM-list columns shadow an outer
  -- reference of the same name), turning "fc.shift = shift" into an
  -- always-true tautology and silently hiding a missing single shift
  -- once the OTHER shift's row existed. Caught by testing "day entered,
  -- night still blank" specifically, not just "both blank".
  return query
    select 'manager', 'blank_cash_drop', 'error', format('%s cash drop not entered — type 0 if there genuinely was none', want_shift)
    from unnest(array['day', 'night']) as want_shift
    where not exists (select 1 from draft_forecourt_cash_drops fc where fc.trading_date = p_trading_date and fc.shift = want_shift);

  -- Manager — warning: a nozzle sold exactly 0, or more than the
  -- configured multiple of its own trailing 30-day average.
  return query
    select 'manager', 'unusual_nozzle_volume', 'warning',
      case when sold = 0 then format('%s sold 0 L today', n.nozzle_id)
        else format('%s sold %s L — more than %sx its 30-day average of %s L', n.nozzle_id, sold, s.unusual_nozzle_multiplier, round(avg_sold, 1)) end
    from nozzle_meters n
    cross join lateral (select n.closing - n.opening as sold) s1
    cross join lateral (
      select avg(h.closing - h.opening) as avg_sold
      from nozzle_meters h
      where h.nozzle_id = n.nozzle_id and h.trading_date < p_trading_date and h.trading_date >= p_trading_date - 30
        and h.opening is not null and h.closing is not null and h.closing >= h.opening
    ) a
    where n.trading_date = p_trading_date and n.opening is not null and n.closing is not null and n.closing >= n.opening
      and (sold = 0 or (a.avg_sold is not null and a.avg_sold > 0 and sold > s.unusual_nozzle_multiplier * a.avg_sold));

  -- Manager — warning: delivery variance (received vs invoiced).
  return query
    select 'manager', 'delivery_variance', 'warning',
      format('%s (%s): received %s L vs invoiced %s L', d.product, coalesce(d.truck_reg, 'no truck reg'),
        (d.dip_after - d.dip_before + coalesce(d.litres_sold_during_offload, 0)), d.invoiced_litres)
    from draft_deliveries d
    where d.trading_date = p_trading_date and d.dip_before is not null and d.dip_after is not null and d.invoiced_litres > 0
      and abs((d.dip_after - d.dip_before + coalesce(d.litres_sold_during_offload, 0)) - d.invoiced_litres) > (s.delivery_variance_pct / 100.0) * d.invoiced_litres;

  -- Manager — warning: the day's total invoiced litres for a product
  -- don't match the day's total dip movement across its delivery lines
  -- — catches both a duplicate line (the 24 Nov / 29 Nov real incidents)
  -- and a two-compartment load entered as one.
  return query
    select 'manager', 'delivery_vs_dip', 'warning',
      format('%s: %s L invoiced across %s line(s), but dip moved %s L', d.product, sum(d.invoiced_litres), count(*), sum(d.dip_after - d.dip_before))
    from draft_deliveries d
    where d.trading_date = p_trading_date and d.dip_before is not null and d.dip_after is not null
    group by d.product
    having sum(d.invoiced_litres) > 0 and abs(sum(d.invoiced_litres) - sum(d.dip_after - d.dip_before)) > (s.delivery_variance_pct / 100.0) * sum(d.invoiced_litres);

  -- Manager — warning: today's closing dip vs a one-day book estimate
  -- (yesterday's APPROVED closing dip + today's draft deliveries − net
  -- litres sold). This is a same-day proxy for a quick look before
  -- submit, not the cumulative since-last-delivery run the approved GP
  -- report computes (v_stock_chain) — the two are not expected to match
  -- exactly and this one is never shown as a GP figure, only as a flag.
  return query
    select 'manager', 'stock_variance', 'warning',
      format('%s: dip %s vs one-day book estimate %s (sold %s L today)', p, dip_today, book, sold_net)
    from (
      select
        p.p,
        (case p.p when 'PMS' then m.dip_pms when 'AGO' then m.dip_ago else m.dip_vp end) as dip_today,
        coalesce((select e.dip_pms from daily_entries e where e.trading_date < p_trading_date and p.p = 'PMS' order by e.trading_date desc limit 1), 0)
          + coalesce((select e.dip_ago from daily_entries e where e.trading_date < p_trading_date and p.p = 'AGO' order by e.trading_date desc limit 1), 0)
          + coalesce((select e.dip_vp from daily_entries e where e.trading_date < p_trading_date and p.p = 'VP' order by e.trading_date desc limit 1), 0)
          + coalesce((select sum(d.invoiced_litres) from draft_deliveries d where d.trading_date = p_trading_date and d.product = p.p), 0)
          - (sold_by_product.sold
             - (case p.p when 'PMS' then coalesce(m.genuse_pms, 0) when 'AGO' then coalesce(m.genuse_ago, 0) else coalesce(m.genuse_vp, 0) end)
             - (case p.p when 'PMS' then coalesce(m.pumptest_returned_pms, 0) when 'AGO' then coalesce(m.pumptest_returned_ago, 0) else coalesce(m.pumptest_returned_vp, 0) end))
          as book,
        (sold_by_product.sold
          - (case p.p when 'PMS' then coalesce(m.genuse_pms, 0) when 'AGO' then coalesce(m.genuse_ago, 0) else coalesce(m.genuse_vp, 0) end)
          - (case p.p when 'PMS' then coalesce(m.pumptest_returned_pms, 0) when 'AGO' then coalesce(m.pumptest_returned_ago, 0) else coalesce(m.pumptest_returned_vp, 0) end)) as sold_net
      from unnest(array['PMS', 'AGO', 'VP']) as p(p)
      cross join manager_day_entries m
      cross join lateral (
        select coalesce(sum(n.closing - n.opening), 0) as sold
        from nozzle_meters n
        where n.trading_date = p_trading_date and fn_nozzle_product(n.nozzle_id) = p.p and n.opening is not null and n.closing is not null
      ) as sold_by_product
      where m.trading_date = p_trading_date
    ) x
    where dip_today is not null and sold_net > 0 and abs(dip_today - book) > (s.stock_variance_pct / 100.0) * sold_net;

  -- Cashier — blocking: nothing entered at all (the per-channel check
  -- below needs a row to inspect, so an all-blank day would otherwise
  -- slip through with no flag at all).
  return query
    select 'cashier', 'no_cashier_entry', 'error', 'Nothing entered yet for this day'
    where not exists (select 1 from cashier_day_entries c where c.trading_date = p_trading_date);

  -- Cashier — blocking: any payment channel or banking amount left
  -- blank (a genuine zero must be typed as 0 — a null never submits).
  return query
    select 'cashier', 'blank_payment_channel', 'error', format('%s left blank — type 0 if there genuinely was none', col)
    from cashier_day_entries c
    cross join lateral (
      values ('Shell Card', c.pay_shell_card), ('Visa', c.pay_visa), ('Airtel Pay', c.pay_airtel),
             ('MTN MoMo Pay', c.pay_momo_mtn), ('Absa Card', c.pay_absa), ('Banking amount', c.bank_centenary)
    ) as v(col, val)
    where c.trading_date = p_trading_date and v.val is null;

  -- Cashier — blocking: banking slip missing when an amount was banked.
  return query
    select 'cashier', 'banking_slip', 'error', 'Banking amount is greater than 0 but no slip number is entered'
    from cashier_day_entries c
    where c.trading_date = p_trading_date and coalesce(c.bank_centenary, 0) > 0 and (c.banking_slip_no is null or btrim(c.banking_slip_no) = '');

  -- Cashier — blocking: safe count missing (night excusable by an
  -- explicit tick, day never is). Same want_shift naming note as the
  -- cash-drop check above — safe_counts has its own "shift" column too.
  return query
    select 'cashier', 'safe_count_missing', 'error', format('%s safe count not recorded', want_shift)
    from unnest(array['day', 'night']) as want_shift
    where not exists (select 1 from safe_counts sc where sc.trading_date = p_trading_date and sc.shift = want_shift)
      and not (want_shift = 'night' and exists (select 1 from cashier_day_entries c where c.trading_date = p_trading_date and c.no_night_shift));

  -- Cashier — warning: today's banking amount repeats yesterday's exactly.
  return query
    select 'cashier', 'repeated_banking_figure', 'warning', format('Banked %s — same figure as the previous day', c.bank_centenary)
    from cashier_day_entries c
    join cashier_day_entries prev on prev.trading_date = p_trading_date - 1
    where c.trading_date = p_trading_date and c.bank_centenary is not null and c.bank_centenary = prev.bank_centenary and c.bank_centenary > 0;

  -- Cashier — warning: expected cash vs counted cash beyond the
  -- admin-set threshold. Same arithmetic as cashier.js's own Expected
  -- cash preview (necessarily a second copy of it: v_daily_report's
  -- version only exists once a day is approved, and this check has to
  -- run before that).
  select pms_price, ago_price, vp_price into prices
    from price_sets where effective_from <= p_trading_date order by effective_from desc limit 1;
  return query
    select 'cashier', 'cash_over_short', 'warning',
      format('Expected %s vs counted %s — off by %s', round(expected), counted, round(counted - expected))
    from (
      select
        (coalesce(sold.pms, 0) * coalesce(prices.pms_price, 0) + coalesce(sold.ago, 0) * coalesce(prices.ago_price, 0) + coalesce(sold.vp, 0) * coalesce(prices.vp_price, 0)
          + coalesce(m.shop_sales, 0) + coalesce(m.lpg_sales, 0) + coalesce(m.lubes_sales, 0)
          + coalesce((select sum(amount) from draft_other_income oi where oi.trading_date = p_trading_date), 0)
          - (coalesce(c.pay_shell_card, 0) + coalesce(c.pay_visa, 0) + coalesce(c.pay_airtel, 0) + coalesce(c.pay_momo_mtn, 0) + coalesce(c.pay_absa, 0)
             + coalesce((select sum(amount) from draft_credit_prepaid_draws cd where cd.trading_date = p_trading_date and cd.type = 'credit'), 0))
        ) as expected,
        coalesce((select sum(counted_amount) from safe_counts sc where sc.trading_date = p_trading_date), 0) as counted
      from cashier_day_entries c
      cross join manager_day_entries m
      cross join lateral (
        select
          coalesce(sum(n.closing - n.opening) filter (where fn_nozzle_product(n.nozzle_id) = 'PMS'), 0) - coalesce(m.genuse_pms, 0) - coalesce(m.pumptest_returned_pms, 0) as pms,
          coalesce(sum(n.closing - n.opening) filter (where fn_nozzle_product(n.nozzle_id) = 'AGO'), 0) - coalesce(m.genuse_ago, 0) - coalesce(m.pumptest_returned_ago, 0) as ago,
          coalesce(sum(n.closing - n.opening) filter (where fn_nozzle_product(n.nozzle_id) = 'VP'), 0) - coalesce(m.genuse_vp, 0) - coalesce(m.pumptest_returned_vp, 0) as vp
        from nozzle_meters n where n.trading_date = p_trading_date and n.opening is not null and n.closing is not null
      ) as sold
      where c.trading_date = p_trading_date and m.trading_date = p_trading_date
    ) x
    where abs(counted - expected) > s.cash_over_short_threshold;
end;
$$;

-- ---------------------------------------------------------------------------
-- transition_day_record(): CREATE OR REPLACE. Same signature as 0040's
-- version. MANAGER_SUBMITTED / CASHIER_SUBMITTED now re-check fn_day_flags
-- themselves (never trust the client — the review screen's Confirm &
-- submit calls the same submit RPC either way), and CASHIER_SUBMITTED
-- auto-locks any still-unlocked safe count for the date (2.6). Also
-- restores 0037's configurable deadlines, which 0040 had reverted to a
-- hardcoded 10:00/12:00 (see this migration's header comment).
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
  manager_deadline time;
  cashier_deadline time;
  unexplained text;
begin
  select * into rec from day_records where trading_date = p_trading_date for update;
  if rec is null then
    raise exception 'day_records row for % does not exist yet', p_trading_date;
  end if;

  kampala_now := now() at time zone 'Africa/Kampala';
  select manager_deadline_time, cashier_deadline_time into manager_deadline, cashier_deadline from settings where id = 1;

  if p_target = 'MANAGER_SUBMITTED' then
    if rec.status <> 'OPEN' then
      raise exception 'cannot submit the manager part for %: status is %, not OPEN', p_trading_date, rec.status;
    end if;
    if not (is_manager_for(p_trading_date) or is_admin()) then
      raise exception 'not authorised to submit the manager part for %', p_trading_date;
    end if;

    perform 1 from fn_day_flags(p_trading_date) where role = 'manager' and severity = 'error' limit 1;
    if found then
      raise exception 'cannot submit: % still has a blocking error (see the review screen)', p_trading_date;
    end if;
    select string_agg(code, ', ') into unexplained
      from fn_day_flags(p_trading_date) f
      where f.role = 'manager' and f.severity = 'warning'
        and not exists (select 1 from day_flag_explanations e where e.trading_date = p_trading_date and e.role = 'manager' and e.flag_code = f.code);
    if unexplained is not null then
      raise exception 'cannot submit: these warnings need a tick and an explanation first — %', unexplained;
    end if;

    deadline := (p_trading_date + 1) + manager_deadline;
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

    perform 1 from fn_day_flags(p_trading_date) where role = 'cashier' and severity = 'error' limit 1;
    if found then
      raise exception 'cannot submit: % still has a blocking error (see the review screen)', p_trading_date;
    end if;
    select string_agg(code, ', ') into unexplained
      from fn_day_flags(p_trading_date) f
      where f.role = 'cashier' and f.severity = 'warning'
        and not exists (select 1 from day_flag_explanations e where e.trading_date = p_trading_date and e.role = 'cashier' and e.flag_code = f.code);
    if unexplained is not null then
      raise exception 'cannot submit: these warnings need a tick and an explanation first — %', unexplained;
    end if;

    deadline := (p_trading_date + 1) + cashier_deadline;
    update day_records set
      status = 'CASHIER_SUBMITTED',
      cashier_submitted_at = now(),
      cashier_submitted_by = auth.uid(),
      late_cashier = (kampala_now > deadline)
    where trading_date = p_trading_date;
    update day_record_events set resolved_at = now()
      where trading_date = p_trading_date and target_role = 'cashier' and resolved_at is null;
    -- 2.6: a safe count locks automatically on cashier submit now, not
    -- only by the cashier's own manual Lock button beforehand.
    update safe_counts set locked_at = now()
      where trading_date = p_trading_date and locked_at is null;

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
