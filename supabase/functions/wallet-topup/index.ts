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

function isAmount(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 1 && value <= 10_000_000;
}

function getSecureCheckoutUrl(value: unknown): string | null {
  if (typeof value !== "string" || value.length > 2048) return null;
  try {
    const checkoutUrl = new URL(value);
    if (checkoutUrl.protocol !== "https:" || !checkoutUrl.hostname ||
        checkoutUrl.username || checkoutUrl.password ||
        (checkoutUrl.hostname !== "obpay.online" && !checkoutUrl.hostname.endsWith(".obpay.online"))) return null;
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

  const authHeader = req.headers.get("Authorization") || "";
  const token = authHeader.replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Sign in to continue." }, 401);

  const url = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
  if (!url || !anonKey || !serviceKey || !obpaySecret) {
    console.error("Wallet top-up service is missing server configuration.");
    return json({ error: "Wallet top-ups are temporarily unavailable." }, 503);
  }

  const callerClient = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: "Bearer " + token } },
  });
  const { data: callerData, error: callerError } = await callerClient.auth.getUser(token);
  const caller = callerData?.user;
  if (callerError || !caller) return json({ error: "Your session is invalid. Sign in again." }, 401);

  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const rateDigest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode("wallet-topup:" + caller.id + ":" + serviceKey),
  );
  const rateHash = Array.from(new Uint8Array(rateDigest), (byte) => byte.toString(16).padStart(2, "0")).join("");
  const { data: allowed, error: rateError } = await admin.rpc("consume_edge_rate_limit", {
    p_key_hash: rateHash,
    p_limit: 12,
    p_window_seconds: 900,
  });
  if (rateError) {
    console.error("Wallet top-up rate limit failed:", rateError.message);
    return json({ error: "Wallet top-ups are temporarily unavailable." }, 503);
  }
  if (allowed !== true) return json({ error: "Too many top-up attempts. Wait 15 minutes and try again." }, 429);

  let body: Record<string, unknown>;
  try {
    const parsed: unknown = await req.json();
    if (!isRecord(parsed)) return json({ error: "Request body must be an object." }, 400);
    body = parsed;
  } catch {
    return json({ error: "Request body must be valid JSON." }, 400);
  }
  const action = String(body.action || "");
  if (!["collect", "check"].includes(action)) return json({ error: "Unsupported wallet top-up action." }, 400);

  async function checkReference(reference: string, event: string) {
    let lookupResponse: Response;
    let lookupText: string;
    try {
      const lookup = await fetchWithTimeout(
        "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(reference),
        { headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" } },
        8000,
      );
      lookupResponse = lookup.response;
      lookupText = lookup.bodyText;
    } catch (error) {
      console.warn("ObPay wallet top-up status lookup is delayed:", error instanceof Error ? error.message : "Provider unavailable.");
      return { status: "pending" as const };
    }
    let lookupBody: JsonRecord = {};
    try {
      const parsed: unknown = JSON.parse(lookupText);
      if (isRecord(parsed)) lookupBody = parsed;
    } catch {
      return { status: "pending" as const };
    }

    if (!lookupResponse.ok || lookupBody.success !== true) {
      return { status: "pending" as const };
    }
    const transaction = lookupBody.data;
    if (!isRecord(transaction) || transaction.reference !== reference || transaction.type !== "collection") {
      return { status: "pending" as const };
    }
    if (transaction.status === "pending" || transaction.status === "processing") {
      return { status: "pending" as const };
    }
    const amount = Number(transaction.amount);
    const currency = String(transaction.currency || "").toUpperCase();
    const payloadHash = await sha256Hex(lookupText);
    if (transaction.status === "failed") {
      const { data, error } = await admin.rpc("process_obpay_wallet_topup_status", {
        p_reference: reference,
        p_event: event,
        p_status: "failed",
        p_amount: amount,
        p_provider_fee: null,
        p_net_amount: null,
        p_currency: currency,
        p_provider_reference: String(transaction.reference || reference),
        p_payload_sha256: payloadHash,
      });
      if (error) {
        console.error("Verified wallet top-up failure could not be recorded:", error.message);
        return { status: "pending" as const };
      }
      return { status: "failed" as const, result: data };
    }
    if (transaction.status !== "success") return { status: "pending" as const };

    const fee = transaction.fee_amount;
    const net = transaction.net_amount;
    if (!Number.isSafeInteger(amount) || typeof fee !== "number" ||
        typeof net !== "number" || !Number.isSafeInteger(fee) || !Number.isSafeInteger(net) ||
        amount < 1 || fee < 0 || fee > amount || net !== amount - fee || currency !== "UGX") {
      console.error("ObPay wallet top-up verification did not include consistent amount, fee, and net fields.");
      return { status: "pending" as const };
    }
    const { data, error } = await admin.rpc("process_obpay_wallet_topup_status", {
      p_reference: reference,
      p_event: event,
      p_status: "success",
      p_amount: amount,
      p_provider_fee: fee,
      p_net_amount: net,
      p_currency: currency,
      p_provider_reference: String(transaction.reference || reference),
      p_payload_sha256: payloadHash,
    });
    if (error) {
      console.error("Verified wallet top-up could not be credited:", error.message);
      return { status: "pending" as const };
    }
    return { status: data?.status === "confirmed" ? "confirmed" as const : "pending" as const, result: data };
  }

  if (action === "check") {
    const { data: topup, error } = await admin.from("wallet_topup_intents")
      .select("id,transaction_reference,expected_amount,currency,status,provider_fee,credited_amount")
      .eq("user_id", caller.id)
      .order("created_at", { ascending: false })
      .limit(1)
      .maybeSingle();
    if (error) {
      console.error("Wallet top-up status lookup failed:", error.message);
      return json({ error: "Top-up status could not be loaded." }, 503);
    }
    if (!topup) return json({ ok: true, status: "not_found" });
    if (topup.status === "confirmed" || topup.status === "failed" || topup.status === "disputed") {
      return json({
        ok: true,
        status: topup.status,
        reference: topup.transaction_reference,
        amount: Number(topup.expected_amount),
        fee: Number(topup.provider_fee || 0),
        credited_amount: Number(topup.credited_amount || 0),
      });
    }
    const result = await checkReference(topup.transaction_reference, "status.check");
    if (result.status === "confirmed") {
      return json({
        ok: true,
        status: "confirmed",
        reference: topup.transaction_reference,
        amount: Number(topup.expected_amount),
        fee: Number(result.result?.provider_fee || 0),
        credited_amount: Number(result.result?.credited_amount || 0),
      });
    }
    if (result.status === "failed") {
      return json({ ok: true, status: "failed", reference: topup.transaction_reference });
    }
    return json({ ok: true, status: topup.status === "initiating" ? "processing" : topup.status, pending: true, reference: topup.transaction_reference });
  }

  const amount = body.amount;
  const payerPhone = String(body.payer_phone || "").trim();
  if (!isAmount(amount) || payerPhone.length > 32) {
    return json({ error: "Enter a whole UGX amount from 1 to 10,000,000 and a valid mobile-money number." }, 400);
  }

  const { data: intent, error: intentError } = await admin.rpc("create_obpay_wallet_topup_intent", {
    p_user_id: caller.id,
    p_amount: amount,
    p_payer_phone: payerPhone,
  });
  if (intentError || !intent?.success) {
    return json({ error: intentError?.message || "A wallet top-up could not be started." }, 400);
  }

  const { data: profile, error: profileError } = await admin.from("profiles")
    .select("username,contact_email")
    .eq("id", caller.id)
    .maybeSingle();
  if (profileError) {
    console.error("Wallet top-up customer lookup failed:", profileError.message);
    await admin.rpc("record_obpay_wallet_topup_response", {
      p_reference: intent.reference,
      p_status: "processing",
      p_provider_reference: null,
      p_failure_reason: "Customer information could not be loaded after creating the payment reference.",
    });
    return json({ ok: true, status: "processing", reference: intent.reference, message: "Check this payment reference before trying again." });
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
        reference: intent.reference,
        currency: "UGX",
        amount,
        phone_number: payerPhone,
        customer_name: String(profile?.username || caller.user_metadata?.username || "GenZBag Member"),
        customer_email: String(profile?.contact_email || caller.email || ""),
        callback_url: url.replace(/\/+$/, "") + "/functions/v1/obpay-webhook",
        description: "GenZBag wallet top-up",
        metadata: { wallet_topup_id: intent.topup_id, user_id: caller.id },
      }),
    }, 20_000);
    response = collection.response;
    let parsed: unknown = {};
    try {
      parsed = JSON.parse(collection.bodyText);
    } catch {
      parsed = {};
    }
    if (isRecord(parsed)) result = parsed;
  } catch (error) {
    const message = error instanceof Error ? error.message : "The provider response was not received.";
    const { error: recordError } = await admin.rpc("record_obpay_wallet_topup_response", {
      p_reference: intent.reference,
      p_status: "processing",
      p_provider_reference: null,
      p_failure_reason: message,
    });
    if (recordError) console.error("Uncertain wallet top-up response could not be recorded:", recordError.message);
    return json({ ok: true, status: "processing", reference: intent.reference, message: "Payment status is uncertain. Check this reference; do not start a second payment." });
  }

  if (response.status === 202 || response.status === 409 || response.status === 429 || response.status >= 500) {
    const { error } = await admin.rpc("record_obpay_wallet_topup_response", {
      p_reference: intent.reference,
      p_status: "processing",
      p_provider_reference: String((isRecord(result.data) ? result.data.reference : null) || intent.reference),
      p_failure_reason: String(result.error || "ObPay returned an uncertain collection response."),
    });
    if (error) console.error("Uncertain wallet top-up response could not be recorded:", error.message);
    return json({ ok: true, status: "processing", reference: intent.reference, message: "Payment status is being checked. Do not start another top-up." });
  }
  if (!response.ok || result.success !== true) {
    const status = response.status >= 400 && response.status < 500 ? "failed" : "processing";
    const { error } = await admin.rpc("record_obpay_wallet_topup_response", {
      p_reference: intent.reference,
      p_status: status,
      p_provider_reference: String((isRecord(result.data) ? result.data.reference : null) || intent.reference),
      p_failure_reason: String(result.error || "ObPay did not confirm collection initiation."),
    });
    if (error) console.error("Wallet top-up rejection could not be recorded:", error.message);
    if (status === "failed") return json({ error: "ObPay could not start this payment. Check the number and try again.", status: "failed" }, 400);
    return json({ ok: true, status: "processing", reference: intent.reference, message: "Payment status is uncertain. Check this reference before trying again." });
  }

  const { error: responseError } = await admin.rpc("record_obpay_wallet_topup_response", {
    p_reference: intent.reference,
    p_status: "pending",
    p_provider_reference: String((isRecord(result.data) ? result.data.reference : null) || intent.reference),
    p_failure_reason: null,
  });
  if (responseError) {
    console.error("Wallet top-up pending state could not be recorded:", responseError.message);
    return json({ ok: true, status: "processing", reference: intent.reference, message: "Payment prompt sent; confirmation is being checked." });
  }
  return json({
    ok: true,
    status: "pending",
    reference: intent.reference,
    prompt_sent: isRecord(result.data) && result.data.prompt_sent === true,
    checkout_url: isRecord(result.data) ? getSecureCheckoutUrl(result.data.checkout_url) : null,
    message: String(isRecord(result.data) && result.data.message || (
      isRecord(result.data) && result.data.prompt_sent === true
        ? "Approve the payment on your phone."
        : "ObPay has not confirmed a phone prompt. Check the payment status before trying again."
    )),
  });
});
