-- NASUUTI_PROMPT_v2_ControlsAndDashboard.md Phase 5, sections 5.5
-- (cash and banking) and 5.6 (debtors and credit).
--
-- fn_cash_days() deliberately does NOT recompute cash_expected/
-- cash_counted/cash_over_short/banked/total_sales itself -- it calls
-- fn_dashboard_days(), already the one place that math lives (ground
-- rule 4), and only joins in the per-channel breakdown and the
-- banking slip number that fn_dashboard_days() doesn't carry.
--
-- fn_debtors() respects the same approved/provisional toggle as the
-- rest of the dashboard: a credit draw a manager has recorded but the
-- director hasn't yet approved is still real exposure the director is
-- carrying, so leaving it out of "debtors" until approval would hide
-- the newest, freshest debt. Opening/closing balances are credit-only
-- (type = 'credit' in credit_prepaid_draws) minus recoveries --
-- prepaid draws/deposits are a customer's OWN money moving the other
-- way and aren't part of what the station is owed.
--
-- The oldest-unpaid-draw FIFO (a customer's recoveries pay off their
-- OLDEST draws first) is the same pattern Phase 2's Wendi settlement
-- balance already uses for the same reason: "any recovery exists" is
-- not "the oldest debt is paid".
--
-- Rollback: drop the four new functions and their composite types.
-- Nothing stored is touched either way.

create type cash_day_row as (
  trading_date date, provisional boolean,
  cash_expected numeric, cash_counted numeric, cash_over_short numeric, banked numeric, total_sales numeric,
  pay_shell_card numeric, pay_visa numeric, pay_airtel numeric, pay_momo_mtn numeric, pay_absa numeric, pay_wendi numeric,
  pay_credit numeric, banking_slip_no text
);

create function fn_cash_days(p_from date, p_to date, p_include_provisional boolean default false)
returns setof cash_day_row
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
    d.trading_date, d.provisional, d.cash_expected, d.cash_counted, d.cash_over_short, d.banked, d.total_sales,
    coalesce(de.pay_shell_card, ce.pay_shell_card), coalesce(de.pay_visa, ce.pay_visa),
    coalesce(de.pay_airtel, ce.pay_airtel), coalesce(de.pay_momo_mtn, ce.pay_momo_mtn),
    coalesce(de.pay_absa, ce.pay_absa), coalesce(de.pay_wendi, ce.pay_wendi),
    coalesce(de.pay_credit, cr.credit_total, 0),
    coalesce(de.banking_slip_no, ce.banking_slip_no)
  from fn_dashboard_days(p_from, p_to, p_include_provisional) d
  left join daily_entries de on de.trading_date = d.trading_date and not d.provisional
  left join cashier_day_entries ce on ce.trading_date = d.trading_date and d.provisional
  left join lateral (
    select coalesce(sum(amount), 0) as credit_total from draft_credit_prepaid_draws
    where trading_date = d.trading_date and type = 'credit'
  ) cr on d.provisional;
end;
$$;

create type wendi_summary_row as (
  unsettled_balance numeric, oldest_unsettled_date date, days_unsettled integer, is_overdue boolean, fees_in_range numeric
);

create function fn_wendi_summary(p_from date, p_to date)
returns wendi_summary_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  r wendi_summary_row;
  st settings;
begin
  if not is_admin() then
    return null;
  end if;
  select * into st from settings where id = 1;
  select unsettled_balance, oldest_unsettled_date into r.unsettled_balance, r.oldest_unsettled_date from v_wendi_balance;
  if r.oldest_unsettled_date is not null then
    r.days_unsettled := current_date - r.oldest_unsettled_date;
    r.is_overdue := r.days_unsettled > st.wendi_settlement_days;
  end if;
  select coalesce(sum(fee), 0) into r.fees_in_range from wendi_settlements where settlement_date between p_from and p_to;
  return r;
end;
$$;

create type debtor_row as (
  customer_id bigint, customer_name text,
  opening_balance numeric, draws numeric, recoveries numeric, closing_balance numeric,
  credit_limit numeric, pct_of_limit numeric,
  oldest_unpaid_draw_date date, days_outstanding integer, is_over_limit boolean
);

