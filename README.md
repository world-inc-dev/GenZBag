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
  - `activation-checkout` — issues server-priced activation options and one-use payment quotes, starts ObPay collections and checks transaction status.
  - `wallet-topup` — starts authenticated member wallet collections and credits only verified net amounts after confirmed ObPay fees.
  - `marketplace-checkout` — starts buyer collections for approved Uganda-UGX listings, verifies ObPay status, and issues short-lived digital download links only to buyers whose orders are complete.
  - `withdrawal-payout` — submits eligible withdrawal requests and contains an idempotent payout path that stays disabled until the merchant fee mode is confirmed.
  - `obpay-webhook` — verifies signed ObPay event notifications and delegates exact payment matching, wallet crediting and payout completion to service-role-only database functions.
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
- Spend-only member wallet top-ups, mobile-money withdrawal requests, status history and eligibility checks.
- Marketplace listings, buyer checkout, seller earnings holds, manual payout requests, buyer reviews and disputes (when the marketplace migration and provider gates have been configured).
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

Uganda mobile-money checkout offers one MTN/Airtel option. Members use their registered phone number; ObPay detects the carrier from that number and sends the approval prompt through MTN or Airtel. The server verifies the exact transaction reference, collection type, amount and currency before activating the account; the dashboard opens automatically when verification reaches the member checkout. Both Uganda network channels must be enabled for automatic routing. Bank transfers use a separate manual-review flow: members submit the bank transaction reference against their quote, and an administrator confirms the actual funds and matching amount/currency before approval. A reference or screenshot alone is not proof of payment. Configure a verified beneficiary and transfer instructions before enabling the `bank_transfer` channel. Rejection requires a reason and allows resubmission. Approval, commissions, and ledger writes are atomic and idempotent; refunds require an actual refund reference and reverse the recorded ledger entries.

The ObPay checkout, spend-only wallet top-up and webhook integrations are implemented. Top-ups are credited only after a provider lookup confirms the exact collection amount, fee, net amount and currency; the credited net balance can fund eligible GenZBag purchases but is excluded from withdrawal eligibility. Store `OBPAY_SECRET_KEY` and `OBPAY_WEBHOOK_SECRET` only in Supabase Edge Function secrets; keep `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` server-side. Configure `RESEND_API_KEY` and `GENZBAG_FROM_EMAIL` for activation and referral email delivery. Never put secrets in the static frontend. A successful provider test ping confirms callback reachability only, not a real payment or activation.

Automatic ObPay payouts are guarded and remain off until the merchant account is confirmed to use `fee_mode=amount` (the provider fee is deducted from the requested payout). Only after verifying that saved provider setting should an operator set both `OBPAY_PAYOUT_FEE_MODE_CONFIRMED=amount` and `OBPAY_AUTO_PAYOUTS_ENABLED=true` as Edge Function secrets. Do not set these flags as part of routine deployment. A payout is marked paid only after a provider transaction lookup confirms its reference, type, status, amount, currency, fee mode and recipient amount; uncertain outcomes remain in processing and are never resent automatically.

Before enabling live collections, back up and inspect the existing Supabase schema, confirm the country-fees and referral-commissions migrations are applied, apply `20261130_obpay_auto_activation.sql`, `20261130_obpay_mobile_money_auto_routing.sql` and `20261201_wallet_topups_and_guarded_payouts.sql`, verify merchant instructions and payment channels, deploy `activation-checkout`, `wallet-topup`, `withdrawal-payout` and `obpay-webhook`, register `https://PROJECT.supabase.co/functions/v1/obpay-webhook` in ObPay, and complete an authorized end-to-end collection with signed callback and transaction lookup. Do not apply database patches blindly to production or enable automatic payouts before the saved fee mode is verified.

Automatic activation occurs only after exact reference, type, amount and currency verification. Pending prompts and browser redirects are not proof of payment.

## Marketplace money movement

The marketplace now has a server-priced Uganda UGX/ObPay collection path. Each order snapshots its gross price and administrator-configured category commission. ObPay collection fees are recorded separately and absorbed by the platform; seller net earnings are gross sales less the category commission. Payment is credited to a seller's **pending** marketplace balance only after provider verification. Earnings become withdrawable only after buyer delivery/completion confirmation or an administrator resolves a dispute to release them.

Seller verification and listing publication are separate manual admin decisions. Digital products use a private Supabase Storage bucket; only the buyer of a confirmed, paid order receives a five-minute signed download link. Seller payout requests reserve cleared earnings, require a minimum UGX 10,000, and remain manual. Rejecting a request returns the reserved balance. Recording a payout as paid requires the actual external transfer reference. Refunds are not automated: an administrator must complete the actual provider refund first and then record its reference and exact gross amount. If seller funds cannot cover the seller-net reversal, the system blocks the refund record and requires financial reconciliation.

An inconclusive ObPay collection remains pending. Before an administrator closes one as unpaid, they must check that exact reference with ObPay, confirm no funds were collected, and record the lookup evidence; uncertain or unavailable provider results must not be closed or retried.

The new additive migration `database/patches/20261201_marketplace_financial_operations.sql` creates the marketplace tables, isolated seller/platform ledgers, RLS policies, private digital-product bucket and guarded database functions. It seeds supported country codes, but all countries—including Uganda—start disabled, and no category commission rates are seeded. An administrator must configure categories/rates and independently verify the merchant's Uganda collection, settlement and refund arrangements before enabling Uganda in the admin Marketplace page. Kenya (KES), Tanzania (TZS), Rwanda (RWF), South Sudan (SSP), other African currencies and USD remain disabled; the integrated marketplace provider path does not support them. Never enable a region based only on the presence of a country row or a successful provider ping.

