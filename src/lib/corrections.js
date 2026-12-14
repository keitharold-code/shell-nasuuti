// Phase 6 — "Known records to correct (do not auto-fix)". This list is
// data about a real, one-time backlog from the Nov/Dec 2026 audits, not
// something a future migration should keep editing — CLAUDE.md's own
// rule ("do not auto-fix... the Directors will correct them through the
// app") means nothing here ever writes to a record.
//
// Resolution is tracked per ITEM (correction_item_status, 0052), not
// inferred from a date. The original design watched day_records for
// "this day was reopened, corrected and re-approved" (edited_after_submit)
// and required every date an item touches to carry that flag — that
// held only while a date hosted at most one open item. It broke the
// first time two unrelated items shared a date: a scripted fix for #10
// (duplicate petty cash, 29 Nov/1 Dec) and #2/#3 (meter openings, 2 Dec)
// flipped edited_after_submit on those three dates as a side effect,
// which silently marked #5 (a 29 Nov delivery duplicate) and #9 (a
// 1-2 Dec banking-figure duplicate) "resolved" too — neither had
// actually been looked at. A correction is resolved when a director
// says so (set_correction_item_resolved, admin-only), never when the
// day it happens to share a date with gets touched for an unrelated
// reason. The day-records signal is kept as "data touched" context
// alongside that, not as the verdict.

import { supabase } from "./supabase.js";
import { fetchDayRecordStatuses } from "./dashboard.js";

export const CORRECTIONS = [
  {
    id: 1,
    title: "PMS1 meter readings, 23–26 Nov",
    detail: "23 Nov: closing 16,232,224.61, opening 1,632,224.61. 24 Nov: opening repeats 23 Nov's opening. 25 Nov: closing 163,184.42. 26 Nov: opening 1,634,184.42. Correct these from the meter photos or WhatsApp reports — do not guess digits.",
    dates: ["2026-11-23", "2026-11-24", "2026-11-25", "2026-11-26"],
  },
  {
    id: 2,
    title: "AGO1 opening, 2 Dec",
    detail: "Opening 60,531.17. The 1 Dec closing is 605,231.17.",
    dates: ["2026-12-02"],
  },
  {
    id: 3,
    title: "PMS3 opening, 2 Dec",
    detail: "Opening 185,158.71. The 1 Dec closing is 1,851,587.71.",
    dates: ["2026-12-02"],
  },
  {
    id: 4,
    title: "AGO delivery entered 3 times, 24 Nov",
    detail: "Truck UBE 582Q. The dip movement fits one 5,000 L load.",
    dates: ["2026-11-24"],
  },
  {
    id: 5,
    title: "V-Power delivery entered twice, 29 Nov",
    detail: "Truck UBE 074N. The dip rose about 10,000 L, so check the delivery note before deleting — it may be one genuine 10,000 L delivery.",
    dates: ["2026-11-29"],
  },
  {
    id: 6,
    title: "All payment channels blank, 30 Nov",
    detail: "Every payment channel was left blank on this day.",
    dates: ["2026-11-30"],
  },
  {
    id: 7,
    title: "Visa blank on several days",
    detail: "Blank on 23, 24 and 27 Nov and on 1–2 Dec. On 2 Dec a Visa recovery of 866,777 is noted — check whether it belongs here.",
    dates: ["2026-11-23", "2026-11-24", "2026-11-27", "2026-12-01", "2026-12-02"],
  },
  {
    id: 8,
    title: "Banking slip numbers missing",
    detail: "Missing on 23, 24, 29 and 30 Nov. No banking recorded at all on 24 and 30 Nov.",
    dates: ["2026-11-23", "2026-11-24", "2026-11-29", "2026-11-30"],
  },
  {
    id: 9,
    title: "Identical banking figure, 1–2 Dec",
    detail: "Banking of 15,753,100 recorded on both 1 Dec and 2 Dec — verify both against the physical slips.",
    dates: ["2026-12-01", "2026-12-02"],
  },
  {
    id: 10,
    title: "Duplicate petty-cash opening rows",
    detail: "More than one opening row recorded on 23 Nov, 29 Nov and 1 Dec.",
    dates: ["2026-11-23", "2026-11-29", "2026-12-01"],
  },
  {
    id: 11,
    title: "No safe count recorded, 23 Nov",
    detail: "Neither a day nor a night safe count was recorded.",
    dates: ["2026-11-23"],
  },
  {
    id: 12,
    title: "Filters added into Lubes, 1 Dec onward",
    detail: "26–28 Nov are expected mixed (pre-agreement, before the Filters tab existed) and need no correction. 1 Dec and 3–7 Dec are different: the team agreed to start using the Filters tab from 1 Dec, but the tab itself wasn't actually live in production until the Phase 1–6 catch-up migrations landed this week — so this isn't anyone missing the agreement, the tool just wasn't deployed yet. Split the filter sales out of lubes for these six days now that it is.",
    dates: ["2026-12-01", "2026-12-03", "2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07"],
  },
];

export async function fetchCorrectionsStatus() {
  const allDates = [...new Set(CORRECTIONS.flatMap((c) => c.dates))];
  const [statuses, itemStatuses] = await Promise.all([
    fetchDayRecordStatuses(allDates),
    fetchCorrectionItemStatuses(),
  ]);
  const byDate = Object.fromEntries(statuses.map((s) => [s.trading_date, s]));
  const byId = Object.fromEntries(itemStatuses.map((s) => [s.correction_id, s]));

  return CORRECTIONS.map((c) => {
    const dateStatuses = c.dates.map((d) => byDate[d]);
    // Context only: every date the item touches has been reopened,
    // corrected and re-approved at least once. Never the resolution
    // verdict on its own -- a date can carry this from an UNRELATED
    // fix (see note above), so it's shown as "data touched", not "done".
    const dataTouched = dateStatuses.every((s) => s && s.status === "APPROVED" && s.edited_after_submit);
    const itemStatus = byId[c.id];
    const resolved = itemStatus?.resolved === true;
    return { ...c, resolved, dataTouched, note: itemStatus?.note ?? null, dateStatuses };
  });
}

async function fetchCorrectionItemStatuses() {
  const { data, error } = await supabase
    .from("correction_item_status")
    .select("correction_id, resolved, note, updated_at");
  if (error) throw error;
  return data ?? [];
}

export async function setCorrectionResolved(correctionId, resolved, note) {
  const { error } = await supabase.rpc("set_correction_item_resolved", {
    p_correction_id: correctionId,
    p_resolved: resolved,
    p_note: note || null,
  });
  if (error) throw error;
}
