// Phase 6 — "Known records to correct (do not auto-fix)". This list is
// data about a real, one-time backlog from the Nov/Dec 2026 audits, not
// something a future migration should keep editing — CLAUDE.md's own
// rule ("do not auto-fix... the Directors will correct them through the
// app") means nothing here ever writes to a record; it only watches
// day_records for the one signal that means "this day was reopened,
// corrected and re-approved" (edited_after_submit, set by Phase 1's
// transition_day_record() the moment a director reopens an already-
// approved day) and reports whether every date an item touches has
// that flag set. A multi-date item resolves only once ALL its dates do
// — fixing one of four corrupted meter days, for instance, leaves the
// other three still wrong.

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
    title: "Filters added into Lubes",
    detail: "26, 27, 28 Nov and 1 Dec, and days in 3–7 Dec — split the filter sales out of lubes now that the Filters line exists.",
    dates: ["2026-11-26", "2026-11-27", "2026-11-28", "2026-12-01", "2026-12-03", "2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07"],
  },
];

export async function fetchCorrectionsStatus() {
  const allDates = [...new Set(CORRECTIONS.flatMap((c) => c.dates))];
  const statuses = await fetchDayRecordStatuses(allDates);
  const byDate = Object.fromEntries(statuses.map((s) => [s.trading_date, s]));

  return CORRECTIONS.map((c) => {
    const dateStatuses = c.dates.map((d) => byDate[d]);
    const resolved = dateStatuses.every((s) => s && s.status === "APPROVED" && s.edited_after_submit);
    return { ...c, resolved, dateStatuses };
  });
}
