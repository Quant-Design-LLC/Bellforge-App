// BellForge push sender. Database triggers (supabase/migrate-1.0.25.sql) call it when someone
// is invited to a challenge, gets or accepts a friend request, or joins your challenge.
//
// Secrets (Supabase > Edge Functions > Secrets), never in this repo:
//   PUSH_WEBHOOK_SECRET  the value the 1.0.25 SQL printed
//   FCM_SERVICE_ACCOUNT  the whole Firebase service account JSON file (Android)
//   APNS_KEY             the contents of the Apple .p8 key file (iOS)
//   APNS_KEY_ID, APNS_TEAM_ID
//   APNS_SANDBOX=1       only for builds run straight from Xcode
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are filled in by Supabase.
// Deploy with JWT verification OFF (the secret header protects it).
import { createClient } from "npm:@supabase/supabase-js@2";

const BUNDLE_ID = "com.quants.bellforge";
const env = (k: string) => Deno.env.get(k) ?? "";
const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });

type Msg = { to: string; from: string; title: string; body: string; go: string; kind: string };
type Result = "ok" | "gone" | "error";

const b64url = (input: ArrayBuffer | Uint8Array | string) => {
  const bytes = typeof input === "string" ? new TextEncoder().encode(input) : new Uint8Array(input as ArrayBuffer);
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
const pemBytes = (pem: string) =>
  Uint8Array.from(atob(pem.replace(/-----[^-]+-----/g, "").replace(/\\n/g, "").replace(/\s+/g, "")), (c) => c.charCodeAt(0));

async function signJwt(header: object, claims: object, key: CryptoKey, alg: "ES256" | "RS256") {
  const data = b64url(JSON.stringify(header)) + "." + b64url(JSON.stringify(claims));
  const algo = alg === "ES256" ? { name: "ECDSA", hash: "SHA-256" } : { name: "RSASSA-PKCS1-v1_5" };
  const sig = await crypto.subtle.sign(algo, key, new TextEncoder().encode(data));
  return data + "." + b64url(sig);
}

// ---- iOS: Apple Push Notification service ----
let apnsJwt: { tok: string; at: number } | null = null;
async function apnsToken() {
  if (apnsJwt && Date.now() - apnsJwt.at < 40 * 60e3) return apnsJwt.tok;
  const key = await crypto.subtle.importKey("pkcs8", pemBytes(env("APNS_KEY")), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const tok = await signJwt({ alg: "ES256", kid: env("APNS_KEY_ID") }, { iss: env("APNS_TEAM_ID"), iat: Math.floor(Date.now() / 1000) }, key, "ES256");
  apnsJwt = { tok, at: Date.now() };
  return tok;
}
async function sendApns(token: string, m: Msg, badge: number): Promise<Result> {
  const host = env("APNS_SANDBOX") === "1" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
  const r = await fetch(`https://${host}/3/device/${token}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${await apnsToken()}`,
      "apns-topic": BUNDLE_ID,
      "apns-push-type": "alert",
      "apns-priority": "10",
      "content-type": "application/json",
    },
    body: JSON.stringify({ aps: { alert: { title: m.title, body: m.body }, sound: "default", badge }, go: m.go, kind: m.kind }),
  });
  if (r.ok) return "ok";
  const t = await r.text();
  console.log("apns", r.status, t);
  return r.status === 410 || /BadDeviceToken|Unregistered/.test(t) ? "gone" : "error";
}

// ---- Android: Firebase Cloud Messaging (HTTP v1) ----
let fcmAuth: { tok: string; exp: number; project: string } | null = null;
async function fcmToken() {
  if (fcmAuth && Date.now() < fcmAuth.exp) return fcmAuth;
  const sa = JSON.parse(env("FCM_SERVICE_ACCOUNT"));
  const key = await crypto.subtle.importKey("pkcs8", pemBytes(sa.private_key), { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const now = Math.floor(Date.now() / 1000);
  const jwt = await signJwt(
    { alg: "RS256", typ: "JWT" },
    { iss: sa.client_email, scope: "https://www.googleapis.com/auth/firebase.messaging", aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600 },
    key,
    "RS256",
  );
  const r = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: jwt }),
  });
  const j = await r.json();
  if (!j.access_token) throw new Error("FCM sign-in failed: " + JSON.stringify(j));
  fcmAuth = { tok: j.access_token, exp: Date.now() + (j.expires_in - 300) * 1000, project: sa.project_id };
  return fcmAuth;
}
async function sendFcm(token: string, m: Msg, badge: number): Promise<Result> {
  const a = await fcmToken();
  const r = await fetch(`https://fcm.googleapis.com/v1/projects/${a.project}/messages:send`, {
    method: "POST",
    headers: { authorization: `Bearer ${a.tok}`, "content-type": "application/json" },
    body: JSON.stringify({
      message: {
        token,
        notification: { title: m.title, body: m.body },
        data: { go: m.go, kind: m.kind },
        android: { priority: "high", notification: { channel_id: "social", icon: "ic_stat_bellforge", color: "#EB6834", notification_count: badge } },
      },
    }),
  });
  if (r.ok) return "ok";
  const t = await r.text();
  console.log("fcm", r.status, t);
  return r.status === 404 || /UNREGISTERED/.test(t) ? "gone" : "error";
}

