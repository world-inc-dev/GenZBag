type JsonRecord = Record<string, unknown>;

export type ObPayPaymentStatus = "success" | "failed" | "pending";

function isRecord(value: unknown): value is JsonRecord {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function isCheckoutLaunchApproved(enabled: string | undefined, approved: string | undefined): boolean {
  return enabled === "true" && approved === "true";
}

export function normalizeUgandaMobileNumber(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const digits = value.replace(/\D/g, "");
  const localNumber = digits.startsWith("256")
    ? digits.slice(3)
    : digits.startsWith("0")
      ? digits.slice(1)
      : digits;
  return /^7\d{8}$/.test(localNumber) ? "256" + localNumber : null;
}

export function obPayTransactionStatus(
  responseOk: boolean,
  body: unknown,
  expectedReference: string,
  expectedAmount: number,
  expectedCurrency: string,
): ObPayPaymentStatus {
  if (!responseOk || !Number.isSafeInteger(expectedAmount) || expectedAmount <= 0 || !isRecord(body) ||
      body.success !== true || !isRecord(body.data)) return "pending";

  const transaction = body.data;
  if (transaction.reference !== expectedReference || transaction.type !== "collection" ||
      Number(transaction.amount) !== expectedAmount ||
      String(transaction.currency || "").toUpperCase() !== expectedCurrency.toUpperCase()) return "pending";

  const status = String(transaction.status || "").toLowerCase();
  return status === "success" || status === "failed" ? status : "pending";
}