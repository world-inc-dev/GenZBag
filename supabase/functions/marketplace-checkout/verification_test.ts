import {
  isCheckoutLaunchApproved,
  normalizeUgandaMobileNumber,
  obPayTransactionStatus,
} from "./verification.ts";

Deno.test("marketplace checkout requires the separate live-approval gate", () => {
  if (isCheckoutLaunchApproved("true", undefined)) throw new Error("Missing live approval must keep collections closed.");
  if (isCheckoutLaunchApproved("true", "false")) throw new Error("False live approval must keep collections closed.");
  if (!isCheckoutLaunchApproved("true", "true")) throw new Error("Both explicit gates should allow checkout.");
});

Deno.test("Uganda mobile-money numbers are normalized and validated", () => {
  const cases: Array<[unknown, string | null]> = [
    ["0712345678", "256712345678"],
    ["+256 712 345 678", "256712345678"],
    ["712345678", "256712345678"],
    ["0612345678", null],
    ["25671234567", null],
    [null, null],
  ];
  for (const [input, expected] of cases) {
    if (normalizeUgandaMobileNumber(input) !== expected) {
      throw new Error("Unexpected phone normalization for " + String(input));
    }
  }
});

Deno.test("provider confirmations require matching reference, type, amount and currency", () => {
  const transaction = {
    success: true,
    data: {
      reference: "GB-MP-ABCDEF0123456789",
      type: "collection",
      amount: 24000,
      currency: "UGX",
      status: "SUCCESS",
    },
  };
  const matchingStatus = obPayTransactionStatus(true, transaction, "GB-MP-ABCDEF0123456789", 24000, "UGX");
  if (matchingStatus !== "success") throw new Error("Matching provider confirmation was not accepted.");

  const mismatchedReference = structuredClone(transaction);
  mismatchedReference.data.reference = "GB-MP-OTHER";
  if (obPayTransactionStatus(true, mismatchedReference, "GB-MP-ABCDEF0123456789", 24000, "UGX") !== "pending") {
    throw new Error("Mismatched provider reference must remain pending.");
  }

  const failed = structuredClone(transaction);
  failed.data.status = "failed";
  if (obPayTransactionStatus(true, failed, "GB-MP-ABCDEF0123456789", 24000, "UGX") !== "failed") {
    throw new Error("A matching provider failure must be recognized.");
  }
});