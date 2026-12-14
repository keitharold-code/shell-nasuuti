// Phase 5 — Director dashboard. First slice: the approved/provisional
// data basis and date range (shared by every section below), 5.1
// (header), 5.2 (performance MTD) and 5.3 (projections). Every number
// here comes from fn_dashboard_days()/fn_dashboard_header() — see
// lib/dashboard.js's header note on why that's the one calculation
// module this screen reads, same as the GP report.

import { PRODUCTS, nonFuelMarginFor } from "../lib/calc.js";
import { num, has, ugx, lit, dmy, iso, addDays } from "../lib/format.js";
import {
  fetchDashboardHeader, fetchDashboardDays,
  fetchStockStatus, fetchOrderTodaySuggestion, fetchProjectedStockSeries,
  fetchCashDays, fetchWendiSummary, fetchDebtors, fetchKayungaBilling,
  fetchStockVarianceSummary, fetchDeliveryShortfallClaims, fetchTopLossDays,
  fetchDataHealthDays, fetchTimelinessSummary, fetchRecallsAndReturns,
} from "../lib/dashboard.js";
import { fetchRecordsSettings } from "../lib/records.js";
import { getState } from "../lib/store.js";
import { fetchCorrectionsStatus, setCorrectionResolved } from "../lib/corrections.js";
import { goToRecordsDay } from "../lib/nav.js";
import { toast } from "../lib/toast.js";

const PRODUCT_LABEL = Object.fromEntries(PRODUCTS.map((p) => [p.k, p.label]));
const STATUS_LABEL = {
  OPEN: "Open", MANAGER_SUBMITTED: "With cashier", CASHIER_SUBMITTED: "Awaiting approval",
  APPROVED: "Approved", RETURNED: "Returned to manager", RETURNED_TO_CASHIER: "Returned to cashier",
};

let header = null;
let rows = [];
let settings = null;
let includeProvisional = false;
let stockStatus = [];
let orderSuggestion = [];
let stockSeries = [];
let cashDays = [];
let wendiSummary = null;
let unbankedToDate = 0;
let debtors = [];
let kayungaBilling = null;
let stockVariance = [];
let deliveryShortfalls = [];
let topLossDays = [];
let healthDays = [];
let timeliness = null;
let recallsReturns = [];
let nonFuel = [];
let corrections = [];
let showResolvedCorrections = false;

function $(root, id) {
  return root.querySelector("#" + id);
}

function daysInMonth(dateStr) {
  const [y, m] = dateStr.split("-").map(Number);
  return new Date(y, m, 0).getDate();
}

function dayOfMonth(dateStr) {
  return Number(dateStr.split("-")[2]);
}

function monthStart(dateStr) {
  return dateStr.slice(0, 8) + "01";
}

function sum(list, pick) {
  return list.reduce((s, r) => s + num(pick(r)), 0);
}

function pct(part, whole) {
  return whole ? (part / whole) * 100 : 0;
}

function fmtPct(p) {
  return (p >= 0 ? "+" : "") + p.toFixed(1) + "%";
}

function correctionsHtml() {
  const unresolved = corrections.filter((c) => !c.resolved);
  const resolved = corrections.filter((c) => c.resolved);
  const shown = showResolvedCorrections ? corrections : unresolved;

  const itemHtml = (c) => {
    const dateLinks = c.dates.map((d) => `<button class="linklike" data-goto="${d}">${dmy(d)}</button>`).join(", ");
    const touchedHint = c.resolved
      ? ""
      : `<span class="hint">${c.dataTouched ? "Every date here has been re-approved since — but that can happen for an unrelated fix. Confirm before marking this resolved." : "Data not yet corrected on at least one date."}</span>`;
    const noteHtml = c.resolved && c.note ? `<span class="hint">${c.note}</span>` : "";
    const actionBtn = c.resolved
      ? `<button class="linklike" data-unresolve="${c.id}">Reopen — still needs correction</button>`
      : `<button class="linklike" data-resolve="${c.id}">Mark resolved…</button>`;
    return `
      <div class="kpi" style="border-left:3px solid ${c.resolved ? "var(--go)" : "var(--signal)"}">
        <span>${c.resolved ? "Resolved" : "Needs correction"}</span>
        <b class="num" style="font-size:16px">${c.title}</b>
        <span>${c.detail}</span>
        <span>${dateLinks}</span>
        ${touchedHint}
        ${noteHtml}
        ${actionBtn}
      </div>
    `;
  };

  return `
    <h2>Corrections needed <small>${unresolved.length} open, ${resolved.length} resolved</small></h2>
    <p class="hint" style="margin-top:0">From the Nov/Dec 2026 audits. Nothing here is auto-fixed — a director corrects the day itself (Reopen → edit → re-approve), then marks the item resolved below. Resolution is tracked per item, not inferred from the date — two unrelated issues can share a date, so fixing one never marks another "done" on its own.</p>
    <label style="display:flex;align-items:center;gap:8px;font-size:13px;color:var(--muted);margin-bottom:10px">
      <input type="checkbox" id="showResolvedCorrections" style="width:auto" ${showResolvedCorrections ? "checked" : ""}>
      Show resolved items too
    </label>
    <div class="kpis">${shown.map(itemHtml).join("") || '<div class="kpi"><span>All clear — nothing open.</span></div>'}</div>
  `;
}

