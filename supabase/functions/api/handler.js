// AirWise API: every database call the website makes goes through here.
// The page holds no database key; it signs in and sends back a session token.
// makeHandler(sql, secret) returns (Request) => Response, so the same code runs
// as a Supabase Edge Function (index.ts) and under Node for local testing.

const enc = new TextEncoder();
const b64u = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64u = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
const SESSION_DAYS = 7;
const PBKDF2_ITER = 600000;

async function pbkdf2(pw, salt, iter) {
  const key = await crypto.subtle.importKey("raw", enc.encode(pw), "PBKDF2", false, ["deriveBits"]);
  return hex(await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt: enc.encode(salt), iterations: iter }, key, 256));
}
async function hashPassword(pw) {
  const salt = hex(crypto.getRandomValues(new Uint8Array(12)));
  return `pbkdf2_sha256$${PBKDF2_ITER}$${salt}$${await pbkdf2(pw, salt, PBKDF2_ITER)}`;
}
async function checkPassword(pw, stored) {
  const [alg, iter, salt, h] = String(stored).split("$");
  if (alg !== "pbkdf2_sha256" || !h) return false;
  const got = await pbkdf2(pw, salt, +iter);
  let diff = got.length ^ h.length;
  for (let i = 0; i < Math.min(got.length, h.length); i++) diff |= got.charCodeAt(i) ^ h.charCodeAt(i);
  return diff === 0;
}

class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
const bad = (m) => { throw new HttpError(400, m); };

