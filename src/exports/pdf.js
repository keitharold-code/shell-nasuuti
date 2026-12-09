import { jsPDF } from "jspdf";
import "jspdf-autotable";
import { PRODUCTS, COLS, rowVals, totVals, totals, isLit, isDeliveryShortfallCol } from "../lib/calc.js";
import { ugx, lit, dmy } from "../lib/format.js";
import { downloadFile } from "../lib/download.js";
import { toast } from "../lib/toast.js";

// Fix 5: 23 columns in one table on A4, even landscape, forces dates
// and long numbers to wrap one character per line. Split at the same
// seam the KPI summary already implies (sales/GP vs stock/cost/cash),
// each half with its own totals row, rather than shrinking fonts
// further on a single wide table.
// 2.5: Filters (calc.js's COLS/rowVals append it last, at index 23, to
// keep every other index stable) is placed here next to the other
// non-fuel lines by REORDERING this display array, not by renumbering
// rowVals — T1_IDX only says what order columns are picked and shown in,
// so moving a column here never touches isLit/isSgn/T2_IDX's indices.
const T1_IDX = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 23, 10, 11];
const T2_IDX = [0, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22];

const PRODUCT_LABEL = Object.fromEntries(PRODUCTS.map((p) => [p.k, p.label]));

// jsPDF's built-in Helvetica font doesn't have a glyph for the proper
// minus sign (U+2212) format.js's sgn() uses — it renders as a broken
// character, and in a narrow autoTable column that forces the whole cell
// to wrap vertically, one character per line. A plain ASCII hyphen has no
// such problem. The web UI and Excel export both render U+2212 fine, so
// this stays local to the PDF export rather than changing sgn() itself.
function sgn(n, f) {
  return (n > 0 ? "+" : n < 0 ? "-" : "") + f(Math.abs(n));
}

