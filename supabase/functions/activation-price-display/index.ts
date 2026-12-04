import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.110.0";

const cors = {
  "Access-Control-Allow-Origin": "https://world-inc-dev.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const authHeader = req.headers.get("Authorization") || "";
    const token = authHeader.toLowerCase().startsWith("bearer ") ? authHeader.slice(7).trim() : "";
    if (!token) return json({ error: "Sign in to continue." }, 401);

    const url = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !anonKey || !serviceKey) return json({ error: "Membership pricing is temporarily unavailable." }, 503);

    const callerClient = createClient(url, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { Authorization: "Bearer " + token } },
    });
    const { data: callerData, error: callerError } = await callerClient.auth.getUser(token);
    const caller = callerData?.user;
    if (callerError || !caller) return json({ error: "Your sign-in session is invalid. Sign in again." }, 401);

    const admin = createClient<any>(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: profile, error: profileError } = await admin.from("profiles")
      .select("country_code,country")
      .eq("id", caller.id)
      .maybeSingle();
    if (profileError || !profile) return json({ error: "Your country profile could not be verified." }, 400);

    const aliases: Record<string, string> = {
      uganda: "UG", ug: "UG",
      kenya: "KE", ke: "KE",
      tanzania: "TZ", tz: "TZ",
      rwanda: "RW", rw: "RW",
      burundi: "BI", bi: "BI",
      "democratic republic of the congo": "CD", "dr congo": "CD", congo: "CD", cd: "CD",
      "south sudan": "SS", ss: "SS",
      ethiopia: "ET", et: "ET",
      somalia: "SO", so: "SO",
      djibouti: "DJ", dj: "DJ",
      eritrea: "ER", er: "ER",
      sudan: "SD", sd: "SD",
      nigeria: "NG", ng: "NG",
      "south africa": "ZA", za: "ZA",
      ghana: "GH", gh: "GH",
    };
    const rawCode = String(profile.country_code || "").trim().toUpperCase();
    const countryName = String(profile.country || "").trim().toLowerCase();
    const countryCode = /^[A-Z]{2}$/.test(rawCode) ? rawCode : (aliases[countryName] || "");
    if (!countryCode) return json({ error: "Your profile needs a valid country. Please update your account details." }, 400);

    let countryGroup = "international";
    if (countryCode === "UG") countryGroup = "uganda";
    else {
      const { data: groupData, error: groupError } = await admin.from("activation_country_group_map")
        .select("country_group")
        .eq("country_code", countryCode)
        .maybeSingle();
      if (groupError) return json({ error: "Membership prices could not be loaded." }, 503);
      if (groupData?.country_group) countryGroup = groupData.country_group;
    }

    const { data: packages, error: packageError } = await admin.from("activation_package_prices")
      .select("package_code,fee_amount,fee_currency")
      .eq("country_group", countryGroup)
      .eq("package_code", "activation")
      .order("fee_amount", { ascending: true });
    if (packageError || !packages?.length) return json({ error: "Membership prices are temporarily unavailable." }, 503);

    return json({
      ok: true,
      country: profile.country || countryCode,
      country_code: countryCode,
      country_group: countryGroup,
      packages: packages.map((item: any) => ({
        package_code: String(item.package_code).toLowerCase(),
        fee_amount: Number(item.fee_amount),
        fee_currency: String(item.fee_currency),
      })),
      channels: [],
    });
  } catch (error) {
    console.error("Membership price display failed:", error);
    return json({ error: "Membership prices are temporarily unavailable." }, 500);
  }
});