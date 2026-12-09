// Phase 5 — Director dashboard data access. Kept separate from
// records.js/data.js, same reasoning as those two already being split
// by concern: this reads fn_dashboard_days()/fn_dashboard_header(),
// the two functions that are themselves the single calculation module
// behind every number this screen shows (approved days straight from
// v_daily_report, provisional days from fn_provisional_day_summary())
// — ground rule 4, "same numbers everywhere".

import { supabase } from "./supabase.js";

export async function fetchDashboardHeader() {
  const { data, error } = await supabase.rpc("fn_dashboard_header");
  if (error) throw error;
  return Array.isArray(data) ? data[0] : data;
}

export async function fetchDashboardDays(from, to, includeProvisional) {
  const { data, error } = await supabase.rpc("fn_dashboard_days", {
    p_from: from,
    p_to: to,
    p_include_provisional: !!includeProvisional,
  });
  if (error) throw error;
  return data ?? [];
}

// ---------------------------------------------------------------------------
// 5.4 — stock status and today's order suggestion
// ---------------------------------------------------------------------------

export async function fetchStockStatus() {
  const { data, error } = await supabase.rpc("fn_stock_status");
  if (error) throw error;
  return data ?? [];
}

export async function fetchOrderTodaySuggestion() {
  const { data, error } = await supabase.rpc("fn_order_today_suggestion");
  if (error) throw error;
  return data ?? [];
}

export async function fetchProjectedStockSeries() {
  const { data, error } = await supabase.rpc("fn_projected_stock_series");
  if (error) throw error;
  return data ?? [];
}

export async function fetchLatestFuelMoney() {
  const { data, error } = await supabase.from("fuel_money_entries").select("amount").order("entered_at", { ascending: false }).limit(1).maybeSingle();
  if (error) throw error;
  return data?.amount ?? 0;
}

export async function addFuelMoneyEntry(amount) {
  const { error } = await supabase.from("fuel_money_entries").insert({ amount });
  if (error) throw error;
}

// ---------------------------------------------------------------------------
// 5.5 — cash and banking, 5.6 — debtors and credit
// ---------------------------------------------------------------------------

export async function fetchCashDays(from, to, includeProvisional) {
  const { data, error } = await supabase.rpc("fn_cash_days", {
    p_from: from, p_to: to, p_include_provisional: !!includeProvisional,
  });
  if (error) throw error;
  return data ?? [];
}

export async function fetchWendiSummary(from, to) {
  const { data, error } = await supabase.rpc("fn_wendi_summary", { p_from: from, p_to: to });
  if (error) throw error;
  return Array.isArray(data) ? data[0] : data;
}

export async function fetchDebtors(from, to, includeProvisional) {
  const { data, error } = await supabase.rpc("fn_debtors", {
    p_from: from, p_to: to, p_include_provisional: !!includeProvisional,
  });
  if (error) throw error;
  return data ?? [];
}

export async function fetchKayungaBilling() {
  const { data, error } = await supabase.rpc("fn_kayunga_billing");
  if (error) throw error;
  return Array.isArray(data) ? data[0] : data;
}

// ---------------------------------------------------------------------------
// 5.7 — stock variance and leakage
// ---------------------------------------------------------------------------

export async function fetchStockVarianceSummary(from, to) {
  const { data, error } = await supabase.rpc("fn_stock_variance_summary", { p_from: from, p_to: to });
  if (error) throw error;
  return data ?? [];
}

export async function fetchDeliveryShortfallClaims(from, to) {
  const { data, error } = await supabase.rpc("fn_delivery_shortfall_claims", { p_from: from, p_to: to });
  if (error) throw error;
  return data ?? [];
}

export async function fetchTopLossDays(from, to, limit = 5) {
  const { data, error } = await supabase.rpc("fn_top_loss_days", { p_from: from, p_to: to, p_limit: limit });
  if (error) throw error;
  return data ?? [];
}

// ---------------------------------------------------------------------------
// 5.9 — data health
// ---------------------------------------------------------------------------

export async function fetchDataHealthDays(from, to) {
  const { data, error } = await supabase.rpc("fn_data_health_days", { p_from: from, p_to: to });
  if (error) throw error;
  return data ?? [];
}

export async function fetchTimelinessSummary(from, to) {
  const { data, error } = await supabase.rpc("fn_timeliness_summary", { p_from: from, p_to: to });
  if (error) throw error;
  return Array.isArray(data) ? data[0] : data;
}

export async function fetchRecallsAndReturns(from, to) {
  const { data, error } = await supabase.rpc("fn_recalls_and_returns", { p_from: from, p_to: to });
  if (error) throw error;
  return data ?? [];
}

// ---------------------------------------------------------------------------
// Phase 6 — "Corrections needed" resolution check. A plain table read,
// not an RPC: status/edited_after_submit are the same two columns the
// Days inbox already reads directly, under the same RLS.
// ---------------------------------------------------------------------------

export async function fetchDayRecordStatuses(dates) {
  const { data, error } = await supabase
    .from("day_records")
    .select("trading_date, status, edited_after_submit")
    .in("trading_date", dates);
  if (error) throw error;
  return data ?? [];
}
