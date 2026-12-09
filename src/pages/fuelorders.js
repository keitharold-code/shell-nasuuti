// Phase 4 — Fuel orders: add/edit/cancel orders, and the delivery-
// matching suggestion the director confirms. Director-only, same as
// the rest of the admin plane; RLS on fuel_orders enforces this
// independently of the tab being hidden (see app.js's TABS gating).

import { PRODUCTS } from "../lib/calc.js";
import { num, has, ugx, lit, dmy, iso } from "../lib/format.js";
import {
  listOpenFuelOrders, listUnmatchedDeliveries, listAllFuelOrders,
  addFuelOrder, updateFuelOrder, cancelFuelOrder, confirmFuelOrderMatch,
} from "../lib/records.js";
import { fetchLatestFuelMoney, addFuelMoneyEntry } from "../lib/dashboard.js";
import { toast } from "../lib/toast.js";

const PRODUCT_LABEL = Object.fromEntries(PRODUCTS.map((p) => [p.k, p.label]));
const STATUS_LABEL = { paid: "Paid", dispatched: "Dispatched", delivered: "Delivered", cancelled: "Cancelled" };

let openOrders = [];
let unmatched = [];
let allOrders = [];
let showAll = false;

function $(root, id) {
  return root.querySelector("#" + id);
}

function openOrdersTableHtml() {
  let h =
    "<thead><tr><th>Order date</th><th>Product</th><th>Litres</th><th>Amount paid</th><th>Vivo ref</th><th>Status</th><th>Days open</th><th>Notes</th><th></th></tr></thead><tbody>";
  if (!openOrders.length) h += '<tr><td colspan="9" class="empty">No open orders.</td></tr>';
  openOrders.forEach((o) => {
    h +=
      `<tr style="cursor:default${o.flagged ? ";background:#fff3e0" : ""}"><td>${dmy(o.order_date)}</td>` +
      `<td>${PRODUCT_LABEL[o.product] || o.product}</td><td>${lit(o.litres)}</td><td>${ugx(o.amount_paid)}</td>` +
      `<td>${o.vivo_ref || ""}</td><td>${STATUS_LABEL[o.status] || o.status}</td>` +
      `<td>${o.days_open}${o.flagged ? " ⚠" : ""}</td><td>${o.notes || ""}</td>` +
      `<td><button class="btn" data-dispatch="${o.id}" style="padding:4px 10px" ${o.status === "dispatched" ? "disabled" : ""}>Mark dispatched</button> ` +
      `<button class="btn danger" data-cancel="${o.id}" style="padding:4px 10px">Cancel</button></td></tr>`;
  });
  return h + "</tbody>";
}

function allOrdersTableHtml() {
  let h = "<thead><tr><th>Order date</th><th>Product</th><th>Litres</th><th>Amount paid</th><th>Vivo ref</th><th>Status</th><th>Delivered on</th><th>Notes</th></tr></thead><tbody>";
  if (!allOrders.length) h += '<tr><td colspan="8" class="empty">No orders yet.</td></tr>';
  allOrders.forEach((o) => {
    h +=
      `<tr style="cursor:default"><td>${dmy(o.order_date)}</td><td>${PRODUCT_LABEL[o.product] || o.product}</td>` +
      `<td>${lit(o.litres)}</td><td>${ugx(o.amount_paid)}</td><td>${o.vivo_ref || ""}</td>` +
      `<td>${STATUS_LABEL[o.status] || o.status}</td><td>${o.delivered_on ? dmy(o.delivered_on) : ""}</td><td>${o.notes || ""}</td></tr>`;
  });
  return h + "</tbody>";
}

