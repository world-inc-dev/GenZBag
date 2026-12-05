import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.110.0";

type SupabaseAdminClient = ReturnType<typeof createClient<any>>;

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

type ActivationPackage = {
  country_group: string;
  package_code: string;
  fee_amount: number;
  fee_currency: string;
  commission_l1_ugx: number;
  commission_l2_ugx: number;
  commission_l3_ugx: number;
};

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

async function exchangeRateToUgx(): Promise<{ rate: number; asOf: string }> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 8000);
  try {
    const response = await fetch("https://open.er-api.com/v6/latest/USD", {
      headers: { Accept: "application/json" },
      signal: controller.signal,
    });
    if (!response.ok) throw new Error("The current USD exchange rate is unavailable.");
    const result = await response.json();
    const rate = Number(result?.rates?.UGX);
    const updatedUnix = Number(result?.time_last_update_unix);
    const asOf = new Date(updatedUnix * 1000);
    if (result?.result !== "success" || result?.base_code !== "USD" ||
        !Number.isFinite(rate) || rate <= 0 ||
        !Number.isFinite(updatedUnix) || asOf.getTime() < Date.now() - 48 * 60 * 60 * 1000 ||
        asOf.getTime() > Date.now() + 5 * 60 * 1000) {
      throw new Error("The current USD exchange rate is stale or invalid.");
    }
    return { rate, asOf: asOf.toISOString() };
  } finally {
    clearTimeout(timeout);
  }
}