function headerHtml() {
  if (!header) return "";
  const yLitres = PRODUCTS.map(({ k, label }) => {
    const y = num(header["yesterday_litres_" + k.toLowerCase()]);
    const a = num(header["avg30_litres_" + k.toLowerCase()]);
    const diff = a ? pct(y - a, a) : 0;
    return `<div class="kpi"><span>${label} yesterday</span><b class="num">${lit(y)} L</b><span>30-day avg ${lit(a)} L (${fmtPct(diff)})</span></div>`;
  }).join("");
  const prices = PRODUCTS.map(({ k, label }) => {
    const price = num(header[k.toLowerCase() + "_price"]);
    const margin = num(header[k.toLowerCase() + "_margin"]);
    return `<div class="kpi"><span>${label} price / margin today</span><b class="num">${ugx(price)}</b><span>margin ${ugx(margin)}/L</span></div>`;
  }).join("");
  return `
    <div class="kpis">
      <div class="kpi hero"><span>Latest trading day</span><b class="num">${header.latest_trading_date ? dmy(header.latest_trading_date) : "—"}</b><span>${STATUS_LABEL[header.latest_status] || header.latest_status || "No data"}</span></div>
      ${yLitres}
      ${prices}
      <div class="kpi"><span>Awaiting approval</span><b class="num">${header.days_awaiting_approval ?? 0}</b></div>
      <div class="kpi"><span>Returned</span><b class="num">${header.days_returned ?? 0}</b></div>
      <div class="kpi"><span>No entry yet (30d)</span><b class="num">${header.days_no_entry ?? 0}</b></div>
      <div class="kpi"><span>Open exceptions</span><b class="num">${header.open_exceptions ?? 0}</b></div>
    </div>
  `;
}

function performanceHtml(from, to) {
  const litresByProduct = {};
  PRODUCTS.forEach(({ k }) => { litresByProduct[k] = sum(rows, (r) => r["litres_" + k.toLowerCase()]); });
  const litresTotal = sum(rows, (r) => r.litres_total);

  const dim = daysInMonth(to);
  const dom = dayOfMonth(to);
  const vivoTarget = num(settings?.vivo_target_litres_month ?? 155000) * (dom / dim);
  const internalTarget = num(settings?.internal_target_litres_month ?? 200000) * (dom / dim);

  const forecourt = sum(rows, (r) => r.forecourt_sales);
  const shop = sum(rows, (r) => r.shop_sales);
  const lpgSales = sum(rows, (r) => r.lpg_sales);
  const lubes = sum(rows, (r) => r.lubes_sales);
  const filters = sum(rows, (r) => r.filters_sales);

  const fuelGp = sum(rows, (r) => r.fuel_gp);
  const nfGp = sum(rows, (r) => r.nf_gp);
  const totalGp = sum(rows, (r) => r.total_gp);
  const netProfit = sum(rows, (r) => r.net_profit);

  const gpPerLitre = PRODUCTS.map(({ k, label }) => {
    const gp = sum(rows, (r) => r["fuel_gp_" + k.toLowerCase()]);
    const l = litresByProduct[k];
    return `<div class="kpi"><span>${label} GP/L</span><b class="num">${ugx(l ? gp / l : 0)}</b></div>`;
  }).join("");

  const targetRow = (label, target) => {
    const variance = litresTotal - target;
    return `<tr><td>${label}</td><td>${lit(target)} L</td><td>${lit(variance)} L</td><td>${fmtPct(pct(variance, target))}</td></tr>`;
  };

  return `
    <h2>Performance <small>${dmy(from)} – ${dmy(to)}</small></h2>
    <div class="kpis">
      ${PRODUCTS.map(({ k, label }) => `<div class="kpi"><span>${label} litres</span><b class="num">${lit(litresByProduct[k])} L</b></div>`).join("")}
      <div class="kpi hero"><span>Total litres</span><b class="num">${lit(litresTotal)} L</b></div>
    </div>
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Target</th><th>Pro-rated to date</th><th>Variance</th><th>%</th></tr></thead><tbody>
        ${targetRow("Vivo (155,000/mo)", vivoTarget)}
        ${targetRow("Internal (200,000/mo)", internalTarget)}
      </tbody></table>
    </div>
    <h2 style="font-size:17px">Litres per day per product</h2>
    ${litresChartHtml(rows)}
    <div class="kpis" style="margin-top:14px">
      <div class="kpi"><span>Forecourt revenue</span><b class="num">${ugx(forecourt)}</b></div>
      <div class="kpi"><span>Shop</span><b class="num">${ugx(shop)}</b></div>
      <div class="kpi"><span>LPG</span><b class="num">${ugx(lpgSales)}</b></div>
      <div class="kpi"><span>Lubes</span><b class="num">${ugx(lubes)}</b></div>
      <div class="kpi"><span>Filters</span><b class="num">${ugx(filters)}</b></div>
    </div>
    <div class="kpis">
      <div class="kpi"><span>Fuel GP</span><b class="num">${ugx(fuelGp)}</b></div>
      <div class="kpi"><span>Non-fuel GP</span><b class="num">${ugx(nfGp)}</b></div>
      <div class="kpi hero"><span>Total GP</span><b class="num">${ugx(totalGp)}</b></div>
      <div class="kpi hero"><span>Net profit</span><b class="num">${ugx(netProfit)}</b></div>
      ${gpPerLitre}
    </div>
    <h2 style="font-size:17px">GP per day</h2>
    ${gpChartHtml(rows)}
  `;
}

