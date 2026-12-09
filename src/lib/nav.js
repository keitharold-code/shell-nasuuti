// Cross-page navigation hints too small to justify a URL query-string
// router. Currently just one: "open this trading day's review on the
// Days screen", used by the dashboard's Corrections-needed list (6)
// to link each item straight to the day it's about.

let pendingRecordsDate = null;

export function goToRecordsDay(date) {
  pendingRecordsDate = date;
  location.hash = "#records";
}

export function consumePendingRecordsDate() {
  const d = pendingRecordsDate;
  pendingRecordsDate = null;
  return d;
}
