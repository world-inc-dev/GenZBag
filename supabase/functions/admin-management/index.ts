import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "https://world-inc-dev.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" } });

async function dispatchReferralEmails(admin: any, activationId: string, adminTestRecipient: string) {
  const { data: queued, error } = await admin
    .from("email_outbox")
    .select("id,user_id,recipient_email,subject,html_body,text_body,attempts,idempotency_key")
    .eq("activation_submission_id", activationId)
    .eq("status", "pending")
    .order("created_at", { ascending: true });

  if (error) {
    console.error("Could not load referral email outbox:", error.message);
    return { sent: 0, queued: 0, setupRequired: false, error: "Email queue could not be loaded." };
  }
  if (!queued?.length) return { sent: 0, queued: 0, setupRequired: false };

  const apiKey = Deno.env.get("RESEND_API_KEY");
  const productionFrom = Deno.env.get("GENZBAG_FROM_EMAIL");
  if (!apiKey) return { sent: 0, queued: queued.length, setupRequired: true };

  let sent = 0;
  for (const item of queued) {
    try {
      const isVerifiedAdminRecipient = String(item.recipient_email || "").trim().toLowerCase() === String(adminTestRecipient || "").trim().toLowerCase();
      const sender = isVerifiedAdminRecipient ? "GenZBag Test <onboarding@resend.dev>" : productionFrom;
      if (!sender) throw new Error("Production email sender is not configured.");
      const response = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: {
          "Authorization": "Bearer " + apiKey,
          "Content-Type": "application/json",
          "Idempotency-Key": String(item.idempotency_key || item.id),
        },
        body: JSON.stringify({
          from: sender,
          to: [item.recipient_email],
          subject: item.subject,
          html: item.html_body,
          text: item.text_body,
        }),
      });
      const responseBody = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(responseBody?.message || responseBody?.name || ("Resend returned " + response.status));

      const { error: updateError } = await admin.from("email_outbox").update({
        status: "sent",
        attempts: Number(item.attempts || 0) + 1,
        sent_at: new Date().toISOString(),
        last_error: null,
      }).eq("id", item.id).eq("status", "pending");
      if (updateError) throw updateError;
      sent++;
    } catch (err) {
      const message = err instanceof Error ? err.message : "Email delivery failed.";
      const { error: updateError } = await admin.from("email_outbox").update({
        attempts: Number(item.attempts || 0) + 1,
        last_error: message.slice(0, 1000),
      }).eq("id", item.id).eq("status", "pending");
      if (updateError) console.error("Could not record email delivery failure:", updateError.message);
      console.error("Referral email delivery failed:", message);
    }
  }
  return { sent, queued: queued.length - sent, setupRequired: false };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  try {
    const authHeader = req.headers.get("Authorization") || "";
    const token = authHeader.replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "Sign in as an administrator." }, 401);

    const url = Deno.env.get("SUPABASE_URL")!;
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const callerClient = createClient(url, anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: callerData, error: callerError } = await callerClient.auth.getUser(token);
    const caller = callerData?.user;
    if (callerError || !caller || caller.app_metadata?.role !== "admin") {
      return json({ error: "Administrator authorization required." }, 403);
    }

    const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const rateLimitBytes = new TextEncoder().encode("admin-management:" + caller.id + ":" + serviceKey);
    const rateLimitDigest = await crypto.subtle.digest("SHA-256", rateLimitBytes);
    const rateLimitHash = Array.from(new Uint8Array(rateLimitDigest)).map((b) => b.toString(16).padStart(2, "0")).join("");
    const { data: adminAllowed, error: adminLimitError } = await admin.rpc("consume_edge_rate_limit", {
      p_key_hash: rateLimitHash, p_limit: 300, p_window_seconds: 900,
    });
    if (adminLimitError) {
      console.error("Admin API rate limit failed:", adminLimitError.message);
      return json({ error: "Administrator service is temporarily unavailable." }, 503);
    }
    if (adminAllowed !== true) return json({ error: "Administrator request limit reached. Wait 15 minutes and try again." }, 429);
    const declaredLength = Number(req.headers.get("content-length") || 0);
    if (declaredLength > 65536) return json({ error: "Request is too large." }, 413);
    const body = await req.json();
    const action = String(body?.action || "");
    const now = new Date().toISOString();

    if (action === "test_email") {
      const apiKey = Deno.env.get("RESEND_API_KEY");
      // Resend's shared testing sender is restricted to the email address on the Resend account.
      // Keep the production/referral sender secret unchanged; this override is test_email only.
      const from = "GenZBag Test <onboarding@resend.dev>";
      const recipient = String(caller.email || "").trim();
      if (!apiKey || !from) return json({ error: "Email setup is incomplete. Check RESEND_API_KEY and GENZBAG_FROM_EMAIL in Supabase Edge Function secrets." }, 503);
      if (!recipient) return json({ error: "Your administrator account has no email address to receive the test." }, 400);
      const response = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: { "Authorization": "Bearer " + apiKey, "Content-Type": "application/json" },
        body: JSON.stringify({
          from,
          to: [recipient],
          subject: "GenZBag email delivery test",
          html: "<div style='font-family:Arial,sans-serif;max-width:560px;margin:auto;padding:24px;color:#172033'><h2 style='color:#0d9488'>GenZBag email is connected</h2><p>This is a test message sent from the GenZBag administrator dashboard.</p><p>Your email delivery configuration is responding successfully.</p><hr><small>© 2026 GenZBag</small></div>",
          text: "GenZBag email is connected. This test message confirms that the administrator dashboard can send email. © 2026 GenZBag"
        })
      });
      const result = await response.json().catch(() => ({}));
      if (!response.ok) {
        console.error("GenZBag test email failed:", result?.message || response.status);
        return json({ error: result?.message || ("Resend returned " + response.status) }, 502);
      }
      await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "admin_test_email_sent", target_type: "admin", target_id: caller.id,
        details: { recipient, resend_email_id: result?.id || null }
      });
      return json({ ok: true, message: "Test email accepted by Resend.", recipient, email_id: result?.id || null });
    }

    if (action === "get_financial_summary") {
      const { data, error } = await admin.rpc("admin_financial_summary");
      if (error) return json({ error: "Financial summary could not be loaded: " + error.message }, 400);
      return json({ ok: true, summary: data });
    }

    if (action === "get_activation_config") {
      const [packages, channels] = await Promise.all([
        admin.from("activation_package_prices")
          .select("country_group,package_code,fee_amount,fee_currency,commission_l1_ugx,commission_l2_ugx,commission_l3_ugx,updated_at")
          .order("country_group").order("package_code"),
        admin.from("activation_payment_channels")
          .select("id,country_group,currency,payment_method,display_name,instructions,enabled,updated_at")
          .order("country_group").order("display_name"),
      ]);
      if (packages.error || channels.error) {
        return json({ error: "Activation settings could not be loaded: " + (packages.error?.message || channels.error?.message) }, 400);
      }
      return json({ ok: true, packages: packages.data || [], channels: channels.data || [] });
    }

    if (action === "update_activation_package") {
      const countryGroup = String(body.country_group || "");
      const packageCode = String(body.package_code || "");
      const feeCurrency = countryGroup === "international" ? "USD" : "UGX";
      const feeAmount = Number(body.fee_amount);
      const commissions = [Number(body.commission_l1_ugx), Number(body.commission_l2_ugx), Number(body.commission_l3_ugx)];
      if (!["uganda", "east_africa", "other_africa", "international"].includes(countryGroup) ||
          !["basic", "standard", "premium"].includes(packageCode) ||
          !Number.isFinite(feeAmount) || feeAmount <= 0 || feeAmount > 100000000 ||
          (feeCurrency === "UGX" && !Number.isInteger(feeAmount)) ||
          commissions.some((amount) => !Number.isInteger(amount) || amount < 0 || amount > 100000000) ||
          (feeCurrency === "UGX" && commissions.reduce((total, amount) => total + amount, 0) > feeAmount)) {
        return json({ error: "Enter valid package pricing and whole-UGX commission amounts." }, 400);
      }
      const { data, error } = await admin.from("activation_package_prices").update({
        fee_amount: feeAmount,
        fee_currency: feeCurrency,
        commission_l1_ugx: commissions[0],
        commission_l2_ugx: commissions[1],
        commission_l3_ugx: commissions[2],
        updated_at: now,
        updated_by: caller.id,
      }).eq("country_group", countryGroup).eq("package_code", packageCode)
        .select("country_group,package_code,fee_amount,fee_currency,commission_l1_ugx,commission_l2_ugx,commission_l3_ugx").maybeSingle();
      if (error || !data) return json({ error: "Package configuration could not be saved: " + (error?.message || "package not found") }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "activation_package_updated", target_type: "activation_package",
        target_id: countryGroup + ":" + packageCode, details: data,
      });
      if (auditError) return json({ error: "Package was saved, but its audit record failed: " + auditError.message }, 503);
      return json({ ok: true, package: data, message: "Activation package settings saved." });
    }

    if (action === "save_activation_channel") {
      const countryGroup = String(body.country_group || "");
      const currency = String(body.currency || "").toUpperCase();
      const paymentMethod = String(body.payment_method || "");
      const displayName = String(body.display_name || "").trim();
      const enabled = body.enabled === true;
      const instructions = body.instructions;
      let serializedInstructions = "";
      try { serializedInstructions = JSON.stringify(instructions); } catch { serializedInstructions = ""; }
      if (!["uganda", "east_africa", "other_africa", "international"].includes(countryGroup) ||
          currency !== (countryGroup === "international" ? "USD" : "UGX") ||
          !["mobile_money", "mtn_mobile_money", "airtel_money", "bank_transfer"].includes(paymentMethod) ||
          displayName.length < 2 || displayName.length > 100 ||
          !instructions || typeof instructions !== "object" || Array.isArray(instructions) ||
          serializedInstructions.length > 5000) {
        return json({ error: "Enter valid channel details. Payment instructions must be a JSON object under 5 KB." }, 400);
      }
      const { data, error } = await admin.from("activation_payment_channels").upsert({
        country_group: countryGroup,
        currency,
        payment_method: paymentMethod,
        display_name: displayName,
        instructions,
        enabled,
        updated_at: now,
        updated_by: caller.id,
      }, { onConflict: "country_group,currency,payment_method" })
        .select("id,country_group,currency,payment_method,display_name,instructions,enabled,updated_at").single();
      if (error || !data) return json({ error: "Payment channel could not be saved: " + (error?.message || "No channel was returned") }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "activation_payment_channel_updated", target_type: "activation_payment_channel",
        target_id: data.id, details: { ...data, instructions: "[configured]" },
      });
      if (auditError) return json({ error: "Payment channel was saved, but its audit record failed: " + auditError.message }, 503);
      return json({ ok: true, channel: data, message: "Payment channel settings saved." });
    }

    if (action === "update_member") {
      const userId = String(body.user_id || "");
      const username = String(body.username || "").trim().toLowerCase();
      const email = String(body.email || "").trim().toLowerCase();
      const phone = String(body.phone || "").trim();
      const uplineId = body.upline_id ? String(body.upline_id) : null;
      if (!/^[0-9a-f-]{36}$/i.test(userId) || !/^[a-z0-9_]{3,30}$/.test(username) ||
          !/^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$/.test(email) || phone.length > 32 ||
          (uplineId && !/^[0-9a-f-]{36}$/i.test(uplineId))) {
        return json({ error: "Enter a valid username, email address, phone number and upline." }, 400);
      }
      if (uplineId === userId) return json({ error: "A member cannot be their own upline." }, 400);
      const { data: existing, error: lookupError } = await admin.auth.admin.getUserById(userId);
      if (lookupError || !existing?.user) return json({ error: "Member account not found." }, 404);
      const { data: oldProfile, error: profileLookupError } = await admin.from("profiles")
        .select("id,username,phone,contact_email,referred_by").eq("id", userId).maybeSingle();
      if (profileLookupError || !oldProfile) return json({ error: "Member profile not found." }, 404);

      if (uplineId) {
        const { data: upline, error: uplineError } = await admin.from("profiles")
          .select("id").eq("id", uplineId).maybeSingle();
        if (uplineError || !upline) return json({ error: "The selected upline does not exist." }, 400);
        // Walk the proposed upline chain to prevent direct or indirect referral cycles.
        let cursor: string | null = uplineId;
        const visited = new Set<string>();
        for (let depth = 0; cursor && depth < 100; depth++) {
          if (cursor === userId) return json({ error: "This upline would create a referral cycle. Choose another member." }, 400);
          if (visited.has(cursor)) return json({ error: "The existing upline chain contains a cycle and cannot be changed safely." }, 409);
          visited.add(cursor);
          const { data: ancestorData, error: ancestorError } = await admin.from("profiles")
            .select("referred_by").eq("id", cursor).maybeSingle();
          if (ancestorError) return json({ error: "Could not validate the selected upline chain." }, 400);
          const ancestor = ancestorData as { referred_by?: string | null } | null;
          cursor = ancestor?.referred_by || null;
        }
        if (cursor) return json({ error: "The selected upline chain is too deep to validate safely." }, 400);
      }

      const before = { username: oldProfile.username || null, email: existing.user.email || null,
        phone: oldProfile.phone || null, upline_id: oldProfile.referred_by || null };
      if (existing.user.email !== email) {
        const { error } = await admin.auth.admin.updateUserById(userId, { email, email_confirm: true });
        if (error) return json({ error: "Email update failed: " + error.message }, 400);
      }
      const { error: profileError } = await admin.from("profiles").update({
        username, contact_email: email, phone: phone || null, updated_at: now,
      }).eq("id", userId);
      if (profileError) return json({ error: "Profile update failed: " + profileError.message }, 400);
      const { error: uplineError } = await admin.rpc("admin_set_member_upline", {
        p_user_id: userId, p_upline_id: uplineId,
      });
      if (uplineError) return json({ error: "Member details were saved, but the referral assignment was not changed: " + uplineError.message }, 503);
      await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "member_profile_updated", target_type: "user", target_id: userId,
        details: { before, after: { username, email, phone, upline_id: uplineId } },
      });
      return json({ ok: true, message: "Member details and upline updated." });
    }

    if (action === "list_member_access") {
      const rawUserIds: unknown[] = Array.isArray(body.user_ids) ? body.user_ids : [];
      const userIds: string[] = Array.from(new Set<string>(rawUserIds.map((v: unknown) => String(v || ""))))
        .filter((v: string) => /^[0-9a-f-]{36}$/i.test(v)).slice(0, 500);
      if (!userIds.length) return json({ ok: true, members: [] });
      const results = await Promise.all(userIds.map(async (userId: string) => {
        const { data, error } = await admin.auth.admin.getUserById(userId);
        if (error || !data?.user) return { user_id: userId, found: false, suspended: null, banned_until: null };
        const bannedUntil = data.user.banned_until || null;
        const suspended = !!bannedUntil && new Date(bannedUntil).getTime() > Date.now();
        return { user_id: userId, found: true, suspended, banned_until: bannedUntil };
      }));
      return json({ ok: true, members: results });
    }

    if (action === "set_member_access") {
      const userId = String(body.user_id || "");
      const suspended = body.suspended === true;
      const note = String(body.note || "").trim().slice(0, 500);
      if (!/^[0-9a-f-]{36}$/i.test(userId)) return json({ error: "A valid member account is required." }, 400);
      if (note.length < 5) return json({ error: "Provide an audit reason of at least 5 characters." }, 400);
      if (userId === caller.id) return json({ error: "You cannot suspend your own administrator account." }, 400);
      const { data: target, error: targetError } = await admin.auth.admin.getUserById(userId);
      if (targetError || !target?.user) return json({ error: "Member account not found." }, 404);
      if (target.user.app_metadata?.role === "admin") return json({ error: "Administrator accounts cannot be suspended from member management." }, 403);
      const { data: changed, error: changeError } = await admin.auth.admin.updateUserById(userId, {
        ban_duration: suspended ? "876000h" : "none",
      });
      if (changeError || !changed?.user) return json({ error: "Account access could not be updated: " + (changeError?.message || "Unknown error"), }, 400);
      const bannedUntil = changed.user.banned_until || null;
      const isSuspended = !!bannedUntil && new Date(bannedUntil).getTime() > Date.now();
      await admin.from("admin_audit_logs").insert({
        admin_id: caller.id,
        action: isSuspended ? "member_access_suspended" : "member_access_restored",
        target_type: "user",
        target_id: userId,
        details: { note, banned_until: bannedUntil },
      });
      return json({ ok: true, suspended: isSuspended, banned_until: bannedUntil, message: isSuspended ? "Member sign-in access suspended." : "Member sign-in access restored." });
    }

    if (action === "review_withdrawal") {
      const id = String(body.id || "");
      const status = String(body.status || "");
      const note = String(body.note || "").trim().slice(0, 500);
      const providerReference = String(body.provider_reference || "").trim().slice(0, 120);
      if (!id || !["under_review", "approved", "rejected", "paid"].includes(status)) {
        return json({ error: "Invalid withdrawal decision." }, 400);
      }
      if (status === "paid" && providerReference.length < 5) {
        return json({ error: "Enter the actual mobile money transaction reference before recording payment." }, 400);
      }
      const { data, error } = await admin.rpc("admin_review_withdrawal", {
        p_request_id: id, p_status: status, p_note: note, p_provider_reference: providerReference,
      });
      if (error || !data?.success) return json({ error: error?.message || "Withdrawal request could not be updated." }, 400);
      await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "withdrawal_" + status, target_type: "withdrawal_request", target_id: id,
        details: { request_id: id, note, provider_reference: status === "paid" ? providerReference : null },
      });
      const message = status === "paid" ? "Payout recorded with transaction reference."
        : status === "rejected" ? "Request rejected and reserved funds returned to the member."
        : "Withdrawal review decision saved.";
      return json({ ok: true, message });
    }

    if (action === "resolve_marketplace_dispute") {
      const id = String(body.id || "");
      const resolution = String(body.resolution || "");
      const note = String(body.note || "").trim().slice(0, 1000);
      if (!/^[0-9a-f-]{36}$/i.test(id) || !["seller_complete", "customer_refund", "close_no_action"].includes(resolution) || note.length < 5) {
        return json({ error: "Enter a valid dispute resolution and an audit note of at least five characters." }, 400);
      }
      const { data, error } = await admin.rpc("admin_resolve_marketplace_dispute", {
        p_dispute_id: id, p_resolution: resolution, p_note: note, p_admin_id: caller.id,
      });
      if (error || !data?.success) return json({ error: error?.message || "Marketplace dispute could not be resolved." }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "marketplace_dispute_" + resolution,
        target_type: "marketplace_dispute", target_id: id,
        details: { dispute_id: id, resolution, note, refund_required: data.refund_required === true },
      });
      if (auditError) return json({ error: "Dispute was updated, but the audit record could not be saved: " + auditError.message }, 503);
      return json({
        ok: true, result: data,
        message: data.refund_required
          ? "Dispute resolved in the customer's favour. A separate verified refund is still required; no refund has been recorded."
          : "Marketplace dispute resolution saved.",
      });
    }

    if (action === "review_marketplace_seller") {
      const sellerId = String(body.seller_id || "");
      const decision = String(body.decision || "");
      const note = String(body.note || "").trim().slice(0, 1000);
      if (!/^[0-9a-f-]{36}$/i.test(sellerId) || !["approved", "rejected", "suspended"].includes(decision)) {
        return json({ error: "Enter a valid seller and review decision." }, 400);
      }
      const { data: seller, error: sellerError } = await admin.from("marketplace_sellers")
        .select("user_id,store_name,status").eq("user_id", sellerId).maybeSingle();
      if (sellerError || !seller) return json({ error: "Marketplace seller was not found." }, 404);
      const { error: updateError } = await admin.from("marketplace_sellers").update({
        status: decision, reviewed_by: caller.id, reviewed_at: now, review_note: note || null,
      }).eq("user_id", sellerId);
      if (updateError) return json({ error: "Seller review could not be saved: " + updateError.message }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "marketplace_seller_" + decision,
        target_type: "marketplace_seller", target_id: sellerId,
        details: { seller_id: sellerId, store_name: seller.store_name, previous_status: seller.status, decision, note },
      });
      if (auditError) return json({ error: "Seller review saved, but its audit log failed: " + auditError.message }, 503);
      return json({ ok: true, message: "Seller status updated and audited." });
    }

    if (action === "moderate_marketplace_listing") {
      const listingId = String(body.listing_id || "");
      const decision = String(body.decision || "");
      const note = String(body.note || "").trim().slice(0, 1000);
      if (!/^[0-9a-f-]{36}$/i.test(listingId) || !["approved", "rejected", "suspended"].includes(decision)) {
        return json({ error: "Enter a valid listing and moderation decision." }, 400);
      }
      const { data: listing, error: listingError } = await admin.from("marketplace_listings")
        .select("id,title,seller_id,status").eq("id", listingId).maybeSingle();
      if (listingError || !listing) return json({ error: "Marketplace listing was not found." }, 404);
      const { error: updateError } = await admin.from("marketplace_listings").update({
        status: decision, rejection_note: note || null,
        approved_by: decision === "approved" ? caller.id : null,
        approved_at: decision === "approved" ? now : null,
        updated_at: now,
      }).eq("id", listingId);
      if (updateError) return json({ error: "Listing moderation could not be saved: " + updateError.message }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "marketplace_listing_" + decision,
        target_type: "marketplace_listing", target_id: listingId,
        details: { listing_id: listingId, title: listing.title, seller_id: listing.seller_id, previous_status: listing.status, decision, note },
      });
      if (auditError) return json({ error: "Listing update saved, but its audit log failed: " + auditError.message }, 503);
      return json({ ok: true, message: "Listing moderation saved and audited." });
    }

    if (action === "update_marketplace_commission") {
      const categoryId = String(body.category_id || "");
      const rate = Number(body.commission_rate);
      if (!/^[0-9a-f-]{36}$/i.test(categoryId) || !Number.isFinite(rate) || rate < 0 || rate > 30) {
        return json({ error: "Enter a valid category and commission rate from 0 to 30 percent." }, 400);
      }
      const { data: category, error: categoryError } = await admin.from("marketplace_categories")
        .select("id,name,commission_rate").eq("id", categoryId).maybeSingle();
      if (categoryError || !category) return json({ error: "Marketplace category was not found." }, 404);
      const { error: updateError } = await admin.from("marketplace_categories")
        .update({ commission_rate: rate, updated_at: now }).eq("id", categoryId);
      if (updateError) return json({ error: "Commission rate could not be saved: " + updateError.message }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "marketplace_commission_updated",
        target_type: "marketplace_category", target_id: categoryId,
        details: { category_id: categoryId, category_name: category.name, previous_rate: category.commission_rate, commission_rate: rate },
      });
      if (auditError) return json({ error: "Commission rate saved, but its audit log failed: " + auditError.message }, 503);
      return json({ ok: true, message: "Category commission updated and audited." });
    }

    if (action === "get_marketplace_financial_summary") {
      const { data, error } = await admin.rpc("admin_get_marketplace_financial_summary", {
        p_admin_id: caller.id,
      });
      if (error) {
        console.error("Marketplace financial summary failed:", error.message);
        return json({ error: "Marketplace financial summary is temporarily unavailable." }, 503);
      }
      return json({ ok: true, summary: data });
    }

    if (action === "record_marketplace_refund") {
      const orderItemId = String(body.order_item_id || "");
      const refundMethod = String(body.refund_method || "");
      const externalReference = String(body.external_reference || "").trim().slice(0, 120);
      const note = String(body.note || "").trim().slice(0, 1000);
      if (!/^[0-9a-f-]{36}$/i.test(orderItemId) ||
          !["mobile_money", "bank"].includes(refundMethod) ||
          externalReference.length < 5 || note.length < 10) {
        return json({ error: "Enter a valid order item, refund method, actual transfer reference, and audit note." }, 400);
      }
      const { data, error } = await admin.rpc("admin_record_marketplace_refund", {
        p_order_item_id: orderItemId,
        p_refund_method: refundMethod,
        p_external_reference: externalReference,
        p_admin_note: note,
        p_admin_id: caller.id,
      });
      if (error || !data?.success) return json({ error: error?.message || "Marketplace refund could not be recorded." }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id,
        action: "marketplace_manual_refund_recorded",
        target_type: "marketplace_refund",
        target_id: data.refund_id,
        details: {
          order_item_id: orderItemId,
          refund_id: data.refund_id,
          amount: data.amount,
          currency: data.currency,
          refund_method: refundMethod,
          external_reference: externalReference,
          note,
          duplicate: data.duplicate === true,
          seller_ledger_reversed: data.seller_ledger_reversed === true,
        },
      });
      if (auditError) return json({ error: "Refund was recorded, but its audit log failed: " + auditError.message }, 503);
      return json({
        ok: true,
        result: data,
        message: data.duplicate
          ? "This same manual refund reference was already recorded."
          : "Manual refund record saved. GenZBag did not send or provider-verify this transfer; reconcile the reference against the external payment record.",
      });
    }

    if (action === "review_marketplace_withdrawal") {
      const id = String(body.id || "");
      const status = String(body.status || "");
      const note = String(body.note || "").trim().slice(0, 500);
      const providerReference = String(body.provider_reference || "").trim().slice(0, 120);
      if (!/^[0-9a-f-]{36}$/i.test(id) || !["under_review", "approved", "processing", "paid", "rejected"].includes(status)) {
        return json({ error: "Invalid Marketplace payout request or decision." }, 400);
      }
      if (status === "paid" && providerReference.length < 5) {
        return json({ error: "Enter the actual payment transaction reference. Record paid only after the transfer has completed." }, 400);
      }
      const { data, error } = await admin.rpc("admin_review_marketplace_withdrawal", {
        p_request_id: id,
        p_status: status,
        p_note: note,
        p_provider_reference: providerReference,
        p_admin_id: caller.id,
      });
      if (error || !data?.success) return json({ error: error?.message || "Marketplace payout could not be updated." }, 400);
      const { error: auditError } = await admin.from("admin_audit_logs").insert({
        admin_id: caller.id,
        action: "marketplace_withdrawal_" + status,
        target_type: "marketplace_withdrawal",
        target_id: id,
        details: { request_id: id, status, note, provider_reference: status === "paid" ? providerReference : null },
      });
      if (auditError) return json({ error: "Payout was updated, but the audit record could not be saved: " + auditError.message }, 503);
      const message = status === "paid" ? "Marketplace payout recorded with its payment reference."
        : status === "rejected" ? "Marketplace payout rejected and reserved funds released."
        : "Marketplace payout status updated to " + status.replace(/_/g, " ") + ".";
      return json({ ok: true, message, duplicate: data.duplicate === true });
    }

    if (action === "review_activation") {
      const id = String(body.id || "");
      const status = String(body.status || "");
      const note = String(body.note || "").trim().slice(0, 500);
      if (!id || !["verified", "rejected"].includes(status)) return json({ error: "Invalid activation decision." }, 400);
      const { data: current, error: currentError } = await admin.from("activation_payment_submissions")
        .select("id,user_id,status,package_code,amount,currency").eq("id", id).maybeSingle();
      if (currentError || !current) return json({ error: currentError?.message || "Activation submission not found." }, 404);
      if (current.status !== "pending") {
        return json({ error: "This activation has already been " + (current.status === "verified" ? "approved" : "rejected") + ". Its decision cannot be changed." }, 409);
      }
      if (current.package_code) {
        const receivedAmount = body.received_amount === undefined || body.received_amount === null
          ? null : Number(body.received_amount);
        const receivedCurrency = String(body.received_currency || "").trim().toUpperCase();
        if (status === "verified" && (!Number.isFinite(receivedAmount) || receivedAmount !== Number(current.amount) ||
            receivedCurrency !== String(current.currency).toUpperCase())) {
          return json({ error: "Enter the actual funds received. Amount and currency must match the quoted payment." }, 400);
        }
        const { data: review, error: reviewError } = await admin.rpc("admin_review_package_activation", {
          p_activation_id: id,
          p_decision: status,
          p_note: note,
          p_received_amount: receivedAmount,
          p_received_currency: receivedCurrency || null,
          p_admin_id: caller.id,
        });
        if (reviewError || !review?.success) {
          return json({ error: reviewError?.message || "Activation could not be reviewed." }, 400);
        }
        const emailDelivery = await dispatchReferralEmails(admin, id, String(caller.email || "").trim());
        return json({
          ok: true,
          message: status === "verified"
            ? "Payment approved. The activation and referral ledger were processed atomically."
            : "Payment rejected. The member can submit a corrected payment reference.",
          referral_emails: emailDelivery,
        });
      }
      const { data, error } = await admin.from("activation_payment_submissions").update({
        status, admin_note: note || null, reviewed_by: caller.id, reviewed_at: now,
      }).eq("id", id).eq("status", "pending").select("id,user_id,status").maybeSingle();
      if (error || !data) return json({ error: error?.message || "Activation could not be reviewed. Refresh and try again." }, 400);

      let emailDelivery: { sent: number; queued: number; setupRequired: boolean; error?: string } = { sent: 0, queued: 0, setupRequired: false };
      emailDelivery = await dispatchReferralEmails(admin, id, String(caller.email || "").trim());

      await admin.from("admin_audit_logs").insert({
        admin_id: caller.id, action: "activation_" + status, target_type: "activation_submission", target_id: id,
        details: { user_id: data.user_id, note, referral_emails_sent: emailDelivery.sent, referral_emails_queued: emailDelivery.queued },
      });
      return json({ ok: true, message: status === "verified" ? "Activation approved. Referral commissions and platform retention have been recorded." : "Activation rejected.", referral_emails: emailDelivery });
    }

    if (action === "refund_activation") {
      const id = String(body.id || "");
      const refundReference = String(body.refund_reference || "").trim();
      const refundAmount = Number(body.refund_amount);
      const refundCurrency = String(body.refund_currency || "").trim().toUpperCase();
      const note = String(body.note || "").trim().slice(0, 500);
      if (!id || !/^[0-9a-f-]{36}$/i.test(id) || refundReference.length < 5 ||
          refundReference.length > 120 || !Number.isFinite(refundAmount) || note.length < 5) {
        return json({ error: "Enter a valid refund reference, amount, and reason." }, 400);
      }
      const { data: refund, error: refundError } = await admin.rpc("admin_refund_package_activation", {
        p_activation_id: id,
        p_refund_reference: refundReference,
        p_refund_amount: refundAmount,
        p_refund_currency: refundCurrency,
        p_note: note,
        p_admin_id: caller.id,
      });
      if (refundError || !refund?.success) return json({ error: refundError?.message || "Activation refund could not be recorded." }, 400);
      const emailDelivery = await dispatchReferralEmails(admin, id, String(caller.email || "").trim());
      return json({ ok: true, message: "Refund recorded and referral commissions reversed.", email_delivery: emailDelivery });
    }

    if (action === "get_marketplace_admin_data") {
      const [sellers, products, categories, countries, payouts, disputes, orders, audit] = await Promise.all([
        admin.from("marketplace_sellers").select("user_id,store_name,store_description,country_code,contact_email,status,review_note,reviewed_at,created_at").order("created_at", { ascending: false }).limit(200),
        admin.from("marketplace_listings").select("id,seller_id,category_id,listing_type,title,description,price_amount,currency,stock_quantity,delivery_type,digital_file_path,status,rejection_note,created_at").order("created_at", { ascending: false }).limit(300),
        admin.from("marketplace_categories").select("id,slug,name,description,listing_type,commission_rate,is_active,sort_order").order("name"),
        Promise.resolve({ data: [{ country_code: "UG", currency: "UGX", provider: "obpay", enabled: false, provider_verified: false }], error: null }),
        admin.from("marketplace_withdrawals").select("id,seller_id,amount,currency,payout_method,payout_details,status,provider_reference,admin_note,reviewed_by,reviewed_at,paid_at,created_at").order("created_at", { ascending: false }).limit(200),
        admin.from("marketplace_disputes").select("id,order_id,order_item_id,opened_by,seller_id,reason,description,status,resolution_note,reviewed_by,reviewed_at,created_at").order("created_at", { ascending: false }).limit(200),
        admin.from("marketplace_order_items").select("id,order_id,listing_id,seller_id,title_snapshot,listing_type,quantity,unit_price,commission_rate,platform_fee,seller_net,fulfilment_status,created_at").order("created_at", { ascending: false }).limit(200),
        Promise.resolve({ data: [], error: null }),
      ]);
      const failed = [sellers, products, categories, countries, payouts, disputes, orders, audit].find((result) => result.error);
      if (failed?.error) return json({ error: "Marketplace administration data could not be loaded: " + failed.error.message }, 503);
      return json({
        ok: true,
        sellers: sellers.data || [],
        products: products.data || [],
        categories: categories.data || [],
        countries: countries.data || [],
        payouts: payouts.data || [],
        disputes: disputes.data || [],
        orders: orders.data || [],
        audit: audit.data || [],
      });
    }

    if (action === "update_marketplace_category") {
      const categoryKey = String(body.category_key || "").trim().toLowerCase();
      const displayName = String(body.display_name || "").trim();
      const commissionBps = Number(body.commission_bps);
      const enabled = body.enabled === true;
      if (!/^[a-z0-9][a-z0-9_-]{1,39}$/.test(categoryKey) ||
          displayName.length < 2 || displayName.length > 80 ||
          !Number.isInteger(commissionBps) || commissionBps < 0 || commissionBps > 10000) {
        return json({ error: "Enter a valid category, display name, and commission from 0 to 10,000 basis points." }, 400);
      }
      const { data, error } = await admin.rpc("admin_marketplace_update_category", {
        p_category_key: categoryKey,
        p_display_name: displayName,
        p_commission_bps: commissionBps,
        p_enabled: enabled,
        p_admin_id: caller.id,
      });
      if (error || !data?.success) return json({ error: error?.message || "Marketplace category could not be saved." }, 400);
      return json({ ok: true, message: "Marketplace category and commission settings saved." });
    }

    if (action === "configure_marketplace_country") {
      const countryCode = String(body.country_code || "").trim().toUpperCase();
      const provider = String(body.provider || "").trim().toLowerCase();
      const enabled = body.enabled === true;
      const providerVerified = body.provider_verified === true;
      const note = String(body.note || "").trim().slice(0, 500);
      if (!["UG", "KE", "TZ", "RW", "SS"].includes(countryCode) || provider.length < 3 || provider.length > 40 ||
          note.length < 10 || (enabled && !providerVerified)) {
        return json({ error: "Choose a supported country, confirm provider verification before enabling, and add an audit note." }, 400);
      }
      const { data, error } = await admin.rpc("admin_marketplace_configure_country", {
        p_country_code: countryCode,
        p_provider: provider,
        p_enabled: enabled,
        p_verified: providerVerified,
        p_note: note,
        p_admin_id: caller.id,
      });
      if (error || !data?.success) return json({ error: error?.message || "Marketplace country settings could not be saved." }, 400);
      return json({ ok: true, message: enabled ? "Marketplace country enabled." : "Marketplace country remains disabled." });
    }

    if (action === "review_marketplace") {
      const reviewAction = String(body.review_action || "");
      const targetId = String(body.target_id || "");
      const decision = String(body.decision || "");
      const note = String(body.note || "").trim().slice(0, 500);
      const externalReference = String(body.external_reference || "").trim();
      const refundAmount = body.refund_amount === undefined || body.refund_amount === null
        ? null : Number(body.refund_amount);
      if (!["seller", "product", "payout", "dispute", "order"].includes(reviewAction) ||
          !/^[0-9a-f-]{36}$/i.test(targetId) || note.length < 5 ||
          (reviewAction === "order" && (decision !== "close_unpaid" || note.length < 10)) ||
          (reviewAction === "dispute" && decision === "refund" &&
            (externalReference.length < 5 || externalReference.length > 120 ||
              !Number.isSafeInteger(refundAmount) || Number(refundAmount) <= 0))) {
        return json({ error: "Enter a valid marketplace decision, target, audit note, and refund details where required." }, 400);
      }
      if (reviewAction === "payout") {
        if (!["under_review", "approved", "processing", "paid", "rejected"].includes(decision)) {
          return json({ error: "Invalid marketplace payout status." }, 400);
        }
        if (decision === "paid" && externalReference.length < 5) {
          return json({ error: "Enter the actual external payout reference before marking this payout paid." }, 400);
        }
        const { data, error } = await admin.rpc("admin_review_marketplace_withdrawal", {
          p_request_id: targetId,
          p_status: decision,
          p_note: note,
          p_provider_reference: externalReference || null,
          p_admin_id: caller.id,
        });
        if (error || !data?.success) {
          return json({ error: error?.message || "Marketplace payout decision could not be recorded." }, 400);
        }
        return json({ ok: true, message: "Marketplace payout decision recorded." });
      }
      const { data, error } = await admin.rpc("admin_marketplace_review", {
        p_action: reviewAction,
        p_target_id: targetId,
        p_decision: decision,
        p_note: note,
        p_external_reference: externalReference || null,
        p_refund_amount: refundAmount,
        p_admin_id: caller.id,
      });
      if (error || !data?.success) return json({ error: error?.message || "Marketplace review could not be recorded." }, 400);
      return json({ ok: true, message: "Marketplace " + reviewAction + " decision recorded." });
    }

    return json({ error: "Unsupported administrator action." }, 400);
  } catch (error) {
    return json({ error: error instanceof Error ? error.message : "Unexpected server error." }, 500);
  }
});