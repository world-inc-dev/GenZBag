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
- Vouchers, client activation support, notifications and member messaging.

## Account activation and referral commissions

GenZBag currently presents one account activation option. For Uganda, the confirmed Basic activation fee is **UGX 18,000**. The confirmed Uganda referral commission allocations are **UGX 10,000 for Level 1, UGX 4,000 for Level 2 and UGX 2,000 for Level 3**. These values are stored in protected database configuration; the database is the source of truth. Do not hardcode old Basic/Standard/Premium prices or commission schedules into the frontend or operator instructions. For other countries and currencies, use only the values returned by the server-side activation options for that member's saved country configuration.

The member checkout obtains the available activation option, fee, currency and enabled payment channels from the server. For Uganda, the configured mobile-money channels are MTN and Airtel. A payment prompt, redirect, screenshot or submitted reference is not proof of payment. Activation must follow exact provider transaction verification for reference, collection type, amount and currency. Rejected manual bank-transfer submissions require a reason and must not activate an account.

After successful account creation, signed-in members see a 10-second congratulations message, then a focused activation screen with the server-provided fee and only currently enabled payment methods. The registered Mobile Money phone-number field appears only after the server returns a valid one-use quote. If email confirmation is required and signup does not produce a session, the same message is shown before directing the member to verify email and sign in; activation remains protected until authenticated.

ObPay credentials and webhook secrets belong only in Supabase Edge Function secrets. Keep the Supabase service-role key server-side; never put it in the static frontend or repository. Configure email-provider secrets only after the sending domain and recipient flows have been reviewed. A provider test ping confirms callback reachability only, not a successful collection, account activation or payout.

Automatic payouts remain disabled unless the payment provider's fee mode has been independently confirmed by the responsible adult operator and the payout safeguards have been reviewed. A payout must not be marked paid until a provider transaction lookup confirms the exact reference, type, status, amount, currency, fee mode and recipient amount. Uncertain outcomes must remain pending and must not be resent automatically.

**Live Marketplace collection status:** The separate `MARKETPLACE_CHECKOUT_ENABLED=true` and `MARKETPLACE_CHECKOUT_LIVE_APPROVED=true` launch gates have been enabled for production by explicit owner authorization. Do not weaken or replace the server-side approval gates, and do not run unapproved test charges against the production ObPay account. Existing order-status checks and eligible digital-download access remain separate actions. Live collection does not enable automatic payouts, and the remaining sandbox lifecycle, refunds, reconciliation and provider-compliance work must still be completed and independently reviewed.

Before any future production review, take and verify a recoverable database backup, inspect the current applied migration history, review all deployed Edge Function versions against the repository, verify payment-provider webhook registration and signature validation, and complete only provider-approved test transactions. Do not apply historical migration filenames blindly or change production payment/payout flags just to make the UI appear live.

Automatic activation must follow exact provider verification. Pending prompts and browser redirects are not proof of payment.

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

The member's **Available Balance** is calculated from referral commissions, less withdrawal reservations and reversals, voucher purchases and client activation payments. Confirmed wallet top-ups are spend-only and are displayed separately; they are excluded from the referral **Withdrawable Balance**. Task rewards and welcome bonuses are tracked separately from the referral wallet. **Net Profits** includes approved task rewards and referral commissions (as well as other qualifying reward entries); task earnings remain individually withdrawable only through their own task balance.

The referral-wallet withdrawal flow:
1. Checks activation, at least 3 active direct referrals, a minimum gross request of UGX 21,000, network, mobile number and available referral balance.
2. Calculates a 2.5% service fee from the gross request. The net payout is the gross request less this fee; the gross amount is reserved from the referral ledger.
3. Creates a withdrawal request for administrator review. Automatic ObPay submission stays disabled until the merchant fee mode is confirmed and the guarded server flags are deliberately enabled.
4. Returns reserved funds through a ledger reversal if the request is rejected.
5. Allows an administrator to mark an approved request as paid only after entering a transaction reference.

Task withdrawals are separate from the referral wallet. Each task uses only its own approved task-reward ledger balance and cannot be combined with earnings from another task. The 2.5% service fee is included in the gross amount reserved; the member receives the gross amount less the fee. Each task must independently meet the task withdrawal minimum shown in the member workspace.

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
- ObPay collection initiation and signed webhook/transaction-verification handling. Live collection requires both `MARKETPLACE_CHECKOUT_ENABLED=true` and the separate `MARKETPLACE_CHECKOUT_LIVE_APPROVED=true` launch gate. Both gates are enabled in production following explicit owner approval. The full ObPay sandbox lifecycle (collection, webhook, fulfilment, refund and reconciliation) remains unverified; live collections can charge customers, so do not run test collections against production. Checkout currently supports approved UGX listings paid by Uganda mobile money.
- Seller fulfilment updates and customer completion confirmation. Seller earnings are released to a separate Marketplace ledger only when the order item is accepted.
- Buyer/seller dispute intake, seller responses and administrator resolution.
- Manual seller payout requests. Funds are reserved in the Marketplace ledger; administrators record a payout as paid only after a real external transfer and its transaction reference are available. No automatic seller transfers are enabled.
- Manual customer-refund recording after the administrator has sent the refund externally. The system records the external reference and reverses Marketplace seller earnings/commission where applicable, but does not send or independently provider-verify the refund.
- Administrator financial reconciliation by currency: gross recorded collections, manual refund records, net after recorded refunds, commission entries/reversals, seller ledger net, paid manual payouts and open payout reservations. Cash on hand remains unavailable until bank and mobile-money statements are reconciled.

Marketplace balances and seller earnings are separate from activation, referral, task-reward and member-wallet balances. A payment prompt is not proof of payment; only verified provider events and transaction lookups can confirm collections. A manually entered refund/payout reference is an audit record, not independent provider verification. End-to-end provider tests, provider approval, financial reconciliation and applicable legal/consumer-protection review remain outstanding; do not represent ledger balances as cash reserves or the platform as fully payment-verified.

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

Production smoke checks run after deployment-related changes and every 30 minutes. They verify the member frontend, administrator frontend, web manifest, service worker, Supabase REST and Supabase Auth endpoints. Run the same check locally with:

```sh
python3 tools/production_health_check.py
```

The smoke workflow must not weaken launch gates, initiate payments or change Supabase secrets. A failed check creates an audit issue and stops; it deliberately does not automatically alter live financial code or automatically roll back production.

For a frontend regression, use an explicit and reviewed rollback: identify the bad commit, create a backup branch, revert only that commit with `git revert <bad-commit>`, push the revert to `main`, confirm the Pages and production health workflows pass, and then verify critical member/admin flows. For a Supabase Edge Function regression, redeploy the last reviewed function version only after comparing source and secrets; never infer rollback correctness from a build number alone. Database migrations are not automatically reversible. Use the verified schema/data backups and a separately reviewed restoration plan before any database rollback.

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
