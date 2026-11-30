"""GenZBag / ObPay verification decision simulator.

LOCAL TEST ONLY:
- Makes no network requests.
- Does not read credentials or secrets.
- Does not connect to Supabase.
- Does not create or activate member accounts.
- signature_valid is a mock fixture, NOT real HMAC verification.
"""

from dataclasses import dataclass


@dataclass(frozen=True)
class ExpectedPayment:
    reference: str
    amount: int
    currency: str


@dataclass(frozen=True)
class MockProviderResult:
    reference: str
    amount: int
    currency: str
    status: str
    signature_valid: bool


class MockVerifier:
    def __init__(self):
        self.processed_event_ids = set()

    def evaluate(self, expected, result, event_id):
        # In production, signature_valid must come from real raw-body
        # HMAC verification. This simulator only uses a test boolean.
        if not result.signature_valid:
            return "REJECTED: invalid signature"

        if result.reference != expected.reference:
            return "REJECTED: reference mismatch"

        if result.amount != expected.amount:
            return "REJECTED: amount mismatch"

        if result.currency.upper() != expected.currency.upper():
            return "REJECTED: currency mismatch"

        if result.status.lower() not in {"success", "completed"}:
            return "REJECTED: payment not successful"

        if event_id in self.processed_event_ids:
            return "IGNORED: duplicate event"

        self.processed_event_ids.add(event_id)
        return "ELIGIBLE IN SIMULATION ONLY: would activate"


def run_tests():
    expected = ExpectedPayment(
        reference="GB-MOCK-001",
        amount=18500,
        currency="UGX",
    )
    verifier = MockVerifier()

    cases = [
        (
            "Valid payment",
            MockProviderResult("GB-MOCK-001", 18500, "UGX", "success", True),
            "event-001",
            "ELIGIBLE IN SIMULATION ONLY: would activate",
        ),
        (
            "Wrong reference",
            MockProviderResult("GB-WRONG", 18500, "UGX", "success", True),
            "event-002",
            "REJECTED: reference mismatch",
        ),
        (
            "Wrong amount",
            MockProviderResult("GB-MOCK-001", 10000, "UGX", "success", True),
            "event-003",
            "REJECTED: amount mismatch",
        ),
        (
            "Wrong currency",
            MockProviderResult("GB-MOCK-001", 18500, "USD", "success", True),
            "event-004",
            "REJECTED: currency mismatch",
        ),
        (
            "Failed payment",
            MockProviderResult("GB-MOCK-001", 18500, "UGX", "failed", True),
            "event-005",
            "REJECTED: payment not successful",
        ),
        (
            "Invalid signature fixture",
            MockProviderResult("GB-MOCK-001", 18500, "UGX", "success", False),
            "event-006",
            "REJECTED: invalid signature",
        ),
        (
            "Duplicate notification",
            MockProviderResult("GB-MOCK-001", 18500, "UGX", "success", True),
            "event-001",
            "IGNORED: duplicate event",
        ),
    ]

    print("GenZBag ObPay mock verification tests")
    print("=" * 42)
    failures = 0

    for name, result, event_id, expected_outcome in cases:
        actual = verifier.evaluate(expected, result, event_id)
        passed = actual == expected_outcome
        print(f"[{'PASS' if passed else 'FAIL'}] {name}: {actual}")
        if not passed:
            failures += 1

    print("=" * 42)
    print(f"{len(cases) - failures}/{len(cases)} tests passed")
    print("Simulation only: no payment or account activation occurred.")
    return failures


if __name__ == "__main__":
    raise SystemExit(1 if run_tests() else 0)
