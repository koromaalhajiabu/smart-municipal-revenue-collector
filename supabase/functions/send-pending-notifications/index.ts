import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// Sends every PENDING row in notification_outbox as an SMS via Africa's
// Talking, then marks it SENT or FAILED. Call this after confirming or
// rejecting an e-Filing (the admin screen does), or on a schedule once
// the council sets one up in the Supabase dashboard (Edge Functions ->
// this function -> Cron).
//
// Needs three secrets, set once in the Supabase dashboard (Project
// Settings -> Edge Functions -> Secrets) with the council's own Africa's
// Talking account - nothing works until these are real:
//   AT_USERNAME   the Africa's Talking app/account username
//   AT_API_KEY    the Africa's Talking API key
//   AT_SENDER_ID  (optional) an approved alphanumeric sender ID or short code
// Until they're set, this function marks every message FAILED with a
// clear reason instead of pretending to send it.

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const AT_USERNAME = Deno.env.get("AT_USERNAME");
const AT_API_KEY = Deno.env.get("AT_API_KEY");
const AT_SENDER_ID = Deno.env.get("AT_SENDER_ID") || "";

Deno.serve(async (req: Request) => {
  if (req.method !== "POST" && req.method !== "GET") {
    return new Response("Method not allowed", { status: 405 });
  }

  const db = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);

  // Require the caller to be a signed-in admin (verify_jwt already proved
  // they are a signed-in Supabase user; this confirms they're an admin).
  const authHeader = req.headers.get("Authorization") || "";
  const jwt = authHeader.replace(/^Bearer /, "");
  const { data: userData } = await db.auth.getUser(jwt);
  const uid = userData?.user?.id;
  if (!uid) return new Response(JSON.stringify({ error: "Not signed in." }), { status: 401 });
  const { data: adminRow } = await db.from("admins").select("user_id").eq("user_id", uid).limit(1);
  if (!adminRow || !adminRow.length) {
    return new Response(JSON.stringify({ error: "Only an admin can send notifications." }), { status: 403 });
  }

  const { data: pending, error } = await db
    .from("notification_outbox")
    .select("*")
    .eq("status", "PENDING")
    .order("created_at", { ascending: true })
    .limit(100);

  if (error) return new Response(JSON.stringify({ error: error.message }), { status: 500 });

  let sent = 0, failed = 0, skipped = 0;

  for (const row of pending || []) {
    if (!row.recipient_phone) {
      await db.from("notification_outbox").update({
        status: "SKIPPED", provider_response: "No phone number on file for this filing.",
      }).eq("id", row.id);
      skipped++;
      continue;
    }

    if (!AT_USERNAME || !AT_API_KEY) {
      await db.from("notification_outbox").update({
        status: "FAILED",
        provider_response: "No SMS provider configured yet. Set AT_USERNAME and AT_API_KEY as Edge Function secrets to go live.",
      }).eq("id", row.id);
      failed++;
      continue;
    }

    try {
      const body = new URLSearchParams({
        username: AT_USERNAME,
        to: row.recipient_phone,
        message: row.message,
      });
      if (AT_SENDER_ID) body.set("from", AT_SENDER_ID);

      const res = await fetch("https://api.africastalking.com/version1/messaging", {
        method: "POST",
        headers: {
          "apiKey": AT_API_KEY,
          "Content-Type": "application/x-www-form-urlencoded",
          "Accept": "application/json",
        },
        body,
      });
      const payload = await res.text();
      if (res.ok) {
        await db.from("notification_outbox").update({
          status: "SENT", provider_response: payload.slice(0, 500), sent_at: new Date().toISOString(),
        }).eq("id", row.id);
        sent++;
      } else {
        await db.from("notification_outbox").update({
          status: "FAILED", provider_response: ("HTTP " + res.status + ": " + payload).slice(0, 500),
        }).eq("id", row.id);
        failed++;
      }
    } catch (err) {
      await db.from("notification_outbox").update({
        status: "FAILED", provider_response: String(err).slice(0, 500),
      }).eq("id", row.id);
      failed++;
    }
  }

  return new Response(JSON.stringify({ sent, failed, skipped, total: (pending || []).length }), {
    headers: { "Content-Type": "application/json" },
  });
});