function unmatchedTableHtml() {
  let h =
    "<thead><tr><th>Delivery date</th><th>Product</th><th>Invoiced L</th><th>Truck</th><th>Suggested match</th><th>Days open</th><th></th></tr></thead><tbody>";
  if (!unmatched.length) h += '<tr><td colspan="7" class="empty">Every delivery is matched to an order.</td></tr>';
  unmatched.forEach((d) => {
    const suggestion = d.suggested_order_id
      ? `Order from ${dmy(d.suggested_order_date)} (#${d.suggested_order_id})`
      : '<span class="hint">No open order for this product</span>';
    h +=
      `<tr style="cursor:default${d.flagged ? ";background:#fff3e0" : ""}"><td>${dmy(d.trading_date)}</td>` +
      `<td>${PRODUCT_LABEL[d.product] || d.product}</td><td>${lit(d.invoiced_litres)}</td><td>${d.truck_reg || ""}</td>` +
      `<td>${suggestion}</td><td>${d.days_open}${d.flagged ? " ⚠" : ""}</td>` +
      `<td>${d.suggested_order_id ? `<button class="btn primary" data-confirm-order="${d.suggested_order_id}" data-confirm-delivery="${d.delivery_id}" style="padding:4px 10px">Confirm match</button>` : ""}</td></tr>`;
  });
  return h + "</tbody>";
}

function build(root) {
  root.innerHTML = `
    <section class="block">
      <h2>Fuel money <small>drives the Dashboard's target cover (5.4)</small></h2>
      <p class="hint" style="margin-top:0">5 days' cover below UGX 250m, 6 days 250–300m, 8 days at 300m+. Pre-filled with the last figure entered.</p>
      <div class="admin-grid">
        <label class="f">Fuel money (UGX)<input type="number" step="any" inputmode="decimal" id="fm-amount"></label>
      </div>
      <button class="btn primary" id="saveFuelMoneyBtn">Save</button>
    </section>

    <section class="block">
      <h2>Order today</h2>
      <p class="hint" style="margin-top:0">A 5,000 L load per product block. Record it here the moment it's paid, so the matching below can find it once the truck arrives.</p>
      <div class="admin-grid">
        <label class="f">Order date<input type="date" id="fo-date"></label>
        <label class="f">Product<select id="fo-product">${PRODUCTS.map((p) => `<option value="${p.k}">${p.label}</option>`).join("")}</select></label>
        <label class="f">Litres<input type="number" step="5000" inputmode="numeric" id="fo-litres" placeholder="5000"></label>
        <label class="f">Amount paid<input type="number" step="any" inputmode="decimal" id="fo-amount"></label>
        <label class="f">Vivo ref<input type="text" id="fo-ref"></label>
        <label class="f">Notes<input type="text" id="fo-notes"></label>
      </div>
      <button class="btn primary" id="addOrderBtn">Record order</button>
    </section>

    <section class="block">
      <h2>Unmatched deliveries <small>suggested match is the oldest open order for that product</small></h2>
      <div class="tscroll"><table id="unmatchedTable"></table></div>
    </section>

    <section class="block">
      <h2>Open orders</h2>
      <div class="tscroll"><table id="openOrdersTable"></table></div>
    </section>

    <section class="block">
      <h2>All orders <small id="allOrdersToggleWrap"><button class="btn" id="toggleAllBtn" style="padding:4px 10px">Show history</button></small></h2>
      <div class="tscroll" id="allOrdersWrap" style="display:none"><table id="allOrdersTable"></table></div>
    </section>
  `;

  $(root, "addOrderBtn").addEventListener("click", () => onAddOrder(root));
  $(root, "openOrdersTable").addEventListener("click", (e) => {
    const cancelId = e.target.dataset.cancel;
    const dispatchId = e.target.dataset.dispatch;
    if (cancelId) onCancelOrder(root, Number(cancelId));
    if (dispatchId) onDispatchOrder(root, Number(dispatchId));
  });
  $(root, "unmatchedTable").addEventListener("click", (e) => {
    const orderId = e.target.dataset.confirmOrder;
    const deliveryId = e.target.dataset.confirmDelivery;
    if (orderId && deliveryId) onConfirmMatch(root, Number(orderId), Number(deliveryId));
  });
  $(root, "toggleAllBtn").addEventListener("click", () => onToggleAll(root));
  $(root, "saveFuelMoneyBtn").addEventListener("click", () => onSaveFuelMoney(root));

  $(root, "fo-date").value = iso(new Date());
}