Before marketplace checkout is enabled, back up and inspect the production schema, apply the new migration, deploy `marketplace-checkout`, update/deploy `obpay-webhook` and `admin-management`, configure the ObPay secrets, verify the private Storage bucket and signed webhook, set category commissions, independently validate merchant settlement/refund procedures, and complete authorized end-to-end tests for payment, delivery hold/release, dispute, refund, digital download, payout rejection and manual payout reference recording. Real payments cannot be initiated until an administrator deliberately enables the verified Uganda provider gate. Keep other countries disabled until a provider integration and settlement/refund process have been separately implemented and verified.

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

The member's **Available Balance** includes referral commissions and confirmed net wallet top-ups, less withdrawal reservations, reversals, voucher purchases and client activation payments. Wallet top-ups are spend-only and are excluded from the separate **Withdrawable Balance** calculation. Top-up credits cannot be withdrawn. Task rewards and welcome bonuses are tracked separately and are not automatically withdrawable.

The withdrawal flow:
1. Checks activation, at least 3 active direct referrals, minimum amount, network, mobile number and available balance.
2. Reserves the requested amount plus the configured 0.80% service fee in the reward ledger.
3. Creates a withdrawal request for administrator review. Automatic ObPay submission stays disabled until the merchant fee mode is confirmed and the guarded server flags are deliberately enabled.
4. Returns reserved funds through a ledger reversal if the request is rejected.
5. Allows an administrator to mark an approved request as paid only after entering a transaction reference.

**Important:** A withdrawal request is not a payment. While automatic payouts are disabled, an administrator must execute any real transfer separately through an approved provider and record the genuine transaction reference. If automation is enabled after the ObPay fee-mode gate is verified, a request is still not marked paid until ObPay confirms success. Do not advertise wallet credits as guaranteed cash or claim that a payout occurred merely because a request was submitted or approved.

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

## Marketplace

The Marketplace member workspace and administrator console include:

- Seller applications, seller approval/suspension, listing moderation and administrator-configurable category commission rates.
- Physical products, digital products, creative/business services and learning materials.
- Private digital-file storage (25 MB limit for supported document/archive/image formats). Sellers upload files while listings are drafts; approved listings become visible after moderation. Customers receive short-lived signed download links only after a verified purchase and seller submission.
- ObPay collection initiation and signed webhook/transaction-verification handling, with an explicit `MARKETPLACE_CHECKOUT_ENABLED` feature gate. **The gate remains disabled** until the complete collection, webhook, fulfilment, refund and reconciliation lifecycle is tested with an authorized provider test.
- Seller fulfilment updates and customer completion confirmation. Seller earnings are released to a separate Marketplace ledger only when the order item is accepted.
- Buyer/seller dispute intake, seller responses and administrator resolution.
- Manual seller payout requests. Funds are reserved in the Marketplace ledger; administrators record a payout as paid only after a real external transfer and its transaction reference are available. No automatic seller transfers are enabled.
- Manual customer-refund recording after the administrator has sent the refund externally. The system records the external reference and reverses Marketplace seller earnings/commission where applicable, but does not send or independently provider-verify the refund.
- Administrator financial reconciliation by currency: gross recorded collections, manual refund records, net after recorded refunds, commission entries/reversals, seller ledger net, paid manual payouts and open payout reservations. Cash on hand remains unavailable until bank and mobile-money statements are reconciled.

Marketplace balances and seller earnings are separate from activation, referral, task-reward and member-wallet balances. A payment prompt is not proof of payment; only verified provider events and transaction lookups can confirm collections. A manually entered refund/payout reference is an audit record, not independent provider verification. Do not enable live checkout or represent ledger balances as cash reserves before end-to-end tests, provider approval, financial reconciliation and applicable legal/consumer-protection review.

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
5. Configure ObPay live API and webhook secrets, register the HTTPS callback, verify merchant instructions, and complete an authorized end-to-end collection and status lookup. A test ping alone does not confirm payment or activation.
6. Obtain the appropriate payment-provider approval, business/legal advice, consumer-protection and fraud controls before any real-money payout or financial promotion.
7. Reconcile actual cash receipts, platform income, member liabilities, expenses and payouts independently. Database ledger credits are not proof of bank or mobile-money funds.
8. Export a verified database backup, all migrations and Edge Function source, and prepare a secure transfer of GitHub/Supabase ownership and secrets.

## Legacy prototype files

`registration.py` and `setup_genzbag.py` are retained as early FastAPI/SQLite prototype material. GitHub Pages does not execute Python; the current browser application uses Supabase.

## Sale handover

See [`SALE_HANDOVER.md`](SALE_HANDOVER.md) for the point-in-time technical inventory, database activity snapshot, money-movement limitations, security status and buyer due-diligence checklist.

A complete transfer should include the GitHub repository and Pages configuration, Supabase project ownership, full database migration/export, Edge Function source, Auth/redirect/email configuration, domain or DNS assets if any, third-party content licences, financial reconciliation, and a written list of known limitations. Transfer secrets directly to the buyer using a secure method; never put them in this repository.

A buyer should independently verify the source, database, user permissions, financial records, third-party licences and legal obligations before accepting the platform.
