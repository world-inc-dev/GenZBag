import { parseObPayWebhook, verifyObPaySignature } from "./verification.ts";

async function sign(body: string, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(body)),
  );
  return Array.from(signature, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

Deno.test("accepts a correctly signed ObPay webhook", async () => {
  const body = JSON.stringify({
    event: "collection.success",
    data: {
      reference: "GB-OBP-123",
      type: "collection",
      status: "success",
      amount: 18500,
      currency: "UGX",
    },
  });
  const secret = "whsec_test_only";
  const signature = await sign(body, secret);
  if (!await verifyObPaySignature(body, signature, secret)) {
    throw new Error("Expected the valid signature to verify.");
  }
  if (parseObPayWebhook(body).data?.reference !== "GB-OBP-123") {
    throw new Error("Expected the webhook reference to parse.");
  }
});

Deno.test("rejects altered ObPay webhook payloads", async () => {
  const body = '{"event":"collection.success","data":{"reference":"GB-OBP-123","amount":18500}}';
  const secret = "whsec_test_only";
  const signature = await sign(body, secret);
  const altered = body.replace("18500", "1");
  if (await verifyObPaySignature(altered, signature, secret)) {
    throw new Error("An altered payload must not verify.");
  }
});

Deno.test("rejects malformed signature formats", async () => {
  if (await verifyObPaySignature("{}", "not-a-signature", "whsec_test_only")) {
    throw new Error("A malformed signature must not verify.");
  }
});

Deno.test("parses collection fee and net amount plus payout fields", () => {
  const collection = parseObPayWebhook(JSON.stringify({
    event: "collection.success",
    data: {
      reference: "GB-TOPUP-123",
      fee_amount: 250,
      net_amount: 9750,
      currency: "UGX",
    },
  }));
  if (collection.data?.fee_amount !== 250 || collection.data.net_amount !== 9750) {
    throw new Error("Expected collection fee and net amount to parse.");
  }

  const payout = parseObPayWebhook(JSON.stringify({
    event: "payout.success",
    data: {
      reference: "GB-PAYOUT-123",
      recipient_gets: 9750,
      total_debit: 10000,
      fee_mode: "amount",
    },
  }));
  if (payout.data?.recipient_gets !== 9750 || payout.data.total_debit !== 10000 ||
      payout.data.fee_mode !== "amount") {
    throw new Error("Expected payout fee-mode and recipient fields to parse.");
  }
});
