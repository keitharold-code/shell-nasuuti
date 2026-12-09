import * as XLSX from "xlsx";
import { PRODUCTS, COLS, rowVals, totVals, totals, isLit, isDeliveryShortfallCol } from "../lib/calc.js";
import { num, dmy } from "../lib/format.js";
import { getState } from "../lib/store.js";
import { downloadFile } from "../lib/download.js";
import { toast } from "../lib/toast.js";

const PRODUCT_LABEL = Object.fromEntries(PRODUCTS.map((p) => [p.k, p.label]));

// Fix 5: same two-table seam as the PDF export (Sales & GP, then
// Stock/costs/cash), here as two sheets instead of one wide "Daily" sheet.
// 2.5: Filters (calc.js appends it last, index 23, so every other index
// here stays stable) is placed next to the other non-fuel lines by
// reordering THIS display array — see pdf.js's own copy of this note.
const T1_IDX = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 23, 10, 11];
const T2_IDX = [0, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22];

export function exportXlsx(rows, discrepancies, settings, from, to) {
  if (!rows.length) {
    toast("No entries in this period to export.");
    return;
  }
  const T = totals(rows);
  const { entries } = getState();

  const summary = [
    ["Shell Nasuuti — Gross profit report"],
    ["Period", dmy(from) + " to " + dmy(to)],
    ["Days recorded", T.days],
    [],
    ["Metric", "Value"],
    ["Net profit (UGX)", Math.round(T.netProfit)],
    ["Total gross profit (UGX)", Math.round(T.totalGP)],
    ["Average GP per day (UGX)", T.days ? Math.round(T.totalGP / T.days) : 0],
    ["Fuel GP (UGX)", Math.round(T.fuelGP)],
    ["Non-fuel GP (UGX)", Math.round(T.nfGP)],
    ["Stock gain/(loss) at cost (UGX)", Math.round(T.stockGainLossAtCost)],
    ["of which delivery shortfall (L)", +T.deliveryShortfallLitres.toFixed(2)],
    ["of which delivery shortfall at cost (UGX)", Math.round(T.deliveryShortfallAtCost)],
    ["Own-use at cost (UGX)", Math.round(T.ownUseAtCost)],
    ["Expenses (UGX)", Math.round(T.expensesTotal)],
    ["Other income (UGX)", Math.round(T.otherIncomeTotal)],
    ["Total sales (UGX)", Math.round(T.totalSales)],
    ["Forecourt sales — litres × price (UGX)", Math.round(T.forecourtSales)],
    ["Cash over/short (UGX)", Math.round(T.cashOverShort)],
    ["Unaccounted sales (UGX)", T.bankingChecksApplicable ? Math.round(T.unaccountedSales) : "—"],
    ["Cash not banked (UGX)", T.bankingChecksApplicable ? Math.round(T.cashNotBanked) : "—"],
    // Fix 4: cash/banking lines the server view already computed but
    // nothing ever read into the summary.
    ["Cash expected (UGX)", Math.round(T.cashExpected)],
    ["Cash drop declared (UGX)", Math.round(T.cashDrop)],
    ["Banked — Centenary (UGX)", Math.round(T.bankCentenary)],
    ...(T.bankExim ? [["Banked — Exim, legacy (UGX)", Math.round(T.bankExim)]] : []),
    ["Shell Card (UGX)", Math.round(T.payShellCard)],
    ["Visa (UGX)", Math.round(T.payVisa)],
    ["Airtel Pay (UGX)", Math.round(T.payAirtel)],
    ["MTN MoMo Pay (UGX)", Math.round(T.payMomoMtn)],
    ["Absa Card (UGX)", Math.round(T.payAbsa)],
    ["Wendi (UGX)", Math.round(T.payWendi)],
    ...(T.deliveriesMissingDips ? [["Deliveries missing dips", T.deliveriesMissingDips]] : []),
    [],
    ["Product", "Litres sold", "Stock var (L)"],
    ...PRODUCTS.map(({ k, label }) => [
      label,
      +T[k.toLowerCase()].toFixed(2),
      +{ PMS: T.stockVarPms, AGO: T.stockVarAgo, VP: T.stockVarVp }[k].toFixed(2),
    ]),
    ["Total", +T.litres.toFixed(2), +T.stockVarTotal.toFixed(2)],
  ];

  // Fix 3c: a delivery-shortfall cell on a day with at least one
  // delivery missing its dip_before/dip_after reads as "dips not
  // recorded" text, never a plain 0 (row is needed, not just v/i, to
  // see that day's deliveries_missing_dips count).
  const roundCell = (v, i, row) => {
    if (i === 0) return dmy(v);
    if (isDeliveryShortfallCol(i) && row?.deliveries_missing_dips > 0) return "dips not recorded";
    if (v == null) return "—";
    return isLit(i) ? +Number(v).toFixed(2) : Math.round(v);
  };
  // Fix 5: two sheets along the same seam as the PDF's two tables,
  // instead of one 23-column "Daily" sheet.
  const pick = (idx) => (arr) => idx.map((i) => arr[i]);
  const pickT1 = pick(T1_IDX), pickT2 = pick(T2_IDX);
  const totalRow = totVals(T);
  const dailySalesGp = [
    pickT1(COLS),
    ...rows.map((row) => pickT1(rowVals(row)).map((v, i) => roundCell(v, T1_IDX[i], row))),
    pickT1(totalRow).map((v, i) => (T1_IDX[i] === 0 ? "Total" : roundCell(v, T1_IDX[i]))),
  ];
  const dailyStockCostsCash = [
    pickT2(COLS),
    ...rows.map((row) => pickT2(rowVals(row)).map((v, i) => roundCell(v, T2_IDX[i], row))),
    pickT2(totalRow).map((v, i) => (T2_IDX[i] === 0 ? "Total" : roundCell(v, T2_IDX[i]))),
  ];

  // v_daily_report carries only computed figures, not every raw input —
  // this sheet reads the raw dips/deliveries/own-use/payments straight from
  // the entries already loaded in the global store, same rows the Daily
  // Entry screen edits.
  const detail = [
    [
      "Date", "PMS dip", "AGO dip", "V-Power dip", "PMS delivered", "AGO delivered", "V-Power delivered",
      "PMS own-use", "AGO own-use", "V-Power own-use",
      "Cash collected", "Mobile money", "Shell Card", "Visa", "Credit", "Airtel", "MTN MoMo", "Cash drop",
      "Banked " + (settings.bankingAccountName || "Centenary"), "Banked Exim (legacy)", "Expenses", "Notes",
    ],
    ...rows.map((row) => {
      const e = entries[row.trading_date] || {};
      return [
        dmy(row.trading_date),
        e.dips?.PMS, e.dips?.AGO, e.dips?.VP,
        e.deliv?.PMS, e.deliv?.AGO, e.deliv?.VP,
        e.genuse?.PMS, e.genuse?.AGO, e.genuse?.VP,
        e.payCash, e.payMomo, e.payShell, e.payVisa, e.payCredit, e.payAirtel, e.payMomoMtn, e.forecourtCashDrop,
        e.bankCente, e.bankExim, e.expenses, e.notes || "",
      ].map((v) => (v == null ? "" : v));
    }),
  ];

  const stock = [
    [
      "Date", "Product", "Issue", "Delivery", "Litres sold", "Day variance L", "Day variance %",
      "Run since", "Days in run", "Cumulative variance L", "Cumulative %",
    ],
    ...discrepancies.map((x) => [
      dmy(x.trading_date), PRODUCT_LABEL[x.product] || x.product, x.reason, x.delivered ? "Yes" : "No", +Number(x.sold).toFixed(2),
      +Number(x.day_var).toFixed(2), x.day_pct == null ? "" : +Number(x.day_pct).toFixed(2),
      x.since ? dmy(x.since) : "", x.days || "",
      x.cum_var == null ? "" : +Number(x.cum_var).toFixed(2), x.cum_pct == null ? "" : +Number(x.cum_pct).toFixed(2),
    ]),
  ];
  if (!discrepancies.length) stock.push(["No stock discrepancies in this period."]);

  const prices = [
    ["Effective from", "PMS price", "PMS margin", "AGO price", "AGO margin", "V-Power price", "V-Power margin"],
    ...[...settings.priceHistory]
      .sort((a, b) => (a.from < b.from ? -1 : 1))
      .map((p) => [dmy(p.from), ...PRODUCTS.flatMap(({ k }) => [num(p[k].price), num(p[k].margin)])]),
  ];

  const margins = [
    ["Effective from", "Shop %", "LPG %", "Lubes %", "Reason"],
    ...[...(settings.nonFuelMarginHistory || [])]
      .sort((a, b) => (a.from < b.from ? -1 : 1))
      .map((m) => [dmy(m.from), m.shop, m.lpg, m.lubes, m.reason || ""]),
  ];

  const wb = XLSX.utils.book_new();
  const add = (aoa, name, w) => {
    const ws = XLSX.utils.aoa_to_sheet(aoa);
    ws["!cols"] = w.map((x) => ({ wch: x }));
    XLSX.utils.book_append_sheet(wb, ws, name);
  };
  add(summary, "Summary", [34, 18]);
  // Fix 5: split in place of the old single 23-column "Daily" sheet.
  add(dailySalesGp, "Daily - Sales & GP", T1_IDX.map((i) => (i === 0 ? 12 : 16)));
  add(dailyStockCostsCash, "Daily - Stock, costs & cash", T2_IDX.map((i) => (i === 0 ? 12 : 16)));
  add(detail, "Dips & cash", Array(22).fill(13));
  add(stock, "Stock check", [12, 12, 40, 10, 12, 14, 14, 12, 12, 18, 14]);
  add(prices, "Prices", Array(7).fill(15));
  add(margins, "Non-fuel margins", [15, 10, 10, 10, 40]);

  const buf = XLSX.write(wb, { type: "array", bookType: "xlsx" });
  downloadFile(
    "ShellNasuuti_GP_" + from + "_to_" + to + ".xlsx",
    new Uint8Array(buf),
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  );
}
