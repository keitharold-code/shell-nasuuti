-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md: the rest of Phase 2 --
-- 2.5 (Filters product line, customer credit limit/billing cycle/merge
-- tool, Kali Kwik) and 2.7 (Wendi). Both follow the existing "add a
-- product/channel" precedent to the letter -- Filters mirrors Lubes
-- (0001/0006/0017), Wendi mirrors Absa Card (0009/0029) -- rather than
-- inventing a new shape for either.
--
-- Rollback: drop merge_customers(), wendi_settlements,
-- draft_wendi_transaction_ids, v_wendi_balance; CREATE OR REPLACE
-- approve_day_record()/v_daily_report/v_nonfuel_gp back to 0041's
-- versions; drop the customers/settings/cashier_day_entries/
-- daily_entries/manager_day_entries/nonfuel_margins columns added below;
-- widen payment_channel_splits' CHECK back; remove the Kali Kwik seed row
-- (only if it has no draws against it).

-- ---------------------------------------------------------------------------
-- 2.5a: Filters -- a fourth non-fuel line next to Shop/LPG/Lubes, same
-- shape as those three everywhere they appear. "Must no longer be added
-- into lubes" (spec) is a data-entry instruction, not a constraint this
-- migration can enforce from the database side -- there is no way to
-- tell a legitimate lubes sale from a filter sale someone mis-categorised
-- by looking at the number alone.
-- ---------------------------------------------------------------------------

alter table manager_day_entries add column filters_sales numeric;
alter table daily_entries add column filters_sales numeric;
alter table nonfuel_margins add column filters_pct numeric;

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

-- filters_sales is appended strictly LAST, not grouped with the other
-- three sales columns -- CREATE OR REPLACE VIEW can only add a column at
-- the very end of the list, never insert one mid-list (same rule
-- 0039/0040 already hit).
create or replace view v_nonfuel_gp as
select
  e.trading_date,
  e.shop_sales, e.lpg_sales, e.lubes_sales,
  coalesce(e.shop_sales, 0) + coalesce(e.lpg_sales, 0) + coalesce(e.lubes_sales, 0) + coalesce(e.filters_sales, 0) as nf_sales,
  coalesce(e.shop_sales, 0) * nm.shop_pct / 100
    + coalesce(e.lpg_sales, 0) * nm.lpg_pct / 100
    + coalesce(e.lubes_sales, 0) * nm.lubes_pct / 100
    -- A filters margin unset for this period (nullable, 2.5 is new) means
    -- no GP is claimed on filter sales yet rather than guessing one --
    -- same "don't invent a number" rule CLAUDE.md already applies to
    -- ETC's prices, applied here to the exact gap this adds.
    + coalesce(e.filters_sales, 0) * coalesce(nm.filters_pct, 0) / 100 as nf_gp,
  e.filters_sales
from daily_entries e
cross join lateral (select fn_nonfuel_margin_in_force(e.trading_date) as rec) as nmf
cross join lateral (select (nmf.rec).*) as nm;

