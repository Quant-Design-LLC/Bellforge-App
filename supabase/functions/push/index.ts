// BellForge push sender. Database triggers (supabase/migrate-1.0.25.sql and 1.0.26) call it when someone
// is invited to a challenge, gets or accepts a friend request, joins your challenge, when a friend
// finishes a workout or gives kudos, and on Sunday evenings for the weekly league recap.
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

type Msg = { to: string; from: string; title: string; body: string; go: string; kind: string; ref?: string };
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
async function friendsOf(id: string): Promise<string[]> {
  const { data } = await db.from("friendships").select("requester,addressee").eq("status", "accepted").or(`requester.eq.${id},addressee.eq.${id}`);
  return (data || []).map((f: { requester: string; addressee: string }) => (f.requester === id ? f.addressee : f.requester));
}
// Optional alerts respect each person's settings (no row = everything on).
async function wants(ids: string[], pref: "friend_workouts" | "kudos" | "weekly"): Promise<string[]> {
  if (!ids.length) return [];
  const { data } = await db.from("notif_prefs").select(`user_id,${pref}`).in("user_id", ids);
  const off = new Set((data || []).filter((r: Record<string, unknown>) => r[pref] === false).map((r: Record<string, unknown>) => r.user_id as string));
  return ids.filter((id) => !off.has(id));
}
async function sentSince(recipient: string, kind: string, hours: number, ref?: string) {
  let q = db.from("push_log").select("id", { count: "exact", head: true }).eq("recipient", recipient).eq("kind", kind)
    .gte("created_at", new Date(Date.now() - hours * 3600e3).toISOString());
  if (ref) q = q.eq("ref", ref);
  const { count } = await q;
  return count || 0;
}
const ord = (n: number) => n + (n % 100 >= 11 && n % 100 <= 13 ? "th" : ["th", "st", "nd", "rd"][n % 10] || "th");
const KUDOS: Record<string, string> = { fire: "sent you fire", muscle: "flexed on your workout", clap: "gave you a round of applause" };

type Ev = { table: string; type: string; record: any; old_record: any };

// Decide who hears about this change, and what it says.
async function messagesFor(ev: Ev): Promise<Msg[]> {
  const r = ev.record || {}, o = ev.old_record || {};
  if (ev.table === "challenge_invites" && ev.type === "INSERT" && r.status === "pending") {
    const c = await challenge(r.challenge_id);
    return [{ to: r.invitee, from: r.inviter, title: `${await personName(r.inviter)} challenged you`,
      body: c ? `Join ${c.name} in BellForge and see who comes out on top.` : "Open BellForge to see the challenge.", go: "friends", kind: "invite" }];
  }
  if (ev.table === "friendships" && ev.type === "INSERT" && r.status === "pending") {
    return [{ to: r.addressee, from: r.requester, title: `${await personName(r.requester)} sent you a friend request`,
      body: "Accept it to follow each other's workouts and start challenges.", go: "friends", kind: "friend_request" }];
  }
  if (ev.table === "friendships" && ev.type === "UPDATE" && o.status === "pending" && r.status === "accepted") {
    return [{ to: r.requester, from: r.addressee, title: `${await personName(r.addressee)} accepted your friend request`,
      body: "You're friends now. Send them a challenge.", go: "friends", kind: "friend_accept" }];
  }
  if (ev.table === "challenge_members" && ev.type === "INSERT") {
    const c = await challenge(r.challenge_id);
    if (c && c.owner !== r.user_id) {
      const team = r.team === 1 ? " on Team Orange" : r.team === 2 ? " on Team Blue" : "";
      return [{ to: c.owner, from: r.user_id, title: `${await personName(r.user_id)} joined ${c.name}${team}`,
        body: "The race is on. Get a workout in.", go: "friends", kind: "join" }];
    }
    return [];
  }
  if (ev.table === "activities" && ev.type === "INSERT" && r.kind === "workout") {
    // A friend finished a workout: at most one alert per friend every 12 hours, and 3 a day in total.
    const who = await personName(r.user_id);
    const what = String(r.title || "a workout").replace(/^Finished\s+/i, "");
    const out: Msg[] = [];
    for (const to of await wants(await friendsOf(r.user_id), "friend_workouts")) {
      if (await sentSince(to, "friend_workout", 12, r.user_id)) continue;
      if ((await sentSince(to, "friend_workout", 24)) >= 3) continue;
      out.push({ to, from: r.user_id, title: `${who} just trained`, body: `${what}${r.minutes ? ` · ${r.minutes} min` : ""}. Your move.`,
        go: "friends", kind: "friend_workout", ref: r.user_id });
    }
    return out;
  }
  if (ev.table === "activity_kudos" && ev.type === "INSERT") {
    const { data: a } = await db.from("activities").select("user_id,title").eq("id", r.activity_id).maybeSingle();
    if (!a || a.user_id === r.user_id) return [];
    const ref = `${r.activity_id}:${r.user_id}`;
    if (!(await wants([a.user_id], "kudos")).length || (await sentSince(a.user_id, "kudos", 24 * 30, ref))) return [];
    return [{ to: a.user_id, from: r.user_id, title: `${await personName(r.user_id)} ${KUDOS[r.emoji] || "gave you kudos"}`,
      body: `On "${String(a.title).slice(0, 80)}"`, go: "friends", kind: "kudos", ref }];
  }
  return [];
}

