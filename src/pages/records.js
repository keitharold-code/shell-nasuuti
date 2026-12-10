// Director's Records inbox + day review + approve/return —
// PLAN_PHASE2.md section 6. Reads straight from the draft tables for a
// not-yet-approved day (there is no v_provisional_report — see this
// file's own note below) and from the real v_daily_report once a day is
// APPROVED, since at that point it's the same row every other report
// reads.

import { dmy, ugx, lit, esc } from "../lib/format.js";
import { fetchDayReport, listCustomers } from "../lib/data.js";
import {
  listDayRecords, fetchDayRecord, approveDayRecord, returnDayRecord, returnDayRecordToCashier,
  listDayRecordEvents, unlockSafeCount, fetchDayFlags, listFlagExplanations,
  fetchDayExceptions, listExceptionReviews, reviewException, unreviewException, approveAllCleanDays,
  listNozzleMeters, fetchManagerDayEntry, fetchCashierDayEntry,
  draftDeliveries, draftOtherOwnUse, listDraftCreditPrepaidDraws,
  listDraftRecoveries, listDraftPrepaidDeposits, listDraftExpenses, draftOtherIncome,
  draftForecourtCashDrops, listSafeCounts, pettyCashLedger,
  grantCreditLimitOverride,
} from "../lib/records.js";
import { toast } from "../lib/toast.js";
import { consumePendingRecordsDate } from "../lib/nav.js";

let records = [];
let statusFilter = "";
let openDate = null;
let reviewExceptions = []; // fn_day_exceptions() result for openDate
let reviewReviews = []; // day_exception_reviews for openDate

function $(root, id) {
  return root.querySelector("#" + id);
}

const STATUS_LABEL = {
  OPEN: "Open",
  MANAGER_SUBMITTED: "Manager submitted",
  CASHIER_SUBMITTED: "Awaiting approval",
  APPROVED: "Approved",
};

function build(root) {
  root.innerHTML = `
    <section class="block">
      <h2>Records inbox</h2>
      <label class="f" style="max-width:260px">Filter by status
        <select id="statusFilter">
          <option value="">All</option>
          <option value="CASHIER_SUBMITTED">Awaiting approval</option>
          <option value="MANAGER_SUBMITTED">Manager submitted</option>
          <option value="OPEN">Open</option>
          <option value="APPROVED">Approved</option>
        </select>
      </label>
      <div class="tscroll" style="margin-top:10px"><table id="inboxTable"></table></div>
      <button class="btn primary" id="approveAllCleanBtn" style="margin-top:10px">Approve all clean days</button>
    </section>
    <section class="block hidden" id="reviewBlock">
      <h2>Day review <small id="reviewDate"></small></h2>
      <div id="reviewBody"></div>
      <div class="actions" style="margin-top:14px">
        <button class="btn primary" id="approveBtn">Approve</button>
        <button class="btn danger" id="returnManagerBtn">Return for correction</button>
        <button class="btn danger" id="returnCashierBtn">Return to Cashier</button>
        <button class="btn" id="closeReviewBtn">Close</button>
      </div>
    </section>
  `;
  $(root, "statusFilter").addEventListener("change", () => {
    statusFilter = $(root, "statusFilter").value;
    refreshInbox(root);
  });
  $(root, "inboxTable").addEventListener("click", (e) => {
    const tr = e.target.closest("tr[data-date]");
    if (tr) openReview(root, tr.dataset.date);
  });
  $(root, "approveBtn").addEventListener("click", () => onApprove(root));
  $(root, "returnManagerBtn").addEventListener("click", () => onReturnToManager(root));
  $(root, "returnCashierBtn").addEventListener("click", () => onReturnToCashier(root));
  $(root, "closeReviewBtn").addEventListener("click", () => closeReview(root));
  $(root, "approveAllCleanBtn").addEventListener("click", () => onApproveAllClean(root));
  $(root, "reviewBody").addEventListener("click", (e) => {
    const b = e.target.closest("[data-unlock]");
    if (b) onUnlockSafeCount(root, b.dataset.unlock);
    const o = e.target.closest("[data-override-customer]");
    if (o) onGrantCreditOverride(root, o.dataset.overrideCustomer);
  });
  $(root, "reviewBody").addEventListener("change", (e) => {
    const ex = e.target.closest("[data-exception]");
    if (ex) onToggleException(root, ex.dataset.exception, ex.checked);
  });
  refreshInbox(root);
}

