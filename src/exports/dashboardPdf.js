// Phase 5, 5.11 — "Download dashboard (PDF)". Takes the exact data the
// screen is already showing (every array/object here comes straight
// from the same fn_dashboard_days()/fn_cash_days()/etc RPC calls
// dashboard.js already rendered on screen) and lays it out across
// several landscape A4 pages — no re-fetch, no re-derived number, so
// a figure in the PDF is identical to the one the director just saw
// (ground rule 4).
//
// Visual conventions (petrol header bar, canopy accent strip, page-
// number footer, autoTable styling) are copied from exports/pdf.js's
// GP report rather than reinvented, so the two PDFs this app produces
// read as one family.

import { jsPDF } from "jspdf";
import "jspdf-autotable";
import { PRODUCTS } from "../lib/calc.js";
import { ugx, lit, dmy } from "../lib/format.js";
import { downloadFile } from "../lib/download.js";
import { toast } from "../lib/toast.js";

const PRODUCT_LABEL = Object.fromEntries(PRODUCTS.map((p) => [p.k, p.label]));
const PETROL = [15, 59, 82], CANOPY = [242, 183, 5], SIGNAL = [184, 55, 43];

function sgn(n, f) {
  const v = Number(n) || 0;
  return (v > 0 ? "+" : v < 0 ? "-" : "") + f(Math.abs(v));
}

function pageHeader(doc, title, from, to) {
  doc.setFillColor(...PETROL); doc.rect(0, 0, 842, 58, "F");
  doc.setFillColor(...CANOPY); doc.rect(0, 58, 842, 4, "F");
  doc.setTextColor(255, 255, 255);
  doc.setFont("helvetica", "bold"); doc.setFontSize(18);
  doc.text("Shell Nasuuti — " + title, 32, 34);
  doc.setFont("helvetica", "normal"); doc.setFontSize(10);
  doc.text(dmy(from) + " to " + dmy(to) + "   ·   Generated " + new Date().toLocaleString(), 32, 50);
  doc.setTextColor(23, 32, 39);
  return 78;
}

function footers(doc) {
  const pages = doc.getNumberOfPages();
  for (let i = 1; i <= pages; i++) {
    doc.setPage(i);
    doc.setFontSize(8); doc.setTextColor(120);
    doc.text("Page " + i + " of " + pages, 810, 585, { align: "right" });
  }
}