function projectionsHtml(to) {
  const dim = daysInMonth(to);
  const dom = dayOfMonth(to);
  const remaining = Math.max(dim - dom, 0);

  const litresTotal = sum(rows, (r) => r.litres_total);
  const totalGp = sum(rows, (r) => r.total_gp);
  const netProfit = sum(rows, (r) => r.net_profit);

  const runRate = (mtd) => (dom ? (mtd / dom) * dim : 0);

  const sorted = [...rows].sort((a, b) => (a.trading_date < b.trading_date ? -1 : 1));
  const last7 = sorted.slice(-7);
  const avgDaily = (pick) => (last7.length ? sum(last7, pick) / last7.length : 0);
  const trend = (mtd, pick) => mtd + avgDaily(pick) * remaining;

  const litresRunRate = runRate(litresTotal);
  const litresTrend = trend(litresTotal, (r) => r.litres_total);
  const gpRunRate = runRate(totalGp);
  const gpTrend = trend(totalGp, (r) => r.total_gp);
  const npRunRate = runRate(netProfit);
  const npTrend = trend(netProfit, (r) => r.net_profit);

  const vivoTarget = num(settings?.vivo_target_litres_month ?? 155000);
  const internalTarget = num(settings?.internal_target_litres_month ?? 200000);

  const neededPerDay = (target) => (remaining ? Math.max(target - litresTotal, 0) / remaining : 0);

  return `
    <h2>Month-end projections</h2>
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th></th><th>Run-rate</th><th>Recent trend (7d)</th></tr></thead><tbody>
        <tr><td>Litres</td><td>${lit(litresRunRate)} L</td><td>${lit(litresTrend)} L</td></tr>
        <tr><td>Total GP</td><td>${ugx(gpRunRate)}</td><td>${ugx(gpTrend)}</td></tr>
        <tr><td>Net profit</td><td>${ugx(npRunRate)}</td><td>${ugx(npTrend)}</td></tr>
      </tbody></table>
    </div>
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Target</th><th>Run-rate gap</th><th>Trend gap</th><th>L/day needed, rest of month</th></tr></thead><tbody>
        <tr><td>Vivo 155,000</td><td>${lit(litresRunRate - vivoTarget)} L</td><td>${lit(litresTrend - vivoTarget)} L</td><td>${lit(neededPerDay(vivoTarget))} L</td></tr>
        <tr><td>Internal 200,000</td><td>${lit(litresRunRate - internalTarget)} L</td><td>${lit(litresTrend - internalTarget)} L</td><td>${lit(neededPerDay(internalTarget))} L</td></tr>
      </tbody></table>
    </div>
    <p class="hint" style="margin-top:0">Run-rate is this range's daily average × days in the month. Recent trend uses the last ${last7.length} day(s)' average for the days still remaining (${remaining}), added to what's already in for this range.</p>
  `;
}

function stockStatusHtml() {
  return stockStatus.map((s) => {
    const label = s.product;
    const cover = s.days_cover != null ? Number(s.days_cover).toFixed(1) + " d" : "—";
    const stockLine = s.current_stock != null
      ? `${lit(s.current_stock)} L${s.stock_is_provisional ? " (provisional, " + dmy(s.stock_date) + ")" : ""}`
      : "No dip reading yet";
    return `
      <div class="kpi" style="border-left:3px solid ${PRODUCT_COLOR[label] || "var(--line)"}">
        <span>${PRODUCT_LABEL[label] || label} — ${stockLine}</span>
        <b class="num">${s.status_label || "—"}</b>
        <span>Cover ${cover} · Ordered not delivered ${lit(s.ordered_not_delivered || 0)} L · Safe order by ${s.latest_safe_order_date ? dmy(s.latest_safe_order_date) : "—"}</span>
      </div>
    `;
  }).join("");
}

function orderSuggestionHtml() {
  if (!orderSuggestion.length) {
    return `<div class="kpi hero"><span>Order today</span><b class="num">Nothing needed today</b></div>`;
  }
  const notToday = !orderSuggestion[0].is_order_day_today;
  const banner = notToday
    ? `<p class="hint" style="margin-top:0">No ordering today — next order day ${dmy(orderSuggestion[0].for_date)}. Suggestion below is for that date.</p>`
    : "";
  const cards = orderSuggestion.map((s) => `
    <div class="kpi hero">
      <span>${s.is_second_load ? "Second load — needs cash check" : "Order today"}</span>
      <b class="num">${PRODUCT_LABEL[s.product] || s.product} ${lit(s.suggested_litres)} L</b>
      <span>${s.reason}</span>
    </div>
  `).join("");
  return banner + `<div class="kpis">${cards}</div>`;
}

function projectedSeriesHtml() {
  const dates = [...new Set(stockSeries.map((p) => p.day_date))].sort();
  if (!dates.length) return '<p class="hint">No projection available — a product needs both a dip reading and a 30-day sales average.</p>';
  let h = "<thead><tr><th>Date</th>" + PRODUCTS.map((p) => `<th>${p.label}</th>`).join("") + "</tr></thead><tbody>";
  dates.forEach((d) => {
    h += `<tr style="cursor:default"><td>${dmy(d)}</td>`;
    PRODUCTS.forEach(({ k }) => {
      const pt = stockSeries.find((p) => p.day_date === d && p.product === k);
      if (!pt) { h += "<td>—</td>"; return; }
      const pct = Math.max(0, Math.min(100, num(pt.pct_of_capacity)));
      const low = num(pt.projected_stock) <= 0;
      h += `<td><div style="position:relative;background:var(--field);border-radius:4px;height:18px;min-width:120px">
        <div style="position:absolute;inset:0;width:${pct}%;background:${low ? "var(--signal)" : "var(--canopy)"};border-radius:4px"></div>
        <span style="position:relative;font-size:12px;padding:0 6px;line-height:18px">${lit(pt.projected_stock)} L (${pct.toFixed(0)}%)</span>
      </div></td>`;
    });
    h += "</tr>";
  });
  return h + "</tbody>";
}

