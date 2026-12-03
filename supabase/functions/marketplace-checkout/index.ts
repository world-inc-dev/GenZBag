import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.110.0";

const cors = {
  "Access-Control-Allow-Origin": "https://world-inc-dev.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
});

function getSecureCheckoutUrl(value: unknown): string | null {
  if (typeof value !== "string" || value.length > 2048) return null;
  try {
    const checkoutUrl = new URL(value);
    if (checkoutUrl.protocol !== "https:" || !checkoutUrl.hostname ||
        checkoutUrl.username || checkoutUrl.password) return null;
    return checkoutUrl.href;
  } catch {
    return null;
  }
}

async function fetchWithTimeout(
  input: string,
  init: RequestInit,
  timeoutMs: number,
): Promise<{ response: Response; bodyText: string }> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const response = await fetch(input, { ...init, signal: controller.signal });
    return { response, bodyText: await response.text() };
  } finally {
    clearTimeout(timeout);
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);
  try {
    const length = Number(req.headers.get("content-length") || 0);
    if (length > 8192) return json({ error: "Request is too large." }, 413);
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "Sign in to check out." }, 401);
    const url = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
    const checkoutEnabled = Deno.env.get("MARKETPLACE_CHECKOUT_ENABLED") === "true";
    if (!checkoutEnabled) return json({ error: "Marketplace checkout is temporarily closed while payment and fulfilment checks are completed." }, 503);
    if (!url || !anonKey || !serviceKey || !obpaySecret) return json({ error: "Marketplace checkout is not configured yet." }, 503);

    const callerClient = createClient(url, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { Authorization: "Bearer " + token } },
    });
    const { data: authData, error: authError } = await callerClient.auth.getUser(token);
    const caller = authData?.user;
    if (authError || !caller) return json({ error: "Your session is invalid. Sign in again." }, 401);

    const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const rateBytes = new TextEncoder().encode("marketplace-checkout:" + caller.id + ":" + serviceKey);
    const rateDigest = await crypto.subtle.digest("SHA-256", rateBytes);
    const rateHash = Array.from(new Uint8Array(rateDigest)).map((b) => b.toString(16).padStart(2, "0")).join("");
    const { data: allowed, error: rateError } = await admin.rpc("consume_edge_rate_limit", {
      p_key_hash: rateHash, p_limit: 12, p_window_seconds: 900,
    });
    if (rateError || allowed !== true) return json({ error: rateError ? "Checkout is temporarily unavailable." : "Too many checkout attempts. Try again later." }, rateError ? 503 : 429);

    const body = await req.json();
    const listingId = String(body?.listing_id || "");
    const quantity = Number(body?.quantity || 1);
    const payerPhone = String(body?.payer_phone || "").trim();
    const idempotencyKey = String(body?.idempotency_key || "");
    const shipping = body?.shipping_details && typeof body.shipping_details === "object" && !Array.isArray(body.shipping_details) ? body.shipping_details : {};
    if (!/^[0-9a-f-]{36}$/i.test(listingId) || !Number.isInteger(quantity) || quantity < 1 || quantity > 20 ||
        !/^[0-9a-f-]{36}$/i.test(idempotencyKey) || !/^(?:\+?256|0)?[0-9]{9,12}$/.test(payerPhone)) {
      return json({ error: "Enter a valid listing, quantity, and mobile-money phone number." }, 400);
    }

    const { data: listingMeta, error: listingMetaError } = await admin.from("marketplace_listings")
      .select("listing_type").eq("id", listingId).maybeSingle();
    if (listingMetaError || !listingMeta) return json({ error: "Marketplace listing was not found." }, 404);
    if (listingMeta.listing_type === "physical") {
      const recipient = String(shipping.recipient_name || "").trim();
      const address = String(shipping.address || "").trim();
      const district = String(shipping.district || "").trim();
      const deliveryPhone = String(shipping.contact_phone || "").trim();
      if (recipient.length < 2 || recipient.length > 100 || address.length < 10 || address.length > 500 ||
          district.length < 2 || district.length > 100 || !/^(?:\+?256|0)?[0-9]{9,12}$/.test(deliveryPhone)) {
        return json({ error: "Physical orders require the recipient name, full delivery address, district/city and a valid delivery phone number." }, 400);
      }
    }

    const reference = "GB-MP-" + crypto.randomUUID().toUpperCase();
    const { data: created, error: createError } = await admin.rpc("marketplace_create_checkout", {
      p_customer_id: caller.id, p_listing_id: listingId, p_quantity: quantity,
      p_idempotency_key: idempotencyKey, p_payment_reference: reference, p_shipping_details: shipping,
    });
    if (createError || !created?.success) {
      console.error("Marketplace order creation failed:", createError?.message || "no order returned");
      return json({ error: createError?.message || "The order could not be created." }, 400);
    }

    const paymentReference = String(created.payment_reference || reference);
    const { data: payment, error: paymentError } = await admin.from("marketplace_payments")
      .select("status,expected_amount,currency,order_id").eq("provider_reference", paymentReference)
      .eq("customer_id", caller.id).maybeSingle();
    if (paymentError || !payment) return json({ error: "The payment record could not be loaded." }, 503);
    if (created.existing || payment.status !== "initiating") {
      return json({
        ok: true, status: payment.status, order_id: created.order_id, order_number: created.order_number,
        reference: paymentReference, amount: Number(payment.expected_amount), currency: payment.currency,
        message: payment.status === "verified" ? "Payment already verified." : "This checkout is already in progress. Do not start another payment.",
      });
    }

    const { data: profile } = await admin.from("profiles").select("username,contact_email").eq("id", caller.id).maybeSingle();
    const customerName = String(profile?.username || caller.user_metadata?.username || "GenZBag Member").trim();
    const customerEmail = String(profile?.contact_email || caller.email || "").trim();
    let response: Response;
    let result: any;
    try {
      const collection = await fetchWithTimeout("https://obpay.online/api/public/v1/collect", {
        method: "POST",
        headers: { Authorization: "Bearer " + obpaySecret, "Content-Type": "application/json", Accept: "application/json" },
        body: JSON.stringify({
          reference: paymentReference, currency: "UGX", amount: Number(payment.expected_amount),
          phone_number: payerPhone, customer_name: customerName, customer_email: customerEmail,
          callback_url: url.replace(/\/+$/, "") + "/functions/v1/obpay-webhook",
          description: "GenZBag Marketplace order " + String(created.order_number),
          metadata: { marketplace_order_id: created.order_id, customer_id: caller.id },
        }),
      }, 20_000);
      response = collection.response;
      try {
        result = JSON.parse(collection.bodyText);
      } catch {
        result = {};
      }
    } catch {
      await admin.rpc("record_obpay_marketplace_collection_response", {
        p_reference: paymentReference, p_status: "pending", p_failure_reason: "Provider response uncertain",
      });
      return json({
        ok: true, status: "pending", order_id: created.order_id, order_number: created.order_number,
        reference: paymentReference, amount: Number(payment.expected_amount), currency: "UGX",
        message: "Payment request outcome is being checked. Do not retry or send another payment.",
      }, 202);
    }

    if (response.status === 202 || response.status === 409 || response.status === 429 || response.status >= 500) {
      await admin.rpc("record_obpay_marketplace_collection_response", {
        p_reference: paymentReference, p_status: "pending", p_failure_reason: String(result?.error || "Provider processing"),
      });
      return json({
        ok: true, status: "pending", order_id: created.order_id, order_number: created.order_number,
        reference: paymentReference, amount: Number(payment.expected_amount), currency: "UGX",
        prompt_sent: result?.data?.prompt_sent === true,
        checkout_url: getSecureCheckoutUrl(result?.data?.checkout_url),
        message: String(result?.data?.message || (result?.data?.prompt_sent === true
          ? "Approve the Mobile Money prompt on your phone. Do not initiate another payment."
          : "ObPay has not confirmed a phone prompt. Check the payment status; do not initiate another payment.")),
      }, 202);
    }
    if (!response.ok || result?.success !== true) {
      await admin.rpc("record_obpay_marketplace_collection_response", {
        p_reference: paymentReference, p_status: "failed", p_failure_reason: String(result?.error || "ObPay rejected collection"),
      });
      return json({ error: "ObPay could not start this payment. No order payment was recorded.", status: "failed" }, 400);
    }
    await admin.rpc("record_obpay_marketplace_collection_response", {
      p_reference: paymentReference, p_status: "pending", p_failure_reason: null,
    });
    return json({
      ok: true, status: "pending", order_id: created.order_id, order_number: created.order_number,
      reference: paymentReference, amount: Number(payment.expected_amount), currency: "UGX",
      prompt_sent: result?.data?.prompt_sent === true,
      checkout_url: getSecureCheckoutUrl(result?.data?.checkout_url),
      message: String(result?.data?.message || (result?.data?.prompt_sent === true
        ? "Approve the Mobile Money prompt on your phone."
        : "ObPay has not confirmed a phone prompt. Check the payment status; do not retry.")),
    });
  } catch (error) {
    console.error("Marketplace checkout failed:", error);
    return json({ error: error instanceof Error ? error.message : "Marketplace checkout is temporarily unavailable." }, 500);
  }
});