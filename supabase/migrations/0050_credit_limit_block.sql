-- Closes a gap flagged but never closed back in 0041: spec 2.3's
-- credit-limit warning ("A draw takes a customer over their credit
-- limit. This BLOCKS unless a director has given an override for that
-- customer and day; the override is logged.") needed customers.
-- credit_limit, added in 0042 for the dashboard's debtors table but
-- never wired into fn_day_flags() itself — acceptance check 8 caught
-- it still missing.
--
-- The check fires only when the customer has an ACTUAL draw recorded
-- today, not merely pre-existing over-limit debt sitting untouched —
-- "a draw takes them over the limit" is about the act of drawing.
-- Balance is the same running total fn_debtors() already computes
-- (prior APPROVED history + today's draft activity), evaluated as of
-- this trading_date, so a manager mid-entry sees the same number the
-- dashboard's debtors table would show once this day is approved.
--
-- Everything else in this CREATE OR REPLACE is 0042's fn_day_flags()
-- copied verbatim (re-read from the file, not reconstructed from
-- memory, after an earlier draft of this migration got the untouched
-- cash_over_short/duplicate_wendi_txn blocks subtly wrong) — only the
-- one new return query block is added, right after blank_cash_drop.
--
-- Rollback: CREATE OR REPLACE fn_day_flags() back to 0042's version
-- (drop the new return query block) and drop credit_limit_overrides.

create table credit_limit_overrides (
  id bigserial primary key,
  customer_id bigint not null references customers(id),
  trading_date date not null references day_records(trading_date) on delete cascade,
  reason text not null check (btrim(reason) <> ''),
  granted_by uuid references profiles(id),
  granted_at timestamptz not null default now(),
  unique (customer_id, trading_date)
);

alter table credit_limit_overrides enable row level security;
alter table credit_limit_overrides force row level security;

create policy credit_limit_overrides_admin on credit_limit_overrides
  for all using (is_admin()) with check (is_admin());

create trigger credit_limit_overrides_audit
  after insert or update or delete on credit_limit_overrides
  for each row execute function audit_row();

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

  -- New: credit limit (spec 2.3).
  return query
    select 'manager', 'credit_limit', 'error',
      format('%s: today''s draw(s) would bring their balance to %s, over their %s limit — a director must override this day to allow it',
        c.name, bal.closing_balance, c.credit_limit)
    from customers c
    cross join lateral (
      select
        coalesce((select sum(amount) from credit_prepaid_draws where customer_id = c.id and type = 'credit' and trading_date < p_trading_date), 0)
        + coalesce((select sum(amount) from draft_credit_prepaid_draws where customer_id = c.id and type = 'credit' and trading_date = p_trading_date), 0)
        - coalesce((select sum(amount) from recoveries where customer_id = c.id and trading_date <= p_trading_date), 0)
        - coalesce((select sum(amount) from draft_recoveries where customer_id = c.id and trading_date = p_trading_date), 0)
        as closing_balance
    ) bal
    where c.credit_limit is not null and c.credit_limit > 0
      and bal.closing_balance > c.credit_limit
      and exists (select 1 from draft_credit_prepaid_draws d where d.customer_id = c.id and d.trading_date = p_trading_date and d.type = 'credit')
      and not exists (select 1 from credit_limit_overrides o where o.customer_id = c.id and o.trading_date = p_trading_date);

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
