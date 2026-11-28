# GenZBag

**Discover Opportunities. Complete Tasks. Track Verified Rewards.**

GenZBag is a mobile-first activities and rewards platform built for Uganda, Nigeria and the wider African market.

## Live project

- **Website:** https://world-inc-dev.github.io/GenZBag/
- **Source repository:** https://github.com/world-inc-dev/GenZBag
- **Frontend hosting:** GitHub Pages
- **Backend:** Supabase project (PostgreSQL, Auth, RLS and Edge Functions)

## Architecture

- Static single-page frontend in `index.html`.
- Supabase Auth for registration, email/password sign-in, username sign-in and password reset.
- PostgreSQL tables and database functions for member profiles, referrals, activities, task submissions, reward ledger, withdrawals, messaging, notifications, vouchers and administrator audit records.
- Edge Function source is versioned under `supabase/functions/`, with deployment settings in `supabase/config.toml`.
- Edge Functions:
  - `username-signin` — resolves a username to its account email and authenticates with Supabase Auth.
  - `signup-availability` — performs registration availability checks behind a server-side IP rate limit.
  - `activation-checkout` — issues server-priced activation options and one-use payment quotes, then submits references for manual review.
  - `pesajet-webhook` — verifies signed PesaJet event notifications and delegates payment matching and one-time activation to a service-role-only database function. It does not create payments or hosted checkout links.
  - `admin-management` — verifies the trusted administrator claim and performs privileged management actions.
- Browser code must contain only the Supabase publishable/anon key. Never commit a service-role key, password, OTP, mobile-money PIN or other secret.

## Member features

- Account registration, sign-in, password reset and profile.
- Country-priced account activation, payment-review status and referral commission history.
- Referral links, direct referral bonus status and referral network.
- Published sponsored activities, video views, music listening and timed challenges.
- Server-issued Math, Colour and Trivia challenge questions.
- Task submissions and administrator review.
- Reward history, available-balance view and net-profit tracking.
- Mobile-money withdrawal requests, status history and eligibility checks.
- Vouchers, client activation support, notifications and member messaging.

## Account activation and referral commissions

The additive `database/patches/20261129_activation_referral_commissions.sql` migration stores package prices and commissions in protected database configuration. Its defaults are:

| Region | Basic | Standard | Premium |
| --- | ---: | ---: | ---: |
| Uganda | UGX 18,500 | UGX 30,500 | UGX 50,500 |
| East Africa (excluding Uganda) | UGX 19,500 | UGX 31,500 | UGX 51,500 |
| Other Africa | UGX 20,500 | UGX 32,500 | UGX 52,500 |
| International | USD 10 | USD 15 | USD 25 |

Referral allocations are package-based and accounted in UGX: Basic UGX 8,000 / 4,000 / 2,000; Standard UGX 12,000 / 5,000 / 3,000; Premium UGX 20,000 / 8,000 / 4,000 for Levels 1–3. Eligible verified referrers receive their level's allocation; amounts for missing or ineligible levels remain in the platform ledger. International quotes store the server-fetched USD→UGX rate and snapshot. Country group is based on the member's saved ISO country code; registration country is self-declared and is not independent proof of location.

The existing member flow submits a transaction reference and payer phone after receiving a short-lived server quote. A reference or screenshot is not payment verification: an administrator must confirm actual funds and matching amount/currency before approval. Rejection requires a reason and allows resubmission. Approval, commissions, and ledger writes are atomic and idempotent; refunds require an actual refund reference and reverse the recorded ledger entries.

An additive PesaJet attempt/event schema, a service-role-only webhook processor, an HMAC-SHA256 verification Edge Function and an admin diagnostics view have been prepared in source. **Automatic activation is not live or ready to deploy.** No checkout-link initiation is implemented: the available official PesaJet SDK material documents a Mobile Money collection prompt, not the requested hosted checkout link. The published material also differs on signature serialization (canonicalized JSON in the TypeScript SDK versus raw bytes in a PHP example). Before using the webhook, obtain PesaJet's written confirmation of its hosted-link contract, exact event payload/signature rules, sandbox credentials and webhook registration procedure. Do not configure production secrets or promise automatic activation until those details have been verified against a real sandbox notification.