export function makeHandler(sql, secret, { allowOrigin = "*" } = {}) {
  if (!secret || secret.length < 32) throw new Error("AIRWISE_SESSION_SECRET must be set (32+ characters)");
  const hmacKey = crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);

  async function makeToken(uid) {
    const body = b64u(enc.encode(JSON.stringify({ uid, exp: Date.now() + SESSION_DAYS * 864e5 })));
    return `${body}.${b64u(await crypto.subtle.sign("HMAC", await hmacKey, enc.encode(body)))}`;
  }
  async function readToken(tok) {
    const [body, sig] = String(tok || "").split(".");
    if (!body || !sig) return null;
    try {
      if (!(await crypto.subtle.verify("HMAC", await hmacKey, unb64u(sig), enc.encode(body)))) return null;
      const p = JSON.parse(new TextDecoder().decode(unb64u(body)));
      return p.exp > Date.now() ? p.uid : null;
    } catch { return null; }
  }

  const userOut = (u) => ({ id: u.user_id, name: u.full_name, email: u.email, role: u.role, status: u.status, scale: u.preferred_scale, created: +new Date(u.created_at) });
  const audit = (uid, action) => sql`INSERT INTO audit_log (user_id, action) VALUES (${uid}, ${String(action).slice(0, 200)})`;

  async function profiles(uids) {
    if (!uids.length) return {};
    const rows = await sql`
      SELECT p.user_id, p.age_group, p.has_children, p.home_location_id, p.home_district_id, p.notify_channel,
             coalesce((SELECT array_agg(condition_id ORDER BY condition_id) FROM profile_condition c WHERE c.profile_id = p.profile_id), '{}') AS cond,
             coalesce((SELECT array_agg(activity_id ORDER BY activity_id) FROM profile_activity a WHERE a.profile_id = p.profile_id), '{}') AS acts
      FROM health_profile p WHERE p.user_id = ANY(${uids})`;
    return Object.fromEntries(rows.map((r) => [r.user_id, { age: r.age_group, cond: r.cond, kids: r.has_children, acts: r.acts, home: r.home_location_id, district: r.home_district_id || "", notify: r.notify_channel }]));
  }
  async function saved(uids) {
    const rows = await sql`SELECT user_id, location_id FROM saved_location WHERE user_id = ANY(${uids}) ORDER BY saved_at`;
    const out = Object.fromEntries(uids.map((u) => [u, []]));
    rows.forEach((r) => out[r.user_id].push(r.location_id));
    return out;
  }
  const alertOut = (a) => ({ id: a.alert_id, uid: a.user_id, type: a.alert_type, loc: a.location_id, thr: a.threshold, mode: a.trigger_mode, active: a.is_active });
  const notifOut = (n) => ({ id: +n.notification_id, uid: n.user_id, alert: n.alert_id, msg: n.message, channel: n.channel === "email" ? "Email (simulated) + in-app" : "In-app", time: +new Date(n.created_at), read: n.is_read });
  const checkinOut = (c) => ({ id: +c.checkin_id, uid: c.user_id, name: (c.full_name || "").split(" ")[0], loc: c.location_id, area: c.area || "", air: c.air_look, smoke: c.smoke_smell ? 1 : 0, rain: c.rain_now, flood: c.flooding, breath: c.breathing, time: +new Date(c.created_at), hidden: c.is_hidden });

  async function publicData() {
    const [rules, acts, settings, checkins, sources, models] = await Promise.all([
      sql`SELECT * FROM recommendation_rule ORDER BY rule_id`,
      sql`SELECT activity_id, intensity FROM activity`,
      sql`SELECT setting_key, value FROM system_setting`,
      sql`SELECT c.*, u.full_name FROM check_in c LEFT JOIN app_user u USING (user_id)
          WHERE NOT c.is_sample AND c.created_at > now() - interval '36 hours' ORDER BY c.created_at DESC LIMIT 500`,
      sql`SELECT * FROM data_source ORDER BY source_id`,
      sql`SELECT m.*, u.full_name FROM prediction_model m LEFT JOIN app_user u ON u.user_id = m.trained_by ORDER BY version`,
    ]);
    const set = Object.fromEntries(settings.map((s) => [s.setting_key, s.value]));
    return {
      rules: rules.map((r) => ({ id: r.rule_id, group: r.health_group, int: r.intensity, go: r.go_max_aqi, caution: r.caution_max_aqi, advice: r.advice })),
      actInt: Object.fromEntries(acts.map((a) => [a.activity_id, a.intensity])),
      floodT: set.flood_thresholds || [25, 50, 75],
      fcSource: set.forecast_source || "cams",
      checkins: checkins.map((c) => { const o = checkinOut(c); if (!c.is_hidden) delete o.hidden; return o; }).filter((c) => !c.hidden),
      sources: sources.map((s) => ({ id: s.source_id, name: s.name, type: s.source_type, endpoint: s.endpoint, interval: s.interval_min, active: s.is_active, last: s.last_sync ? +new Date(s.last_sync) : null, records: +s.record_count })),
      models: models.map((m) => ({ version: m.version, days: m.window_days, trainedAt: +new Date(m.trained_at), by: m.full_name || "System", active: m.is_active, w: m.weights, mae: +m.mae_ugm3, rmse: +m.rmse_ugm3, r2: m.r2 == null ? null : +m.r2, nTrain: m.n_train, nTest: m.n_test })),
    };
  }

  async function stateFor(u) {
    const admin = u.role === "admin";
    const users = admin ? await sql`SELECT * FROM app_user ORDER BY user_id` : [u];
    const uids = users.map((x) => x.user_id);
    const [prof, sv, alerts, notifs, feedback, log, hidden] = await Promise.all([
      profiles(uids), saved(uids),
      admin ? sql`SELECT * FROM alert ORDER BY alert_id` : sql`SELECT * FROM alert WHERE user_id = ${u.user_id} ORDER BY alert_id`,
      sql`SELECT * FROM notification WHERE user_id = ${u.user_id} ORDER BY created_at DESC LIMIT 100`,
      sql`SELECT f.*, r.activity_id, r.location_id FROM feedback f JOIN recommendation r USING (rec_id)
          WHERE ${admin} OR f.user_id = ${u.user_id} ORDER BY f.created_at DESC LIMIT 300`,
      admin ? sql`SELECT l.*, u.full_name FROM audit_log l LEFT JOIN app_user u USING (user_id) ORDER BY created_at DESC LIMIT 200` : [],
      admin ? sql`SELECT c.*, u.full_name FROM check_in c LEFT JOIN app_user u USING (user_id)
                  WHERE c.is_hidden AND c.created_at > now() - interval '36 hours'` : [],
    ]);
    return {
      me: u.user_id,
      users: users.map(userOut), profiles: prof, saved: sv,
      alerts: alerts.map(alertOut), notifs: notifs.map(notifOut),
      feedback: feedback.map((f) => ({ id: +f.feedback_id, uid: f.user_id, act: f.activity_id, loc: f.location_id, rating: f.rating, comment: f.comment || "", time: +new Date(f.created_at) })),
      log: log.map((l) => ({ time: +new Date(l.created_at), who: l.full_name || "Guest", what: l.action })),
      hiddenCheckins: hidden.map(checkinOut),
    };
  }

  async function saveProfile(tx, uid, p) {
    const ages = ["child", "adult", "senior"];
    const [row] = await tx`
      INSERT INTO health_profile (user_id, age_group, has_children, home_location_id, home_district_id, notify_channel)
      VALUES (${uid}, ${ages.includes(p.age) ? p.age : "adult"}, ${!!p.kids}, ${p.home || "kl"}, ${p.district || null}, ${p.notify === "email" ? "email" : "inapp"})
      ON CONFLICT (user_id) DO UPDATE SET age_group = excluded.age_group, has_children = excluded.has_children,
        home_location_id = excluded.home_location_id, home_district_id = excluded.home_district_id, notify_channel = excluded.notify_channel
      RETURNING profile_id`;
    await tx`DELETE FROM profile_condition WHERE profile_id = ${row.profile_id}`;
    await tx`DELETE FROM profile_activity WHERE profile_id = ${row.profile_id}`;
    for (const c of new Set(p.cond || [])) await tx`INSERT INTO profile_condition VALUES (${row.profile_id}, ${c})`;
    for (const a of new Set(p.acts || [])) await tx`INSERT INTO profile_activity VALUES (${row.profile_id}, ${a})`;
    if (p.home) await tx`INSERT INTO saved_location (user_id, location_id) VALUES (${uid}, ${p.home}) ON CONFLICT DO NOTHING`;
  }

  // ---- operations ----
  const PUBLIC = {
    async public() { return publicData(); },

    async login({ email, pw }) {
      const [u] = await sql`SELECT * FROM app_user WHERE email = ${String(email || "").trim().toLowerCase()}`;
      if (!u || !(await checkPassword(String(pw || ""), u.password_hash))) throw new HttpError(401, "Email or password is incorrect.");
      if (u.status !== "active") throw new HttpError(403, "This account has been deactivated. Contact the administrator.");
      await audit(u.user_id, "signed in");
      return { token: await makeToken(u.user_id), ...(await stateFor(u)) };
    },

    async register({ name, email, pw }) {
      name = String(name || "").trim().slice(0, 100);
      email = String(email || "").trim().toLowerCase();
      if (!name) bad("Enter your name.");
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) bad("Enter a valid email address.");
      if (String(pw || "").length < 6) bad("Password must be at least 6 characters.");
      const hash = await hashPassword(pw);
      const u = await sql.begin(async (tx) => {
        const [dup] = await tx`SELECT 1 FROM app_user WHERE email = ${email}`;
        if (dup) bad("An account with this email already exists.");
        const [u] = await tx`INSERT INTO app_user (full_name, email, password_hash) VALUES (${name}, ${email}, ${hash}) RETURNING *`;
        await saveProfile(tx, u.user_id, { age: "adult", cond: [], kids: false, acts: ["walk"], home: "kl", notify: "inapp" });
        await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, 'registered a new account')`;
        return u;
      });
      return { token: await makeToken(u.user_id), ...(await stateFor(u)) };
    },
  };

  const USER = {
    async state(_, u) { return stateFor(u); },

    async log({ what }, u) { await audit(u.user_id, what); return {}; },

    async profile({ name, profile, pwold, pwnew }, u) {
      await sql.begin(async (tx) => {
        if (pwnew) {
          if (!(await checkPassword(String(pwold || ""), u.password_hash))) bad("Current password is incorrect");
          if (String(pwnew).length < 6) bad("New password must be at least 6 characters");
          await tx`UPDATE app_user SET password_hash = ${await hashPassword(pwnew)} WHERE user_id = ${u.user_id}`;
        }
        if (name && String(name).trim()) await tx`UPDATE app_user SET full_name = ${String(name).trim().slice(0, 100)} WHERE user_id = ${u.user_id}`;
        await saveProfile(tx, u.user_id, profile || {});
        await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, 'updated health profile')`;
      });
      return {};
    },

    async scale({ scale }, u) {
      await sql`UPDATE app_user SET preferred_scale = ${scale === "us" ? "us" : "my"} WHERE user_id = ${u.user_id}`;
      return {};
    },

    async home({ district }, u) {
      await sql`UPDATE health_profile SET home_district_id = ${district || null} WHERE user_id = ${u.user_id}`;
      return {};
    },

    async saveLocation({ loc, on }, u) {
      if (on) await sql`INSERT INTO saved_location (user_id, location_id) VALUES (${u.user_id}, ${loc}) ON CONFLICT DO NOTHING`;
      else await sql`DELETE FROM saved_location WHERE user_id = ${u.user_id} AND location_id = ${loc}`;
      return {};
    },

    async alertCreate({ type, loc, thr, mode }, u) {
      const [a] = await sql`INSERT INTO alert (user_id, location_id, alert_type, threshold, trigger_mode)
        VALUES (${u.user_id}, ${loc}, ${type}, ${Math.round(+thr)}, ${mode}) RETURNING *`;
      await audit(u.user_id, "created an alert");
      return alertOut(a);
    },
    async alertToggle({ id }, u) {
      const [a] = await sql`UPDATE alert SET is_active = NOT is_active WHERE alert_id = ${id} AND user_id = ${u.user_id} RETURNING *`;
      if (!a) throw new HttpError(404, "Alert not found");
      return alertOut(a);
    },
    async alertDelete({ id }, u) {
      await sql`DELETE FROM alert WHERE alert_id = ${id} AND user_id = ${u.user_id}`;
      return {};
    },

    async notify({ items }, u) {
      const out = [];
      for (const n of (items || []).slice(0, 20)) {
        const [own] = await sql`SELECT 1 FROM alert WHERE alert_id = ${n.alert} AND user_id = ${u.user_id}`;
        if (!own) continue;
        const [r] = await sql`INSERT INTO notification (user_id, alert_id, message, channel)
          VALUES (${u.user_id}, ${n.alert}, ${String(n.msg).slice(0, 300)}, ${n.email ? "email" : "inapp"}) RETURNING *`;
        out.push({ ...notifOut(r), key: n.key });
      }
      return { notifs: out };
    },
    async notifRead({ id }, u) {
      if (id === "all") await sql`UPDATE notification SET is_read = true WHERE user_id = ${u.user_id}`;
      else await sql`UPDATE notification SET is_read = true WHERE notification_id = ${id} AND user_id = ${u.user_id}`;
      return {};
    },

    async recs({ items }, u) {
      for (const r of (items || []).slice(0, 20)) {
        await sql`INSERT INTO recommendation (user_id, activity_id, location_id, status, window_start, window_end)
          VALUES (${u.user_id}, ${r.act}, ${r.loc}, ${r.status},
                  ${r.from ? new Date(r.from) : null}, ${r.to && r.from && r.to > r.from ? new Date(r.to) : null})`;
      }
      return {};
    },

    async feedback({ act, loc, rating, comment }, u) {
      await sql.begin(async (tx) => {
        let [rec] = await tx`SELECT rec_id FROM recommendation WHERE user_id = ${u.user_id} AND activity_id = ${act} AND location_id = ${loc}
                             ORDER BY created_at DESC LIMIT 1`;
        if (!rec) [rec] = await tx`INSERT INTO recommendation (user_id, activity_id, location_id, status) VALUES (${u.user_id}, ${act}, ${loc}, 'go') RETURNING rec_id`;
        await tx`INSERT INTO feedback (rec_id, user_id, rating, comment) VALUES (${rec.rec_id}, ${u.user_id}, ${rating ? 1 : 0}, ${String(comment || "").slice(0, 500) || null})
                 ON CONFLICT (rec_id, user_id) DO UPDATE SET rating = excluded.rating, comment = excluded.comment, created_at = now()`;
        await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, 'rated a recommendation')`;
      });
      return {};
    },

    async checkin({ loc, district, area, air, smoke, rain, flood, breath, level }, u) {
      const v = [air, rain, flood, breath, level].map((x) => Math.round(+x));
      const r = await sql.begin(async (tx) => {
        const [old] = await tx`SELECT checkin_id FROM check_in WHERE user_id = ${u.user_id} AND created_at::date = now()::date`;
        const row = old
          ? (await tx`UPDATE check_in SET location_id = ${loc}, district_id = ${district || null}, area = ${area || null}, air_look = ${v[0]}, smoke_smell = ${!!smoke},
                       rain_now = ${v[1]}, flooding = ${v[2]}, breathing = ${v[3]}, danger_level = ${v[4]}, created_at = now()
                       WHERE checkin_id = ${old.checkin_id} RETURNING *`)[0]
          : (await tx`INSERT INTO check_in (user_id, location_id, district_id, area, air_look, smoke_smell, rain_now, flooding, breathing, danger_level)
                       VALUES (${u.user_id}, ${loc}, ${district || null}, ${area || null}, ${v[0]}, ${!!smoke}, ${v[1]}, ${v[2]}, ${v[3]}, ${v[4]}) RETURNING *`)[0];
        await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, ${old ? "updated a daily check-in" : "submitted a daily check-in"})`;
        return { row, updated: !!old };
      });
      return { checkin: checkinOut({ ...r.row, full_name: u.full_name }), updated: r.updated };
    },
  };

  const ADMIN = {
    async userUpdate({ id, status, role }, u) {
      if (id === u.user_id) bad("You can't change your own account here.");
      const [t] = await sql`UPDATE app_user SET status = coalesce(${status ?? null}, status), role = coalesce(${role ?? null}, role)
                            WHERE user_id = ${id} RETURNING *`;
      if (!t) throw new HttpError(404, "User not found");
      await audit(u.user_id, status ? `${status === "active" ? "reactivated" : "deactivated"} ${t.full_name}` : `changed ${t.full_name}'s role to ${role}`);
      return userOut(t);
    },

    async reportHide({ id, hidden }, u) {
      await sql`UPDATE check_in SET is_hidden = ${!!hidden} WHERE checkin_id = ${id}`;
      await audit(u.user_id, hidden ? "hid a community report" : "restored a community report");
      return {};
    },

    async rules({ rules, floodT, actInt }, u) {
      await sql.begin(async (tx) => {
        for (const r of rules || []) await tx`UPDATE recommendation_rule SET go_max_aqi = ${r.go}, caution_max_aqi = ${r.caution}, advice = ${String(r.advice).slice(0, 300)} WHERE rule_id = ${r.id}`;
        if (floodT) await tx`INSERT INTO system_setting (setting_key, value, updated_by) VALUES ('flood_thresholds', ${tx.json(floodT)}, ${u.user_id})
                             ON CONFLICT (setting_key) DO UPDATE SET value = excluded.value, updated_by = excluded.updated_by, updated_at = now()`;
        for (const [a, i] of Object.entries(actInt || {})) await tx`UPDATE activity SET intensity = ${i} WHERE activity_id = ${a}`;
        await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, 'updated recommendation rules and flood levels')`;
      });
      return {};
    },

    async forecastSource({ value }, u) {
      const v = value === "model" ? "model" : "cams";
      await sql`INSERT INTO system_setting (setting_key, value, updated_by) VALUES ('forecast_source', ${sql.json(v)}, ${u.user_id})
                ON CONFLICT (setting_key) DO UPDATE SET value = excluded.value, updated_by = excluded.updated_by, updated_at = now()`;
      await audit(u.user_id, `set the user-facing forecast to ${v === "model" ? "the AirWise model" : "the CAMS forecast"}`);
      return {};
    },

    async sourceToggle({ id }, u) {
      const [s] = await sql`UPDATE data_source SET is_active = NOT is_active WHERE source_id = ${id} RETURNING *`;
      if (s) await audit(u.user_id, `${s.is_active ? "activated" : "paused"} ${s.name}`);
      return {};
    },
    async sourceSync({ id, records }, u) {
      const [s] = await sql`UPDATE data_source SET last_sync = now(), record_count = coalesce(${records ?? null}, record_count) WHERE source_id = ${id} RETURNING *`;
      if (s) await audit(u.user_id, `refreshed ${s.name}`);
      return {};
    },

    async modelSave({ model: m, active = true }, u) {
      await sql.begin(async (tx) => {
        if (active) await tx`UPDATE prediction_model SET is_active = false WHERE is_active`;
        const [row] = await tx`INSERT INTO prediction_model (version, window_days, trained_at, trained_by, weights, mae_ugm3, rmse_ugm3, r2, n_train, n_test, is_active)
          VALUES (${m.version}, ${m.days}, ${new Date(m.trainedAt || Date.now())}, ${m.system ? null : u.user_id}, ${tx.json(m.w)},
                  ${m.mae}, ${m.rmse}, ${m.r2 ?? null}, ${m.nTrain}, ${m.nTest}, ${!!active})
          ON CONFLICT (version) DO UPDATE SET is_active = excluded.is_active RETURNING model_id`;
        for (const [h, s] of Object.entries(m.hz || {})) {
          if (!s || !s.n) continue;
          await tx`INSERT INTO model_horizon_score VALUES (${row.model_id}, ${+h}, ${s.n}, ${s.model}, ${s.persist}, ${s.daily})
                   ON CONFLICT (model_id, lead_hours) DO NOTHING`;
        }
        if (!m.system) await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, ${`retrained model (v${m.version}, ${m.days}-day window)`})`;
      });
      return {};
    },
    async modelActivate({ version }, u) {
      await sql.begin(async (tx) => {
        await tx`UPDATE prediction_model SET is_active = false WHERE is_active`;
        await tx`UPDATE prediction_model SET is_active = true WHERE version = ${version}`;
        await tx`INSERT INTO audit_log (user_id, action) VALUES (${u.user_id}, ${"activated model v" + version})`;
      });
      return {};
    },
  };

  const cors = {
    "Access-Control-Allow-Origin": allowOrigin,
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, x-airwise-token",
    "Access-Control-Max-Age": "86400",
  };
  const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { ...cors, "content-type": "application/json" } });

  return async function handle(req) {
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
    if (req.method !== "POST") return json(405, { error: "Use POST" });
    let body;
    try { body = await req.json(); } catch { return json(400, { error: "Invalid JSON" }); }
    const op = String(body.op || "");
    try {
      if (Object.hasOwn(PUBLIC, op)) return json(200, await PUBLIC[op](body));
      const uid = await readToken(req.headers.get("x-airwise-token"));
      if (!uid) return json(401, { error: "Please sign in again." });
      const [u] = await sql`SELECT * FROM app_user WHERE user_id = ${uid}`;
      if (!u || u.status !== "active") return json(401, { error: "Please sign in again." });
      if (Object.hasOwn(USER, op)) return json(200, await USER[op](body, u));
      if (Object.hasOwn(ADMIN, op)) {
        if (u.role !== "admin") return json(403, { error: "Admins only." });
        return json(200, await ADMIN[op](body, u));
      }
      return json(404, { error: "Unknown operation" });
    } catch (e) {
      if (e instanceof HttpError) return json(e.status, { error: e.message });
      if (e && e.code && /^23/.test(e.code)) return json(400, { error: "That change breaks a data rule: " + (e.detail || e.message) });
      console.error(op, e);
      return json(500, { error: "Server error" });
    }
  };
}
