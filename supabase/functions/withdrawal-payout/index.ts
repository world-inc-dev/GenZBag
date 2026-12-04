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

async function fetchJson(url: string, init: RequestInit) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 12_000);
  try {
    const response = await fetch(url, { ...init, signal: controller.signal });
    const text = await response.text();
    let body: JsonRecord = {};
    try {
      const parsed: unknown = JSON.parse(text);
      if (isRecord(parsed)) body = parsed;
    } catch {
      body = {};
    }
    return { response, text, body };
  } finally {
    clearTimeout(timeout);
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Sign in to continue." }, 401);

  const url = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !anonKey || !serviceKey) {
    console.error("Withdrawal payout service is missing Supabase configuration.");
    return json({ error: "Withdrawal service is temporarily unavailable." }, 503);
  }

  const callerClient = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: "Bearer " + token } },
  });
  const { data: callerData, error: callerError } = await callerClient.auth.getUser(token);
  if (callerError || !callerData?.user) return json({ error: "Your session is invalid. Sign in again." }, 401);

  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const rateDigest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode("withdrawal-payout:" + callerData.user.id + ":" + serviceKey),
  );
  const rateHash = Array.from(new Uint8Array(rateDigest), (byte) => byte.toString(16).padStart(2, "0")).join("");
  const { data: allowed, error: rateError } = await admin.rpc("consume_edge_rate_limit", {
    p_key_hash: rateHash,
    p_limit: 5,
    p_window_seconds: 900,
  });
  if (rateError) {
    console.error("Withdrawal payout rate limit failed:", rateError.message);
    return json({ error: "Withdrawal service is temporarily unavailable." }, 503);
  }
  if (allowed !== true) return json({ error: "Too many withdrawal attempts. Wait 15 minutes and try again." }, 429);

  let body: JsonRecord;
  try {
    const parsed: unknown = await req.json();
    if (!isRecord(parsed)) return json({ error: "Request body must be an object." }, 400);
    body = parsed;
  } catch {
    return json({ error: "Request body must be valid JSON." }, 400);
  }
  if (body.action === "check") {
    if (typeof body.request_id !== "string" || !/^[0-9a-f-]{36}$/i.test(body.request_id)) {
      return json({ error: "A valid withdrawal request ID is required." }, 400);
    }
    const { data: existing, error: lookupError } = await admin.from("withdrawal_requests")
      .select("id,user_id,amount,currency,status,payout_reference,payout_details")
      .eq("id", body.request_id)
      .eq("user_id", callerData.user.id)
      .maybeSingle();
    if (lookupError) return json({ error: "Withdrawal status could not be loaded." }, 503);
    if (!existing) return json({ error: "Withdrawal request not found." }, 404);
    if (existing.status !== "processing" || !existing.payout_reference) {
      return json({ ok: true, status: existing.status, request_id: existing.id });
    }
    const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
    if (!obpaySecret) return json({ ok: true, status: "processing", request_id: existing.id });
    try {
      const lookup = await fetchJson(
        "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(existing.payout_reference),
        { headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" } },
      );
      if (!lookup.response.ok || lookup.body.success !== true || !isRecord(lookup.body.data)) {
        return json({ ok: true, status: "processing", request_id: existing.id });
      }
      const transaction = lookup.body.data;
      const providerStatus = String(transaction.status || "").toLowerCase();
      if (transaction.reference !== existing.payout_reference || transaction.type !== "payout" ||
          Number(transaction.amount) !== Number(existing.payout_details?.net_receive ?? existing.amount) ||
          String(transaction.currency || "").toUpperCase() !== String(existing.currency).toUpperCase() ||
          !["success", "failed"].includes(providerStatus)) {
        return json({ ok: true, status: "processing", request_id: existing.id });
      }
      const fee = transaction.fee_amount ?? transaction.fee;
      const { data: processed, error: processError } = await admin.rpc("process_obpay_withdrawal_status", {
        p_reference: existing.payout_reference,
        p_status: providerStatus,
        p_amount: Number(transaction.amount),
        p_provider_fee: typeof fee === "number" ? fee : null,
        p_recipient_gets: typeof transaction.recipient_gets === "number" ? transaction.recipient_gets : null,
        p_total_debit: typeof transaction.total_debit === "number" ? transaction.total_debit : null,
        p_currency: String(transaction.currency || ""),
        p_fee_mode: String(transaction.fee_mode || ""),
        p_payload_sha256: await sha256Hex(lookup.text),
      });
      if (processError) {
        console.error("Verified payout status could not be recorded:", processError.message);
        return json({ ok: true, status: "processing", request_id: existing.id });
      }
      const status = processed?.outcome === "payout_paid" ? "paid" :
        processed?.outcome === "payout_failed_and_reversed" ? "rejected" : "processing";
      return json({ ok: true, status, request_id: existing.id });
    } catch (error) {
      console.warn("Withdrawal status check was inconclusive:", error instanceof Error ? error.message : "Provider unavailable.");
      return json({ ok: true, status: "processing", request_id: existing.id });
    }
  }
  if (body.action !== "submit" ||
      typeof body.amount !== "number" || !Number.isSafeInteger(body.amount) ||
      body.amount < 21_000 || !["mtn", "airtel"].includes(String(body.network || "")) ||
      typeof body.mobile_number !== "string" ||
      body.mobile_number.replace(/[^0-9]/g, "").length < 9 ||
      body.mobile_number.replace(/[^0-9]/g, "").length > 12) {
    return json({ error: "Enter a whole amount of at least UGX 21,000 and a valid MTN or Airtel number." }, 400);
  }

  const { data: request, error: requestError } = await callerClient.rpc("create_withdrawal_request", {
    p_amount: body.amount,
    p_network: body.network,
    p_mobile_number: body.mobile_number,
  });
  if (requestError || !request?.success) {
    return json({ error: requestError?.message || "Withdrawal request could not be created." }, 400);
  }

  return json({
    ok: true,
    status: "pending",
    auto_payout: false,
    request_id: request.request_id,
    message: "Your withdrawal request is queued for manual review. A staff member must approve and send the payout.",
  });
});
