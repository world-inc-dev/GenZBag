import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import {
  canonicalizePesaJetBody,
  parsePesaJetWebhook,
  type PesaJetWebhook,
  sha256Hex,
  verifyPesaJetSignature,
} from "./verification.ts";

type SupabaseAdminClient = ReturnType<typeof createClient<any>>;

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

function requiredString(value: unknown, maxLength: number): string | null {
  if (typeof value !== "string") return null;
  const normalized = value.trim();
  return normalized.length > 0 && normalized.length <= maxLength ? normalized : null;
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

async function dispatchActivationEmails(admin: SupabaseAdminClient, activationId: string) {
  const { data: queued, error } = await admin.from("email_outbox")
    .select("id,recipient_email,subject,html_body,text_body,attempts,idempotency_key")
    .eq("activation_submission_id", activationId)
    .eq("status", "pending")
    .order("created_at", { ascending: true });
  if (error) {
    console.error("Could not load activation notification queue:", error.message);
    return;
  }
  if (!queued?.length) return;

  const apiKey = Deno.env.get("RESEND_API_KEY");
  const sender = Deno.env.get("GENZBAG_FROM_EMAIL");
  if (!apiKey || !sender) {
    console.error("Activation notifications remain queued; Resend is not configured.");
    return;
  }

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
    } catch (error) {
      const message = error instanceof Error ? error.message : "Email delivery failed.";
      const { error: updateError } = await admin.from("email_outbox").update({
        attempts: Number(item.attempts || 0) + 1,
        last_error: message.slice(0, 1000),
      }).eq("id", item.id).eq("status", "pending");
      if (updateError) console.error("Could not record activation notification failure:", updateError.message);
      console.error("Activation notification delivery failed:", message);
    }
  }
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const contentLength = Number(req.headers.get("content-length") || 0);
  if (contentLength > 16_384) return json({ error: "Request is too large." }, 413);

  const webhookSecret = Deno.env.get("PESAJET_WEBHOOK_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!webhookSecret || !supabaseUrl || !serviceRoleKey) {
    console.error("PesaJet webhook is missing server configuration.");
    return json({ error: "Webhook service is not configured." }, 503);
  }

  let rawBody: string;
  try {
    rawBody = await readBoundedBody(req, 16_384);
  } catch (error) {
    if (error instanceof RangeError) return json({ error: error.message }, 413);
    return json({ error: "Could not read webhook body." }, 400);
  }

  let payload: PesaJetWebhook;
  try {
    payload = parsePesaJetWebhook(rawBody);
  } catch {
    return json({ error: "Webhook body is invalid." }, 400);
  }

  const signature = req.headers.get("X-Webhook-Signature") || payload.signature || "";
  let signatureValid = false;
  try {
    signatureValid = await verifyPesaJetSignature(rawBody, signature, webhookSecret);
  } catch (error) {
    console.error("PesaJet signature verification failed:", error);
    return json({ error: "Webhook verification is temporarily unavailable." }, 503);
  }
  if (!signatureValid) return json({ error: "Invalid webhook signature." }, 401);

  if (payload.event === "ping" || payload.event === "webhook.test") {
    return json({ received: true, ignored: true });
  }
  if (!["payment.completed", "payment.failed", "payment.expired"].includes(payload.event)) {
    return json({ error: "Unsupported payment event." }, 400);
  }

  const transactionId = requiredString(payload.transactionId, 120);
  const reference = requiredString(payload.reference, 120);
  const status = requiredString(payload.status, 32);
  const currency = requiredString(payload.currency, 3);
  const provider = requiredString(payload.provider, 32);
  const amount = typeof payload.amount === "number" ? payload.amount : Number.NaN;
  if (!transactionId || !reference || !status || !currency || !provider ||
      !Number.isFinite(amount) || amount <= 0 ||
      (payload.providerReference !== undefined && !requiredString(payload.providerReference, 120)) ||
      (payload.failureReason !== undefined && !requiredString(payload.failureReason, 500))) {
    return json({ error: "Required payment fields are invalid." }, 400);
  }

  const eventHash = await sha256Hex(canonicalizePesaJetBody(rawBody));
  const admin = createClient<any>(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data, error } = await admin.rpc("process_pesajet_activation_webhook", {
    p_transaction_id: transactionId,
    p_reference: reference,
    p_event: payload.event,
    p_status: status,
    p_amount: amount,
    p_currency: currency,
    p_provider: provider,
    p_provider_reference: payload.providerReference || null,
    p_failure_reason: payload.failureReason || null,
    p_payload_sha256: eventHash,
  });
  if (error) {
    console.error("PesaJet webhook processing failed:", error.message);
    return json({ error: "Payment notification could not be processed." }, 503);
  }

  if (typeof data?.activation_submission_id === "string") {
    await dispatchActivationEmails(admin, data.activation_submission_id);
  }
  return json({ received: true, result: data });
});