export function exportDashboardPdf(data, from, to) {
  const {
    header, rows, settings, includeProvisional,
    stockStatus, orderSuggestion,
    cashDays, wendiSummary, unbankedToDate,
    debtors, kayungaBilling,
    stockVariance, deliveryShortfalls, topLossDays,
    nonFuel,
    healthDays, timeliness, recallsReturns,
  } = data;

  const doc = new jsPDF({ orientation: "landscape", unit: "pt", format: "a4" });
  const tbl = (opts) => doc.autoTable({ theme: "grid", styles: { fontSize: 8, cellPadding: 3 }, headStyles: { fillColor: PETROL }, margin: { left: 24, right: 24 }, ...opts });

  // --- Page 1: header, performance, projections ---------------------
  let y = pageHeader(doc, "Director dashboard", from, to);
  if (includeProvisional) {
    doc.setFontSize(9); doc.setTextColor(120);
    doc.text("Includes submitted-not-yet-approved days (shown shaded on screen, marked \"prov.\" below).", 32, y + 2);
  }
  doc.setFontSize(12); doc.setTextColor(23, 32, 39);
  doc.text("At a glance", 24, y + 20);
  tbl({
    startY: y + 28, tableWidth: 380,
    head: [["Header", "Value"]],
    body: [
      ["Latest trading day", header?.latest_trading_date ? dmy(header.latest_trading_date) + " — " + header.latest_status : "—"],
      ["Awaiting approval / returned", String(header?.days_awaiting_approval ?? 0) + " / " + String(header?.days_returned ?? 0)],
      ["No entry yet (30d) / open exceptions", String(header?.days_no_entry ?? 0) + " / " + String(header?.open_exceptions ?? 0)],
      ...PRODUCTS.map(({ k, label }) => [
        label + " yesterday vs 30d avg",
        lit(header?.["yesterday_litres_" + k.toLowerCase()]) + " L vs " + lit(header?.["avg30_litres_" + k.toLowerCase()]) + " L",
      ]),
    ],
  });
  const atGlanceY = doc.lastAutoTable.finalY;

  const litresTotal = rows.reduce((s, r) => s + (Number(r.litres_total) || 0), 0);
  const totalGp = rows.reduce((s, r) => s + (Number(r.total_gp) || 0), 0);
  const netProfit = rows.reduce((s, r) => s + (Number(r.net_profit) || 0), 0);
  const totalSales = rows.reduce((s, r) => s + (Number(r.total_sales) || 0), 0);
  doc.setFontSize(12); doc.text("Performance (range total)", 430, y + 20);
  tbl({
    startY: y + 28, margin: { left: 430, right: 24 },
    head: [["Measure", "Value"]],
    body: [
      ["Total litres", lit(litresTotal) + " L"],
      ["Total sales", ugx(totalSales)],
      ["Total GP", ugx(totalGp)],
      ["Net profit", ugx(netProfit)],
      ...PRODUCTS.map(({ k, label }) => [label + " litres", lit(rows.reduce((s, r) => s + (Number(r["litres_" + k.toLowerCase()]) || 0), 0)) + " L"]),
    ],
  });

  let y2 = Math.max(atGlanceY, doc.lastAutoTable.finalY) + 30;
  doc.setFontSize(12); doc.text("Stock status & today's order", 24, y2);
  tbl({
    startY: y2 + 8,
    head: [["Product", "Stock", "Cover", "Status", "Safe order by"]],
    body: stockStatus.map((s) => [
      PRODUCT_LABEL[s.product] || s.product,
      s.current_stock != null ? lit(s.current_stock) + " L" + (s.stock_is_provisional ? " (prov.)" : "") : "—",
      s.days_cover != null ? Number(s.days_cover).toFixed(1) + " d" : "—",
      s.status_label || "—",
      s.latest_safe_order_date ? dmy(s.latest_safe_order_date) : "—",
    ]),
  });
  if (orderSuggestion.length) {
    let oy = doc.lastAutoTable.finalY + 10;
    doc.setFontSize(9); doc.setTextColor(23, 32, 39);
    orderSuggestion.forEach((s) => {
      doc.text("• " + s.reason, 24, oy);
      oy += 12;
    });
  }

  // --- Page 2: cash & banking, debtors --------------------------------
  doc.addPage();
  y = pageHeader(doc, "Cash, banking & debtors", from, to);
  const w = wendiSummary || {};
  tbl({
    startY: y, tableWidth: 380,
    head: [["Cash & banking", "Value"]],
    body: [
      ["Expected cash (range)", ugx(cashDays.reduce((s, r) => s + (Number(r.cash_expected) || 0), 0))],
      ["Counted cash (range)", ugx(cashDays.reduce((s, r) => s + (Number(r.cash_counted) || 0), 0))],
      ["Cumulative over/short", sgn(cashDays.reduce((s, r) => s + (Number(r.cash_over_short) || 0), 0), ugx)],
      ["Unbanked to date", ugx(unbankedToDate)],
      ["Wendi unsettled balance", ugx(w.unsettled_balance || 0) + (w.oldest_unsettled_date ? " since " + dmy(w.oldest_unsettled_date) : "")],
      ["Wendi fees (range)", ugx(w.fees_in_range || 0)],
    ],
  });
  const cashY = doc.lastAutoTable.finalY;

  doc.setFontSize(12); doc.text("Debtors & credit", 430, y - 8);
  const totalDebt = debtors.reduce((s, d) => s + (Number(d.closing_balance) || 0), 0);
  tbl({
    startY: y, margin: { left: 430, right: 24 },
    head: [["Customer", "Closing", "% limit", "Over limit"]],
    body: debtors.slice(0, 12).map((d) => [
      d.customer_name, ugx(d.closing_balance),
      d.pct_of_limit != null ? Number(d.pct_of_limit).toFixed(0) + "%" : "—",
      d.is_over_limit ? "Yes" : "",
    ]),
  });
  let y3 = Math.max(cashY, doc.lastAutoTable.finalY) + 20;
  if (kayungaBilling) {
    doc.setFontSize(9); doc.setTextColor(23, 32, 39);
    doc.text(
      "Kayunga: week " + dmy(kayungaBilling.billing_week_start) + "–" + dmy(kayungaBilling.billing_week_end)
        + "   draws/due Friday " + ugx(kayungaBilling.draws_this_week)
        + "   last Friday paid: " + (kayungaBilling.last_friday_paid ? "Yes" : "No"),
      24, y3
    );
    y3 += 16;
  }
  doc.setFontSize(9); doc.text("Total debtors " + ugx(totalDebt), 24, y3);

  // --- Page 3: daily cash table ----------------------------------------
  doc.addPage();
  y = pageHeader(doc, "Daily cash & banking", from, to);
  tbl({
    startY: y, theme: "striped", styles: { fontSize: 7, cellPadding: 2.5 },
    head: [["Date", "Expected", "Counted", "Over/short", "Banked"]],
    body: cashDays.map((r) => [
      dmy(r.trading_date) + (r.provisional ? " (prov.)" : ""),
      ugx(r.cash_expected), ugx(r.cash_counted), sgn(r.cash_over_short, ugx), ugx(r.banked),
    ]),
  });

  // --- Page 4: stock variance & leakage, non-fuel ---------------------
  doc.addPage();
  y = pageHeader(doc, "Stock variance, leakage & non-fuel", from, to);
  tbl({
    startY: y, tableWidth: 460,
    head: [["Product", "Delivery-day var", "Non-delivery var", "Cumulative since delivery"]],
    body: PRODUCTS.map(({ k, label }) => {
      const s = stockVariance.find((v) => v.product === k) || {};
      return [
        label,
        sgn(s.delivery_days_variance_l, lit) + " L (" + ugx(s.delivery_days_variance_cost || 0) + ")",
        sgn(s.non_delivery_days_variance_l, lit) + " L (" + ugx(s.non_delivery_days_variance_cost || 0) + ")",
        s.cum_since_delivery_l != null ? sgn(s.cum_since_delivery_l, lit) + " L" : "—",
      ];
    }),
  });
  const svY = doc.lastAutoTable.finalY;

  doc.setFontSize(12); doc.text("Non-fuel", 500, y - 8);
  tbl({
    startY: y, margin: { left: 500, right: 24 },
    head: [["Category", "Sales", "GP", "Restock pool"]],
    body: (nonFuel || []).map((c) => [c.label, ugx(c.sales), ugx(c.gp), ugx(c.restock)]),
  });

  let y4 = Math.max(svY, doc.lastAutoTable.finalY) + 20;
  doc.setFontSize(12); doc.setTextColor(23, 32, 39);
  doc.text("Delivery shortfall claims (a claim list for Vivo)", 24, y4);
  tbl({
    startY: y4 + 8,
    head: [["Date", "Product", "Truck", "Invoiced", "Shortfall", "At cost"]],
    body: deliveryShortfalls.length
      ? deliveryShortfalls.map((c) => [dmy(c.trading_date), PRODUCT_LABEL[c.product] || c.product, c.truck_reg || "", lit(c.invoiced_litres) + " L", lit(c.shortfall_litres) + " L (" + Number(c.shortfall_pct).toFixed(1) + "%)", ugx(c.shortfall_at_cost)])
      : [["No deliveries over the threshold.", "", "", "", "", ""]],
  });
  let y5 = doc.lastAutoTable.finalY + 20;
  if (y5 > 520) { doc.addPage(); y5 = pageHeader(doc, "Stock variance (cont.)", from, to) + 20; }
  doc.setFontSize(12); doc.text("Top 5 days by loss at cost", 24, y5);
  tbl({
    startY: y5 + 8, tableWidth: 300,
    headStyles: { fillColor: SIGNAL },
    head: [["Date", "Loss at cost"]],
    body: topLossDays.map((d) => [dmy(d.trading_date), ugx(d.loss_at_cost)]),
  });

  // --- Page 5: data health ---------------------------------------------
  doc.addPage();
  y = pageHeader(doc, "Data health", from, to);
  const t = timeliness || {};
  doc.setFontSize(10); doc.setTextColor(23, 32, 39);
  doc.text(
    "Manager on-time: " + (t.manager_on_time_pct != null ? Number(t.manager_on_time_pct).toFixed(0) + "%" : "—")
      + " (" + (t.manager_submitted_count ?? 0) + " submitted)   ·   Cashier on-time: "
      + (t.cashier_on_time_pct != null ? Number(t.cashier_on_time_pct).toFixed(0) + "%" : "—")
      + " (" + (t.cashier_submitted_count ?? 0) + " submitted)   ·   Recalls & returns: " + recallsReturns.length,
    32, y - 8
  );
  tbl({
    startY: y, theme: "striped", styles: { fontSize: 7, cellPadding: 2.5 },
    head: [["Date", "Manager", "Cashier", "Day status", "Exceptions", "Ever returned"]],
    body: healthDays.map((d) => [dmy(d.trading_date), d.manager_status, d.cashier_status, d.day_status, String(d.exceptions_count), d.has_been_returned ? "Yes" : ""]),
  });

  footers(doc);
  downloadFile("ShellNasuuti_Dashboard_" + from + "_to_" + to + ".pdf", doc.output("arraybuffer"), "application/pdf");
}