function inboxTableHtml() {
  if (!records.length) return '<tbody><tr><td class="empty">Nothing here.</td></tr></tbody>';
  let h = "<thead><tr><th>Date</th><th>Status</th><th>Manager</th><th>Cashier</th><th>Flags</th></tr></thead><tbody>";
  records.forEach((r) => {
    const flags = [
      r.late_manager ? "Manager late" : "",
      r.late_cashier ? "Cashier late" : "",
      r.returned_reason ? "Returned" : "",
      r.edited_after_submit ? "Edited after approval" : "",
    ].filter(Boolean).join(", ");
    h += `<tr data-date="${r.trading_date}" tabindex="0"><td>${dmy(r.trading_date)}</td><td>${STATUS_LABEL[r.status] || r.status}</td><td>${r.manager_submitted_at ? "✓" : "—"}</td><td>${r.cashier_submitted_at ? "✓" : "—"}</td><td class="${flags ? "neg" : ""}">${flags || "—"}</td></tr>`;
  });
  return h + "</tbody>";
}

async function refreshInbox(root) {
  try {
    records = await listDayRecords(statusFilter ? { statuses: [statusFilter] } : {});
  } catch (err) {
    toast("Couldn't load records: " + (err.message || ""));
    records = [];
  }
  $(root, "inboxTable").innerHTML = inboxTableHtml();
}

function kv(label, val, cls) {
  return `<div class="kv"><span>${label}</span><b class="num ${cls || ""}">${val}</b></div>`;
}

function safeCountKv(s) {
  const label = `${s.shift === "day" ? "Day" : "Night"} safe count`;
  const val = `${ugx(s.counted_amount)}${s.locked_at ? " (locked)" : ""}`;
  const unlockBtn = s.locked_at ? ` <button class="btn danger" data-unlock="${s.shift}" style="padding:2px 7px;margin-left:6px">Unlock</button>` : "";
  return `<div class="kv"><span>${label}</span><b class="num">${val}${unlockBtn}</b></div>`;
}

function eventsHistoryHtml(events) {
  if (!events.length) return "";
  const label = {
    manager_recalled: "Manager recalled",
    cashier_recalled: "Cashier recalled",
    director_returned_to_manager: "Director returned to Manager",
    director_returned_to_cashier: "Director returned to Cashier",
    director_reopened_to_manager: "Director reopened (Manager)",
    director_reopened_to_cashier: "Director reopened (Cashier only)",
  };
  let h = "<h3 style='margin-top:16px'>History</h3>";
  events.forEach((e) => {
    h += `<div class="hint">${label[e.action] || e.action} → ${e.target_role}: ${esc(e.reason)}${e.resolved_at ? "" : " (not yet resubmitted)"}</div>`;
  });
  return h;
}

// Read-only — for a day not yet CASHIER_SUBMITTED, there is nothing to
// approve yet, so this is just preview context, not Phase 3's tick-gate.
function flagsReadonlyHtml(flags, explanations) {
  if (!flags.length) return "";
  let h = "<h3 style='margin-top:16px'>Flags</h3>";
  flags.forEach((f) => {
    if (f.severity === "error") {
      const overrideBtn = f.code === "credit_limit"
        ? ` <button class="btn danger" data-override-customer="${esc(f.message.split(":")[0])}" style="padding:2px 8px;font-size:12px">Override</button>`
        : "";
      h += `<div class="notice err">[${f.role}] ${esc(f.message)}${overrideBtn}</div>`;
    } else {
      const ex = explanations.find((e) => e.role === f.role && e.flag_code === f.code);
      h += `<div class="notice warn">[${f.role}] ${esc(f.message)}${ex ? ` — <i>${esc(ex.explanation)}</i>` : " (not yet explained)"}</div>`;
    }
  });
  return h;
}

// Phase 3: the approval exceptions panel — every item fn_day_exceptions()
// lists (a still-firing warning, or a recall/return/reopen event),
// shown with the staff's own explanation where one applies, a tick box,
// and who/when it was reviewed. interactive=false (an already-APPROVED
// day) shows the same list fixed, disabled, as a record of what was
// reviewed before approving.
function exceptionsPanelHtml(exceptions, reviews, explanations, interactive) {
  if (!exceptions.length) return '<h3 style="margin-top:16px">Exceptions</h3><div class="hint">None — this day is clean.</div>';
  let h = "<h3 style='margin-top:16px'>Exceptions <small>tick each one before approving</small></h3>";
  exceptions.forEach((ex) => {
    const review = reviews.find((r) => r.exception_key === ex.exception_key);
    const explanation = ex.kind === "warning" ? explanations.find((e) => e.role === ex.role && e.flag_code === ex.exception_key.split(":")[2]) : null;
    h += `<div class="notice ${review ? "" : "warn"}">
      <label style="display:flex;align-items:flex-start;gap:8px">
        <input type="checkbox" data-exception="${esc(ex.exception_key)}" style="width:auto;margin-top:2px" ${review ? "checked" : ""} ${interactive ? "" : "disabled"}>
        <span>[${ex.role}] ${esc(ex.summary)}${explanation ? ` — <i>${esc(explanation.explanation)}</i>` : ""}</span>
      </label>
    </div>`;
  });
  return h;
}