-- ---------------------------------------------------------------------------
-- 2.5b: customer admin -- credit limit, billing cycle (storage only;
-- Phase 5's dashboard is what reads these), and the merge tool.
-- ---------------------------------------------------------------------------

alter table customers
  add column credit_limit numeric,
  add column billing_cycle_start_dow smallint check (billing_cycle_start_dow between 0 and 6),
  add column billing_due_dow smallint check (billing_due_dow between 0 and 6);

-- Kali Kwik: "a customer... generator fuel is recorded as a credit sale
-- to Kali Kwik in section F, not own-use in section D" (spec 2.5) is a
-- data-entry instruction for staff, not something the database can tell
-- apart from any other own-use litres -- this just makes sure the
-- customer record exists to record it against.
insert into customers (name, notes)
select 'Kali Kwik', 'Generator fuel -- record as a credit sale here, not as own-use.'
where not exists (select 1 from customers where name = 'Kali Kwik');

-- merge_customers(): moves every draw/recovery/deposit, draft AND
-- approved, from one customer to another and deactivates the source --
-- director-only, reason required, logged. Named for the real case this
-- phase exists to fix ("Kayunga Foods Ltd" vs "Kayunga Foods & Beverages
-- Ltd" from the Nov/Dec audits) but not hardcoded to it.
create function merge_customers(p_from_id bigint, p_to_id bigint, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then
    raise exception 'only a director can merge customers';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'a reason is required to merge customers';
  end if;
  if p_from_id = p_to_id then
    raise exception 'cannot merge a customer into itself';
  end if;
  if not exists (select 1 from customers where id = p_from_id) then
    raise exception 'customer % does not exist', p_from_id;
  end if;
  if not exists (select 1 from customers where id = p_to_id) then
    raise exception 'customer % does not exist', p_to_id;
  end if;

  update credit_prepaid_draws set customer_id = p_to_id where customer_id = p_from_id;
  update draft_credit_prepaid_draws set customer_id = p_to_id where customer_id = p_from_id;
  update recoveries set customer_id = p_to_id where customer_id = p_from_id;
  update draft_recoveries set customer_id = p_to_id where customer_id = p_from_id;
  update prepaid_deposits set customer_id = p_to_id where customer_id = p_from_id;
  update draft_prepaid_deposits set customer_id = p_to_id where customer_id = p_from_id;

  update customers set is_active = false where id = p_from_id;

  insert into audit_log (table_name, record_key, action, old_data, new_data, changed_by, reason)
  values ('customers', p_from_id::text, 'update',
    jsonb_build_object('merged_into', null), jsonb_build_object('merged_into', p_to_id), auth.uid(), p_reason);
end;
$$;

-- ---------------------------------------------------------------------------
-- 2.7: Wendi (Pearl Bank wallet) -- a payment channel like Airtel/MoMo/
-- Absa (0009/0029's own precedent, repeated once more here), PLUS
-- settlement tracking and optional duplicate-transaction-ID detection,
-- which no earlier channel needed because none of them sit in an
-- intermediate merchant wallet before reaching Centenary.
-- ---------------------------------------------------------------------------

alter table daily_entries add column pay_wendi numeric;
alter table cashier_day_entries add column pay_wendi numeric;

alter table settings
  add column wendi_fee_pct numeric not null default 0,
  add column wendi_settlement_days integer not null default 2;

alter table payment_channel_splits drop constraint payment_channel_splits_channel_check;
alter table payment_channel_splits add constraint payment_channel_splits_channel_check
  check (channel in ('cash', 'momo', 'shell', 'visa', 'airtel', 'momo_mtn', 'absa', 'wendi'));
alter table draft_payment_channel_splits drop constraint draft_payment_channel_splits_channel_check;
alter table draft_payment_channel_splits add constraint draft_payment_channel_splits_channel_check
  check (channel in ('cash', 'momo', 'shell', 'visa', 'airtel', 'momo_mtn', 'absa', 'wendi'));

-- Settlements and transaction IDs are standalone primitives anchored on
-- day_records, same treatment as safe_counts/nozzle_meters/
-- petty_cash_ledger (0020-0022) -- real the moment they're written, no
-- draft-then-copy-at-approval step, because nothing about "money moved
-- out of the merchant wallet on this date" changes at approval time.
create table wendi_settlements (
  id bigserial primary key,
  trading_date date not null references day_records(trading_date) on delete cascade,
  settlement_date date not null,
  amount_moved numeric not null,
  fee numeric not null default 0,
  reference text,
  created_by uuid references profiles(id),
  created_at timestamptz not null default now()
);

create index wendi_settlements_date_idx on wendi_settlements (trading_date);

create trigger wendi_settlements_set_created_by
  before insert on wendi_settlements
  for each row execute function set_created_by();

create trigger wendi_settlements_audit
  after insert or update or delete on wendi_settlements
  for each row execute function audit_row();

alter table wendi_settlements enable row level security;

create policy wendi_settlements_select on wendi_settlements
  for select
  using (is_admin() or is_cashier_for(trading_date));

create policy wendi_settlements_write on wendi_settlements
  for insert
  with check (can_cashier_edit(trading_date));

create policy wendi_settlements_update on wendi_settlements
  for update
  using (can_cashier_edit(trading_date))
  with check (can_cashier_edit(trading_date));

create policy wendi_settlements_delete_admin on wendi_settlements
  for delete
  using (is_admin());

create table draft_wendi_transaction_ids (
  id bigserial primary key,
  trading_date date not null references day_records(trading_date) on delete cascade,
  txn_id text not null,
  created_by uuid references profiles(id),
  created_at timestamptz not null default now()
);

create index draft_wendi_transaction_ids_date_idx on draft_wendi_transaction_ids (trading_date);
create index draft_wendi_transaction_ids_txn_idx on draft_wendi_transaction_ids (txn_id);

create trigger draft_wendi_transaction_ids_set_created_by
  before insert on draft_wendi_transaction_ids
  for each row execute function set_created_by();

create trigger draft_wendi_transaction_ids_audit
  after insert or update or delete on draft_wendi_transaction_ids
  for each row execute function audit_row();

alter table draft_wendi_transaction_ids enable row level security;

create policy draft_wendi_transaction_ids_select on draft_wendi_transaction_ids
  for select
  using (is_admin() or is_cashier_for(trading_date));

create policy draft_wendi_transaction_ids_write on draft_wendi_transaction_ids
  for insert
  with check (can_cashier_edit(trading_date));

create policy draft_wendi_transaction_ids_delete on draft_wendi_transaction_ids
  for delete
  using (can_cashier_edit(trading_date) or is_admin());

-- Unsettled Wendi balance = takings to date minus settlements and fees
-- to date. Oldest unsettled date is a FIFO approximation, not a real
-- allocation (a settlement doesn't actually say which day's takings it
-- swept) -- the earliest trading_date whose RUNNING cumulative takings
-- first exceeds the total settled to date, i.e. the first day whose
-- money can't all be accounted for by what's been swept out so far.
create view v_wendi_balance as
select
  coalesce((select sum(pay_wendi) from cashier_day_entries), 0)
    - coalesce((select sum(amount_moved) from wendi_settlements), 0)
    - coalesce((select sum(fee) from wendi_settlements), 0) as unsettled_balance,
  (
    select min(r.trading_date)
    from (
      select trading_date, sum(coalesce(pay_wendi, 0)) over (order by trading_date) as cum_takings
      from cashier_day_entries
      where coalesce(pay_wendi, 0) > 0
    ) r
    where r.cum_takings > (
      select coalesce(sum(amount_moved), 0) + coalesce(sum(fee), 0) from wendi_settlements
    )
  ) as oldest_unsettled_date;

-- ---------------------------------------------------------------------------
-- v_daily_report: CREATE OR REPLACE, same column list as 0041 plus
-- pay_wendi folded into every cash-channel formula (electronic_paid,
-- total_paid, cash_expected, cash_over_short, unaccounted_sales,
-- records_expected_cash, records_over_short) and exposed as its own
-- passthrough column alongside the other channels (Fix 4's pattern).
-- Same filters_sales/filters_pct caveat as v_nonfuel_gp above.
--
-- filters_sales and pay_wendi themselves are NOT inserted next to the
-- other sales/channel columns -- same append-only-at-the-end rule as
-- v_nonfuel_gp just above (and 0039/0040 before it): both are appended
-- strictly last, after correction_reason.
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
    + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0)) as electronic_paid,
  (coalesce(e.pay_cash, 0) + coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
    + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0)) as total_paid,
  (f.forecourt_sales - (coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
    + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0))) as cash_expected,
  e.forecourt_cash_drop as cash_drop,
  (e.forecourt_cash_drop is not null) as cash_drop_entered,
  case when e.forecourt_cash_drop is not null then
    e.forecourt_cash_drop - (f.forecourt_sales - (coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
      + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0)))
  end as cash_over_short,
  (coalesce(e.bank_centenary, 0) + coalesce(e.bank_exim, 0)) as banked,
  e.non_fuel_cash_banked_with_forecourt as banking_applicable,
  case when e.non_fuel_cash_banked_with_forecourt
    and not (s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date) then
    (f.forecourt_sales + nf.nf_sales)
      - (coalesce(e.pay_cash, 0) + coalesce(e.pay_momo, 0) + coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0)
         + coalesce(e.pay_credit, 0) + coalesce(e.pay_airtel, 0) + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0))
  end as unaccounted_sales,
  case when e.non_fuel_cash_banked_with_forecourt
    and not (s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date) then
    coalesce(e.pay_cash, 0) - coalesce(e.expenses, 0) - (coalesce(e.bank_centenary, 0) + coalesce(e.bank_exim, 0))
  end as cash_not_banked,
  (s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date) as records_live,
  case when s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date then
    (f.forecourt_sales + nf.nf_sales) + coalesce(oi.other_income_total, 0)
      - (coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0) + coalesce(e.pay_airtel, 0)
         + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0) + coalesce(e.pay_credit, 0))
  end as records_expected_cash,
  case when s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date then
    coalesce(e.pay_cash, 0) - (
      (f.forecourt_sales + nf.nf_sales) + coalesce(oi.other_income_total, 0)
      - (coalesce(e.pay_shell_card, 0) + coalesce(e.pay_visa, 0) + coalesce(e.pay_airtel, 0)
         + coalesce(e.pay_momo_mtn, 0) + coalesce(e.pay_absa, 0) + coalesce(e.pay_wendi, 0) + coalesce(e.pay_credit, 0))
    )
  end as records_over_short,
  case when s.records_go_live_date is not null and e.trading_date >= s.records_go_live_date then
    coalesce(e.pay_cash, 0) - (coalesce(e.bank_centenary, 0) + coalesce(e.bank_exim, 0))
  end as records_not_banked,
  e.pay_shell_card, e.pay_visa, e.pay_airtel, e.pay_momo_mtn, e.pay_absa,
  e.bank_centenary, e.bank_exim,
  coalesce(md.deliveries_missing_dips, 0) as deliveries_missing_dips,
  coalesce(dr.edited_after_submit, false) as corrected_after_approval,
  case when coalesce(dr.edited_after_submit, false) then dr.returned_reason end as correction_reason,
  -- Appended last (see this view's header note): 2.5/2.7 additions.
  nf.filters_sales,
  e.pay_wendi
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
join lateral (select nf0.nf_sales, nf0.nf_gp, nf0.shop_sales, nf0.lpg_sales, nf0.lubes_sales, nf0.filters_sales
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

-- ---------------------------------------------------------------------------
-- fn_day_flags(): CREATE OR REPLACE, same shape as 0041's version, with
-- pay_wendi folded into the blank-channel and cash-over-short checks,
-- plus a new warning for a Wendi transaction ID repeated within 30 days
-- (spec 2.7: "fake and repeated mobile-money IDs have already happened
-- at this station").
-- ---------------------------------------------------------------------------

create or replace function fn_day_flags(p_trading_date date)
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

  return query
    select 'manager', 'meter_direction', 'error',
      format('%s: closing (%s) is less than opening (%s)', n.nozzle_id, n.closing, n.opening)
    from nozzle_meters n
    where n.trading_date = p_trading_date and n.opening is not null and n.closing is not null and n.closing < n.opening;

  return query
    select 'manager', 'meter_ceiling', 'error',
      format('%s sold %s L today — above the %s L/day ceiling', n.nozzle_id, (n.closing - n.opening),
        case fn_nozzle_product(n.nozzle_id) when 'PMS' then s.meter_ceiling_pms when 'AGO' then s.meter_ceiling_ago else s.meter_ceiling_vp end)
    from nozzle_meters n
    where n.trading_date = p_trading_date and n.opening is not null and n.closing is not null
      and (n.closing - n.opening) > case fn_nozzle_product(n.nozzle_id) when 'PMS' then s.meter_ceiling_pms when 'AGO' then s.meter_ceiling_ago else s.meter_ceiling_vp end;

  return query
    select 'manager', 'duplicate_delivery', 'error',
      format('%s deliveries logged for %s / %s — edit the existing line instead of adding another', count(*), d.product, d.truck_reg)
    from draft_deliveries d
    where d.trading_date = p_trading_date and d.truck_reg is not null
    group by d.product, d.truck_reg
    having count(*) > 1;

  return query
    select 'manager', 'blank_cash_drop', 'error', format('%s cash drop not entered — type 0 if there genuinely was none', want_shift)
    from unnest(array['day', 'night']) as want_shift
    where not exists (select 1 from draft_forecourt_cash_drops fc where fc.trading_date = p_trading_date and fc.shift = want_shift);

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

  return query
    select 'manager', 'delivery_variance', 'warning',
      format('%s (%s): received %s L vs invoiced %s L', d.product, coalesce(d.truck_reg, 'no truck reg'),
        (d.dip_after - d.dip_before + coalesce(d.litres_sold_during_offload, 0)), d.invoiced_litres)
    from draft_deliveries d
    where d.trading_date = p_trading_date and d.dip_before is not null and d.dip_after is not null and d.invoiced_litres > 0
      and abs((d.dip_after - d.dip_before + coalesce(d.litres_sold_during_offload, 0)) - d.invoiced_litres) > (s.delivery_variance_pct / 100.0) * d.invoiced_litres;

  return query
    select 'manager', 'delivery_vs_dip', 'warning',
      format('%s: %s L invoiced across %s line(s), but dip moved %s L', d.product, sum(d.invoiced_litres), count(*), sum(d.dip_after - d.dip_before))
    from draft_deliveries d
    where d.trading_date = p_trading_date and d.dip_before is not null and d.dip_after is not null
    group by d.product
    having sum(d.invoiced_litres) > 0 and abs(sum(d.invoiced_litres) - sum(d.dip_after - d.dip_before)) > (s.delivery_variance_pct / 100.0) * sum(d.invoiced_litres);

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

  return query
    select 'cashier', 'no_cashier_entry', 'error', 'Nothing entered yet for this day'
    where not exists (select 1 from cashier_day_entries c where c.trading_date = p_trading_date);

  return query
    select 'cashier', 'blank_payment_channel', 'error', format('%s left blank — type 0 if there genuinely was none', col)
    from cashier_day_entries c
    cross join lateral (
      values ('Shell Card', c.pay_shell_card), ('Visa', c.pay_visa), ('Airtel Pay', c.pay_airtel),
             ('MTN MoMo Pay', c.pay_momo_mtn), ('Absa Card', c.pay_absa), ('Wendi', c.pay_wendi), ('Banking amount', c.bank_centenary)
    ) as v(col, val)
    where c.trading_date = p_trading_date and v.val is null;

  return query
    select 'cashier', 'banking_slip', 'error', 'Banking amount is greater than 0 but no slip number is entered'
    from cashier_day_entries c
    where c.trading_date = p_trading_date and coalesce(c.bank_centenary, 0) > 0 and (c.banking_slip_no is null or btrim(c.banking_slip_no) = '');

  return query
    select 'cashier', 'safe_count_missing', 'error', format('%s safe count not recorded', want_shift)
    from unnest(array['day', 'night']) as want_shift
    where not exists (select 1 from safe_counts sc where sc.trading_date = p_trading_date and sc.shift = want_shift)
      and not (want_shift = 'night' and exists (select 1 from cashier_day_entries c where c.trading_date = p_trading_date and c.no_night_shift));

  return query
    select 'cashier', 'repeated_banking_figure', 'warning', format('Banked %s — same figure as the previous day', c.bank_centenary)
    from cashier_day_entries c
    join cashier_day_entries prev on prev.trading_date = p_trading_date - 1
    where c.trading_date = p_trading_date and c.bank_centenary is not null and c.bank_centenary = prev.bank_centenary and c.bank_centenary > 0;

  -- A Wendi transaction ID that also appears on an earlier day within
  -- the last 30 days: "fake and repeated mobile-money IDs have already
  -- happened at this station" (spec 2.7) -- a real ID is never reused.
  return query
    select 'cashier', 'duplicate_wendi_txn', 'warning',
      format('Transaction ID %s also appears on %s', t.txn_id, to_char(prior.trading_date, 'DD Mon YYYY'))
    from draft_wendi_transaction_ids t
    join draft_wendi_transaction_ids prior
      on prior.txn_id = t.txn_id and prior.trading_date <> t.trading_date
      and prior.trading_date >= t.trading_date - 30 and prior.trading_date < t.trading_date
    where t.trading_date = p_trading_date;

  select pms_price, ago_price, vp_price into prices
    from price_sets where effective_from <= p_trading_date order by effective_from desc limit 1;
  return query
    select 'cashier', 'cash_over_short', 'warning',
      format('Expected %s vs counted %s — off by %s', round(expected), counted, round(counted - expected))
    from (
      select
        (coalesce(sold.pms, 0) * coalesce(prices.pms_price, 0) + coalesce(sold.ago, 0) * coalesce(prices.ago_price, 0) + coalesce(sold.vp, 0) * coalesce(prices.vp_price, 0)
          + coalesce(m.shop_sales, 0) + coalesce(m.lpg_sales, 0) + coalesce(m.lubes_sales, 0) + coalesce(m.filters_sales, 0)
          + coalesce((select sum(amount) from draft_other_income oi where oi.trading_date = p_trading_date), 0)
          - (coalesce(c.pay_shell_card, 0) + coalesce(c.pay_visa, 0) + coalesce(c.pay_airtel, 0) + coalesce(c.pay_momo_mtn, 0) + coalesce(c.pay_absa, 0) + coalesce(c.pay_wendi, 0)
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