function cashBankingHtml(from, to) {
  const expectedMtd = sum(cashDays, (r) => r.cash_expected);
  const countedMtd = sum(cashDays, (r) => r.cash_counted);
  const overShortMtd = sum(cashDays, (r) => r.cash_over_short);

  const sorted = [...cashDays].sort((a, b) => (a.trading_date < b.trading_date ? -1 : 1));
  let cum = 0;
  let prevBanked = null;
  const dailyRows = sorted.map((r) => {
    cum += num(r.cash_over_short);
    const cardsAndMobile = num(r.pay_shell_card) + num(r.pay_visa) + num(r.pay_airtel) + num(r.pay_momo_mtn) + num(r.pay_absa) + num(r.pay_wendi);
    const expectedBankable = num(r.total_sales) - cardsAndMobile - num(r.pay_credit);
    const pctBanked = expectedBankable > 0 ? (num(r.banked) / expectedBankable) * 100 : null;
    const flags = [];
    if (num(r.banked) === 0) flags.push("No banking");
    else if (pctBanked != null && pctBanked < 90) flags.push("Banked < 90%");
    if (prevBanked != null && num(r.banked) > 0 && num(r.banked) === prevBanked) flags.push("Repeated amount");
    prevBanked = num(r.banked);
    return `<tr style="cursor:default${flags.length ? ";background:#fff3e0" : ""}">
      <td>${dmy(r.trading_date)}${r.provisional ? " (prov.)" : ""}</td>
      <td>${ugx(r.cash_expected)}</td><td>${ugx(r.cash_counted)}</td>
      <td>${ugx(r.cash_over_short)}</td><td>${ugx(cum)}</td>
      <td>${ugx(r.banked)}</td><td>${pctBanked != null ? pctBanked.toFixed(0) + "%" : "—"}</td>
      <td>${flags.join(", ") || ""}</td>
    </tr>`;
  }).join("");

  const channels = [
    ["Shell Card", sum(cashDays, (r) => r.pay_shell_card)],
    ["Visa", sum(cashDays, (r) => r.pay_visa)],
    ["Airtel", sum(cashDays, (r) => r.pay_airtel)],
    ["MTN MoMo", sum(cashDays, (r) => r.pay_momo_mtn)],
    ["Absa", sum(cashDays, (r) => r.pay_absa)],
    ["Wendi", sum(cashDays, (r) => r.pay_wendi)],
    ["Credit", sum(cashDays, (r) => r.pay_credit)],
    ["Cash (counted)", countedMtd],
  ];
  const mixTotal = channels.reduce((s, [, v]) => s + v, 0);
  const mixRows = channels.map(([label, v]) => `<tr style="cursor:default"><td>${label}</td><td>${ugx(v)}</td><td>${pct(v, mixTotal).toFixed(1)}%</td></tr>`).join("");

  const w = wendiSummary || {};
  const wendiOverdue = w.is_overdue ? ` — overdue (>${settings?.wendi_settlement_days ?? 2}d)` : "";

  return `
    <h2>Cash &amp; banking <small>${dmy(from)} – ${dmy(to)}</small></h2>
    <div class="kpis">
      <div class="kpi"><span>Expected cash MTD</span><b class="num">${ugx(expectedMtd)}</b></div>
      <div class="kpi"><span>Counted cash MTD</span><b class="num">${ugx(countedMtd)}</b></div>
      <div class="kpi hero"><span>Cumulative over/short</span><b class="num">${ugx(overShortMtd)}</b></div>
      <div class="kpi"><span>Unbanked to date</span><b class="num">${ugx(unbankedToDate)}</b></div>
      <div class="kpi"><span>Wendi unsettled</span><b class="num">${ugx(w.unsettled_balance || 0)}</b><span>${w.oldest_unsettled_date ? "since " + dmy(w.oldest_unsettled_date) + wendiOverdue : "—"}</span></div>
      <div class="kpi"><span>Wendi fees MTD</span><b class="num">${ugx(w.fees_in_range || 0)}</b></div>
    </div>
    <h2 style="font-size:17px">Cash over/short per day</h2>
    ${cashOverShortChartHtml(cashDays)}
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Date</th><th>Expected</th><th>Counted</th><th>Over/short</th><th>Cumulative</th><th>Banked</th><th>% banked</th><th>Flags</th></tr></thead>
      <tbody>${dailyRows || '<tr><td colspan="8" class="empty">No days in range.</td></tr>'}</tbody></table>
    </div>
    <h2 style="font-size:17px">Payment mix MTD</h2>
    <div class="tscroll">
      <table><thead><tr><th>Channel</th><th>Amount</th><th>%</th></tr></thead><tbody>${mixRows}</tbody></table>
    </div>
  `;
}

function debtorsHtml(toDate) {
  const totalDebt = sum(debtors, (r) => r.closing_balance);
  const mtdSales = sum(rows, (r) => r.total_sales);
  const rowsHtml = debtors.map((d) => `
    <tr style="cursor:default${d.is_over_limit ? ";background:#ffe5e5" : ""}">
      <td>${d.customer_name}${d.is_over_limit ? ' <b style="color:var(--signal)">Over limit</b>' : ""}</td>
      <td>${ugx(d.opening_balance)}</td><td>${ugx(d.draws)}</td><td>${ugx(d.recoveries)}</td>
      <td>${ugx(d.closing_balance)}</td><td>${d.credit_limit != null ? ugx(d.credit_limit) : "—"}</td>
      <td>${d.pct_of_limit != null ? Number(d.pct_of_limit).toFixed(0) + "%" : "—"}</td>
      <td>${d.oldest_unpaid_draw_date ? dmy(d.oldest_unpaid_draw_date) : "—"}</td>
      <td>${d.days_outstanding ?? "—"}</td>
    </tr>
  `).join("");

  const k = kayungaBilling;
  const kayungaBlock = k ? `
    <div class="kpis">
      <div class="kpi"><span>Kayunga billing week</span><b class="num">${dmy(k.billing_week_start)} – ${dmy(k.billing_week_end)}</b></div>
      <div class="kpi"><span>Draws this week / due Friday</span><b class="num">${ugx(k.draws_this_week)}</b></div>
      <div class="kpi"><span>Last Friday (${dmy(k.last_friday)}) paid?</span><b class="num">${k.last_friday_paid ? "Yes" : "No"}</b></div>
    </div>
  ` : "";

  return `
    <h2>Debtors &amp; credit <small>as of ${dmy(toDate)}</small></h2>
    ${kayungaBlock}
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Customer</th><th>Opening</th><th>Draws</th><th>Recoveries</th><th>Closing</th><th>Limit</th><th>% of limit</th><th>Oldest unpaid</th><th>Days out</th></tr></thead>
      <tbody>${rowsHtml || '<tr><td colspan="9" class="empty">No debtors.</td></tr>'}</tbody></table>
    </div>
    <div class="kpis">
      <div class="kpi hero"><span>Total debtors</span><b class="num">${ugx(totalDebt)}</b></div>
      <div class="kpi"><span>As % of MTD sales</span><b class="num">${pct(totalDebt, mtdSales).toFixed(1)}%</b></div>
    </div>
  `;
}

