import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.110.0";
import {
  isCheckoutLaunchApproved,
  normalizeUgandaMobileNumber,
  obPayTransactionStatus,
} from "./verification.ts";

const cors = {
  "Access-Control-Allow-Origin": "https://world-inc-dev.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

type JsonRecord = Record<string, unknown>;

function isRecord(value: unknown): value is JsonRecord {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

async function sha256Hex(value: string) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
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

async function readBoundedBody(req: Request, maxBytes: number): Promise<string> {
  const reader = req.body?.getReader();
  if (!reader) return "";
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const chunk = await reader.read();
    if (chunk.done) break;
    total += chunk.value.byteLength;
    if (total > maxBytes) {
      await reader.cancel();
      throw new RangeError("Request is too large.");
    }
    chunks.push(chunk.value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(bytes);
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Sign in to continue." }, 401);
  if (Number(req.headers.get("content-length") || 0) > 16_384) {
    return json({ error: "Request is too large." }, 413);
  }

  const url = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
  if (!url || !anonKey || !serviceKey) {
    console.error("Marketplace checkout is missing server configuration.");
    return json({ error: "Marketplace payments are temporarily unavailable." }, 503);
  }

  const callerClient = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: "Bearer " + token } },
  });
  const { data: callerData, error: callerError } = await callerClient.auth.getUser(token);
  const caller = callerData?.user;
  if (callerError || !caller) return json({ error: "Your session is invalid. Sign in again." }, 401);
  const callerId = caller.id;

  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const rateDigest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode("marketplace-checkout:" + caller.id + ":" + serviceKey),
  );
  const rateHash = Array.from(new Uint8Array(rateDigest), (byte) => byte.toString(16).padStart(2, "0")).join("");
  const { data: allowed, error: rateError } = await admin.rpc("consume_edge_rate_limit", {
    p_key_hash: rateHash,
    p_limit: 12,
    p_window_seconds: 900,
  });
  if (rateError) {
    console.error("Marketplace rate limit failed:", rateError.message);
    return json({ error: "Marketplace payments are temporarily unavailable." }, 503);
  }
  if (allowed !== true) return json({ error: "Too many marketplace payment attempts. Try again later." }, 429);

  let body: JsonRecord;
  try {
    const parsed: unknown = JSON.parse(await readBoundedBody(req, 16_384));
    if (!isRecord(parsed)) return json({ error: "Request body must be an object." }, 400);
    body = parsed;
  } catch (error) {
    return json(
      { error: error instanceof RangeError ? error.message : "Request body must be valid JSON." },
      error instanceof RangeError ? 413 : 400,
    );
  }

  if (body.action === "collect" &&
      !isCheckoutLaunchApproved(
        Deno.env.get("MARKETPLACE_CHECKOUT_ENABLED"),
        Deno.env.get("MARKETPLACE_CHECKOUT_LIVE_APPROVED"),
      )) {
    return json({ error: "Marketplace checkout is not enabled for live collections yet." }, 503);
  }

  async function checkOrder(orderId: string) {
    const { data: order, error: orderError } = await admin.from("marketplace_orders")
      .select("id,customer_id,order_number,total_amount,currency,payment_status,status")
      .eq("id", orderId)
      .eq("customer_id", callerId)
      .maybeSingle();
    if (orderError) {
      console.error("Marketplace order lookup failed:", orderError.message);
      return json({ error: "Order status could not be loaded." }, 503);
    }
    if (!order) return json({ error: "Marketplace order not found." }, 404);
    const { data: payment, error: paymentError } = await admin.from("marketplace_payments")
      .select("provider_reference,expected_amount,currency,status")
      .eq("order_id", order.id)
      .eq("provider", "ObPay")
      .maybeSingle();
    if (paymentError) {
      console.error("Marketplace payment lookup failed:", paymentError.message);
      return json({ error: "Payment status could not be loaded." }, 503);
    }
    if (!payment || typeof payment.provider_reference !== "string") {
      console.error("Marketplace order has no matching ObPay payment record.");
      return json({ error: "Payment status could not be loaded." }, 503);
    }
    const reference = payment.provider_reference;
    const responseData = {
      ok: true,
      order_id: order.id,
      order_number: order.order_number,
      amount: Number(order.total_amount),
      currency: order.currency,
      reference,
      fulfillment_status: order.status,
    };
    const paymentStatus = String(payment.status || "").toLowerCase();
    if (["verified", "failed", "disputed", "refunded"].includes(paymentStatus)) {
      return json({ ...responseData, status: paymentStatus });
    }
    if (!obpaySecret) {
      console.error("Marketplace status lookup is missing the ObPay API key.");
      return json({ error: "Marketplace payment checks are temporarily unavailable." }, 503);
    }

    let response: Response;
    let responseText: string;
    try {
      const lookup = await fetchWithTimeout(
        "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(reference),
        { headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" } },
        8000,
      );
      response = lookup.response;
      responseText = lookup.bodyText;
    } catch (error) {
      console.warn("Marketplace provider status check failed:", error instanceof Error ? error.message : "Provider unavailable.");
      return json({ ...responseData, status: "pending", message: "Payment is not confirmed yet. Check again shortly." });
    }
    let lookupBody: unknown = {};
    try {
      const parsed: unknown = JSON.parse(responseText);
      lookupBody = parsed;
    } catch (error) {
      console.warn("Marketplace provider returned invalid status JSON:", error instanceof Error ? error.message : "Invalid JSON.");
      return json({ ...responseData, status: "pending", message: "Payment is not confirmed yet. Check again shortly." });
    }
    const providerStatus = obPayTransactionStatus(
      response.ok,
      lookupBody,
      reference,
      Number(payment.expected_amount),
      String(payment.currency || ""),
    );
    if (providerStatus === "pending") {
      return json({ ...responseData, status: "pending", message: "Payment is not confirmed yet. Check again shortly." });
    }
    const transaction = isRecord(lookupBody) && isRecord(lookupBody.data) ? lookupBody.data : {};
    const { data: processed, error: processError } = await admin.rpc("process_obpay_marketplace_webhook", {
      p_reference: reference,
      p_event: providerStatus === "success" ? "collection.success" : "collection.failed",
      p_status: providerStatus,
      p_amount: Number(transaction.amount),
      p_currency: String(transaction.currency || ""),
      p_provider_transaction_id: String(transaction.id || transaction.transaction_id || reference),
      p_payload_sha256: await sha256Hex(responseText),
    });
    if (processError) {
      console.error("Verified marketplace payment could not be recorded:", processError.message);
      return json({ error: "Verified payment status could not be recorded. Contact support with the payment reference." }, 503);
    }
    if (!isRecord(processed) || processed.success !== true ||
        !["verified", "failed"].includes(String(processed.payment_status || ""))) {
      console.error("Marketplace provider status returned an unexpected database result.");
      return json({ error: "Verified payment status could not be recorded. Contact support with the payment reference." }, 503);
    }
    return json({ ...responseData, status: processed.payment_status });
  }

  if (body.action === "check") {
    if (typeof body.order_id !== "string" || !/^[0-9a-f-]{36}$/i.test(body.order_id)) {
      return json({ error: "A valid order ID is required." }, 400);
    }
    return await checkOrder(body.order_id);
  }

  if (body.action !== "collect" || typeof body.listing_id !== "string" ||
      !/^[0-9a-f-]{36}$/i.test(body.listing_id) ||
      typeof body.idempotency_key !== "string" ||
      !/^[A-Za-z0-9._:-]{16,100}$/.test(body.idempotency_key) ||
      typeof body.quantity !== "number" || !Number.isSafeInteger(body.quantity) ||
      body.quantity < 1 || body.quantity > 20) {
    return json({ error: "A valid listing, quantity and checkout key are required." }, 400);
  }
  if (!obpaySecret) {
    console.error("Marketplace collection is missing the ObPay API key.");
    return json({ error: "Marketplace payments are temporarily unavailable." }, 503);
  }
  const payerPhone = normalizeUgandaMobileNumber(body.payer_phone);
  if (!payerPhone) {
    return json({ error: "Enter a valid Uganda mobile-money number." }, 400);
  }

  const { data: listing, error: listingError } = await admin.from("marketplace_listings")
    .select("listing_type,status,currency")
    .eq("id", body.listing_id)
    .maybeSingle();
  if (listingError) {
    console.error("Marketplace listing lookup failed:", listingError.message);
    return json({ error: "This listing could not be checked for checkout." }, 503);
  }
  if (!listing || listing.status !== "approved" || listing.currency !== "UGX") {
    return json({ error: "This listing is not available for Uganda mobile-money checkout." }, 400);
  }
  let shippingDetails: JsonRecord = {};
  if (listing.listing_type === "physical") {
    const rawShipping = isRecord(body.shipping_details) ? body.shipping_details : {};
    const recipientName = typeof rawShipping.recipient_name === "string"
      ? rawShipping.recipient_name.trim()
      : "";
    const address = typeof rawShipping.address === "string"
      ? rawShipping.address.trim()
      : "";
    const district = typeof rawShipping.district === "string"
      ? rawShipping.district.trim()
      : "";
    const deliveryPhone = normalizeUgandaMobileNumber(rawShipping.contact_phone);
    if (recipientName.length < 2 || recipientName.length > 100 || address.length < 10 ||
        address.length > 500 || district.length < 2 || district.length > 100 || !deliveryPhone) {
      return json({ error: "Complete valid delivery details for this physical listing." }, 400);
    }
    shippingDetails = {
      recipient_name: recipientName,
      address,
      district,
      contact_phone: deliveryPhone,
    };
  }

  const paymentReference = "GB-MP-" + crypto.randomUUID().toUpperCase();
  const { data: intent, error: intentError } = await admin.rpc("marketplace_create_checkout", {
    p_customer_id: callerId,
    p_listing_id: body.listing_id,
    p_quantity: body.quantity,
    p_idempotency_key: body.idempotency_key,
    p_payment_reference: paymentReference,
    p_shipping_details: shippingDetails,
  });
  if (intentError) {
    console.error("Marketplace checkout order creation failed:", intentError.message);
    return json({ error: "Marketplace order could not be created. Check the listing details and try again." }, 400);
  }
  if (!isRecord(intent) || intent.success !== true ||
      typeof intent.order_id !== "string" || typeof intent.payment_reference !== "string" ||
      !Number.isSafeInteger(Number(intent.amount)) || Number(intent.amount) <= 0 ||
      typeof intent.currency !== "string" || typeof intent.order_number !== "string") {
    console.error("Marketplace checkout RPC returned an invalid order intent.");
    return json({ error: "Marketplace order could not be prepared safely." }, 503);
  }
  const orderId = intent.order_id;
  const reference = intent.payment_reference;
  const amount = Number(intent.amount);
  const currency = intent.currency;
  const orderNumber = intent.order_number;
  if (intent.existing === true) return await checkOrder(orderId);

  const { data: profile, error: profileError } = await admin.from("profiles")
    .select("username,contact_email")
    .eq("id", caller.id)
    .maybeSingle();
  if (profileError) {
    console.warn("Marketplace payer profile lookup failed; using authenticated account details:", profileError.message);
  }

  let response: Response;
  let result: JsonRecord = {};
  try {
    const collection = await fetchWithTimeout("https://obpay.online/api/public/v1/collect", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + obpaySecret,
        "Content-Type": "application/json",
        Accept: "application/json",
      },
      body: JSON.stringify({
        reference,
        currency,
        amount,
        phone_number: payerPhone,
        customer_name: String(profile?.username || caller.user_metadata?.username || "GenZBag Marketplace Buyer"),
        customer_email: String(profile?.contact_email || caller.email || ""),
        callback_url: url.replace(/\/+$/, "") + "/functions/v1/obpay-webhook",
        description: "GenZBag Marketplace order",
        metadata: { marketplace_order_id: orderId, user_id: caller.id },
      }),
    }, 12_000);
    response = collection.response;
    const parsed: unknown = JSON.parse(collection.bodyText || "{}");
    if (isRecord(parsed)) result = parsed;
  } catch (error) {
    console.warn("Marketplace collection response was not received:", error instanceof Error ? error.message : "Provider unavailable.");
    return json({ ok: true, status: "pending", order_id: orderId, order_number: orderNumber, amount, currency, reference,
      message: "Payment status is uncertain. Check this order; do not start a second payment." }, 202);
  }

  if (!response.ok || result.success !== true) {
    console.warn("ObPay marketplace collection was not confirmed:", response.status, result.error || "Provider response was inconclusive.");
    if (response.status >= 400 && response.status < 500 &&
        ![408, 409, 425, 429].includes(response.status) && result.success === false) {
      return await checkOrder(orderId);
    }
    return json({ ok: true, status: "pending", order_id: orderId, order_number: orderNumber, amount, currency, reference,
      message: "Payment status is being checked. Check this order before trying again." }, 202);
  }
  return json({
    ok: true,
    status: "pending",
    order_id: orderId,
    order_number: orderNumber,
    amount,
    currency,
    reference,
    prompt_sent: isRecord(result.data) && result.data.prompt_sent === true,
    message: isRecord(result.data) && result.data.prompt_sent === true
      ? String(result.data.message || "Approve the payment prompt on your phone.")
      : "Payment request accepted. Check your phone and verify the status before trying again.",
  });
});
