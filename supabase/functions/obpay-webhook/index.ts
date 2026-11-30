import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { parseObPayWebhook, sha256Hex, verifyObPaySignature } from "./verification.ts";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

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
  if (!["collection.success", "collection.failed"].includes(payload.event)) {
    return json({ error: "Unsupported payment event." }, 400);
  }
  const data = payload.data;
  if (!data?.reference || data.type !== "collection" ||
      !["success", "failed", "pending"].includes(data.status || "") ||
      typeof data.amount !== "number" || data.amount <= 0 ||
      typeof data.currency !== "string") {
    return json({ error: "Required payment fields are invalid." }, 400);
  }

  let verifiedStatus = data.status;
  if (payload.event === "collection.success") {
    const lookup = await fetch(
      "https://obpay.online/api/public/v1/transactions/" + encodeURIComponent(data.reference),
      { headers: { Authorization: "Bearer " + obpaySecret, Accept: "application/json" } },
    );
    const lookupBody = await lookup.json().catch(() => ({}));
    if (!lookup.ok || lookupBody?.success !== true) {
      return json({ error: "ObPay transaction could not be verified." }, 503);
    }
    const lookupData = lookupBody.data;
    if (lookupData?.reference !== data.reference ||
        lookupData?.type !== "collection" ||
        lookupData?.status !== "success" ||
        Number(lookupData?.amount) !== data.amount ||
        String(lookupData?.currency || "").toUpperCase() !== String(data.currency).toUpperCase()) {
      return json({ error: "ObPay transaction did not match the signed webhook." }, 409);
    }
    verifiedStatus = "success";
  }

  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: result, error } = await admin.rpc("process_obpay_activation_webhook", {
    p_reference: data.reference,
    p_event: payload.event,
    p_status: verifiedStatus,
    p_amount: data.amount,
    p_currency: data.currency,
    p_provider_reference: req.headers.get("X-ObPay-Event") || payload.event,
    p_payload_sha256: await sha256Hex(rawBody),
  });
  if (error) {
    console.error("ObPay webhook processing failed:", error.message);
    return json({ error: "Payment notification could not be processed." }, 503);
  }
  return json({ received: true, result });
});