// Status → which of the two return/reopen buttons make sense, and their
// wording. "Return to Manager" and "Reopen (Manager)" are the SAME DB
// transition (RETURNED, → status OPEN) — the only difference is whether
// the day was already approved — same for the Cashier pair
// (RETURNED_TO_CASHIER, → status MANAGER_SUBMITTED). See 0040's migration
// comment for why one target covers both cases.
function configureReturnButtons(root, status) {
  const approveBtn = $(root, "approveBtn");
  const mgrBtn = $(root, "returnManagerBtn");
  const cshBtn = $(root, "returnCashierBtn");
  approveBtn.classList.toggle("hidden", status !== "CASHIER_SUBMITTED");
  if (status === "APPROVED") {
    mgrBtn.classList.remove("hidden");
    mgrBtn.textContent = "Reopen (Manager)";
    cshBtn.classList.remove("hidden");
    cshBtn.textContent = "Reopen (Cashier only)";
  } else if (status === "CASHIER_SUBMITTED") {
    mgrBtn.classList.remove("hidden");
    mgrBtn.textContent = "Return for correction";
    cshBtn.classList.remove("hidden");
    cshBtn.textContent = "Return to Cashier";
  } else if (status === "MANAGER_SUBMITTED") {
    mgrBtn.classList.remove("hidden");
    mgrBtn.textContent = "Return for correction";
    cshBtn.classList.add("hidden");
  } else {
    // OPEN — nothing submitted yet, nothing to return.
    mgrBtn.classList.add("hidden");
    cshBtn.classList.add("hidden");
  }
}

function updateApproveEnabled(root, status) {
  const approveBtn = $(root, "approveBtn");
  if (status !== "CASHIER_SUBMITTED") return; // already hidden by configureReturnButtons
  const allReviewed = reviewExceptions.every((ex) => reviewReviews.some((r) => r.exception_key === ex.exception_key));
  approveBtn.disabled = !allReviewed;
}

