import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "https://world-inc-dev.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" } });
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  try {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "Sign in to continue." }, 401);
    const url = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !anonKey || !serviceKey) return json({ error: "Marketplace fulfilment service is not configured." }, 503);

    const callerClient = createClient(url, anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: authData, error: authError } = await callerClient.auth.getUser(token);
    const caller = authData?.user;
    if (authError || !caller) return json({ error: "Your session is invalid. Sign in again." }, 401);

    const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode("marketplace-fulfilment:" + caller.id + ":" + serviceKey));
    const rateKey = Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, "0")).join("");
    const { data: allowed, error: rateError } = await admin.rpc("consume_edge_rate_limit", {
      p_key_hash: rateKey, p_limit: 60, p_window_seconds: 900,
    });
    if (rateError) return json({ error: "Marketplace service is temporarily unavailable." }, 503);
    if (allowed !== true) return json({ error: "Too many Marketplace updates. Wait and try again." }, 429);

    const declaredLength = Number(req.headers.get("content-length") || 0);
    if (declaredLength > 8192) return json({ error: "Request is too large." }, 413);
    const body = await req.json();
    const action = String(body?.action || "");
    const itemId = String(body?.order_item_id || "");
    if (!UUID.test(itemId)) return json({ error: "A valid order item is required." }, 400);

    if (action === "get_shipping_details") {
      const { data: item, error: itemError } = await admin.from("marketplace_order_items")
        .select("id,order_id,seller_id,listing_type").eq("id", itemId).maybeSingle();
      if (itemError || !item) return json({ error: "Order item was not found." }, 404);
      if (item.seller_id !== caller.id || item.listing_type !== "physical") {
        return json({ error: "You are not authorised to view these delivery details." }, 403);
      }
      const { data: order, error: orderError } = await admin.from("marketplace_orders")
        .select("customer_id,payment_status,shipping_details").eq("id", item.order_id).maybeSingle();
      if (orderError || !order || !["verified", "partially_refunded"].includes(order.payment_status)) {
        return json({ error: "Verified paid order details are unavailable." }, 409);
      }
      const details = order.shipping_details && typeof order.shipping_details === "object" ? order.shipping_details : {};
      return json({ ok: true, shipping_details: {
        recipient_name: String(details.recipient_name || ""),
        address: String(details.address || ""),
        district: String(details.district || ""),
        contact_phone: String(details.contact_phone || ""),
      }});
    }

    if (action === "update_fulfilment") {
      const nextStatus = String(body?.next_status || "");
      const note = String(body?.seller_note || "").trim().slice(0, 1000);
      if (!["processing", "dispatched", "delivered", "submitted"].includes(nextStatus)) {
        return json({ error: "Invalid fulfilment update." }, 400);
      }
      const { data, error } = await admin.rpc("marketplace_update_item_fulfilment", {
        p_actor_id: caller.id,
        p_order_item_id: itemId,
        p_next_status: nextStatus,
        p_seller_note: note || null,
      });
      if (error) return json({ error: error.message || "Order fulfilment could not be updated." }, 400);
      return json({ ok: true, result: Array.isArray(data) ? data[0] : data, message: "Order fulfilment updated." });
    }

    if (action === "confirm_completion") {
      const { data, error } = await admin.rpc("marketplace_confirm_item_completion", {
        p_actor_id: caller.id,
        p_order_item_id: itemId,
      });
      if (error) return json({ error: error.message || "Order completion could not be confirmed." }, 400);
      return json({ ok: true, result: Array.isArray(data) ? data[0] : data, message: "Completion confirmed and seller earnings released to the Marketplace ledger." });
    }

    if (action === "request_withdrawal") {
      const amount = Number(body?.amount);
      const currency = String(body?.currency || "").trim().toUpperCase();
      const payoutMethod = String(body?.payout_method || "");
      const details = body?.payout_details && typeof body.payout_details === "object" && !Array.isArray(body.payout_details)
        ? body.payout_details : {};
      if (!Number.isSafeInteger(amount) || amount <= 0 || !/^[A-Z]{3}$/.test(currency)) {
        return json({ error: "Enter a valid whole-number amount and currency." }, 400);
      }
      if (!["mobile_money", "bank"].includes(payoutMethod)) return json({ error: "Choose a supported payout method." }, 400);
      const { data, error } = await admin.rpc("marketplace_request_seller_withdrawal", {
        p_actor_id: caller.id,
        p_amount: amount,
        p_currency: currency,
        p_payout_method: payoutMethod,
        p_payout_details: details,
      });
      if (error) return json({ error: error.message || "Marketplace payout request could not be submitted." }, 400);
      return json({ ok: true, result: Array.isArray(data) ? data[0] : data, message: "Payout request submitted and funds reserved for admin review." });
    }

    if (action === "open_dispute") {
      const reason = String(body?.reason || "");
      const description = String(body?.description || "").trim();
      if (!["not_received", "not_as_described", "damaged", "wrong_item", "digital_access", "service_issue", "other"].includes(reason) ||
          description.length < 10 || description.length > 2000) {
        return json({ error: "Choose a reason and describe the issue in 10 to 2000 characters." }, 400);
      }
      const { data, error } = await admin.rpc("marketplace_open_dispute", {
        p_actor_id: caller.id, p_order_item_id: itemId, p_reason: reason, p_description: description,
      });
      if (error) return json({ error: error.message || "Marketplace dispute could not be opened." }, 400);
      return json({ ok: true, result: data, message: "Dispute opened for admin review. The order is now on hold." });
    }

    if (action === "seller_respond_dispute") {
      const disputeId = String(body?.dispute_id || "");
      const response = String(body?.response || "").trim();
      if (!UUID.test(disputeId) || response.length < 10 || response.length > 2000) {
        return json({ error: "Enter a valid dispute and a response between 10 and 2000 characters." }, 400);
      }
      const { data, error } = await admin.rpc("marketplace_seller_respond_dispute", {
        p_actor_id: caller.id, p_dispute_id: disputeId, p_response: response,
      });
      if (error) return json({ error: error.message || "Dispute response could not be saved." }, 400);
      return json({ ok: true, result: data, message: "Seller response submitted for admin review." });
    }

    return json({ error: "Unsupported Marketplace fulfilment action." }, 400);
  } catch (error) {
    console.error("Marketplace fulfilment error:", error instanceof Error ? error.message : error);
    return json({ error: error instanceof Error ? error.message : "Unexpected Marketplace service error." }, 500);
  }
});