The migration has not been applied to a database and the Edge Function has not been deployed. Once PesaJet confirms its contract, store `PESAJET_WEBHOOK_SECRET`, `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` only as Supabase server-side secrets; configure `RESEND_API_KEY` and `GENZBAG_FROM_EMAIL` if activation/commission emails should be delivered. Never put these values in the static frontend. Run `deno test supabase/functions/pesajet-webhook/verification_test.ts` for local signature-unit tests; these tests do not represent a PesaJet sandbox payment or prove payment settlement.

Payment channels seed disabled. Do not enable one or instruct members to pay until the merchant recipient and instructions have been verified. Before deployment, back up and inspect the existing Supabase schema, apply `database/patches/20261128_activation_country_fees.sql` if it is not already applied, then review and apply `database/patches/20261129_activation_referral_commissions.sql` and deploy the updated Edge Functions. Do not apply these patches blindly to production; the new migration intentionally aborts if it finds duplicate email idempotency keys.

## Activity and reward rules

- Video viewing: maximum 5 starts per Kampala calendar day; reward timer is 60 seconds.
- Music listening: maximum 3 starts per Kampala calendar day; reward timer is 69 seconds.
- Daily Tap Earnings and Spin & Win limits are enforced by database functions.
- The dashboard's **Social Likes & Comments** section lists active General-category tasks. Eligible sponsored social tasks pay UGX 500 per approved like and UGX 1,000 per approved comment. Members submit proof for administrator review; rates apply only to active published campaigns and remain subject to campaign terms and platform rules.
- Math and Colour challenges use server-issued questions and require a perfect score to qualify for the displayed UGX 1,000 reward.
- Trivia Challenge uses server-issued questions and requires a perfect score to qualify for UGX 3,000.
- Challenge rewards are credited only after administrator approval.
- Some activity rewards are scheduled for a configured weekday. The member wallet releases eligible scheduled credits when it refreshes.
- The UGX 10,500 direct-referral bonus is a one-time bonus for 30 direct referrals and is credited to the available-balance ledger category.

All reward rules are implemented in database functions; browser-side timers and labels are not the authority for eligibility. A ledger credit is not proof of cash reserves or a completed payout.

## Wallet and withdrawals

The member's **Available Balance** is calculated from referral commission credits and the corresponding withdrawal, reversal, voucher-purchase and client-activation ledger entries. Task rewards and welcome bonuses are tracked separately and are not automatically withdrawable.

The withdrawal flow:
1. Checks activation, at least 3 active direct referrals, minimum amount, network, mobile number and available balance.
2. Reserves the requested amount plus the configured 0.80% service fee in the reward ledger.
3. Creates a withdrawal request for administrator review.
4. Returns reserved funds through a ledger reversal if the request is rejected.
5. Allows an administrator to mark an approved request as paid only after entering a transaction reference.

**Important:** GenZBag does not currently have an automated MTN or Airtel payout-provider integration. A withdrawal request is not a payment. An administrator must execute any real transfer separately through an approved provider and record the genuine transaction reference. Do not advertise wallet credits as guaranteed cash or claim that a payout occurred merely because a request was submitted or approved.

## Administrator console

Administrator access depends on the trusted Supabase Auth `app_metadata.role=admin` claim. Do not assign admin access through user-editable metadata or browser code.

The administrator console supports:
- Operational overview with a dashboard introduction, exact seven-day signup trend, money-in/out comparison, server-calculated retained-before-expenses figure, explicit unavailable net-profit status, withdrawal-status diagram and direct review-queue links.
- Responsive grouped navigation and a black terminal-style administrator sign-in with a rotating GenZBag mark, original browser-generated formant-filtered, pulsing robotic effects, a rapidly scrolling Python-style workspace boot stream (visual only; not executed), and inline credential prompts. Successful trusted-admin authentication shows an “Access granted” system screen; rejected credentials or roles show “Access denied” with a synthetic alarm and short robotic status voice when browser speech is available. Startup audio begins after an explicit click, there is no startup narration or skip control, and reduced-motion behavior is supported.
- Guided task creation with organized task details, rewards, availability, member instructions and a searchable task library.
- Submission review and reward approval.
- Member management and activation review, including package/channel configuration, referral chain, payment verification, rejection and refund history.
- Withdrawal review, rejection/refund and recording of a completed manual payout.
- Financial statement with verified income sources, member commission/reward balances and recorded withdrawals. Net profit is intentionally unavailable until business expenses and cash reconciliation are recorded; the retained-before-expenses figure is not cash on hand or net profit.
- Support and audit history.
- Member profile administration and email delivery actions.

