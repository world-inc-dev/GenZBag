export type PesaJetWebhook = {
  event: string;
  transactionId?: string;
  status?: string;
  amount?: number;
  currency?: string;
  provider?: string;
  reference?: string;
  providerReference?: string;
  failureReason?: string;
  signature?: string;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function parsePesaJetWebhook(rawBody: string): PesaJetWebhook {
  const parsed: unknown = JSON.parse(rawBody);
  if (!isRecord(parsed) || typeof parsed.event !== "string") {
    throw new Error("Webhook body must be an object with an event name.");
  }
  return {
    event: parsed.event,
    transactionId: typeof parsed.transactionId === "string" ? parsed.transactionId : undefined,
    status: typeof parsed.status === "string" ? parsed.status : undefined,
    amount: typeof parsed.amount === "number" ? parsed.amount : undefined,
    currency: typeof parsed.currency === "string" ? parsed.currency : undefined,
    provider: typeof parsed.provider === "string" ? parsed.provider : undefined,
    reference: typeof parsed.reference === "string" ? parsed.reference : undefined,
    providerReference: typeof parsed.providerReference === "string" ? parsed.providerReference : undefined,
    failureReason: typeof parsed.failureReason === "string" ? parsed.failureReason : undefined,
    signature: typeof parsed.signature === "string" ? parsed.signature : undefined,
  };
}

export function canonicalizePesaJetBody(rawBody: string): string {
  const parsed: unknown = JSON.parse(rawBody);
  if (!isRecord(parsed)) throw new Error("Webhook body must be a JSON object.");
  const { signature: _signature, ...signedPayload } = parsed;
  return JSON.stringify(signedPayload);
}

function decodeHex(value: string): Uint8Array | null {
  if (!/^(?:[0-9a-f]{2})+$/i.test(value)) return null;
  const bytes = new Uint8Array(value.length / 2);
  for (let i = 0; i < bytes.length; i++) {
    bytes[i] = Number.parseInt(value.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

export async function verifyPesaJetSignature(
  rawBody: string,
  signature: string,
  secret: string,
): Promise<boolean> {
  const provided = decodeHex(signature.trim());
  if (!provided || !secret) return false;

  let canonicalBody: string;
  try {
    canonicalBody = canonicalizePesaJetBody(rawBody);
  } catch {
    return false;
  }

  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const expected = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(canonicalBody)),
  );
  if (provided.length !== expected.length) return false;

  let difference = 0;
  for (let i = 0; i < expected.length; i++) difference |= expected[i] ^ provided[i];
  return difference === 0;
}

export async function sha256Hex(value: string): Promise<string> {
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
  );
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}
