import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { parseObPayWebhook, sha256Hex, verifyObPaySignature } from "./verification.ts";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

async function dispatchActivationReferralEmails(admin: any, activationId: string) {
 const {data:queued,error}=await admin.from("email_outbox").select("id,recipient_email,subject,html_body,text_body,attempts,idempotency_key").eq("activation_submission_id",activationId).eq("status","pending").order("created_at",{ascending:true});
 if(error){console.error("Could not load activation referral email queue:",error.message);return {sent:0,queued:0};}
 if(!queued?.length)return {sent:0,queued:0};
 const apiKey=Deno.env.get("RESEND_API_KEY"),sender=Deno.env.get("GENZBAG_FROM_EMAIL");
 if(!apiKey||!sender)return {sent:0,queued:queued.length};
 let sent=0;
 for(const item of queued){
  try{
   const response=await fetch("https://api.resend.com/emails",{method:"POST",headers:{"Authorization":"Bearer "+apiKey,"Content-Type":"application/json","Idempotency-Key":String(item.idempotency_key||item.id)},body:JSON.stringify({from:sender,to:[item.recipient_email],subject:item.subject,html:item.html_body,text:item.text_body})});
   const responseBody=await response.json().catch(()=>({}));
   if(!response.ok)throw new Error(responseBody?.message||responseBody?.name||("Resend returned "+response.status));
   const {error:updateError}=await admin.from("email_outbox").update({status:"sent",attempts:Number(item.attempts||0)+1,sent_at:new Date().toISOString(),last_error:null}).eq("id",item.id).eq("status","pending");
   if(updateError)throw updateError;
   sent++;
  }catch(err){
   const message=err instanceof Error?err.message:"Referral email delivery failed.";
   await admin.from("email_outbox").update({attempts:Number(item.attempts||0)+1,last_error:message.slice(0,1000)}).eq("id",item.id).eq("status","pending");
   console.error("Referral email remains queued:",message);
  }
 }
 return {sent,queued:queued.length-sent};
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
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);
  const secret = Deno.env.get("OBPAY_WEBHOOK_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const obpaySecret = Deno.env.get("OBPAY_SECRET_KEY");
  if (!secret || !obpaySecret || !supabaseUrl || !serviceRoleKey) {
    console.error("ObPay webhook is missing server configuration.");
    return json({ error: "Webhook service is not configured." }, 503);
  }

  let rawBody: string;
  try {
    rawBody = await readBoundedBody(req, 16_384);
  } catch (error) {
    return json({ error: error instanceof RangeError ? error.message : "Could not read webhook body." },
      error instanceof RangeError ? 413 : 400);
  }

  const signature = req.headers.get("X-ObPay-Signature") || "";
  if (!await verifyObPaySignature(rawBody, signature, secret)) {
    return json({ error: "Invalid webhook signature." }, 401);
  }

  let payload;
  try {
    payload = parseObPayWebhook(rawBody);
  } catch {
    return json({ error: "Webhook body is invalid." }, 400);
  }
  if (payload.event === "test.ping") return json({ received: true, ignored: true });
  const isCollection = ["collection.success", "collection.failed"].includes(payload.event);
  const isPayout = ["payout.success", "payout.failed"].includes(payload.event);
  if (!isCollection && !isPayout) {
    return json({ error: "Unsupported payment event." }, 400);
  }
  const data = payload.data;
  const expectedType = isPayout ? "payout" : "collection";
  const expectedStatus = payload.event.endsWith(".success") ? "success" : "failed";
  if (!data?.reference || data.type !== expectedType ||
      data.status !== expectedStatus ||
      typeof data.amount !== "number" || data.amount <= 0 ||
      typeof data.currency !== "string") {
    return json({ error: "Required payment fields are invalid." }, 400);
  }

  const isWalletTopup = data.reference.toUpperCase().startsWith("GB-TU-");
  const isMarketplaceOrder = data.reference.toUpperCase().startsWith("GB-MP-");
  const isAutomaticPayout = data.reference.toUpperCase().startsWith("GB-WD-");
  const isMarketplaceCollection = data.reference.toUpperCase().startsWith("GB-MP-");
  if (isPayout && !isAutomaticPayout) return json({ received: true, ignored: true });
  let lookupData: Record<string, unknown> | null = null;
  const requiresLookup = payload.event === "collection.success" || isPayout;
  if (requiresLookup) {
    const lookup = await fetch(
      "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(data.reference),
      { headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" } },
    );
    const lookupValue: unknown = await lookup.json().catch(() => ({}));
    if (!lookup.ok || !isRecord(lookupValue) || lookupValue.success !== true || !isRecord(lookupValue.data)) {
      return json({ error: "ObPay transaction could not be verified." }, 503);
    }
    const candidate = lookupValue.data;
    const lookupStatus = String(candidate?.status || "").toLowerCase();
    if (candidate?.reference !== data.reference ||
        candidate?.type !== expectedType ||
        lookupStatus !== expectedStatus ||
        Number(candidate?.amount) !== data.amount ||
        String(candidate?.currency || "").toUpperCase() !== String(data.currency).toUpperCase()) {
      return json({ error: "ObPay transaction did not match the signed webhook." }, 409);
    }
    lookupData = candidate;
  }

  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const payloadHash = await sha256Hex(rawBody);
  let result: unknown;
  let error: { message: string } | null = null;
  if (isMarketplaceOrder) {
    const fee = lookupData?.fee_amount;
    const net = lookupData?.net_amount;
    if (expectedStatus === "success" &&
        (typeof fee !== "number" || !Number.isSafeInteger(fee) ||
          typeof net !== "number" || !Number.isSafeInteger(net) ||
          fee < 0 || fee > Number(lookupData?.amount) || net < 0 ||
          Number(lookupData?.amount) - fee !== net)) {
      return json({ error: "ObPay marketplace fee details could not be verified." }, 503);
    }
    const processed = await admin.rpc("process_marketplace_payment_status", {
      p_reference: data.reference,
      p_status: expectedStatus,
      p_amount: Number(lookupData?.amount ?? data.amount),
      p_provider_fee: typeof fee === "number" ? fee : null,
      p_currency: String(lookupData?.currency ?? data.currency),
      p_provider_reference: data.reference,
      p_payload_sha256: payloadHash,
      p_event: payload.event,
    });
    result = processed.data;
    error = processed.error;
  } else if (isWalletTopup) {
    const fee = lookupData?.fee_amount;
    const net = lookupData?.net_amount;
    if (expectedStatus === "success" &&
        (typeof fee !== "number" || !Number.isSafeInteger(fee) ||
          typeof net !== "number" || !Number.isSafeInteger(net) ||
          Number(lookupData?.amount) - fee !== net)) {
      return json({ error: "ObPay top-up fee details could not be verified." }, 503);
    }
    const processed = await admin.rpc("process_obpay_wallet_topup_status", {
      p_reference: data.reference,
      p_event: payload.event,
      p_status: expectedStatus,
      p_amount: lookupData ? Number(lookupData.amount) : data.amount,
      p_provider_fee: typeof fee === "number" ? fee : null,
      p_net_amount: typeof net === "number" ? net : null,
      p_currency: lookupData ? String(lookupData.currency || "") : data.currency,
      p_provider_reference: data.reference,
      p_payload_sha256: payloadHash,
    });
    result = processed.data;
    error = processed.error;
  } else if (isAutomaticPayout) {
    const fee = lookupData?.fee_amount ?? lookupData?.fee;
    const processed = await admin.rpc("process_obpay_withdrawal_status", {
      p_reference: data.reference,
      p_status: expectedStatus,
      p_amount: Number(lookupData?.amount),
      p_provider_fee: typeof fee === "number" ? fee : null,
      p_recipient_gets: typeof lookupData?.recipient_gets === "number" ? lookupData.recipient_gets : null,
      p_total_debit: typeof lookupData?.total_debit === "number" ? lookupData.total_debit : null,
      p_currency: String(lookupData?.currency || ""),
      p_fee_mode: String(lookupData?.fee_mode || ""),
      p_payload_sha256: payloadHash,
    });
    result = processed.data;
    error = processed.error;
  } else if (isMarketplaceCollection) {
    const processed = await admin.rpc("process_obpay_marketplace_webhook", {
      p_reference: data.reference,
      p_event: payload.event,
      p_status: expectedStatus,
      p_amount: lookupData ? Number(lookupData.amount) : data.amount,
      p_currency: lookupData ? String(lookupData.currency || "") : data.currency,
      p_provider_transaction_id: String(lookupData?.id || lookupData?.transaction_id || data.reference),
      p_payload_sha256: payloadHash,
    });
    result = processed.data;
    error = processed.error;
  } else {
    const processed = await admin.rpc("process_obpay_activation_webhook", {
      p_reference: data.reference,
      p_event: payload.event,
      p_status: expectedStatus,
      p_amount: data.amount,
      p_currency: data.currency,
      p_provider_reference: req.headers.get("X-ObPay-Event") || payload.event,
      p_payload_sha256: payloadHash,
    });
    result = processed.data;
    error = processed.error;
  }
  if (error) {
    console.error("ObPay webhook processing failed:", error.message);
    return json({ error: "Payment notification could not be processed." }, 503);
  }
  let referralEmailDispatch: { sent: number; queued: number } | null = null;
  if (!isWalletTopup && !isAutomaticPayout && !isMarketplaceCollection && isRecord(result)) {
    const activationId = String(result.activation_submission_id || "");
    if (/^[0-9a-f-]{36}$/i.test(activationId)) referralEmailDispatch = await dispatchActivationReferralEmails(admin, activationId);
  }
  return json({ received: true, result, referral_email_dispatch: referralEmailDispatch });
});