function stockVarianceHtml(from, to) {
  const summaryRows = PRODUCTS.map(({ k, label }) => {
    const s = stockVariance.find((v) => v.product === k) || {};
    return `<tr style="cursor:default">
      <td>${label}</td>
      <td>${lit(s.delivery_days_variance_l || 0)} L (${ugx(s.delivery_days_variance_cost || 0)})</td>
      <td>${lit(s.non_delivery_days_variance_l || 0)} L (${ugx(s.non_delivery_days_variance_cost || 0)})</td>
      <td>${s.cum_since_delivery_l != null ? lit(s.cum_since_delivery_l) + " L (" + Number(s.cum_since_delivery_pct || 0).toFixed(1) + "%)" : "—"}</td>
      <td>${s.cum_since_date ? dmy(s.cum_since_date) + ", " + (s.cum_days ?? 0) + "d" : "—"}</td>
    </tr>`;
  }).join("");

  const claimsTotal = sum(deliveryShortfalls, (c) => c.shortfall_at_cost);
  const claimsRows = deliveryShortfalls.map((c) => `
    <tr style="cursor:default">
      <td>${dmy(c.trading_date)}</td><td>${PRODUCT_LABEL[c.product] || c.product}</td><td>${c.truck_reg || ""}</td>
      <td>${lit(c.invoiced_litres)} L</td><td>${lit(c.shortfall_litres)} L (${Number(c.shortfall_pct).toFixed(1)}%)</td>
      <td>${ugx(c.shortfall_at_cost)}</td>
    </tr>
  `).join("");

  const topRows = topLossDays.map((d) => `<tr style="cursor:default"><td>${dmy(d.trading_date)}</td><td>${ugx(d.loss_at_cost)}</td></tr>`).join("");

  return `
    <h2>Stock variance &amp; leakage <small>${dmy(from)} – ${dmy(to)}, approved days only</small></h2>
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Product</th><th>Delivery-day variance</th><th>Non-delivery-day variance</th><th>Cumulative since last delivery</th><th>Since / days</th></tr></thead>
      <tbody>${summaryRows}</tbody></table>
    </div>
    <h2 style="font-size:17px">Delivery shortfall claims <small>&gt; ${settings?.delivery_variance_pct ?? 0.5}% — a claim list for Vivo</small></h2>
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Date</th><th>Product</th><th>Truck</th><th>Invoiced</th><th>Shortfall</th><th>At cost</th></tr></thead>
      <tbody>${claimsRows || '<tr><td colspan="6" class="empty">No deliveries over the threshold.</td></tr>'}</tbody></table>
    </div>
    <div class="kpi hero" style="margin-bottom:14px"><span>Total claim value</span><b class="num">${ugx(claimsTotal)}</b></div>
    <h2 style="font-size:17px">Top 5 days by loss at cost</h2>
    <div class="tscroll">
      <table><thead><tr><th>Date</th><th>Loss at cost</th></tr></thead>
      <tbody>${topRows || '<tr><td colspan="2" class="empty">No days in range.</td></tr>'}</tbody></table>
    </div>
  `;
}

function computeNonFuelBreakdown() {
  const CATS = [["shop", "Shop"], ["lpg", "LPG"], ["lubes", "Lubes"], ["filters", "Filters"]];
  const globalSettings = getState().settings || {};
  return CATS.map(([key, label]) => {
    let sales = 0, gp = 0, restock = 0;
    rows.forEach((r) => {
      const s = num(r[key + "_sales"]);
      const m = nonFuelMarginFor(globalSettings, r.trading_date);
      const pctM = num(m?.[key]) || 0;
      sales += s;
      gp += s * pctM / 100;
      restock += s * (1 - pctM / 100);
    });
    return { label, sales, gp, restock };
  });
}

function nonFuelHtml() {
  const catRows = nonFuel;
  const rowsHtml = catRows.map((c) => `<tr style="cursor:default"><td>${c.label}</td><td>${ugx(c.sales)}</td><td>${ugx(c.gp)}</td><td>${ugx(c.restock)}</td></tr>`).join("");
  return `
    <h2>Non-fuel</h2>
    <div class="tscroll">
      <table><thead><tr><th>Category</th><th>Sales MTD</th><th>GP MTD</th><th>Restock pool MTD</th></tr></thead>
      <tbody>${rowsHtml}</tbody></table>
    </div>
    <p class="hint">Restock pool = sales × (1 − margin) — the money to set aside to rebuy stock for that category, using each day's own margin in force.</p>
  `;
}

const RECALL_RETURN_LABEL = {
  manager_recalled: "Manager recalled",
  cashier_recalled: "Cashier recalled",
  director_returned_to_manager: "Director returned to manager",
  director_returned_to_cashier: "Director returned to cashier",
  director_reopened_to_manager: "Director reopened (manager)",
  director_reopened_to_cashier: "Director reopened (cashier)",
};

function dataHealthHtml(from, to) {
  const dayRows = healthDays.map((d) => `
    <tr style="cursor:default${d.exceptions_count > 0 ? ";background:#fff3e0" : ""}">
      <td>${dmy(d.trading_date)}</td><td>${d.manager_status}</td><td>${d.cashier_status}</td>
      <td>${STATUS_LABEL[d.day_status] || d.day_status}</td><td>${d.exceptions_count}</td>
      <td>${d.has_been_returned ? "Yes" : ""}</td>
    </tr>
  `).join("");

  const t = timeliness || {};
  const counts = {};
  recallsReturns.forEach((e) => { counts[e.action] = (counts[e.action] || 0) + 1; });
  const countsHtml = Object.entries(counts).map(([action, n]) => `<li>${RECALL_RETURN_LABEL[action] || action}: ${n}</li>`).join("");
  const reasonsHtml = recallsReturns.map((e) => `<tr style="cursor:default"><td>${dmy(e.occurred_at.slice(0, 10))}</td><td>${RECALL_RETURN_LABEL[e.action] || e.action}</td><td>${dmy(e.trading_date)}</td><td>${e.reason}</td></tr>`).join("");

  return `
    <h2>Data health <small>${dmy(from)} – ${dmy(to)}</small></h2>
    <div class="kpis">
      <div class="kpi"><span>Manager on-time %</span><b class="num">${t.manager_on_time_pct != null ? Number(t.manager_on_time_pct).toFixed(0) + "%" : "—"}</b><span>${t.manager_submitted_count ?? 0} submitted</span></div>
      <div class="kpi"><span>Cashier on-time %</span><b class="num">${t.cashier_on_time_pct != null ? Number(t.cashier_on_time_pct).toFixed(0) + "%" : "—"}</b><span>${t.cashier_submitted_count ?? 0} submitted</span></div>
      <div class="kpi"><span>Recalls &amp; returns</span><b class="num">${recallsReturns.length}</b></div>
    </div>
    <div class="tscroll" style="margin-bottom:14px">
      <table><thead><tr><th>Date</th><th>Manager</th><th>Cashier</th><th>Day status</th><th>Exceptions</th><th>Ever returned</th></tr></thead>
      <tbody>${dayRows || '<tr><td colspan="6" class="empty">No days in range.</td></tr>'}</tbody></table>
    </div>
    <h2 style="font-size:17px">Recalls &amp; returns this range</h2>
    <ul>${countsHtml || "<li>None.</li>"}</ul>
    <div class="tscroll">
      <table><thead><tr><th>When</th><th>Action</th><th>Trading date</th><th>Reason</th></tr></thead>
      <tbody>${reasonsHtml || '<tr><td colspan="4" class="empty">None in range.</td></tr>'}</tbody></table>
    </div>
  `;
}