async function openReview(root, date) {
  openDate = date;
  $(root, "reviewBlock").classList.remove("hidden");
  $(root, "reviewDate").textContent = dmy(date);
  $(root, "reviewBody").innerHTML = '<div class="hint">Loading…</div>';

  const rec = await fetchDayRecord(date).catch(() => null);
  const status = rec?.status || "OPEN";
  const explanations = await listFlagExplanations(date).catch(() => []);
  configureReturnButtons(root, status);

  if (status === "CASHIER_SUBMITTED" || status === "APPROVED") {
    const [exceptions, reviews] = await Promise.all([
      fetchDayExceptions(date).catch(() => []),
      listExceptionReviews(date).catch(() => []),
    ]);
    reviewExceptions = exceptions;
    reviewReviews = reviews;
  } else {
    reviewExceptions = [];
    reviewReviews = [];
  }

  if (status === "APPROVED") {
    const [dayReport, safeCounts] = await Promise.all([
      fetchDayReport(date).catch(() => null),
      listSafeCounts(date).catch(() => []),
    ]);
    const r = dayReport?.report;
    let h = r
      ? kv("Net profit", ugx(r.net_profit)) +
        kv("Total GP", ugx(r.total_gp)) +
        kv("Records expected cash", r.records_live ? ugx(r.records_expected_cash) : "—") +
        kv("Over/(Short)", r.records_live ? ugx(r.records_over_short) : "—", Math.abs(r.records_over_short || 0) > 1 ? "neg" : "") +
        kv("Not banked", r.records_live ? ugx(r.records_not_banked) : "—") +
        (r.corrected_after_approval ? `<div class="notice err">Corrected after approval: ${esc(r.correction_reason || "")}</div>` : "")
      : '<div class="hint">No approved report found for this date.</div>';
    h += "<h3 style='margin-top:16px'>Safe counts</h3>";
    h += safeCounts.map(safeCountKv).join("") || '<div class="hint">None.</div>';
    h += exceptionsPanelHtml(reviewExceptions, reviewReviews, explanations, false);
    $(root, "reviewBody").innerHTML = h;
    return;
  }

  const [nozzles, manager, cashier, deliveries, ownUse, credits, recoveries, deposits, expenses, otherIncome, cashDrops, safeCounts, pettyCash, flags, events] =
    await Promise.all([
      listNozzleMeters(date).catch(() => []),
      fetchManagerDayEntry(date).catch(() => null),
      fetchCashierDayEntry(date).catch(() => null),
      draftDeliveries.list(date).catch(() => []),
      draftOtherOwnUse.list(date).catch(() => []),
      listDraftCreditPrepaidDraws(date).catch(() => []),
      listDraftRecoveries(date).catch(() => []),
      listDraftPrepaidDeposits(date).catch(() => []),
      listDraftExpenses(date).catch(() => []),
      draftOtherIncome.list(date).catch(() => []),
      draftForecourtCashDrops.list(date).catch(() => []),
      listSafeCounts(date).catch(() => []),
      pettyCashLedger.list(date).catch(() => []),
      fetchDayFlags(date).catch(() => []),
      listDayRecordEvents(date).catch(() => []),
    ]);

  let h = "<h3>Manager</h3>";
  h += kv("Status", rec?.manager_submitted_at ? "Submitted" + (rec.late_manager ? " (late)" : "") : "Not yet submitted");
  h += `<div class="hint">Nozzles: ${nozzles.map((n) => `${n.nozzle_id} ${lit(n.opening || 0)}→${lit(n.closing || 0)}`).join(", ") || "none"}</div>`;
  h += kv("Dips", `PMS ${lit(manager?.dip_pms || 0)} · AGO ${lit(manager?.dip_ago || 0)} · VP ${lit(manager?.dip_vp || 0)}`);
  h += kv("Non-fuel sales", `Shop ${ugx(manager?.shop_sales || 0)} · LPG ${ugx(manager?.lpg_sales || 0)} · Lubes ${ugx(manager?.lubes_sales || 0)} · Filters ${ugx(manager?.filters_sales || 0)}`);
  h += kv("Deliveries", deliveries.length ? deliveries.map((d) => `${d.product} ${lit(d.invoiced_litres)}L`).join(", ") : "None");
  h += kv("Own-use (other)", ownUse.length ? ownUse.map((o) => `${o.product} ${lit(o.litres)}L`).join(", ") : "None");
  h += kv("Credit/prepaid draws", credits.length ? credits.map((c) => ugx(c.amount)).join(", ") : "None");
  h += kv("Forecourt cash drops", cashDrops.map((c) => `${c.shift}: ${ugx(c.amount)}`).join(", ") || "None");
  h += `<div class="hint">Remarks: ${esc(manager?.remarks || "None")}</div>`;

  h += "<h3 style='margin-top:16px'>Cashier</h3>";
  h += kv("Status", rec?.cashier_submitted_at ? "Submitted" + (rec.late_cashier ? " (late)" : "") : "Not yet submitted");
  h += safeCounts.map(safeCountKv).join("") || kv("Safe counts", "None");
  h += kv("Payment channels", `Shell ${ugx(cashier?.pay_shell_card || 0)} · Visa ${ugx(cashier?.pay_visa || 0)} · Airtel ${ugx(cashier?.pay_airtel || 0)} · MoMo ${ugx(cashier?.pay_momo_mtn || 0)} · Absa ${ugx(cashier?.pay_absa || 0)} · Wendi ${ugx(cashier?.pay_wendi || 0)}`);
  h += kv("Recoveries", recoveries.length ? recoveries.map((r) => ugx(r.amount)).join(", ") : "None");
  h += kv("Prepaid deposits", deposits.length ? deposits.map((d) => ugx(d.amount)).join(", ") : "None");
  h += kv("Payments from takings", expenses.length ? expenses.map((e) => `${e.category} ${ugx(e.amount)}${e.confirmed_at ? " ✓" : ""}`).join(", ") : "None");
  h += kv("Petty cash", pettyCash.length ? pettyCash.map((p) => `${p.event_type} ${ugx(p.amount)}`).join(", ") : "None");
  h += kv("Banking", `${ugx(cashier?.bank_centenary || 0)} — slip ${cashier?.banking_slip_no || "none"}`);
  if (rec?.returned_reason) h += `<div class="notice err">Previously returned: ${esc(rec.returned_reason)}</div>`;
  h += flagsReadonlyHtml(flags, explanations);
  h += eventsHistoryHtml(events);
  h += exceptionsPanelHtml(reviewExceptions, reviewReviews, explanations, true);

  $(root, "reviewBody").innerHTML = h;
  updateApproveEnabled(root, status);
}

