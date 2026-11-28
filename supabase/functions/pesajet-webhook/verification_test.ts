import {
  parsePesaJetWebhook,
  verifyPesaJetSignature,
} from "./verification.ts";

async function sign(payload: Record<string, unknown>, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = new Uint8Array(
    await crypto.subtle.sign(
      "HMAC",
      key,
      new TextEncoder().encode(JSON.stringify(payload)),
    ),
  );
  return Array.from(signature, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

Deno.test("accepts a correctly signed PesaJet payload", async () => {
  const payload = {
    event: "payment.completed",
    transactionId: "provider-transaction-123",
    reference: "GB-PJ-123456",
    status: "COMPLETED",
    amount: 18500,
    currency: "UGX",
    provider: "MTN",
  };
  const secret = "test-only-webhook-secret";
  const signature = await sign(payload, secret);
  if (!await verifyPesaJetSignature(JSON.stringify(payload), signature, secret)) {
    throw new Error("Expected the valid signature to verify.");
  }
});

Deno.test("rejects altered payloads and malformed signatures", async () => {
  const payload = {
    event: "payment.completed",
    transactionId: "provider-transaction-123",
    reference: "GB-PJ-123456",
    status: "COMPLETED",
    amount: 18500,
    currency: "UGX",
    provider: "MTN",
  };
  const secret = "test-only-webhook-secret";
  const signature = await sign(payload, secret);
  const altered = JSON.stringify({ ...payload, amount: 1 });
  if (await verifyPesaJetSignature(altered, signature, secret)) {
    throw new Error("An altered payload must not verify.");
  }
  if (await verifyPesaJetSignature(JSON.stringify(payload), "xyz", secret)) {
    throw new Error("A malformed signature must not verify.");
  }
});

Deno.test("canonicalizes the officially documented body signature field", async () => {
  const signedPayload = {
    event: "payment.failed",
    transactionId: "provider-transaction-456",
    reference: "GB-PJ-654321",
    status: "FAILED",
    amount: 18500,
    currency: "UGX",
    provider: "AIRTEL",
  };
  const secret = "test-only-webhook-secret";
  const signature = await sign(signedPayload, secret);
  const body = JSON.stringify({ ...signedPayload, signature });
  if (!await verifyPesaJetSignature(body, signature, secret)) {
    throw new Error("The signature field should be excluded from canonicalized body data.");
  }
  if (parsePesaJetWebhook(body).event !== "payment.failed") {
    throw new Error("Expected the signed webhook event to parse.");
  }
});