Privileged administrator actions must remain behind the `admin-management` Edge Function or database functions that verify the trusted administrator claim. Never grant administrator rights from the frontend.

## Database security and recent hardening

The Supabase project has RLS enabled on application tables. Recent hardening includes:
- Enabling RLS on private challenge and activity-session tables.
- Adding missing foreign-key indexes and optimising selected RLS policies.
- Restricting the signup-availability database function to the service role; the public frontend now calls the rate-limited `signup-availability` Edge Function.
- Enforcing Kampala-day video and music limits in database functions, with transaction-level locks to prevent simultaneous requests bypassing the limits.
- Correcting the direct-referral bonus ledger entry type.
- Including pending scheduled rewards in the administrator financial summary.
- Publishing the Math and Colour challenge task records required by the secure challenge session function.

The Supabase migration history contains the applied changes. Before a buyer rebuilds the backend in another Supabase project, export and version the complete migration SQL, Edge Function source, Auth configuration and any required secrets through a secure handover process. The README and migration names alone are not a database backup.

## Deployment

The live frontend is deployed from the `main` branch using GitHub Pages. After a commit, confirm the corresponding Pages build in GitHub Actions before describing the change as deployed.

In Supabase Authentication → URL Configuration, configure:
- Site URL: `https://world-inc-dev.github.io/GenZBag/`
- Allowed redirect URLs: include the same live URL.

Confirm email delivery, password reset and signup redirects after any environment transfer.

## Known production-readiness requirements

GenZBag is an active software project, not yet a verified profitable business or a fully production-certified financial service. Before operating at scale or completing a sale, the owner/buyer should:
1. Enable Supabase leaked-password protection under Authentication → Sign In / Providers → Email → Prevent use of leaked passwords, if the project plan supports it (Supabase Pro and above), and review the remaining Auth security settings.
2. Complete a function-by-function review of the authenticated SECURITY DEFINER functions. They are used by member workflows and must not be indiscriminately revoked.
3. Run end-to-end tests with separate member and administrator accounts, including signup, referrals, challenges, task approvals, wallet reconciliation, voucher purchases, withdrawal rejection/refund and manual payout recording.
4. Configure `RESEND_API_KEY` and `GENZBAG_FROM_EMAIL` in Supabase and test queued activation and referral email delivery.
5. Configure and verify real merchant instructions before enabling payment channels. PesaJet automatic activation remains inactive until its hosted-checkout and webhook contracts are confirmed, sandbox-tested and deployed; otherwise administrators must verify actual receipts manually.
6. Obtain the appropriate payment-provider approval, business/legal advice, consumer-protection and fraud controls before any real-money payout or financial promotion.
7. Reconcile actual cash receipts, platform income, member liabilities, expenses and payouts independently. Database ledger credits are not proof of bank or mobile-money funds.
8. Export a verified database backup, all migrations and Edge Function source, and prepare a secure transfer of GitHub/Supabase ownership and secrets.

## Legacy prototype files

`registration.py` and `setup_genzbag.py` are retained as early FastAPI/SQLite prototype material. GitHub Pages does not execute Python; the current browser application uses Supabase.

## Sale handover

See [`SALE_HANDOVER.md`](SALE_HANDOVER.md) for the point-in-time technical inventory, database activity snapshot, money-movement limitations, security status and buyer due-diligence checklist.

A complete transfer should include the GitHub repository and Pages configuration, Supabase project ownership, full database migration/export, Edge Function source, Auth/redirect/email configuration, domain or DNS assets if any, third-party content licences, financial reconciliation, and a written list of known limitations. Transfer secrets directly to the buyer using a secure method; never put them in this repository.

A buyer should independently verify the source, database, user permissions, financial records, third-party licences and legal obligations before accepting the platform.
