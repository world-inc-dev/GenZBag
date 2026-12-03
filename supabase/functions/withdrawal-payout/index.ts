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

  const autoPayoutEnabled = Deno.env.get("OBPAY_AUTO_PAYOUTS_ENABLED") === "true";
  const feeModeConfirmed = Deno.env.get("OBPAY_PAYOUT_FEE_MODE_CONFIRMED") === "amount";
  if (!autoPayoutEnabled || !feeModeConfirmed) {
    return json({
      ok: true,
      status: "pending",
      auto_payout: false,
      request_id: request.request_id,
      message: "Your request is queued for manual review. Automatic payout remains off until the ObPay fee mode is confirmed.",
    });
  }

  const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
  if (!obpaySecret) {
    console.error("Automatic withdrawals are enabled but the ObPay API key is missing.");
    return json({ ok: true, status: "pending", auto_payout: false, request_id: request.request_id, message: "Your request is queued for manual review." });
  }

  const providerHeaders = {
    Authorization: "Bearer " + obpaySecret,
    Accept: "application/json",
    "Content-Type": "application/json",
  };
  const manual = (message: string) => json({
    ok: true,
    status: "pending",
    auto_payout: false,
    request_id: request.request_id,
    message,
  });

  try {
    const methods = await fetchJson("https://obpay.online/api/public/v1/payout-methods?currency=UGX", {
      headers: providerHeaders,
    });
    const rules = methods.body.data;
    if (!methods.response.ok || methods.body.success !== true || !isRecord(rules) ||
        rules.available !== true || !Array.isArray(rules.methods) ||
        Number(request.net_receive ?? request.amount) < Number(rules.minimum || 0) ||
        Number(request.net_receive ?? request.amount) > Number(rules.maximum || Number.MAX_SAFE_INTEGER) ||
        !rules.methods.some((method) => isRecord(method) && method.value === body.network)) {
      console.warn("Automatic payout skipped because ObPay rules or network availability could not be confirmed.");
      return manual("Automatic payout is unavailable for this network right now. Your request remains queued for manual review.");
    }

    const nameCheck = await fetchJson("https://obpay.online/api/public/v1/verify-name", {
      method: "POST",
      headers: providerHeaders,
      body: JSON.stringify({ phone_number: body.mobile_number, currency: "UGX", country: "UG" }),
    });
    const nameData = nameCheck.body.data;
    if (!nameCheck.response.ok || nameCheck.body.success !== true || !isRecord(nameData) ||
        nameData.name_found !== true || typeof nameData.customer_name !== "string" ||
        !nameData.customer_name.trim()) {
      console.warn("Automatic payout skipped because the recipient name could not be verified.");
      return manual("The recipient name could not be verified. Your request remains queued for manual review.");
    }

    const balance = await fetchJson("https://obpay.online/api/public/v1/balance?currency=UGX", {
      headers: providerHeaders,
    });
    const balanceData = balance.body.data;
    if (!balance.response.ok || balance.body.success !== true || !isRecord(balanceData) ||
        Number(balanceData.available_balance) < Number(request.net_receive ?? request.amount)) {
      console.warn("Automatic payout skipped because ObPay balance could not cover the payout.");
      return manual("Automatic payout is waiting for available provider funds. Your request remains queued for manual review.");
    }

    const { data: payout, error: beginError } = await admin.rpc("begin_obpay_withdrawal", {
      p_request_id: request.request_id,
    });
    if (beginError || !payout?.success || typeof payout.reference !== "string") {
      console.error("Automatic payout could not claim the withdrawal:", beginError?.message || "Invalid payout claim.");
      return manual("Automatic payout could not start safely. Your request remains queued for manual review.");
    }

    if (payout.duplicate !== true) {
      const details = isRecord(payout.payout_details) ? payout.payout_details : {};
      const submission = await fetchJson("https://obpay.online/api/public/v1/payouts", {
        method: "POST",
        headers: providerHeaders,
        body: JSON.stringify({
          reference: payout.reference,
          amount: Number(payout.amount),
          currency: "UGX",
          phone_number: String(details.mobile_number || body.mobile_number),
          customer_name: nameData.customer_name,
          callback_url: url.replace(/\/+$/, "") + "/functions/v1/obpay-webhook",
          description: "GenZBag member withdrawal",
          metadata: { withdrawal_request_id: request.request_id, user_id: callerData.user.id },
        }),
      });
      if (!submission.response.ok && submission.response.status !== 202 && submission.response.status !== 409) {
        console.warn("ObPay payout submission returned an uncertain response; checking the saved reference.");
      }
    }

    const lookup = await fetchJson(
      "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(payout.reference),
      { headers: providerHeaders },
    );
    if (!lookup.response.ok || lookup.body.success !== true || !isRecord(lookup.body.data)) {
      return json({ ok: true, status: "processing", request_id: request.request_id, message: "Payout status is uncertain. The original ObPay reference is being retained for verification." });
    }

    const transaction = lookup.body.data;
    const providerStatus = String(transaction.status || "").toLowerCase();
    if (transaction.reference !== payout.reference || transaction.type !== "payout" ||
        Number(transaction.amount) !== Number(request.amount) ||
        String(transaction.currency || "").toUpperCase() !== "UGX" ||
        !["success", "failed"].includes(providerStatus)) {
      return json({ ok: true, status: "processing", request_id: request.request_id, message: "Payout remains in progress until ObPay confirms its final status." });
    }

    const fee = transaction.fee_amount ?? transaction.fee;
    const { data: processed, error: processError } = await admin.rpc("process_obpay_withdrawal_status", {
      p_reference: payout.reference,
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
      return json({ ok: true, status: "processing", request_id: request.request_id, message: "ObPay confirmed a status, but it needs reconciliation before the wallet is updated." });
    }
    if (processed?.outcome === "payout_paid") {
      return json({ ok: true, status: "paid", request_id: request.request_id, message: "ObPay confirmed your payout." });
    }
    if (processed?.outcome === "payout_failed_and_reversed") {
      return json({ ok: true, status: "rejected", request_id: request.request_id, message: "ObPay confirmed the payout failed; the reserved balance was returned." });
    }
    return json({ ok: true, status: "processing", request_id: request.request_id, message: "Payout is awaiting verified completion." });
  } catch (error) {
    console.error("Automatic ObPay payout did not complete:", error instanceof Error ? error.message : "Unknown provider error.");
    return json({ ok: true, status: "processing", request_id: request.request_id, message: "Payout status is uncertain. The same reference will be checked; it will not be resent." });
  }
});