async function loadAll(root) {
  try {
    [openOrders, unmatched] = await Promise.all([listOpenFuelOrders(), listUnmatchedDeliveries()]);
  } catch (err) {
    toast("Couldn't load fuel orders: " + (err.message || ""));
    return;
  }
  const fmEl = $(root, "fm-amount");
  if (fmEl && document.activeElement !== fmEl && !fmEl.value) {
    try {
      fmEl.value = await fetchLatestFuelMoney();
    } catch (err) {
      toast("Couldn't load fuel money: " + (err.message || ""));
    }
  }
  $(root, "openOrdersTable").innerHTML = openOrdersTableHtml();
  $(root, "unmatchedTable").innerHTML = unmatchedTableHtml();
  if (showAll) {
    try {
      allOrders = await listAllFuelOrders();
    } catch (err) {
      toast("Couldn't load order history: " + (err.message || ""));
    }
    $(root, "allOrdersTable").innerHTML = allOrdersTableHtml();
  }
}

async function onAddOrder(root) {
  const order_date = $(root, "fo-date").value;
  const product = $(root, "fo-product").value;
  const litres = $(root, "fo-litres").value;
  if (!order_date || !has(litres)) {
    toast("Pick the order date and litres.");
    return;
  }
  if (num(litres) % 5000 !== 0) {
    toast("Litres must be a multiple of 5,000.");
    return;
  }
  try {
    await addFuelOrder({
      order_date,
      product,
      litres: num(litres),
      amount_paid: has($(root, "fo-amount").value) ? num($(root, "fo-amount").value) : null,
      vivo_ref: $(root, "fo-ref").value || null,
      notes: $(root, "fo-notes").value || null,
    });
    $(root, "fo-litres").value = "";
    $(root, "fo-amount").value = "";
    $(root, "fo-ref").value = "";
    $(root, "fo-notes").value = "";
    toast("Order recorded.");
    await loadAll(root);
  } catch (err) {
    toast("Couldn't record the order: " + (err.message || ""));
  }
}

async function onDispatchOrder(root, id) {
  try {
    await updateFuelOrder(id, { status: "dispatched" });
    toast("Marked dispatched.");
    await loadAll(root);
  } catch (err) {
    toast("Couldn't update the order: " + (err.message || ""));
  }
}

async function onCancelOrder(root, id) {
  if (!confirm("Cancel this order?")) return;
  try {
    await cancelFuelOrder(id);
    toast("Order cancelled.");
    await loadAll(root);
  } catch (err) {
    toast("Couldn't cancel the order: " + (err.message || ""));
  }
}

async function onConfirmMatch(root, orderId, deliveryId) {
  try {
    await confirmFuelOrderMatch(orderId, deliveryId);
    toast("Match confirmed — order marked delivered.");
    await loadAll(root);
  } catch (err) {
    toast("Couldn't confirm the match: " + (err.message || ""));
  }
}

async function onToggleAll(root) {
  showAll = !showAll;
  $(root, "toggleAllBtn").textContent = showAll ? "Hide history" : "Show history";
  $(root, "allOrdersWrap").style.display = showAll ? "" : "none";
  if (showAll) await loadAll(root);
}

async function onSaveFuelMoney(root) {
  const amount = $(root, "fm-amount").value;
  if (!has(amount)) {
    toast("Enter the fuel money figure.");
    return;
  }
  try {
    await addFuelMoneyEntry(num(amount));
    toast("Fuel money saved.");
  } catch (err) {
    toast("Couldn't save: " + (err.message || ""));
  }
}

export function renderFuelOrders(root) {
  const needsBuild = root.dataset.activePage !== "fuelorders" || !root.querySelector("#openOrdersTable");
  if (needsBuild) {
    build(root);
    root.dataset.activePage = "fuelorders";
  }
  loadAll(root);
}