export function exportPdf(rows, discrepancies, settings, from, to) {
  if (!rows.length) {
    toast("No entries in this period to export.");
    return;
  }
  const T = totals(rows);
  const doc = new jsPDF({ orientation: "landscape", unit: "pt", format: "a4" });
  const petrol = [15, 59, 82], canopy = [242, 183, 5];

  doc.setFillColor(...petrol); doc.rect(0, 0, 842, 58, "F");
  doc.setFillColor(...canopy); doc.rect(0, 58, 842, 4, "F");
  doc.setTextColor(255, 255, 255);
  doc.setFont("helvetica", "bold"); doc.setFontSize(18);
  doc.text("Shell Nasuuti — Gross profit report", 32, 34);
  doc.setFont("helvetica", "normal"); doc.setFontSize(10);
  doc.text(
    dmy(from) + " to " + dmy(to) + "   ·   " + T.days + " day(s) recorded   ·   Generated " + new Date().toLocaleString(),
    32,
    50
  );
  doc.setTextColor(23, 32, 39);

  doc.autoTable({
    startY: 78, theme: "grid", styles: { fontSize: 9, cellPadding: 4 },
    headStyles: { fillColor: petrol }, margin: { left: 32, right: 32 }, tableWidth: 380,
    head: [["Summary", "UGX"]],
    body: [
      ["Net profit", ugx(T.netProfit)],
      ["Total gross profit", ugx(T.totalGP)],
      ["Average GP per day", T.days ? ugx(T.totalGP / T.days) : "0"],
      ["Fuel GP", ugx(T.fuelGP)],
      ["Non-fuel GP", ugx(T.nfGP)],
      ["Stock gain/(loss) at cost", sgn(T.stockGainLossAtCost, ugx)],
      ["of which delivery shortfall at cost", sgn(T.deliveryShortfallAtCost, ugx)],
      ["Own-use at cost", ugx(T.ownUseAtCost)],
      ["Expenses", ugx(T.expensesTotal)],
      ["Other income", ugx(T.otherIncomeTotal)],
      ["Total sales", ugx(T.totalSales)],
      ["Forecourt sales (litres × price)", ugx(T.forecourtSales)],
      ["Cash over/short", sgn(T.cashOverShort, ugx)],
      ["Unaccounted sales", T.bankingChecksApplicable ? sgn(T.unaccountedSales, ugx) : "—"],
      ["Cash not banked", T.bankingChecksApplicable ? sgn(T.cashNotBanked, ugx) : "—"],
      // Fix 4.
      ["Cash expected", ugx(T.cashExpected)],
      ["Cash drop declared", ugx(T.cashDrop)],
      ["Banked — Centenary", ugx(T.bankCentenary)],
      ...(T.bankExim ? [["Banked — Exim (legacy)", ugx(T.bankExim)]] : []),
      ["Shell Card", ugx(T.payShellCard)],
      ["Visa", ugx(T.payVisa)],
      ["Airtel Pay", ugx(T.payAirtel)],
      ["MTN MoMo Pay", ugx(T.payMomoMtn)],
      ["Absa Card", ugx(T.payAbsa)],
      ["Wendi", ugx(T.payWendi)],
      ...(T.deliveriesMissingDips ? [["Deliveries missing dips", String(T.deliveriesMissingDips)]] : []),
    ],
    columnStyles: { 1: { halign: "right" } },
  });
  const summaryFinalY = doc.lastAutoTable.finalY;

  doc.autoTable({
    startY: 78, theme: "grid", styles: { fontSize: 9, cellPadding: 4 },
    headStyles: { fillColor: petrol }, margin: { left: 430, right: 32 },
    // Fix 4: Stock var (L) added alongside the litres-sold figures
    // already here.
    head: [["Product", "Litres sold", "Stock var (L)"]],
    body: [
      ...PRODUCTS.map(({ k, label }) => [
        label,
        lit(T[k.toLowerCase()]),
        sgn({ PMS: T.stockVarPms, AGO: T.stockVarAgo, VP: T.stockVarVp }[k], lit),
      ]),
      ["Total", lit(T.litres), sgn(T.stockVarTotal, lit)],
    ],
    columnStyles: { 1: { halign: "right" }, 2: { halign: "right" } },
  });
  const productFinalY = doc.lastAutoTable.finalY;

  // The two tables above sit side by side from the same startY, so the
  // next section must clear whichever one actually ran taller — not just
  // the one that happened to be drawn last (doc.lastAutoTable only knows
  // about that most recent call).
  const y = Math.max(summaryFinalY, productFinalY, 78) + 60;
  // Fix 3c: a delivery-shortfall cell on a day with at least one
  // delivery missing its dip_before/dip_after reads as "dips not
  // recorded", never a plain 0 — row is needed here (not just v, i)
  // to see that day's deliveries_missing_dips count.
  const fmt = (v, i, row) => {
    if (i === 0) return dmy(v);
    if (isDeliveryShortfallCol(i) && row?.deliveries_missing_dips > 0) return "dips not recorded";
    if (v == null) return "—";
    // Stock var L / stock gain-loss at cost / delivery shortfall (L, at
    // cost) / net profit / cash over-short / unaccounted sales / cash not
    // banked — see calc.js's isSgn/isBankingCheck for the same column
    // indices split across two helpers there; this table has no separate
    // null-as-dash branch (handled just above), so both groups share one
    // signed-formatting list here.
    if ([12, 13, 14, 15, 19, 20, 21, 22].includes(i)) return sgn(v, isLit(i) ? lit : ugx);
    return isLit(i) ? lit(v) : ugx(v);
  };
  // Fix 5: split at the same seam T1_IDX/T2_IDX name — Sales & GP, then
  // Stock/costs/cash — rather than one 23-column table that forces
  // dates and totals to wrap even on landscape A4.
  const pick = (idx) => (arr) => idx.map((i) => arr[i]);
  const pickT1 = pick(T1_IDX), pickT2 = pick(T2_IDX);
  const totalRow = totVals(T);

  doc.setFontSize(12); doc.setTextColor(23, 32, 39);
  doc.text("Table 1 — Sales & GP", 24, Math.max(y, 250) - 8);
  doc.autoTable({
    startY: Math.max(y, 250), theme: "striped", styles: { fontSize: 7, cellPadding: 2.5, halign: "right" },
    headStyles: { fillColor: petrol, halign: "right", fontSize: 7 },
    footStyles: { fillColor: canopy, textColor: [29, 26, 12], halign: "right" },
    margin: { left: 24, right: 24 }, columnStyles: { 0: { halign: "left" } },
    showFoot: "lastPage",
    head: [pickT1(COLS)],
    body: rows.map((row) => pickT1(rowVals(row)).map((v, i) => fmt(v, T1_IDX[i], row))),
    foot: [pickT1(totalRow).map((v, i) => (T1_IDX[i] === 0 ? "Total" : fmt(v, T1_IDX[i])))],
  });

  doc.setFontSize(12); doc.setTextColor(23, 32, 39);
  let t2y = doc.lastAutoTable.finalY + 28;
  if (t2y > 480) { doc.addPage(); t2y = 40; }
  doc.text("Table 2 — Stock, costs & cash", 24, t2y - 8);
  doc.autoTable({
    startY: t2y, theme: "striped", styles: { fontSize: 7, cellPadding: 2.5, halign: "right" },
    headStyles: { fillColor: petrol, halign: "right", fontSize: 7 },
    footStyles: { fillColor: canopy, textColor: [29, 26, 12], halign: "right" },
    margin: { left: 24, right: 24 }, columnStyles: { 0: { halign: "left" } },
    showFoot: "lastPage",
    head: [pickT2(COLS)],
    body: rows.map((row) => pickT2(rowVals(row)).map((v, i) => fmt(v, T2_IDX[i], row))),
    foot: [pickT2(totalRow).map((v, i) => (T2_IDX[i] === 0 ? "Total" : fmt(v, T2_IDX[i])))],
  });

  doc.setFontSize(12); doc.setTextColor(23, 32, 39);
  let yy = doc.lastAutoTable.finalY + 28;
  if (yy > 520) { doc.addPage(); yy = 40; }
  doc.text("Stock discrepancies", 24, yy);
  doc.autoTable({
    startY: yy + 8, theme: "grid", styles: { fontSize: 8, cellPadding: 3, halign: "right" },
    headStyles: { fillColor: [184, 55, 43], halign: "right" }, margin: { left: 24, right: 24 },
    columnStyles: { 0: { halign: "left" }, 1: { halign: "left" }, 2: { halign: "left" } },
    head: [["Date", "Product", "Issue", "Delivery", "Litres sold", "Day var L", "Since", "Days", "Cum. var L", "Cum. %"]],
    body: discrepancies.length
      ? discrepancies.map((x) => [
          dmy(x.trading_date), PRODUCT_LABEL[x.product] || x.product, x.reason, x.delivered ? "Yes" : "No", lit(x.sold), sgn(x.day_var, lit),
          x.since ? dmy(x.since) : "—", x.days || "—", x.cum_var == null ? "—" : sgn(x.cum_var, lit),
          x.cum_pct == null ? "—" : Number(x.cum_pct).toFixed(2) + "%",
        ])
      : [["No stock discrepancies in this period.", "", "", "", "", "", "", "", "", ""]],
  });

  const pages = doc.getNumberOfPages();
  for (let i = 1; i <= pages; i++) {
    doc.setPage(i);
    doc.setFontSize(8); doc.setTextColor(120);
    doc.text("Page " + i + " of " + pages, 810, 585, { align: "right" });
  }

  downloadFile("ShellNasuuti_GP_" + from + "_to_" + to + ".pdf", doc.output("arraybuffer"), "application/pdf");
}