async function dispatchOutboxEmails(admin: SupabaseAdminClient, activationId: string) {
  const { data: queued, error } = await admin.from("email_outbox")
    .select("id,recipient_email,subject,html_body,text_body,attempts,idempotency_key")
    .eq("activation_submission_id", activationId)
    .eq("status", "pending")
    .order("created_at", { ascending: true });

  if (error) {
    console.error("Could not load activation email outbox:", error.message);
    return { sent: 0, queued: 0, setupRequired: false, error: "Email queue could not be loaded." };
  }
  if (!queued?.length) return { sent: 0, queued: 0, setupRequired: false };

  const apiKey = Deno.env.get("RESEND_API_KEY");
  const sender = Deno.env.get("GENZBAG_FROM_EMAIL");
  if (!apiKey || !sender) return { sent: 0, queued: queued.length, setupRequired: true };

  let sent = 0;
  for (const item of queued) {
    try {
      const response = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: {
          Authorization: "Bearer " + apiKey,
          "Content-Type": "application/json",
          "Idempotency-Key": String(item.idempotency_key || item.id),
        },
        body: JSON.stringify({
          from: sender,
          to: [item.recipient_email],
          subject: item.subject,
          html: item.html_body,
          text: item.text_body,
        }),
      });
      const result = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(result?.message || "Email provider returned " + response.status);

      const { error: updateError } = await admin.from("email_outbox").update({
        status: "sent",
        attempts: Number(item.attempts || 0) + 1,
        sent_at: new Date().toISOString(),
        last_error: null,
      }).eq("id", item.id).eq("status", "pending");
      if (updateError) throw updateError;
      sent++;
    } catch (error) {
      const message = error instanceof Error ? error.message : "Email delivery failed.";
      const { error: updateError } = await admin.from("email_outbox").update({
        attempts: Number(item.attempts || 0) + 1,
        last_error: message.slice(0, 1000),
      }).eq("id", item.id).eq("status", "pending");
      if (updateError) console.error("Could not record activation email failure:", updateError.message);
      console.error("Activation email delivery failed:", message);
    }
  }
  return { sent, queued: queued.length - sent, setupRequired: false };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const declaredLength = Number(req.headers.get("content-length") || 0);
    if (declaredLength > 8192) return json({ error: "Request is too large." }, 413);

    const authHeader = req.headers.get("Authorization") || "";
    const token = authHeader.replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "Sign in to continue." }, 401);

    const url = Deno.env.get("SUPABASE_URL");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !serviceKey) {
      console.error("Activation checkout is missing Supabase server configuration.");
      return json({ error: "Activation service is temporarily unavailable." }, 503);
    }

    // The Edge gateway has already validated the incoming JWT (verify_jwt=true).
    // Resolve its user with the service client so auth verification does not depend
    // on a separately configured legacy anon key.
    // Verify the caller JWT directly against Supabase Auth. The Edge gateway
    // already validates the JWT; this lookup resolves the corresponding user
    // without relying on an SDK auth session stored on the service client.
    const userResponse = await fetch(url.replace(/\/$/, "") + "/auth/v1/user", {
      method: "GET",
      headers: {
        Authorization: "Bearer " + token,
        apikey: serviceKey,
        Accept: "application/json",
      },
    });
    if (!userResponse.ok) {
      const authError = await userResponse.text().catch(() => "");
      console.warn("Activation caller verification failed:", userResponse.status, authError.slice(0, 240));
      return json({ error: "Your sign-in could not be verified. Please sign in again." }, 401);
    }
    const caller = await userResponse.json().catch(() => null);
    if (!caller?.id) {
      console.warn("Activation caller verification failed: Auth returned no user ID.");
      return json({ error: "Your sign-in could not be verified. Please sign in again." }, 401);
    }
    const admin = createClient<any>(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const rateBytes = new TextEncoder().encode("activation-checkout:" + caller.id + ":" + serviceKey);
    const rateDigest = await crypto.subtle.digest("SHA-256", rateBytes);
    const rateHash = Array.from(new Uint8Array(rateDigest)).map((byte) => byte.toString(16).padStart(2, "0")).join("");
    const { data: allowed, error: rateError } = await admin.rpc("consume_edge_rate_limit", {
      p_key_hash: rateHash,
      p_limit: 30,
      p_window_seconds: 900,
    });
    if (rateError) {
      console.error("Activation checkout rate limit failed:", rateError.message);
      return json({ error: "Activation service is temporarily unavailable." }, 503);
    }
    if (allowed !== true) return json({ error: "Too many activation requests. Wait 15 minutes and try again." }, 429);

    const body = await req.json();
    const action = String(body?.action || "");
    if (!["get_options", "quote", "collect", "check", "dispatch_emails"].includes(action)) {
      return json({ error: "Unsupported activation action." }, 400);
    }

    if (action === "dispatch_emails") {
      const activationId = String(body?.activation_id || "");
      if (!/^[0-9a-f-]{36}$/i.test(activationId)) {
        return json({ error: "A valid activation reference is required." }, 400);
      }
      const { data: activation, error: activationError } = await admin.from("activation_payment_submissions")
        .select("id,user_id,status")
        .eq("id", activationId)
        .maybeSingle();
      if (activationError) return json({ error: "Activation notifications could not be verified." }, 503);
      if (!activation || activation.status !== "verified") {
        return json({ error: "Only a verified activation can send notifications." }, 403);
      }
      if (activation.user_id !== caller.id) {
        const { data: target, error: targetError } = await admin.from("profiles")
          .select("referred_by")
          .eq("id", activation.user_id)
          .maybeSingle();
        if (targetError) return json({ error: "Activation notifications could not be verified." }, 503);
        if (target?.referred_by !== caller.id) {
          return json({ error: "You cannot send notifications for this activation." }, 403);
        }
      }
      await dispatchOutboxEmails(admin, activation.id);
      return json({ ok: true });
    }

    if (action === "check") {
      const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
      if (!obpaySecret) return json({ error: "Automatic payment verification is temporarily unavailable." }, 503);
      const { data: attempt, error: attemptError } = await admin.from("activation_payment_attempts")
        .select("id,transaction_reference,expected_amount,currency,status,package_code,payment_method")
        .eq("user_id", caller.id)
        .order("created_at", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (attemptError) return json({ error: "Payment status could not be loaded." }, 503);
      if (!attempt) return json({ ok: true, status: "not_in_progress" });
      const attemptDetails = {
        reference: attempt.transaction_reference,
        package_code: attempt.package_code,
        amount: Number(attempt.expected_amount),
        currency: attempt.currency,
        payment_method: attempt.payment_method,
      };
      if (attempt.status === "completed") return json({ ok: true, status: "verified", ...attemptDetails });
      if (attempt.status === "failed" || attempt.status === "expired") {
        return json({ ok: true, status: "failed", ...attemptDetails });
      }
      if (attempt.status === "disputed") return json({ ok: true, status: "disputed", ...attemptDetails });
      if (!["initiating", "pending", "processing"].includes(attempt.status)) {
        return json({ ok: true, status: "not_in_progress" });
      }

      const lookupController = new AbortController();
      const lookupTimeout = setTimeout(() => lookupController.abort(), 8000);
      let lookup: Response;
      let lookupBody: any;
      try {
        lookup = await fetch(
          "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(attempt.transaction_reference),
          {
            headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" },
            signal: lookupController.signal,
          },
        );
        lookupBody = await lookup.json().catch(() => ({}));
      } catch (error) {
        console.warn("ObPay activation status lookup is delayed:", error instanceof Error ? error.message : "Unknown network error");
        return json({ ok: true, status: String(attempt.status), pending: true, ...attemptDetails });
      } finally {
        clearTimeout(lookupTimeout);
      }
      if (!lookup.ok && lookup.status !== 404) {
        return json({ ok: true, status: String(attempt.status), pending: true, ...attemptDetails });
      }
      if (!lookupBody?.success || lookupBody?.data?.status !== "success") {
        if (lookupBody?.data?.status === "failed") {
          const failedResult = await admin.rpc("process_obpay_activation_status", {
            p_reference: attempt.transaction_reference,
            p_status: "failed",
            p_amount: Number(lookupBody.data.amount),
            p_currency: String(lookupBody.data.currency || attempt.currency),
          });
          if (failedResult.error) {
            console.error("ObPay failed-payment status could not be recorded:", failedResult.error.message);
            return json({ error: "The failed payment status could not be safely recorded. Please refresh and check again." }, 503);
          }
          if (failedResult.data?.outcome === "amount_or_currency_mismatch") {
            return json({ ok: true, status: "disputed", ...attemptDetails });
          }
          if (failedResult.data?.outcome !== "collection_failed") {
            return json({ error: "The payment status could not be confirmed. Please check again." }, 503);
          }
          return json({ ok: true, status: "failed", ...attemptDetails });
        }
        return json({ ok: true, status: "pending", pending: true, ...attemptDetails });
      }
      const result = await admin.rpc("process_obpay_activation_status", {
        p_reference: attempt.transaction_reference,
        p_status: "success",
        p_amount: Number(lookupBody.data.amount),
        p_currency: String(lookupBody.data.currency || attempt.currency),
      });
      if (result.error) {
        console.error("Verified ObPay payment could not be finalized:", result.error.message);
        return json({ error: "Verified payment could not be activated yet. Refresh and check again; do not pay again." }, 503);
      }
      const outcome = String(result.data?.outcome || "");
      const activationId = String(result.data?.activation_submission_id || "");
      if (["activated", "duplicate_completed_transaction"].includes(outcome) &&
          /^[0-9a-f-]{36}$/i.test(activationId)) {
        await dispatchOutboxEmails(admin, activationId);
        return json({ ok: true, status: "verified", result: result.data });
      }
      if (["amount_or_currency_mismatch", "member_already_has_activation"].includes(outcome)) {
        return json({ ok: true, status: "disputed", result: result.data, ...attemptDetails });
      }
      if (outcome === "still_pending") {
        return json({ ok: true, status: "pending", pending: true, ...attemptDetails });
      }
      if (outcome === "unmatched_reference") {
        console.error("ObPay returned success for an unmatched activation reference.");
        return json({ error: "The payment reference could not be matched to this account. Contact support before retrying." }, 409);
      }
      console.error("Unexpected ObPay activation processing outcome:", outcome);
      return json({ error: "The payment could not be confirmed as activated. Refresh and check again; do not pay again." }, 503);
    }

    if (action === "collect") {
      const quoteId = String(body?.quote_id || "");
      const payerPhone = String(body?.payer_phone || "").trim();
      if (!/^[0-9a-f-]{36}$/i.test(quoteId) || payerPhone.length > 32) {
        return json({ error: "Enter a valid quote and payer phone number." }, 400);
      }
      const { data: quote, error: quoteError } = await admin.from("activation_payment_quotes")
        .select("payment_method")
        .eq("id", quoteId)
        .eq("user_id", caller.id)
        .maybeSingle();
      if (quoteError) {
        console.error("Activation collection quote lookup failed:", quoteError.message);
        return json({ error: "The payment quote could not be verified." }, 503);
      }
      if (!quote) return json({ error: "This activation quote is invalid or belongs to another account." }, 400);
      if (!["mobile_money", "mtn_mobile_money", "airtel_money"].includes(quote.payment_method)) {
        return json({ error: "This payment method cannot use Mobile Money prompt collection." }, 400);
      }
      const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
      if (!obpaySecret) return json({ error: "Automatic Mobile Money payment is temporarily unavailable." }, 503);
      const { data: attempt, error: attemptError } = await admin.rpc("create_obpay_activation_attempt", {
        p_quote_id: quoteId,
        p_user_id: caller.id,
        p_payer_phone: payerPhone,
      });
      if (attemptError || !attempt?.success) {
        return json({ error: attemptError?.message || "Payment request could not be created." }, 400);
      }
      async function markCollectionProcessing(reason: string) {
        const { error } = await admin.rpc("record_obpay_collection_response", {
          p_reference: attempt.reference,
          p_status: "processing",
          p_provider_reference: null,
          p_failure_reason: reason,
        });
        if (error) console.error("Uncertain ObPay activation response could not be recorded:", error.message);
      }

      const { data: profile } = await admin.from("profiles")
        .select("username,contact_email")
        .eq("id", caller.id)
        .maybeSingle();
      const customerName = String(profile?.username || caller.user_metadata?.username || "GenZBag Member").trim();
      const customerEmail = String(profile?.contact_email || caller.email || "").trim();
      const collectionController = new AbortController();
      const collectionTimeout = setTimeout(() => collectionController.abort(), 20_000);
      let response: Response;
      let result: any;
      try {
        response = await fetch("https://obpay.online/api/public/v1/collect", {
          method: "POST",
          headers: {
            Authorization: "Bearer " + obpaySecret,
            "Content-Type": "application/json",
            Accept: "application/json",
          },
          body: JSON.stringify({
            reference: attempt.reference,
            currency: attempt.currency,
            amount: Number(attempt.amount),
            phone_number: payerPhone,
            customer_name: customerName,
            customer_email: customerEmail,
            callback_url: url.replace(/\/+$/, "") + "/functions/v1/obpay-webhook",
            redirect_url: "https://world-inc-dev.github.io/GenZBag/",
            description: String(attempt.package_code).toUpperCase() + " GenZBag activation",
            metadata: { activation_attempt_id: attempt.attempt_id, user_id: caller.id },
          }),
          signal: collectionController.signal,
        });
        try {
          result = await response.json();
        } catch {
          await markCollectionProcessing("ObPay returned an unreadable response; payment outcome is uncertain.");
          return json({
            ok: true,
            status: "processing",
            reference: attempt.reference,
            message: "We couldn't confirm ObPay's response. We're checking this payment; do not submit another request.",
          });
        }
      } catch (error) {
        console.warn("ObPay activation collection response is uncertain:", error instanceof Error ? error.message : "Unknown network error");
        await markCollectionProcessing("ObPay collection response timed out or the connection failed; payment outcome is uncertain.");
        return json({
          ok: true,
          status: "processing",
          reference: attempt.reference,
          message: "We didn't receive confirmation from ObPay. We're checking this payment; do not submit another request.",
        });
      } finally {
        clearTimeout(collectionTimeout);
      }
      if (response.status === 202 || response.status === 409 || response.status >= 500) {
        await markCollectionProcessing(String(result.error || "ObPay returned an uncertain collection response."));
        return json({
          ok: true,
          status: "processing",
          reference: attempt.reference,
          message: "ObPay is still checking this request. Do not submit another payment while its status is pending.",
        });
      }
      if (!response.ok || result.success !== true) {
        await admin.rpc("record_obpay_collection_response", {
          p_reference: attempt.reference,
          p_status: "failed",
          p_provider_reference: null,
          p_failure_reason: String(result.error || "ObPay rejected the payment request."),
        });
        return json({ error: "The payment request could not be started. Check the number and try again.", status: "failed" }, 400);
      }

      const { error: recordError } = await admin.rpc("record_obpay_collection_response", {
        p_reference: attempt.reference,
        p_status: "pending",
        p_provider_reference: String(result.data?.reference || attempt.reference),
        p_failure_reason: null,
      });
      if (recordError) console.error("ObPay activation pending response could not be recorded:", recordError.message);
      return json({
        ok: true,
        status: "pending",
        reference: attempt.reference,
        prompt_sent: result.data?.prompt_sent === true,
        duplicate: result.data?.duplicate === true,
        checkout_url: result.data?.duplicate === true ? null : getSecureCheckoutUrl(result.data?.checkout_url),
        message: String(result.data?.message ||
          (result.data?.prompt_sent === true
            ? "Approve the payment on your phone."
            : "ObPay did not confirm a phone prompt. Your payment is being checked; do not retry.")),
      });
    }

    const { data: profile, error: profileError } = await admin.from("profiles")
      .select("country_code,country")
      .eq("id", caller.id)
      .maybeSingle();
    if (profileError || !profile) {
      console.error("Activation country lookup failed:", profileError?.message || "profile not found");
      return json({ error: "Your country profile could not be verified. Contact support." }, 400);
    }
    const countryCode = String(profile.country_code || "").trim().toUpperCase();
    if (!/^[A-Z]{2}$/.test(countryCode)) {
      return json({ error: "Your profile is missing a valid ISO country code. Contact support to update it." }, 400);
    }

    let countryGroup = "international";
    if (countryCode === "UG") countryGroup = "uganda";
    else {
      const { data: groupData, error: groupError } = await admin.from("activation_country_group_map")
        .select("country_group")
        .eq("country_code", countryCode)
        .maybeSingle();
      if (groupError) {
        console.error("Activation country group lookup failed:", groupError.message);
        return json({ error: "Activation prices could not be loaded." }, 503);
      }
      if (groupData?.country_group) countryGroup = groupData.country_group;
    }

    const { data: packages, error: packageError } = await admin.from("activation_package_prices")
      .select("country_group,package_code,fee_amount,fee_currency,commission_l1_ugx,commission_l2_ugx,commission_l3_ugx")
      .eq("country_group", countryGroup)
      .eq("package_code", "activation")
      .order("fee_amount", { ascending: true });
    if (packageError || !packages?.length) {
      console.error("Activation package lookup failed:", packageError?.message || "no packages configured");
      return json({ error: "Activation packages are temporarily unavailable." }, 503);
    }

    if (action === "get_options") {
      const currencies = Array.from(new Set(packages.map((item: ActivationPackage) => item.fee_currency)));
      const { data: channels, error: channelError } = await admin.from("activation_payment_channels")
        .select("id,country_group,currency,payment_method,display_name,instructions")
        .eq("country_group", countryGroup)
        .eq("enabled", true)
        .in("currency", currencies)
        .order("display_name", { ascending: true });
      if (channelError) {
        console.error("Activation payment channel lookup failed:", channelError.message);
        return json({ error: "Payment options could not be loaded." }, 503);
      }
      return json({
        ok: true,
        country: profile.country || countryCode,
        country_code: countryCode,
        country_group: countryGroup,
        packages: packages.map((item: ActivationPackage) => ({
          package_code: item.package_code,
          fee_amount: Number(item.fee_amount),
          fee_currency: item.fee_currency,
          commission_l1_ugx: Number(item.commission_l1_ugx),
          commission_l2_ugx: Number(item.commission_l2_ugx),
          commission_l3_ugx: Number(item.commission_l3_ugx),
        })),
        channels: channels || [],
      });
    }

    const packageCode = String(body?.package_code || "").toLowerCase();
    const paymentMethod = String(body?.payment_method || "");
    if (packageCode !== "activation" ||
        !["mobile_money", "mtn_mobile_money", "airtel_money", "bank_transfer"].includes(paymentMethod) ||
        !/^[a-z][a-z0-9_]{2,31}$/.test(paymentMethod)) {
      return json({ error: "Select account activation and a valid payment method." }, 400);
    }
    const packageRow = (packages as ActivationPackage[]).find((item) => item.package_code === packageCode);
    if (!packageRow) return json({ error: "Account activation is not configured for your country." }, 400);

    let channel: {
      payment_method: string;
      display_name: string;
      instructions: Record<string, unknown>;
    } | null = null;
    if (paymentMethod === "mobile_money") {
      if (countryGroup !== "uganda") {
        return json({ error: "Automatic MTN/Airtel routing is currently available for Uganda only." }, 400);
      }
      const { data: configuredChannels, error: channelError } = await admin.from("activation_payment_channels")
        .select("payment_method,display_name,instructions")
        .eq("country_group", countryGroup)
        .eq("currency", packageRow.fee_currency)
        .in("payment_method", ["mtn_mobile_money", "airtel_money"])
        .eq("enabled", true);
      const enabled = new Set((configuredChannels || []).map((item: any) => item.payment_method));
      if (channelError || !enabled.has("mtn_mobile_money") || !enabled.has("airtel_money")) {
        if (channelError) console.error("Activation auto-routing channel validation failed:", channelError.message);
        return json({ error: "Automatic Mobile Money checkout requires both MTN and Airtel channels to be enabled." }, 400);
      }
      channel = {
        payment_method: "mobile_money",
        display_name: "MTN or Airtel Mobile Money",
        instructions: {},
      };
    } else {
      const { data: configuredChannel, error: channelError } = await admin.from("activation_payment_channels")
        .select("payment_method,display_name,instructions")
        .eq("country_group", countryGroup)
        .eq("currency", packageRow.fee_currency)
        .eq("payment_method", paymentMethod)
        .eq("enabled", true)
        .maybeSingle();
      if (channelError || !configuredChannel) {
        if (channelError) console.error("Activation channel validation failed:", channelError.message);
        return json({ error: "This payment method is not currently configured for your package and country." }, 400);
      }
      channel = configuredChannel;
    }

    let fxRate = 1;
    let fxProvider: string | null = null;
    let fxAsOf: string | null = null;
    if (packageRow.fee_currency === "USD") {
      const exchange = await exchangeRateToUgx();
      fxRate = exchange.rate;
      fxProvider = "open.er-api.com";
      fxAsOf = exchange.asOf;
    }
    const accountingAmountUgx = packageRow.fee_currency === "USD"
      ? Math.round(Number(packageRow.fee_amount) * fxRate * 100) / 100
      : Number(packageRow.fee_amount);
    const commissions = Number(packageRow.commission_l1_ugx) +
      Number(packageRow.commission_l2_ugx) + Number(packageRow.commission_l3_ugx);
    if (!Number.isFinite(accountingAmountUgx) || accountingAmountUgx <= 0 || commissions > accountingAmountUgx) {
      return json({ error: "This package is not available at the current exchange rate. Contact support." }, 503);
    }

    const expiresAt = new Date(Date.now() + 15 * 60 * 1000).toISOString();
    const { data: quote, error: quoteError } = await admin.from("activation_payment_quotes").insert({
      user_id: caller.id,
      country_code: countryCode,
      country_group: countryGroup,
      package_code: packageRow.package_code,
      payment_method: channel.payment_method,
      expected_amount: packageRow.fee_amount,
      currency: packageRow.fee_currency,
      accounting_amount_ugx: accountingAmountUgx,
      commission_l1_ugx: packageRow.commission_l1_ugx,
      commission_l2_ugx: packageRow.commission_l2_ugx,
      commission_l3_ugx: packageRow.commission_l3_ugx,
      fx_rate: fxRate,
      fx_provider: fxProvider,
      fx_as_of: fxAsOf,
      expires_at: expiresAt,
    }).select("id").single();
    if (quoteError || !quote) {
      console.error("Activation quote could not be stored:", quoteError?.message || "missing quote");
      return json({ error: "A secure activation quote could not be created." }, 503);
    }

    return json({
      ok: true,
      quote_id: quote.id,
      package_code: packageRow.package_code,
      expected_amount: Number(packageRow.fee_amount),
      currency: packageRow.fee_currency,
      accounting_amount_ugx: accountingAmountUgx,
      fx_rate: fxRate,
      fx_provider: fxProvider,
      fx_as_of: fxAsOf,
      expires_at: expiresAt,
      payment_method: channel.payment_method,
      payment_display_name: channel.display_name,
      payment_instructions: channel.instructions,
    });
  } catch (error) {
    console.error("Activation checkout failed:", error);
    return json({
      error: error instanceof Error && error.name === "AbortError"
        ? "The currency-rate service timed out. Please try again."
        : error instanceof Error ? error.message : "Activation service is temporarily unavailable.",
    }, 500);
  }
});
