export type ObPayWebhook = {
  event: string;
  created_at?: string;
  data?: {
    reference?: string;
    type?: string;
    status?: string;
    amount?: number;
    fee?: number;
    fee_amount?: number;
    net_amount?: number;
    recipient_gets?: number;
    total_debit?: number;
    fee_mode?: string;
    currency?: string;
    phone_number?: string;
    metadata?: Record<string, unknown>;
  };
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function parseObPayWebhook(rawBody: string): ObPayWebhook {
  const parsed: unknown = JSON.parse(rawBody);
  if (!isRecord(parsed) || typeof parsed.event !== "string") {
    throw new Error("Webhook body must be an object with an event name.");
  }
  const data = isRecord(parsed.data) ? parsed.data : undefined;
  return {
    event: parsed.event,
    created_at: typeof parsed.created_at === "string" ? parsed.created_at : undefined,
    data: data ? {
      reference: typeof data.reference === "string" ? data.reference : undefined,
      type: typeof data.type === "string" ? data.type : undefined,
      status: typeof data.status === "string" ? data.status : undefined,
      amount: typeof data.amount === "number" ? data.amount : undefined,
      fee: typeof data.fee === "number" ? data.fee : undefined,
      fee_amount: typeof data.fee_amount === "number" ? data.fee_amount : undefined,
      net_amount: typeof data.net_amount === "number" ? data.net_amount : undefined,
      recipient_gets: typeof data.recipient_gets === "number" ? data.recipient_gets : undefined,
      total_debit: typeof data.total_debit === "number" ? data.total_debit : undefined,
      fee_mode: typeof data.fee_mode === "string" ? data.fee_mode : undefined,
      currency: typeof data.currency === "string" ? data.currency : undefined,
      phone_number: typeof data.phone_number === "string" ? data.phone_number : undefined,
      metadata: isRecord(data.metadata) ? data.metadata : undefined,
    } : undefined,
  };
}

export async function verifyObPaySignature(
  rawBody: string,
  signature: string,
  secret: string,
): Promise<boolean> {
  if (!/^[0-9a-f]{64}$/i.test(signature) || !secret) return false;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const expected = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(rawBody)),
  );
  const provided = new Uint8Array(
    signature.match(/.{2}/g)!.map((byte) => Number.parseInt(byte, 16)),
  );
  if (provided.length !== expected.length) return false;
  let difference = 0;
  for (let i = 0; i < expected.length; i++) difference |= expected[i] ^ provided[i];
  return difference === 0;
}

export async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), (byte) =>
    byte.toString(16).padStart(2, "0")).join("");
}
