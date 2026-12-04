import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.110.0";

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

  // Fail closed: Marketplace collections stay disabled while GenZBag is in test mode.
  // Keep order-status checks and already-authorized download handling available.
  if (body.action === "collect") {
    return json({ error: "Marketplace payment collection is disabled while the platform remains in test mode." }, 503);
  }

  if (body.action === "download") {
    if (typeof body.order_id !== "string" || !/^[0-9a-f-]{36}$/i.test(body.order_id)) {
      return json({ error: "A valid paid order ID is required." }, 400);
    }
    const { data: order, error: orderError } = await admin.from("marketplace_orders")
      .select("id,product_id")
      .eq("id", body.order_id)
      .eq("buyer_id", caller.id)
      .eq("payment_status", "confirmed")
      .in("fulfillment_status", ["awaiting_delivery", "completed"])
      .maybeSingle();
    if (orderError) {
      console.error("Marketplace download order lookup failed:", orderError.message);
      return json({ error: "Download access could not be verified." }, 503);
    }
    if (!order) return json({ error: "Only a confirmed, paid order can access its digital product." }, 403);
    const { data: product, error: productError } = await admin.from("marketplace_products")
      .select("product_type,digital_object_path")
      .eq("id", order.product_id)
      .maybeSingle();
    if (productError) {
      console.error("Marketplace digital product lookup failed:", productError.message);
      return json({ error: "Digital download access could not be loaded." }, 503);
    }
    if (product?.product_type !== "digital" || !product.digital_object_path) {
      return json({ error: "This order does not have an available digital download." }, 404);
    }
    const { data: signed, error: signedError } = await admin.storage
      .from("marketplace-digital-products")
      .createSignedUrl(product.digital_object_path, 300);
    if (signedError || !signed?.signedUrl) {
      console.error("Marketplace signed download URL failed:", signedError?.message || "No URL returned.");
      return json({ error: "The digital download is temporarily unavailable." }, 503);
    }
    return json({ ok: true, download_url: signed.signedUrl, expires_in: 300 });
  }

  async function checkOrder(orderId: string) {
    const { data: order, error: orderError } = await admin.from("marketplace_orders")
      .select("id,buyer_id,transaction_reference,gross_amount,currency,payment_status,fulfillment_status")
      .eq("id", orderId)
      .eq("buyer_id", callerId)
      .maybeSingle();
    if (orderError) {
      console.error("Marketplace order lookup failed:", orderError.message);
      return json({ error: "Order status could not be loaded." }, 503);
    }
    if (!order) return json({ error: "Marketplace order not found." }, 404);
    if (order.payment_status === "confirmed" || order.payment_status === "failed" ||
        order.payment_status === "disputed" || order.payment_status === "refunded") {
      return json({
        ok: true,
        order_id: order.id,
        reference: order.transaction_reference,
        status: order.payment_status,
        fulfillment_status: order.fulfillment_status,
      });
    }

    let response: Response;
    let responseText: string;
    try {
      const lookup = await fetchWithTimeout(
        "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(order.transaction_reference),
        { headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" } },
        8000,
      );
      response = lookup.response;
      responseText = lookup.bodyText;
    } catch (error) {
      console.warn("Marketplace provider status check failed:", error instanceof Error ? error.message : "Provider unavailable.");
      return json({ ok: true, order_id: order.id, reference: order.transaction_reference, status: "pending" });
    }
    let lookupBody: JsonRecord = {};
    try {
      const parsed: unknown = JSON.parse(responseText);
      if (isRecord(parsed)) lookupBody = parsed;
    } catch {
      return json({ ok: true, order_id: order.id, reference: order.transaction_reference, status: "pending" });
    }
    const transaction = lookupBody.data;
    if (!response.ok || lookupBody.success !== true || !isRecord(transaction) ||
        transaction.reference !== order.transaction_reference || transaction.type !== "collection") {
      return json({ ok: true, order_id: order.id, reference: order.transaction_reference, status: "pending" });
    }
    const providerStatus = String(transaction.status || "").toLowerCase();
    if (!["success", "failed"].includes(providerStatus)) {
      return json({ ok: true, order_id: order.id, reference: order.transaction_reference, status: "pending" });
    }
    const amount = Number(transaction.amount);
    const currency = String(transaction.currency || "").toUpperCase();
    const fee = transaction.fee_amount;
    const net = transaction.net_amount;
    if (!Number.isSafeInteger(amount) || amount !== Number(order.gross_amount) || currency !== "UGX" ||
        (providerStatus === "success" && (typeof fee !== "number" || !Number.isSafeInteger(fee) ||
          typeof net !== "number" || !Number.isSafeInteger(net) || fee < 0 || fee > amount ||
          net < 0 || net !== amount - fee))) {
      console.error("ObPay marketplace transaction did not match the stored order.");
      return json({ ok: true, order_id: order.id, reference: order.transaction_reference, status: "pending" });
    }
    const { data: processed, error: processError } = await admin.rpc("process_marketplace_payment_status", {
      p_reference: order.transaction_reference,
      p_status: providerStatus,
      p_amount: amount,
      p_provider_fee: typeof fee === "number" ? fee : null,
      p_currency: currency,
      p_provider_reference: String(transaction.reference),
      p_payload_sha256: await sha256Hex(responseText),
      p_event: "status.check",
    });
    if (processError) {
      console.error("Verified marketplace payment could not be recorded:", processError.message);
      return json({ error: "Verified payment status could not be recorded. Contact support with the payment reference." }, 503);
    }
    return json({
      ok: true,
      order_id: order.id,
      reference: order.transaction_reference,
      status: providerStatus === "success" && processed?.outcome === "payment_confirmed_held"
        ? "confirmed"
        : providerStatus === "failed" && processed?.outcome === "payment_failed"
          ? "failed"
          : "pending",
      fulfillment_status: providerStatus === "success" ? "awaiting_delivery" : "awaiting_payment",
    });
  }

  if (body.action === "check") {
    if (!obpaySecret) {
      console.error("Marketplace status lookup is missing the ObPay API key.");
      return json({ error: "Marketplace payment checks are temporarily unavailable." }, 503);
    }
    if (typeof body.order_id !== "string" || !/^[0-9a-f-]{36}$/i.test(body.order_id)) {
      return json({ error: "A valid order ID is required." }, 400);
    }
    return await checkOrder(body.order_id);
  }

  if (body.action !== "collect" || typeof body.product_id !== "string" ||
      !/^[0-9a-f-]{36}$/i.test(body.product_id)) {
    return json({ error: "A valid product and checkout action are required." }, 400);
  }
  if (!obpaySecret) {
    console.error("Marketplace collection is missing the ObPay API key.");
    return json({ error: "Marketplace payments are temporarily unavailable." }, 503);
  }
  const payerPhone = String(body.payer_phone || "").trim();
  if (payerPhone.replace(/[^0-9]/g, "").length < 9 || payerPhone.replace(/[^0-9]/g, "").length > 12) {
    return json({ error: "Enter a valid Uganda mobile-money number." }, 400);
  }

  const fulfillmentDetails = isRecord(body.fulfillment_details) ? body.fulfillment_details : {};
  const { data: intent, error: intentError } = await callerClient.rpc("marketplace_create_order_intent", {
    p_product_id: body.product_id,
    p_fulfillment_details: fulfillmentDetails,
  });
  if (intentError || !intent?.success) {
    return json({ error: intentError?.message || "Marketplace order could not be created." }, 400);
  }
  if (intent.existing) {
    return json({
      ok: true,
      status: "pending",
      order_id: intent.order_id,
      reference: intent.reference,
      message: "A payment for this product is already pending. Check its status before trying again.",
    });
  }

  const { data: profile, error: profileError } = await admin.from("profiles")
    .select("username,contact_email")
    .eq("id", caller.id)
    .maybeSingle();
  if (profileError) {
    console.error("Marketplace payer lookup failed:", profileError.message);
    return json({ ok: true, status: "pending", order_id: intent.order_id, reference: intent.reference,
      message: "The payment order was created but could not be started. Check its status before retrying." }, 202);
  }

  let response: Response;
  let result: JsonRecord = {};
  try {
    response = await fetch("https://obpay.online/api/public/v1/collect", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + obpaySecret,
        "Content-Type": "application/json",
        Accept: "application/json",
      },
      body: JSON.stringify({
        reference: intent.reference,
        currency: "UGX",
        amount: Number(intent.amount),
        phone_number: payerPhone,
        customer_name: String(profile?.username || caller.user_metadata?.username || "GenZBag Marketplace Buyer"),
        customer_email: String(profile?.contact_email || caller.email || ""),
        callback_url: url.replace(/\/+$/, "") + "/functions/v1/obpay-webhook",
        description: "GenZBag Marketplace order",
        metadata: { marketplace_order_id: intent.order_id, user_id: caller.id },
      }),
    });
    const parsed: unknown = await response.json().catch(() => ({}));
    if (isRecord(parsed)) result = parsed;
  } catch (error) {
    console.warn("Marketplace collection response was not received:", error instanceof Error ? error.message : "Provider unavailable.");
    return json({ ok: true, status: "pending", order_id: intent.order_id, reference: intent.reference,
      message: "Payment status is uncertain. Check this order; do not start a second payment." }, 202);
  }

  if (!response.ok || result.success !== true) {
    console.warn("ObPay marketplace collection was not confirmed:", response.status, result.error || "Provider response was inconclusive.");
    if (response.status >= 400 && response.status < 500 &&
        ![408, 409, 425, 429].includes(response.status) && result.success === false) {
      const { data: rejected, error: rejectError } = await admin.rpc("record_marketplace_collection_rejection", {
        p_reference: intent.reference,
        p_http_status: response.status,
        p_payload_sha256: await sha256Hex(JSON.stringify(result)),
      });
      if (rejectError) {
        console.error("Definitive marketplace collection rejection could not be recorded:", rejectError.message);
        return json({ ok: true, status: "pending", order_id: intent.order_id, reference: intent.reference,
          message: "The provider rejected the request, but the result could not be safely recorded. Check this order before retrying." }, 202);
      }
      if (rejected?.outcome === "provider_rejected") {
        return json({ ok: true, status: "failed", order_id: intent.order_id, reference: intent.reference,
          message: "The provider rejected this payment request. No payment was confirmed." });
      }
    }
    return json({ ok: true, status: "pending", order_id: intent.order_id, reference: intent.reference,
      message: "Payment status is being checked. Check this order before trying again." }, 202);
  }
  return json({
    ok: true,
    status: "pending",
    order_id: intent.order_id,
    reference: intent.reference,
    prompt_sent: isRecord(result.data) && result.data.prompt_sent === true,
    message: String(isRecord(result.data) ? result.data.message || "Approve the payment prompt on your phone." : "Approve the payment prompt on your phone."),
  });
});