function closeReview(root) {
  openDate = null;
  $(root, "reviewBlock").classList.add("hidden");
}

async function onApprove(root) {
  if (!openDate) return;
  if (!confirm(`Approve ${dmy(openDate)}? This copies the submitted drafts into the permanent record.`)) return;
  try {
    await approveDayRecord(openDate);
    toast("Day approved.");
    closeReview(root);
    refreshInbox(root);
  } catch (err) {
    toast("Couldn't approve: " + (err.message || ""));
  }
}

// Phase 3: a tick is saved immediately (not batched until Approve) —
// the server re-checks every exception at the moment of approval
// regardless, so there is nothing to lose by persisting each tick as it
// happens, and it means closing and reopening the review screen doesn't
// lose progress.
async function onToggleException(root, exceptionKey, checked) {
  try {
    if (checked) await reviewException(openDate, exceptionKey);
    else await unreviewException(openDate, exceptionKey);
    reviewReviews = await listExceptionReviews(openDate).catch(() => reviewReviews);
    updateApproveEnabled(root, "CASHIER_SUBMITTED");
  } catch (err) {
    toast("Couldn't save: " + (err.message || ""));
    openReview(root, openDate);
  }
}

async function onApproveAllClean(root) {
  if (!confirm("Approve every CASHIER_SUBMITTED day that has zero exceptions? Days with exceptions are never touched by this.")) return;
  try {
    const n = await approveAllCleanDays();
    toast(`Approved ${n} clean day${n === 1 ? "" : "s"}.`);
    refreshInbox(root);
  } catch (err) {
    toast("Couldn't approve: " + (err.message || ""));
  }
}

async function onReturnToManager(root) {
  if (!openDate) return;
  const reason = prompt("Reason (required):");
  if (!reason || !reason.trim()) return;
  try {
    await returnDayRecord(openDate, reason.trim());
    toast("Done.");
    closeReview(root);
    refreshInbox(root);
  } catch (err) {
    toast("Couldn't do that: " + (err.message || ""));
  }
}

async function onReturnToCashier(root) {
  if (!openDate) return;
  const reason = prompt("Reason (required):");
  if (!reason || !reason.trim()) return;
  try {
    await returnDayRecordToCashier(openDate, reason.trim());
    toast("Done.");
    closeReview(root);
    refreshInbox(root);
  } catch (err) {
    toast("Couldn't do that: " + (err.message || ""));
  }
}

async function onUnlockSafeCount(root, shift) {
  const reason = prompt(`Reason for unlocking the ${shift} safe count (required):`);
  if (!reason || !reason.trim()) return;
  try {
    await unlockSafeCount(openDate, shift, reason.trim());
    toast("Safe count unlocked.");
    openReview(root, openDate);
  } catch (err) {
    toast("Couldn't unlock: " + (err.message || ""));
  }
}

async function onGrantCreditOverride(root, customerName) {
  const reason = prompt(`Reason for overriding ${customerName}'s credit limit on ${dmy(openDate)} (required):`);
  if (!reason || !reason.trim()) return;
  try {
    const customers = await listCustomers();
    const customer = customers.find((c) => c.name === customerName.trim());
    if (!customer) {
      toast(`Couldn't find a customer named "${customerName.trim()}".`);
      return;
    }
    await grantCreditLimitOverride(openDate, customer.id, reason.trim());
    toast("Credit limit override granted.");
    openReview(root, openDate);
  } catch (err) {
    toast("Couldn't grant the override: " + (err.message || ""));
  }
}

export function renderRecords(root) {
  const needsBuild = root.dataset.activePage !== "records" || !root.querySelector("#inboxTable");
  if (needsBuild) {
    build(root);
    root.dataset.activePage = "records";
  } else {
    refreshInbox(root);
  }
  // The dashboard's Corrections-needed list (Phase 6) links straight to
  // a day's review — openReview() fetches that day's own data
  // independently of whatever the inbox happens to be showing, so this
  // doesn't need to wait on refreshInbox().
  const pending = consumePendingRecordsDate();
  if (pending) openReview(root, pending);
}