async function personName(id: string) {
  const { data } = await db.from("profiles").select("display_name,username").eq("id", id).maybeSingle();
  return data ? (data.display_name || "@" + data.username) : "A friend";
}
async function challenge(id: string) {
  const { data } = await db.from("challenges").select("name,owner").eq("id", id).maybeSingle();
  return data as { name: string; owner: string } | null;
}

// Decide who hears about this change, and what it says.
async function messageFor(ev: { table: string; type: string; record: any; old_record: any }): Promise<Msg | null> {
  const r = ev.record || {}, o = ev.old_record || {};
  if (ev.table === "challenge_invites" && ev.type === "INSERT" && r.status === "pending") {
    const c = await challenge(r.challenge_id);
    return { to: r.invitee, from: r.inviter, title: `${await personName(r.inviter)} challenged you`,
      body: c ? `Join ${c.name} in BellForge and see who comes out on top.` : "Open BellForge to see the challenge.", go: "friends", kind: "invite" };
  }
  if (ev.table === "friendships" && ev.type === "INSERT" && r.status === "pending") {
    return { to: r.addressee, from: r.requester, title: `${await personName(r.requester)} sent you a friend request`,
      body: "Accept it to follow each other's workouts and start challenges.", go: "friends", kind: "friend_request" };
  }
  if (ev.table === "friendships" && ev.type === "UPDATE" && o.status === "pending" && r.status === "accepted") {
    return { to: r.requester, from: r.addressee, title: `${await personName(r.addressee)} accepted your friend request`,
      body: "You're friends now. Send them a challenge.", go: "friends", kind: "friend_accept" };
  }
  if (ev.table === "challenge_members" && ev.type === "INSERT") {
    const c = await challenge(r.challenge_id);
    if (c && c.owner !== r.user_id) {
      return { to: c.owner, from: r.user_id, title: `${await personName(r.user_id)} joined ${c.name}`,
        body: "The race is on. Get a workout in.", go: "friends", kind: "join" };
    }
  }
  return null;
}

Deno.serve(async (req) => {
  const secret = env("PUSH_WEBHOOK_SECRET");
  if (!secret || req.headers.get("x-bf-secret") !== secret) return new Response("forbidden", { status: 403 });
  let ev;
  try { ev = await req.json(); } catch { return new Response("bad request", { status: 400 }); }

  const m = await messageFor(ev);
  if (!m || !m.to || m.to === m.from) return Response.json({ sent: 0 });

  // Stay quiet between people who blocked each other.
  const { data: blk } = await db.from("blocks").select("blocker")
    .or(`and(blocker.eq.${m.to},blocked.eq.${m.from}),and(blocker.eq.${m.from},blocked.eq.${m.to})`).limit(1);
  if (blk && blk.length) return Response.json({ sent: 0, blocked: true });

  const { data: toks } = await db.from("device_tokens").select("token,platform").eq("user_id", m.to);
  if (!toks || !toks.length) return Response.json({ sent: 0 });

  // The number on the app icon: invites + friend requests waiting.
  const [inv, fr] = await Promise.all([
    db.from("challenge_invites").select("challenge_id", { count: "exact", head: true }).eq("invitee", m.to).eq("status", "pending"),
    db.from("friendships").select("requester", { count: "exact", head: true }).eq("addressee", m.to).eq("status", "pending"),
  ]);
  const badge = (inv.count || 0) + (fr.count || 0);

  let sent = 0;
  const gone: string[] = [];
  await Promise.all(toks.map(async (t: { token: string; platform: string }) => {
    try {
      const res = t.platform === "ios" ? await sendApns(t.token, m, badge) : await sendFcm(t.token, m, badge);
      if (res === "ok") sent++;
      if (res === "gone") gone.push(t.token);
    } catch (e) {
      console.log("send failed", t.platform, String(e));
    }
  }));
  if (gone.length) await db.from("device_tokens").delete().in("token", gone);
  return Response.json({ sent });
});