const PRODUCT_COLOR = { PMS: "var(--prod-pms)", AGO: "var(--prod-ago)", VP: "var(--prod-vp)" };

function legendHtml(items) {
  return `<div style="display:flex;gap:16px;flex-wrap:wrap;margin-bottom:6px;font-size:13px;color:var(--muted)">
    ${items.map(([label, color]) => `<span><span style="display:inline-block;width:10px;height:10px;border-radius:2px;background:${color};margin-right:5px;vertical-align:middle"></span>${label}</span>`).join("")}
  </div>`;
}

// litres/day/product (5.10): three lines, one per product, with each
// product's own average over the shown range as a dashed reference
// line in that same product's colour — "same colours everywhere"
// means the average line is an extension of its series' identity,
// never a 4th hue.
function litresChartHtml(chartRows) {
  if (!chartRows.length) return '<div class="empty">No days in range.</div>';
  const sorted = [...chartRows].sort((a, b) => (a.trading_date < b.trading_date ? -1 : 1));
  const W = Math.max(600, sorted.length * 28), H = 180, pad = 30;
  const maxY = Math.max(1, ...PRODUCTS.flatMap(({ k }) => sorted.map((r) => num(r["litres_" + k.toLowerCase()]))));
  const xStep = (W - pad * 2) / Math.max(1, sorted.length - 1);
  const yOf = (v) => H - (v / maxY) * (H - 10);

  let svg = `<svg viewBox="0 0 ${W} ${H + 22}" width="100%" role="img" aria-label="Litres per day per product" style="max-height:260px">`;
  PRODUCTS.forEach(({ k, label }) => {
    const color = PRODUCT_COLOR[k];
    const vals = sorted.map((r) => num(r["litres_" + k.toLowerCase()]));
    const avg = vals.reduce((s, v) => s + v, 0) / (vals.length || 1);
    const pathD = vals.map((v, i) => `${i === 0 ? "M" : "L"}${pad + i * xStep},${yOf(v)}`).join(" ");
    svg += `<path d="${pathD}" fill="none" stroke="${color}" stroke-width="2"/>`;
    vals.forEach((v, i) => {
      svg += `<circle cx="${pad + i * xStep}" cy="${yOf(v)}" r="2.5" fill="${color}"><title>${label} ${dmy(sorted[i].trading_date)}: ${lit(v)} L</title></circle>`;
    });
    svg += `<line x1="${pad}" x2="${W - pad}" y1="${yOf(avg)}" y2="${yOf(avg)}" stroke="${color}" stroke-width="1.5" stroke-dasharray="4,3" opacity="0.7"><title>${label} average: ${lit(avg)} L</title></line>`;
  });
  svg += `<line x1="${pad}" x2="${W - pad}" y1="${H}" y2="${H}" stroke="var(--line)"/></svg>`;

  return legendHtml(PRODUCTS.map(({ k, label }) => [label + " (— avg, dashed)", PRODUCT_COLOR[k]])) + `<div style="overflow-x:auto">${svg}</div>`;
}

// GP/day (5.10): fuel vs non-fuel, same stacked-bar shape and colours
// reports.js's own GP chart already uses, so a director sees one
// consistent GP chart language across both screens.
function gpChartHtml(chartRows) {
  if (!chartRows.length) return '<div class="empty">No days in range.</div>';
  const sorted = [...chartRows].sort((a, b) => (a.trading_date < b.trading_date ? -1 : 1));
  const W = Math.max(600, sorted.length * 34), H = 180, pad = 24;
  const max = Math.max(1, ...sorted.map((r) => num(r.total_gp)));
  const bw = (W - pad * 2) / sorted.length;
  let svg = `<svg viewBox="0 0 ${W} ${H + 22}" width="100%" role="img" aria-label="Gross profit per day" style="max-height:260px">`;
  sorted.forEach((r, i) => {
    const hf = (num(r.fuel_gp) / max) * (H - 10);
    const hn = (num(r.nf_gp) / max) * (H - 10);
    const bx = pad + i * bw + bw * 0.15, w = bw * 0.7;
    svg += `<g><title>${dmy(r.trading_date)}${r.provisional ? " (prov.)" : ""}: ${ugx(r.total_gp)}</title><rect x="${bx}" y="${H - hf}" width="${w}" height="${hf}" fill="var(--petrol-2)"/><rect x="${bx}" y="${H - hf - hn}" width="${w}" height="${hn}" fill="var(--canopy)"/></g>`;
  });
  svg += `<line x1="${pad}" x2="${W - pad}" y1="${H}" y2="${H}" stroke="var(--line)"/></svg>`;
  return legendHtml([["Fuel GP", "var(--petrol-2)"], ["Non-fuel GP", "var(--canopy)"]]) + `<div style="overflow-x:auto">${svg}</div>`;
}

