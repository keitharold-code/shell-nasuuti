-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 3: the approval
-- exceptions panel.
--
-- "Every blocking error and warning that fired for that day" (spec) is,
-- in practice, only ever warnings by the time a day reaches
-- CASHIER_SUBMITTED -- Phase 2's own transition_day_record() already
-- refuses to let MANAGER_SUBMITTED/CASHIER_SUBMITTED through while a
-- blocking error is still open, and nothing can edit the underlying
-- data once submitted (can_manager_edit()/can_cashier_edit() both
-- require OPEN/MANAGER_SUBMITTED). So "every exception" here is every
-- still-firing warning plus every recall/return/reopen event for the
-- date -- fn_day_exceptions() is that combined list, one key per item,
-- and is the ONLY place that list is computed (read by the review
-- screen, and by approve_day_record() itself at the moment of approval
-- -- same "server re-checks, never trusts the client" discipline as
-- Phase 2's blocking-error gate).
--
-- Rollback: CREATE OR REPLACE approve_day_record()/transition_day_record()/
-- recall_manager_submission()/recall_cashier_submission() back to 0042's
-- /0041's/0040's versions; drop fn_day_exceptions(), review_exception(),
-- unreview_exception(), approve_all_clean_days(), day_exception_reviews.

create table day_exception_reviews (
  id bigserial primary key,
  trading_date date not null references day_records(trading_date) on delete cascade,
  exception_key text not null,
  reviewed_by uuid references profiles(id),
  reviewed_at timestamptz not null default now(),
  unique (trading_date, exception_key)
);

create index day_exception_reviews_date_idx on day_exception_reviews (trading_date);

create trigger day_exception_reviews_audit
  after insert or update or delete on day_exception_reviews
  for each row execute function audit_row();

alter table day_exception_reviews enable row level security;

-- Director-only, full stop -- there is no self-review path; a director
-- ticking an exception IS the control, not a record the staff who
-- caused it could also write.
create policy day_exception_reviews_admin on day_exception_reviews
  for all
  using (is_admin())
  with check (is_admin());

-- fn_day_exceptions(): warnings (fn_day_flags, severity = 'warning')
-- plus every day_record_events row for the date, each given a stable
-- key -- 'warning:<role>:<code>' or 'event:<id>' -- so a tick survives
-- being re-rendered and a NEW warning or event after a resubmission
-- gets its own fresh, unreviewed key rather than silently inheriting an
-- old tick.
create function fn_day_exceptions(p_trading_date date)
returns table(exception_key text, kind text, role text, summary text)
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
    select 'warning:' || f.role || ':' || f.code, 'warning', f.role, f.message
    from fn_day_flags(p_trading_date) f
    where f.severity = 'warning';

  return query
    select
      'event:' || e.id::text,
      'event',
      e.target_role,
      (case e.action
        when 'manager_recalled' then 'Manager recalled their submission'
        when 'cashier_recalled' then 'Cashier recalled their submission'
        when 'director_returned_to_manager' then 'Director returned to Manager'
        when 'director_returned_to_cashier' then 'Director returned to Cashier'
        when 'director_reopened_to_manager' then 'Director reopened (Manager)'
        when 'director_reopened_to_cashier' then 'Director reopened (Cashier only)'
        else e.action
      end) || ': ' || e.reason
    from day_record_events e
    where e.trading_date = p_trading_date;
end;
$$;

create function review_exception(p_trading_date date, p_exception_key text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then
    raise exception 'only a director can review an exception';
  end if;
  insert into day_exception_reviews (trading_date, exception_key, reviewed_by)
  values (p_trading_date, p_exception_key, auth.uid())
  on conflict (trading_date, exception_key) do nothing;
end;
$$;

create function unreview_exception(p_trading_date date, p_exception_key text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then
    raise exception 'only a director can review an exception';
  end if;
  delete from day_exception_reviews where trading_date = p_trading_date and exception_key = p_exception_key;
end;
$$;

-- approve_day_record(): CREATE OR REPLACE, same body as 0042's version,
-- with one new check right after the status guard -- every exception
-- fn_day_exceptions() currently lists for this date must already have a
-- matching day_exception_reviews row, or approval is refused. This is
-- the enforcement; the review screen's checkboxes are the courtesy.
create or replace function approve_day_record(p_trading_date date)
returns day_records
language plpgsql
security definer
set search_path = public
as $$
declare
  rec day_records;
  m manager_day_entries;
  c cashier_day_entries;
  sold_pms numeric;
  sold_ago numeric;
  sold_vp numeric;
  summed_cash_drop numeric;
  summed_pay_credit numeric;
  summed_safe_cash numeric;
begin
  select * into rec from day_records where trading_date = p_trading_date for update;
  if rec is null then
    raise exception 'day_records row for % does not exist', p_trading_date;
  end if;
  if not is_admin() then
    raise exception 'only a director can approve a day';
  end if;
  if rec.status <> 'CASHIER_SUBMITTED' then
    raise exception 'cannot approve %: status is %, not CASHIER_SUBMITTED', p_trading_date, rec.status;
  end if;

  if exists (
    select 1 from fn_day_exceptions(p_trading_date) ex
    where not exists (
      select 1 from day_exception_reviews r
      where r.trading_date = p_trading_date and r.exception_key = ex.exception_key
    )
  ) then
    raise exception 'cannot approve %: every exception must be ticked as reviewed first', p_trading_date;
  end if;

  select * into m from manager_day_entries where trading_date = p_trading_date;
  select * into c from cashier_day_entries where trading_date = p_trading_date;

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

  select coalesce(sum(amount), 0) into summed_cash_drop
    from draft_forecourt_cash_drops where trading_date = p_trading_date;
  select coalesce(sum(amount), 0) into summed_pay_credit
    from draft_credit_prepaid_draws where trading_date = p_trading_date and type = 'credit';
  select coalesce(sum(counted_amount), 0) into summed_safe_cash
    from safe_counts where trading_date = p_trading_date;

  insert into daily_entries (
    trading_date, dip_pms, dip_ago, dip_vp, sold_pms, sold_ago, sold_vp,
    genuse_pms, genuse_ago, genuse_vp, pumptest_returned_pms, pumptest_returned_ago, pumptest_returned_vp,
    shop_sales, lpg_sales, lubes_sales, filters_sales, notes,
    pay_cash, pay_credit, pay_shell_card, pay_visa, pay_airtel, pay_momo_mtn, pay_absa, pay_wendi, bank_centenary,
    non_fuel_cash_banked_with_forecourt, banking_slip_no, banking_slip_photo_url,
    forecourt_cash_drop
  ) values (
    p_trading_date, m.dip_pms, m.dip_ago, m.dip_vp, sold_pms, sold_ago, sold_vp,
    m.genuse_pms, m.genuse_ago, m.genuse_vp, m.pumptest_returned_pms, m.pumptest_returned_ago, m.pumptest_returned_vp,
    m.shop_sales, m.lpg_sales, m.lubes_sales, m.filters_sales, m.remarks,
    summed_safe_cash, summed_pay_credit, c.pay_shell_card, c.pay_visa, c.pay_airtel, c.pay_momo_mtn, c.pay_absa, c.pay_wendi, c.bank_centenary,
    coalesce(c.non_fuel_cash_banked_with_forecourt, true), c.banking_slip_no, c.banking_slip_photo_url,
    summed_cash_drop
  )
  on conflict (trading_date) do update set
    dip_pms = excluded.dip_pms, dip_ago = excluded.dip_ago, dip_vp = excluded.dip_vp,
    sold_pms = excluded.sold_pms, sold_ago = excluded.sold_ago, sold_vp = excluded.sold_vp,
    genuse_pms = excluded.genuse_pms, genuse_ago = excluded.genuse_ago, genuse_vp = excluded.genuse_vp,
    pumptest_returned_pms = excluded.pumptest_returned_pms,
    pumptest_returned_ago = excluded.pumptest_returned_ago,
    pumptest_returned_vp = excluded.pumptest_returned_vp,
    shop_sales = excluded.shop_sales, lpg_sales = excluded.lpg_sales, lubes_sales = excluded.lubes_sales,
    filters_sales = excluded.filters_sales,
    notes = excluded.notes,
    pay_cash = excluded.pay_cash, pay_credit = excluded.pay_credit,
    pay_shell_card = excluded.pay_shell_card, pay_visa = excluded.pay_visa,
    pay_airtel = excluded.pay_airtel, pay_momo_mtn = excluded.pay_momo_mtn, pay_absa = excluded.pay_absa,
    pay_wendi = excluded.pay_wendi,
    bank_centenary = excluded.bank_centenary,
    non_fuel_cash_banked_with_forecourt = excluded.non_fuel_cash_banked_with_forecourt,
    banking_slip_no = excluded.banking_slip_no, banking_slip_photo_url = excluded.banking_slip_photo_url,
    forecourt_cash_drop = excluded.forecourt_cash_drop;

  insert into deliveries (
    trading_date, product, invoice_no, invoiced_litres, dip_before, dip_after,
    litres_sold_during_offload, truck_reg, photo_url, created_by, draft_delivery_id
  )
  select trading_date, product, invoice_no, invoiced_litres, dip_before, dip_after,
    litres_sold_during_offload, truck_reg, photo_url, created_by, id
  from draft_deliveries where trading_date = p_trading_date
  on conflict (draft_delivery_id) do update set
    product = excluded.product, invoice_no = excluded.invoice_no, invoiced_litres = excluded.invoiced_litres,
    dip_before = excluded.dip_before, dip_after = excluded.dip_after,
    litres_sold_during_offload = excluded.litres_sold_during_offload,
    truck_reg = excluded.truck_reg, photo_url = excluded.photo_url;

  delete from deliveries d
  where d.trading_date = p_trading_date
    and d.draft_delivery_id is not null
    and not exists (select 1 from draft_deliveries dd where dd.id = d.draft_delivery_id)
    and not exists (select 1 from vivo_claims vc where vc.delivery_id = d.id);

  delete from other_own_use where trading_date = p_trading_date;
  insert into other_own_use (trading_date, product, litres, reason, created_by)
    select trading_date, product, litres, reason, created_by
    from draft_other_own_use where trading_date = p_trading_date;

  delete from credit_prepaid_draws where trading_date = p_trading_date;
  insert into credit_prepaid_draws (trading_date, customer_id, type, product, litres, amount, vehicle_reg, created_by)
    select trading_date, customer_id, type, product, litres, amount, vehicle_reg, created_by
    from draft_credit_prepaid_draws where trading_date = p_trading_date;

  delete from recoveries where trading_date = p_trading_date;
  insert into recoveries (trading_date, customer_id, amount, mode, created_by)
    select trading_date, customer_id, amount, mode, created_by
    from draft_recoveries where trading_date = p_trading_date;

  delete from prepaid_deposits where trading_date = p_trading_date;
  insert into prepaid_deposits (trading_date, customer_id, amount, mode, created_by)
    select trading_date, customer_id, amount, mode, created_by
    from draft_prepaid_deposits where trading_date = p_trading_date;

  delete from expense_entries where trading_date = p_trading_date;
  insert into expense_entries (
    trading_date, category, amount, gross_pay, nssf_amount, description, paid_from,
    receipt_url, confirmed_by, confirmed_at, created_by
  )
  select trading_date, category, amount, gross_pay, nssf_amount, description, paid_from,
    receipt_url, confirmed_by, confirmed_at, created_by
  from draft_expense_entries where trading_date = p_trading_date;

  delete from other_income where trading_date = p_trading_date;
  insert into other_income (trading_date, category, description, amount, created_by)
    select trading_date, category, description, amount, created_by
    from draft_other_income where trading_date = p_trading_date;

  delete from payment_channel_splits where trading_date = p_trading_date;
  insert into payment_channel_splits (trading_date, channel, department, amount, other_note, created_by)
    select trading_date, channel, department, amount, other_note, created_by
    from draft_payment_channel_splits where trading_date = p_trading_date;

  update day_records set
    status = 'APPROVED',
    approved_at = now(),
    approved_by = auth.uid()
  where trading_date = p_trading_date;

  select * into rec from day_records where trading_date = p_trading_date;
  return rec;
end;
$$;

-- "Approve all clean days": approves every CASHIER_SUBMITTED day with
-- zero exceptions, in one action. A day WITH exceptions is never
-- touched here -- it isn't skipped-with-a-warning, it's simply outside
-- what this function selects at all, same as the spec's "never
-- bulk-approved."
create function approve_all_clean_days()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  d date;
  n integer := 0;
begin
  if not is_admin() then
    raise exception 'only a director can approve days';
  end if;
  for d in
    select dr.trading_date from day_records dr
    where dr.status = 'CASHIER_SUBMITTED'
      and not exists (select 1 from fn_day_exceptions(dr.trading_date))
    order by dr.trading_date
  loop
    perform approve_day_record(d);
    n := n + 1;
  end loop;
  return n;
end;
$$;

-- ---------------------------------------------------------------------------
-- Invalidate stale reviews. A director's tick answers "I've looked at
-- THIS warning/event, on THIS data" -- once the day is recalled,
-- returned or reopened, the underlying data can change before the next
-- approval, so every existing tick for that date is cleared rather than
-- silently carried over. (A warning whose flag_code repeats after
-- resubmission gets the SAME exception_key — without this, the old tick
-- would cover it regardless of what actually changed.)
-- ---------------------------------------------------------------------------

create or replace function recall_manager_submission(p_trading_date date, p_reason text)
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

  delete from day_exception_reviews where trading_date = p_trading_date;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
  values ('day_records', p_trading_date::text, 'recall',
    jsonb_build_object('status', rec.status), jsonb_build_object('status', 'OPEN'),
    auth.uid(), p_reason);

  select * into rec from day_records where trading_date = p_trading_date;
  return rec;
end;
$$;

create or replace function recall_cashier_submission(p_trading_date date, p_reason text)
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

  update day_records set
    status = 'MANAGER_SUBMITTED',
    cashier_submitted_at = null,
    cashier_submitted_by = null
  where trading_date = p_trading_date;

  delete from day_exception_reviews where trading_date = p_trading_date;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
  values ('day_records', p_trading_date::text, 'recall',
    jsonb_build_object('status', 'CASHIER_SUBMITTED'), jsonb_build_object('status', 'MANAGER_SUBMITTED'),
    auth.uid(), p_reason);

  select * into rec from day_records where trading_date = p_trading_date;
  return rec;
end;
$$;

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

    delete from day_exception_reviews where trading_date = p_trading_date;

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

    delete from day_exception_reviews where trading_date = p_trading_date;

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
