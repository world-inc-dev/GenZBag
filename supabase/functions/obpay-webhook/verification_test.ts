const encoder = new TextEncoder();

async function signBody(body: string, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );

  const signature = await crypto.subtle.sign(
    "HMAC",
    key,
    encoder.encode(body),
  );

  return Array.from(new Uint8Array(signature))
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

async function verifyBody(
  body: string,
  signature: string,
  secret: string,
): Promise<boolean> {
  if (!/^[a-f0-9]{64}$/i.test(signature)) return false;

  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["verify"],
  );

  const bytes = new Uint8Array(
    signature.match(/.{2}/g)!.map((byte) => parseInt(byte, 16)),
  );

  return crypto.subtle.verify(
    "HMAC",
    key,
    bytes,
    encoder.encode(body),
  );
}

Deno.test("accepts a valid simulated signature", async () => {
  const secret = "LOCAL-TEST-SECRET-ONLY";
  const body = '{"event":"collection.success","test_mode":true}';
  const signature = await signBody(body, secret);

  if (!(await verifyBody(body, signature, secret))) {
    throw new Error("Valid signature was rejected");
  }
});

Deno.test("rejects a modified payload", async () => {
  const secret = "LOCAL-TEST-SECRET-ONLY";
  const body = '{"event":"collection.success","test_mode":true}';
  const signature = await signBody(body, secret);

  if (await verifyBody(body + " ", signature, secret)) {
    throw new Error("Modified payload was accepted");
  }
});

Deno.test("rejects an invalid signature format", async () => {
  const accepted = await verifyBody(
    '{"test_mode":true}',
    "not-a-valid-signature",
    "LOCAL-TEST-SECRET-ONLY",
  );

  if (accepted) {
    throw new Error("Invalid signature format was accepted");
  }
});