create function fn_debtors(p_from date, p_to date, p_include_provisional boolean default false)
returns setof debtor_row
language sql
stable
security definer
set search_path = public
as $$
  with all_draws as (
    select customer_id, trading_date, amount, id from credit_prepaid_draws where type = 'credit'
    union all
    select dd.customer_id, dd.trading_date, dd.amount, dd.id
    from draft_credit_prepaid_draws dd
    join day_records dr on dr.trading_date = dd.trading_date
    where dd.type = 'credit' and dr.status = 'CASHIER_SUBMITTED' and p_include_provisional
  ),
  all_recoveries as (
    select customer_id, trading_date, amount from recoveries
    union all
    select dr2.customer_id, dr2.trading_date, dr2.amount
    from draft_recoveries dr2
    join day_records drr on drr.trading_date = dr2.trading_date
    where drr.status = 'CASHIER_SUBMITTED' and p_include_provisional
  ),
  cum_draws as (
    select customer_id, trading_date, amount,
      sum(amount) over (partition by customer_id order by trading_date, id) as cum_amount
    from all_draws
  ),
  recov_total as (
    select customer_id, sum(amount) as total_recovered from all_recoveries group by customer_id
  ),
  oldest_unpaid as (
    select cd.customer_id, min(cd.trading_date) as oldest_unpaid_draw_date
    from cum_draws cd
    left join recov_total rt on rt.customer_id = cd.customer_id
    where cd.cum_amount > coalesce(rt.total_recovered, 0)
    group by cd.customer_id
  ),
  balances as (
    select c.id,
      coalesce((select sum(amount) from all_draws where customer_id = c.id and trading_date <= p_to), 0)
        - coalesce((select sum(amount) from all_recoveries where customer_id = c.id and trading_date <= p_to), 0) as closing_balance
    from customers c
  )
  select
    c.id, c.name,
    coalesce((select sum(amount) from all_draws where customer_id = c.id and trading_date < p_from), 0)
      - coalesce((select sum(amount) from all_recoveries where customer_id = c.id and trading_date < p_from), 0),
    coalesce((select sum(amount) from all_draws where customer_id = c.id and trading_date between p_from and p_to), 0),
    coalesce((select sum(amount) from all_recoveries where customer_id = c.id and trading_date between p_from and p_to), 0),
    b.closing_balance,
    c.credit_limit,
    case when c.credit_limit > 0 then b.closing_balance / c.credit_limit * 100 end,
    ou.oldest_unpaid_draw_date,
    case when ou.oldest_unpaid_draw_date is not null then (current_date - ou.oldest_unpaid_draw_date) end,
    coalesce(c.credit_limit > 0 and b.closing_balance > c.credit_limit, false)
  from customers c
  join balances b on b.id = c.id
  left join oldest_unpaid ou on ou.customer_id = c.id
  where c.is_active and exists (select 1 from all_draws where customer_id = c.id) and is_admin()
  order by b.closing_balance desc;
$$;

create type kayunga_billing_row as (
  billing_week_start date, billing_week_end date, draws_this_week numeric, last_friday date, last_friday_paid boolean
);

create function fn_kayunga_billing()
returns kayunga_billing_row
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  r kayunga_billing_row;
  cust_id bigint;
  days_since_sat integer;
  total_recovered numeric;
begin
  if not is_admin() then
    return null;
  end if;

  select id into cust_id from customers where name = 'Kayunga Foods Ltd' limit 1;
  if cust_id is null then
    return null;
  end if;

  days_since_sat := (extract(dow from current_date)::integer + 1) % 7;
  r.billing_week_start := current_date - days_since_sat;
  r.billing_week_end := r.billing_week_start + 6;
  r.last_friday := r.billing_week_start - 1;

  select coalesce(sum(amount), 0) into r.draws_this_week
  from credit_prepaid_draws
  where customer_id = cust_id and type = 'credit' and trading_date between r.billing_week_start and r.billing_week_end;

  select coalesce(sum(amount), 0) into total_recovered from recoveries where customer_id = cust_id;

  r.last_friday_paid := not exists (
    select 1 from (
      select trading_date, sum(amount) over (order by trading_date, id) as cum_amount
      from credit_prepaid_draws
      where customer_id = cust_id and type = 'credit' and trading_date <= r.last_friday
    ) cd
    where cd.cum_amount > total_recovered
  );

  return r;
end;
$$;