// Sunday evening: where you finished in your friends' XP league this week.
async function weeklyMessages(): Promise<Msg[]> {
  const now = new Date();
  const mon = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() - ((now.getUTCDay() + 6) % 7)));
  const thisWeek = (d: string | null) => !!d && Math.abs(Date.parse(d) - mon.getTime()) <= 864e5;
  const { data: toks } = await db.from("device_tokens").select("user_id");
  const users = await wants([...new Set((toks || []).map((t: { user_id: string }) => t.user_id))], "weekly");
  const ref = mon.toISOString().slice(0, 10);
  const out: Msg[] = [];
  for (const me of users) {
    if (await sentSince(me, "weekly", 24 * 6, ref)) continue;
    const ids = [me, ...(await friendsOf(me))];
    const { data: ps } = await db.from("profiles").select("id,display_name,username,xp_week,week_start,week_workouts").in("id", ids);
    const rows = (ps || []).map((p: any) => ({ id: p.id, name: p.display_name || "@" + p.username, xp: thisWeek(p.week_start) ? p.xp_week || 0 : 0,
      n: thisWeek(p.week_start) ? p.week_workouts || 0 : 0 })).sort((a: any, b: any) => b.xp - a.xp);
    const mine = rows.find((x: any) => x.id === me);
    if (!mine) continue;
    if (rows.length < 2) {
      if (!mine.n) continue; // nothing to celebrate and no league: the daily reminder covers it
      out.push({ to: me, from: me, title: `You trained ${mine.n} time${mine.n === 1 ? "" : "s"} this week`, body: "Keep it going. Add a friend to start a weekly league.", go: "friends", kind: "weekly", ref });
      continue;
    }
    const rank = rows.findIndex((x: any) => x.id === me) + 1;
    const lead = rows[0], next = rows[1];
    out.push(rank === 1 && mine.xp > 0
      ? { to: me, from: me, title: `You won your league this week`, body: `${mine.xp.toLocaleString()} XP, ${(mine.xp - next.xp).toLocaleString()} ahead of ${next.name}. New week starts tomorrow.`, go: "friends", kind: "weekly", ref }
      : { to: me, from: me, title: `You finished ${ord(rank)} of ${rows.length} in your league`, body: `${lead.name} won with ${lead.xp.toLocaleString()} XP. New week, new chance, starting tomorrow.`, go: "friends", kind: "weekly", ref });
  }
  return out;
}

async function deliver(m: Msg) {
  if (m.from !== m.to) {
    // Stay quiet between people who blocked each other.
    const { data: blk } = await db.from("blocks").select("blocker")
      .or(`and(blocker.eq.${m.to},blocked.eq.${m.from}),and(blocker.eq.${m.from},blocked.eq.${m.to})`).limit(1);
    if (blk && blk.length) return 0;
  }
  const { data: toks } = await db.from("device_tokens").select("token,platform").eq("user_id", m.to);
  if (!toks || !toks.length) return 0;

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
  if (sent) await db.from("push_log").insert({ recipient: m.to, kind: m.kind, ref: m.ref ?? null });
  return sent;
}

Deno.serve(async (req) => {
  const secret = env("PUSH_WEBHOOK_SECRET");
  if (!secret || req.headers.get("x-bf-secret") !== secret) return new Response("forbidden", { status: 403 });
  let ev: Ev;
  try { ev = await req.json(); } catch { return new Response("bad request", { status: 400 }); }

  const msgs = ev.table === "weekly" ? await weeklyMessages() : await messagesFor(ev);
  let sent = 0;
  for (const m of msgs) {
    if (!m.to || (m.to === m.from && m.kind !== "weekly")) continue;
    sent += await deliver(m);
  }
  return Response.json({ messages: msgs.length, sent });
});