// Cash over/short per day (5.10): diverging bars from a zero baseline.
function cashOverShortChartHtml(chartRows) {
  if (!chartRows.length) return '<div class="empty">No days in range.</div>';
  const sorted = [...chartRows].sort((a, b) => (a.trading_date < b.trading_date ? -1 : 1));
  const W = Math.max(600, sorted.length * 34), H = 160, pad = 24;
  const maxAbs = Math.max(1, ...sorted.map((r) => Math.abs(num(r.cash_over_short))));
  const bw = (W - pad * 2) / sorted.length;
  const mid = H / 2;
  let svg = `<svg viewBox="0 0 ${W} ${H + 22}" width="100%" role="img" aria-label="Cash over or short per day" style="max-height:220px">`;
  sorted.forEach((r, i) => {
    const v = num(r.cash_over_short);
    const h = (Math.abs(v) / maxAbs) * (mid - 6);
    const bx = pad + i * bw + bw * 0.15, w = bw * 0.7;
    const color = v >= 0 ? "var(--go)" : "var(--signal)";
    const y = v >= 0 ? mid - h : mid;
    svg += `<g><title>${dmy(r.trading_date)}: ${ugx(v)}</title><rect x="${bx}" y="${y}" width="${w}" height="${h}" fill="${color}"/></g>`;
  });
  svg += `<line x1="${pad}" x2="${W - pad}" y1="${mid}" y2="${mid}" stroke="var(--line)"/></svg>`;
  return legendHtml([["Over", "var(--go)"], ["Short", "var(--signal)"]]) + `<div style="overflow-x:auto">${svg}</div>`;
}

// Projected stock (5.10/5.4): one small line chart per product, each
// with its own tank-capacity line and the 1-day-of-sales line marked
// — a single combined chart doesn't work here since each product's
// capacity sits on a different scale.
function projectedStockChartHtml() {
  if (!stockSeries.length) return '<div class="empty">No projection available.</div>';
  const charts = PRODUCTS.map(({ k, label }) => {
    const pts = stockSeries.filter((p) => p.product === k).sort((a, b) => (a.day_date < b.day_date ? -1 : 1));
    if (!pts.length) return `<div><h3 style="font-size:14px;margin:0 0 6px">${label}</h3><div class="empty">No projection.</div></div>`;
    const capacity = num(pts[0].tank_capacity);
    const avg30 = (stockStatus.find((s) => s.product === k) || {}).avg30;
    const oneDayLine = num(avg30);
    const W = 260, H = 120, pad = 10;
    const maxY = Math.max(capacity, ...pts.map((p) => num(p.projected_stock))) * 1.05;
    const xStep = (W - pad * 2) / Math.max(1, pts.length - 1);
    const yOf = (v) => H - (v / maxY) * (H - 10);
    const color = PRODUCT_COLOR[k];
    const pathD = pts.map((p, i) => `${i === 0 ? "M" : "L"}${pad + i * xStep},${yOf(num(p.projected_stock))}`).join(" ");
    let svg = `<svg viewBox="0 0 ${W} ${H + 4}" width="100%" role="img" aria-label="${label} projected stock" style="max-height:140px">`;
    svg += `<line x1="${pad}" x2="${W - pad}" y1="${yOf(capacity)}" y2="${yOf(capacity)}" stroke="var(--line)" stroke-dasharray="3,2"><title>Tank capacity ${lit(capacity)} L</title></line>`;
    if (oneDayLine > 0) svg += `<line x1="${pad}" x2="${W - pad}" y1="${yOf(oneDayLine)}" y2="${yOf(oneDayLine)}" stroke="var(--signal)" stroke-dasharray="2,2" opacity="0.7"><title>1 day of sales</title></line>`;
    svg += `<path d="${pathD}" fill="none" stroke="${color}" stroke-width="2"/>`;
    pts.forEach((p, i) => {
      svg += `<circle cx="${pad + i * xStep}" cy="${yOf(num(p.projected_stock))}" r="2.5" fill="${color}"><title>${dmy(p.day_date)}: ${lit(p.projected_stock)} L</title></circle>`;
    });
    svg += "</svg>";
    return `<div><h3 style="font-size:14px;margin:0 0 6px">${label}</h3>${svg}</div>`;
  });
  return `<div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:14px">${charts.join("")}</div>
    <p class="hint">Dashed grey = tank capacity. Dashed red = one day of sales left.</p>`;
}

function build(root) {
  const today = iso(new Date());
  root.innerHTML = `
    <section class="block">
      <h2>Dashboard</h2>
      <div class="admin-grid">
        <label class="f">From<input type="date" id="db-from"></label>
        <label class="f">To<input type="date" id="db-to"></label>
        <label class="f" style="flex-direction:row;align-items:center;gap:8px;display:flex">
          <input type="checkbox" id="db-provisional" style="width:auto">
          Include submitted, not yet approved
        </label>
      </div>
      <button class="btn primary" id="exportPdfBtn">Download dashboard (PDF)</button>
      <div id="dbHeader"></div>
    </section>

    <section class="block" id="dbCorrections"></section>

    <section class="block" id="dbPerformance"></section>
    <section class="block" id="dbProjections"></section>

    <section class="block">
      <h2>Stock &amp; today's order</h2>
      <div id="dbOrderSuggestion"></div>
      <h2 style="font-size:17px;margin-top:18px">Per-product status</h2>
      <div class="kpis" id="dbStockStatus"></div>
      <h2 style="font-size:17px;margin-top:18px">7-day projected stock</h2>
      <div id="dbStockChart"></div>
      <div class="tscroll"><table id="dbStockSeries"></table></div>
    </section>

    <section class="block" id="dbCashBanking"></section>
    <section class="block" id="dbDebtors"></section>
    <section class="block" id="dbStockVariance"></section>
    <section class="block" id="dbNonFuel"></section>
    <section class="block" id="dbDataHealth"></section>
  `;

  $(root, "db-from").value = monthStart(today);
  $(root, "db-to").value = today;
  $(root, "db-from").addEventListener("change", () => loadAll(root));
  $(root, "db-to").addEventListener("change", () => loadAll(root));
  $(root, "db-provisional").addEventListener("change", (e) => {
    includeProvisional = e.target.checked;
    loadAll(root);
  });
  $(root, "exportPdfBtn").addEventListener("click", () => onExportPdf(root));

  $(root, "dbCorrections").addEventListener("click", (e) => {
    const date = e.target.dataset.goto;
    if (date) { goToRecordsDay(date); return; }
    const resolveId = e.target.dataset.resolve;
    if (resolveId) { onMarkCorrectionResolved(root, Number(resolveId)); return; }
    const unresolveId = e.target.dataset.unresolve;
    if (unresolveId) { onMarkCorrectionUnresolved(root, Number(unresolveId)); return; }
  });
  $(root, "dbCorrections").addEventListener("change", (e) => {
    if (e.target.id === "showResolvedCorrections") {
      showResolvedCorrections = e.target.checked;
      $(root, "dbCorrections").innerHTML = correctionsHtml();
    }
  });
  loadCorrections(root);
}

