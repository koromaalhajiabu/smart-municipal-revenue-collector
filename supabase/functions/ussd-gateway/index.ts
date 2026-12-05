import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// Feature-phone e-Filing over USSD (Africa's Talking webhook contract).
// Lets a ratepayer without a smartphone file a levy from any handset, via
// the council's own short code once one is registered with a telco or
// aggregator. Needs no Supabase Auth: Africa's Talking authenticates the
// webhook call itself (shared secret below), and this function uses the
// project's service-role key to read/write directly, the same way the rest
// of the app's SECURITY DEFINER functions already narrow what's exposed.
//
// Africa's Talking POSTs application/x-www-form-urlencoded fields:
//   sessionId, serviceCode, phoneNumber, text
// `text` accumulates every choice the caller has made so far, separated by
// '*' (e.g. "1*TP-0402*1*5000*1"). A response is "CON ..." to keep the
// session open and show another menu, or "END ..." to close it.

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const WEBHOOK_SECRET = Deno.env.get("USSD_WEBHOOK_SECRET"); // optional, set once the council has one

const LEVY_TYPES = ["Market levy", "Stall rent", "Business licence"];
const METHODS = ["Orange Money", "Africell Money", "Cash"];

function fmt(n: number) {
  return "Le " + Math.round(n).toLocaleString("en-US");
}

function currentPeriod() {
  const d = new Date();
  return d.getFullYear() + "-" + String(d.getMonth() + 1).padStart(2, "0");
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response("END Method not allowed.", { status: 405 });
  }

  if (WEBHOOK_SECRET) {
    const url = new URL(req.url);
    if (url.searchParams.get("secret") !== WEBHOOK_SECRET) {
      return new Response("END Unauthorized.", { status: 401 });
    }
  }

  const contentType = req.headers.get("content-type") || "";
  let params: URLSearchParams;
  if (contentType.includes("application/json")) {
    const body = await req.json();
    params = new URLSearchParams(body);
  } else {
    params = new URLSearchParams(await req.text());
  }

  const phoneNumber = (params.get("phoneNumber") || "").trim();
  const text = (params.get("text") || "").trim();
  const steps = text.length ? text.split("*") : [];

  const db = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);
  let response = "END Sorry, something went wrong. Please try again.";

  try {
    if (steps.length === 0) {
      response = "CON Welcome to SmartMunicipal - Freetown City Council\n1. File a levy\n2. Check my filings";
    } else if (steps[0] === "2") {
      if (steps.length === 1) {
        response = "CON Enter your taxpayer ID";
      } else {
        const taxpayerId = steps[1];
        const { data: filings } = await db
          .from("e_filings")
          .select("period, status")
          .eq("taxpayer_id", taxpayerId)
          .order("created_at", { ascending: false })
          .limit(3);
        if (!filings || !filings.length) {
          response = "END No filings found for that taxpayer ID.";
        } else {
          response = "END Your recent filings:\n" +
            filings.map((f) => f.period + ": " + f.status).join("\n");
        }
      }
    } else if (steps[0] === "1") {
      if (steps.length === 1) {
        response = "CON Enter your taxpayer ID (e.g. TP-0402)";
      } else if (steps.length === 2) {
        const taxpayerId = steps[1];
        const { data: rows } = await db
          .from("taxpayers")
          .select("id, business, zone, standard_rate")
          .eq("id", taxpayerId)
          .limit(1);
        const tp = rows && rows[0];
        if (!tp) {
          response = "END No taxpayer found with that ID.";
        } else {
          response = "CON " + tp.business + ", " + tp.zone + ". Standard rate " + fmt(Number(tp.standard_rate)) +
            "\n1. Market levy\n2. Stall rent\n3. Business licence";
        }
      } else if (steps.length === 3) {
        const choice = Number(steps[2]);
        if (!LEVY_TYPES[choice - 1]) { response = "END Invalid choice."; }
        else response = "CON Enter the amount you are paying (Le)";
      } else if (steps.length === 4) {
        const amount = Number(steps[3]);
        if (!(amount > 0)) { response = "END Enter a whole number amount greater than zero."; }
        else response = "CON How did you pay?\n1. Orange Money\n2. Africell Money\n3. Cash";
      } else if (steps.length === 5) {
        const methodChoice = Number(steps[4]);
        const method = METHODS[methodChoice - 1];
        if (!method) { response = "END Invalid choice."; }
        else if (method === "Cash") {
          const amount = Number(steps[3]);
          response = "CON Confirm: file " + fmt(amount) + " as Cash for " + steps[1] + "?\n1. Yes\n2. No";
        } else {
          response = "CON Enter the mobile money reference from your SMS receipt";
        }
      } else if (steps.length === 6 && METHODS[Number(steps[4]) - 1] !== "Cash") {
        const amount = Number(steps[3]);
        const method = METHODS[Number(steps[4]) - 1];
        const ref = steps[5];
        if (!/^[A-Za-z0-9-]{6,}$/.test(ref)) {
          response = "END Enter a reference of at least 6 letters or digits.";
        } else {
          response = "CON Confirm: file " + fmt(amount) + " via " + method + ", ref " + ref.toUpperCase() +
            " for " + steps[1] + "?\n1. Yes\n2. No";
        }
      } else {
        // Final confirmation step, either at index 6 (cash) or 7 (mobile money).
        const isCash = METHODS[Number(steps[4]) - 1] === "Cash";
        const confirmIndex = isCash ? 6 : 7;
        if (steps.length !== confirmIndex + 1) {
          response = "END Session expired. Please dial in again.";
        } else {
          const confirm = steps[confirmIndex];
          if (confirm !== "1") {
            response = "END Filing cancelled.";
          } else {
            const taxpayerId = steps[1];
            const levyType = LEVY_TYPES[Number(steps[2]) - 1];
            const amount = Number(steps[3]);
            const method = METHODS[Number(steps[4]) - 1];
            const reference = isCash ? "" : steps[5].toUpperCase();

            const { data: rows } = await db
              .from("taxpayers")
              .select("id, business, zone")
              .eq("id", taxpayerId)
              .limit(1);
            const tp = rows && rows[0];
            if (!tp) {
              response = "END No taxpayer found with that ID.";
            } else {
              const { error } = await db.from("e_filings").insert({
                id: crypto.randomUUID(),
                taxpayer_id: tp.id,
                business: tp.business,
                zone: tp.zone,
                levy: levyType,
                period: currentPeriod(),
                declared_amount: amount,
                payment_method: method,
                reference,
                filer_name: "USSD ratepayer",
                filer_phone: phoneNumber,
              });
              if (error) {
                if (String(error.message).includes("e_filings_momo_reference_key")) {
                  response = "END This mobile money reference has already been filed.";
                } else if (String(error.message).includes("e_filings_one_open_filing_per_period")) {
                  response = "END You already have a filing open for this period.";
                } else {
                  response = "END Could not submit your filing. Please try again later.";
                }
              } else {
                response = "END Filing submitted. A council officer will confirm it once your payment is verified. Thank you.";
              }
            }
          }
        }
      }
    } else {
      response = "END Invalid choice.";
    }
  } catch (_err) {
    response = "END Sorry, something went wrong. Please try again.";
  }

  return new Response(response, { headers: { "Content-Type": "text/plain" } });
});
