// OLLOOS · edge function "notify"
// Invia una notifica Web Push e, se configurata, una email al destinatario.
// Sicurezza: richiede un JWT valido. Il destinatario è sempre risolto lato
// server (user id diretto oppure codice salone -> proprietario).
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import webpush from "npm:web-push@3.6.7";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

function escapeHtml(value: string) {
  return String(value || "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  if (!supabaseUrl || !anonKey || !serviceKey) {
    return json({ error: "server_not_configured" }, 500);
  }

  const authorization = req.headers.get("Authorization") || "";
  if (!authorization.toLowerCase().startsWith("bearer ")) {
    return json({ error: "auth_required" }, 401);
  }

  // Verifica il chiamante con la sua sessione.
  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false },
  });
  const { data: authData, error: authError } = await userClient.auth.getUser();
  if (authError || !authData?.user) return json({ error: "auth_required" }, 401);
  const callerId = authData.user.id;

  let payload: Record<string, unknown> = {};
  try {
    payload = await req.json();
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const title = String(payload.title || "OLLOOS").slice(0, 120);
  const body = String(payload.body || "").slice(0, 500);
  const kind = String(payload.kind || "generic").slice(0, 40);
  const targetUrl = String(payload.url || "").slice(0, 300);

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false },
  });

  let recipient = String(payload.to || "").trim();
  if (!recipient && payload.salon_code) {
    const { data, error } = await admin.rpc("get_salon_owner", {
      p_code: String(payload.salon_code).trim(),
    });
    if (error) return json({ error: "salon_lookup_failed" }, 500);
    recipient = data ? String(data) : "";
  }
  if (!recipient) return json({ error: "missing_recipient" }, 400);
  if (recipient === callerId) return json({ ok: true, skipped: "self" });
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(recipient)) {
    return json({ error: "invalid_recipient" }, 400);
  }

  const { data: profile } = await admin
    .from("profiles")
    .select("id, role, email")
    .eq("id", recipient)
    .maybeSingle();
  if (!profile) return json({ error: "recipient_not_found" }, 404);

  // Rispetta le preferenze salvate nel destinatario (default: attive).
  const { data: stateRow } = await admin
    .from("user_states")
    .select("state")
    .eq("user_id", recipient)
    .maybeSingle();
  const prefs = (stateRow?.state?.prefs || {}) as Record<string, unknown>;
  const wantsPush = prefs.push !== false;
  const wantsEmail = prefs.email !== false;

  let pushSent = 0;
  let emailSent = false;
  let emailSkipped = "";

  const vapidPublic = Deno.env.get("VAPID_PUBLIC_KEY") || "";
  const vapidPrivate = Deno.env.get("VAPID_PRIVATE_KEY") || "";
  const vapidSubject = Deno.env.get("VAPID_SUBJECT") || "mailto:postmaster@olloos.com";

  if (wantsPush && vapidPublic && vapidPrivate) {
    try {
      webpush.setVapidDetails(vapidSubject, vapidPublic, vapidPrivate);
    } catch (err) {
      console.warn("OLLOOS notify · VAPID non valido", err);
    }
    const { data: subs } = await admin
      .from("push_subscriptions")
      .select("endpoint, p256dh, auth")
      .eq("user_id", recipient);

    for (const sub of subs || []) {
      try {
        await webpush.sendNotification(
          {
            endpoint: sub.endpoint,
            keys: { p256dh: sub.p256dh, auth: sub.auth },
          },
          JSON.stringify({ title, body, url: targetUrl, kind }),
          { TTL: 3600 },
        );
        pushSent++;
      } catch (err) {
        const status = (err as { statusCode?: number })?.statusCode;
        if (status === 404 || status === 410) {
          await admin.from("push_subscriptions").delete().eq("endpoint", sub.endpoint);
        } else {
          console.warn("OLLOOS notify · push non inviata", status || err);
        }
      }
    }
  }

  const resendKey = Deno.env.get("RESEND_API_KEY") || "";
  if (wantsEmail && resendKey) {
    const email = String(profile.email || "").trim();
    if (email) {
      const from = Deno.env.get("RESEND_FROM") || "OLLOOS <notifiche@olloos.com>";
      const site = targetUrl || supabaseUrl;
      try {
        const res = await fetch("https://api.resend.com/emails", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${resendKey}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            from,
            to: [email],
            subject: title,
            html:
              `<div style="font-family:Arial,sans-serif;line-height:1.5">` +
              `<h2 style="margin:0 0 12px">${escapeHtml(title)}</h2>` +
              `<p style="margin:0 0 16px">${escapeHtml(body)}</p>` +
              `<p><a href="${escapeHtml(site)}" style="color:#0b7a4b">Apri OLLOOS</a></p>` +
              `</div>`,
          }),
        });
        emailSent = res.ok;
        if (!res.ok) console.warn("OLLOOS notify · email rifiutata", res.status);
      } catch (err) {
        console.warn("OLLOOS notify · email non inviata", err);
      }
    }
  } else if (wantsEmail && !resendKey) {
    emailSkipped = "resend_not_configured";
  }

  return json({ ok: true, push: pushSent, email: emailSent, email_skipped: emailSkipped });
});