async function loadCorrections(root) {
  try {
    corrections = await fetchCorrectionsStatus();
  } catch (err) {
    toast("Couldn't load corrections needed: " + (err.message || ""));
    return;
  }
  $(root, "dbCorrections").innerHTML = correctionsHtml();
}

async function onMarkCorrectionResolved(root, id) {
  const note = prompt("How was this corrected (required — e.g. which day was reopened, what the real figure was)?:");
  if (!note || !note.trim()) return;
  try {
    await setCorrectionResolved(id, true, note.trim());
    toast("Marked resolved.");
    await loadCorrections(root);
  } catch (err) {
    toast("Couldn't mark resolved: " + (err.message || ""));
  }
}

async function onMarkCorrectionUnresolved(root, id) {
  if (!confirm("Reopen this item as still needing correction?")) return;
  try {
    await setCorrectionResolved(id, false, null);
    toast("Reopened.");
    await loadCorrections(root);
  } catch (err) {
    toast("Couldn't reopen: " + (err.message || ""));
  }
}

async function loadAll(root) {
  const from = $(root, "db-from").value;
  const to = $(root, "db-to").value;
  if (!from || !to) return;
  try {
    [header, rows, settings, stockStatus, orderSuggestion, stockSeries, cashDays, wendiSummary, debtors, kayungaBilling, stockVariance, deliveryShortfalls, topLossDays, healthDays, timeliness, recallsReturns] = await Promise.all([
      fetchDashboardHeader(),
      fetchDashboardDays(from, to, includeProvisional),
      settings || fetchRecordsSettings(),
      fetchStockStatus(),
      fetchOrderTodaySuggestion(),
      fetchProjectedStockSeries(),
      fetchCashDays(from, to, includeProvisional),
      fetchWendiSummary(from, to),
      fetchDebtors(from, to, includeProvisional),
      fetchKayungaBilling(),
      fetchStockVarianceSummary(from, to),
      fetchDeliveryShortfallClaims(from, to),
      fetchTopLossDays(from, to, 5),
      fetchDataHealthDays(from, to),
      fetchTimelinessSummary(from, to),
      fetchRecallsAndReturns(from, to),
    ]);
  } catch (err) {
    toast("Couldn't load the dashboard: " + (err.message || ""));
    return;
  }
  try {
    const unbankedFrom = settings?.records_go_live_date || "2020-01-01";
    const fullHistory = unbankedFrom < to ? await fetchCashDays(unbankedFrom, to, includeProvisional) : cashDays;
    unbankedToDate = sum(fullHistory, (r) => {
      const cardsAndMobile = num(r.pay_shell_card) + num(r.pay_visa) + num(r.pay_airtel) + num(r.pay_momo_mtn) + num(r.pay_absa) + num(r.pay_wendi);
      return num(r.total_sales) - cardsAndMobile - num(r.pay_credit) - num(r.banked);
    });
  } catch (err) {
    toast("Couldn't compute unbanked-to-date: " + (err.message || ""));
  }
  $(root, "dbHeader").innerHTML = headerHtml();
  $(root, "dbPerformance").innerHTML = performanceHtml(from, to);
  $(root, "dbProjections").innerHTML = projectionsHtml(to);
  $(root, "dbOrderSuggestion").innerHTML = orderSuggestionHtml();
  $(root, "dbStockStatus").innerHTML = stockStatusHtml();
  $(root, "dbStockChart").innerHTML = projectedStockChartHtml();
  $(root, "dbStockSeries").innerHTML = projectedSeriesHtml();
  $(root, "dbCashBanking").innerHTML = cashBankingHtml(from, to);
  $(root, "dbDebtors").innerHTML = debtorsHtml(to);
  $(root, "dbStockVariance").innerHTML = stockVarianceHtml(from, to);
  nonFuel = computeNonFuelBreakdown();
  $(root, "dbNonFuel").innerHTML = nonFuelHtml();
  $(root, "dbDataHealth").innerHTML = dataHealthHtml(from, to);
}

async function onExportPdf(root) {
  const from = $(root, "db-from").value;
  const to = $(root, "db-to").value;
  if (!rows.length && !cashDays.length) {
    toast("Nothing loaded yet to export.");
    return;
  }
  try {
    const { exportDashboardPdf } = await import("../exports/dashboardPdf.js");
    exportDashboardPdf(
      { header, rows, settings, includeProvisional, stockStatus, orderSuggestion, cashDays, wendiSummary, unbankedToDate, debtors, kayungaBilling, stockVariance, deliveryShortfalls, topLossDays, nonFuel, healthDays, timeliness, recallsReturns },
      from, to
    );
  } catch (err) {
    toast("Couldn't export the PDF: " + (err.message || ""));
  }
}

export function renderDashboard(root) {
  const needsBuild = root.dataset.activePage !== "dashboard" || !root.querySelector("#dbHeader");
  if (needsBuild) {
    build(root);
    root.dataset.activePage = "dashboard";
  }
  loadAll(root);
}
