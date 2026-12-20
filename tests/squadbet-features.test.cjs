const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const ts = require("typescript");
const { spawnSync } = require("node:child_process");

const read = (p) => fs.readFileSync(p, "utf8");
function load(tsPath) {
  const js = ts.transpileModule(read(tsPath), { compilerOptions: { target: "ES2020", module: "CommonJS" } }).outputText;
  const mod = { exports: {} };
  vm.runInNewContext(js, { module: mod, exports: mod.exports, require: () => ({}) });
  return mod.exports;
}

// ---------- usernames ----------
test("usernames: Emmy / emmy / EMMY normalise to the same name; format rules", () => {
  const u = load("lib/username.ts");
  assert.strictEqual(u.normalizeUsername("Emmy"), u.normalizeUsername("EMMY"));
  assert.strictEqual(u.normalizeUsername(" emmy "), u.normalizeUsername("Emmy"));
  assert.strictEqual(u.usernameFormatProblem("Emmy_7"), null);
  for (const bad of ["ab", "has space", "x".repeat(21), "bad!", ""]) assert.ok(u.usernameFormatProblem(bad), bad);
  assert.strictEqual(u.USERNAME_TAKEN_TITLE, "Username unavailable");
  assert.strictEqual(u.USERNAME_TAKEN_MESSAGE, "Username already in use. Try another one.");
});

test("usernames: API excludes the caller, validates server-side; register page checks twice", () => {
  const check = read("app/api/users/check-username/route.ts");
  assert.match(check, /p_exclude_user: excludeUserId/);
  assert.match(check, /usernameFormatProblem/);
  const change = read("app/api/users/username/route.ts");
  assert.match(change, /is_username_available/);
  assert.match(change, /error\.code === "23505"/);
  const reg = read("app/register/page.tsx");
  assert.match(reg, /checkUsername\(cleanUsername\)/);
  assert.match(reg, /usernameStatus === "taken"/);
});

// ---------- Continue Your Game ----------
test("continue game: only own Whot/Pool, links to the SAME match, Ludo excluded", () => {
  const c = load("lib/continue-game.ts");
  assert.strictEqual(c.isContinuableGame("Whot"), "Whot");
  assert.strictEqual(c.isContinuableGame("8-ball Pool"), "Pool");
  assert.strictEqual(c.isContinuableGame("Ludo"), null);
  assert.strictEqual(c.continueHref("abc-123"), "/match/abc-123");
  assert.ok(c.isUnfinished("in_progress") && c.isUnfinished("lobby"));
  assert.ok(!c.isUnfinished("completed") && !c.isUnfinished("cancelled"));
  assert.strictEqual(c.resultLabel("completed", "me", "me", "x"), "You won");
  assert.strictEqual(c.resultLabel("completed", "me", "other", "x"), "You lost");
  assert.strictEqual(c.resultLabel("cancelled", "me", null, "both_disconnected_refund"), "Stakes refunded");
  const comp = read("components/continue-game.tsx");
  assert.doesNotMatch(comp, /\.rpc\(|\.insert\(|wallets/, "never creates matches or touches the wallet");
});

// ---------- match access security ----------
function mockDb({ match, challenge }) {
  const table = (row) => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: row, error: null }) }) }) });
  return { from: (t) => table(t === "matches" ? match : challenge) };
}
test("direct URL access: backend gate rejects everything except accepted participants", async () => {
  const { checkMatchAccess, ACCESS_DENIED_MESSAGE } = load("lib/match-access.ts");
  assert.strictEqual(ACCESS_DENIED_MESSAGE, "Please connect with a registered user to play.");
  const m = { id: "m1", challenge_id: "c1", player1_id: "A", player2_id: "B", game: "Whot", status: "in_progress" };
  const ch = { id: "c1", status: "accepted", game: "Whot", sender_id: "A", recipient_id: "B" };
  assert.strictEqual((await checkMatchAccess(mockDb({ match: m, challenge: ch }), "m1", "A", "whot")).ok, true);
  assert.strictEqual((await checkMatchAccess(mockDb({ match: m, challenge: ch }), "m1", "B", "whot")).ok, true);
  const denies = [
    ["stranger", mockDb({ match: m, challenge: ch }), "X"],
    ["no match", mockDb({ match: null, challenge: ch }), "A"],
    ["pending challenge", mockDb({ match: m, challenge: { ...ch, status: "pending" } }), "A"],
    ["no challenge", mockDb({ match: m, challenge: null }), "A"],
    ["challenge other players", mockDb({ match: m, challenge: { ...ch, sender_id: "A", recipient_id: "Z" } }), "A"],
    ["challenge other game", mockDb({ match: m, challenge: { ...ch, game: "8-ball Pool" } }), "A"],
    ["match without challenge", mockDb({ match: { ...m, challenge_id: null }, challenge: ch }), "A"],
    ["same player twice", mockDb({ match: { ...m, player2_id: "A" }, challenge: ch }), "A"],
  ];
  for (const [name, db, user] of denies) {
    const r = await checkMatchAccess(db, "m1", user, "whot");
    assert.strictEqual(r.ok, false, name);
    assert.strictEqual(r.error, ACCESS_DENIED_MESSAGE, name);
  }
  const wrongGame = await checkMatchAccess(mockDb({ match: m, challenge: ch }), "m1", "A", "8-ball pool");
  assert.strictEqual(wrongGame.ok, false);
});

test("every Whot and Pool API route calls the server-side gate", () => {
  for (const f of ["route", "action/route", "heartbeat/route", "exit/route", "ready/route"]) {
    assert.match(read(`app/api/whot/[matchId]/${f}.ts`), /checkMatchAccess\(db, matchId, [^)]*"whot"\)/, f);
  }
  assert.match(read("lib/pool/access.ts"), /checkMatchAccess\(db, matchId, userId, "8-ball pool"/);
});

// ---------- Ludo ----------
test("Ludo is disabled: no play button, no gameplay page, no challenges, no acceptance", () => {
  const dash = read("app/dashboard/page.tsx");
  assert.match(dash, /Coming Soon/);
  assert.doesNotMatch(dash, /router\.push\("\/ludo"\)|"\/ludo"/);
  assert.match(dash, /<option value="Ludo" disabled>/);
  assert.match(dash, /challengeGame === "Ludo"/);
  const page = read("app/ludo/page.tsx");
  assert.match(page, /Coming Soon/);
  assert.doesNotMatch(page, /three|supabase|rpc\(/);
  assert.match(read("app/match/[matchId]/page.tsx"), /Ludo is Coming Soon/);
  assert.match(read("supabase/migrations/202612090001_accept_challenge_insufficient_funds.sql"), /Ludo is Coming Soon/);
  assert.match(read("supabase/migrations/202612100004_disable_ludo_challenges.sql"), /CHECK \(game <> 'Ludo'\) NOT VALID/);
});

// ---------- real wallet / privacy / encoding ----------
test("no virtual-coin wording; wallet card shows the real balance", () => {
  const dash = read("app/dashboard/page.tsx");
  assert.doesNotMatch(dash, /Virtual coins|virtual wallet/i);
  assert.match(dash, /Wallet balance/);
});

test("emails are never displayed publicly", () => {
  const dash = read("app/dashboard/page.tsx");
  assert.doesNotMatch(dash, /\{email\}|user\.email/);
  assert.doesNotMatch(read("app/page.tsx"), /user\.email/);
  for (const f of ["app/dashboard/page.tsx", "app/match/[matchId]/page.tsx"]) {
    for (const m of read(f).matchAll(/from\("profiles"\)\s*\.select\(\s*"([^"]*)"/g)) assert.doesNotMatch(m[1], /mail/i, f);
  }
  const session = read("app/api/pool/[matchId]/session/route.ts");
  assert.match(session, /username: typeof row\?\.username/);
  assert.doesNotMatch(session, /email/i);
});

test("no mojibake or literal &#x20; remains in source files", () => {
  const bad = /[ÂÃ][\u0080-¿Œ-™]|â[\u0080-¿Œ-™]|&#x20;/;
  const skip = /(node_modules|\.next|_backup|backup|\.bak|before-|encoding-damaged|\.git)/;
  const hits = [];
  (function walk(d) {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (skip.test(p)) continue;
      if (e.isDirectory()) walk(p);
      else if (/\.(tsx?|jsx?|css|sql)$/.test(e.name) && bad.test(read(p))) hits.push(p);
    }
  })(".");
  assert.deepStrictEqual(hits, []);
});

// ---------- wallet transfer ----------
test("transfer API: server-only money movement, password re-confirmation, idempotency key", () => {
  const r = read("app/api/wallet/transfer/route.ts");
  assert.match(r, /signInWithPassword/);
  assert.match(r, /rpc\("send_money_by_uid"/);
  assert.match(r, /p_idempotency_key: idempotencyKey/);
  assert.match(r, /5% transfer fee|5% fee/);
  const ui5 = read("components/send-money.tsx");
  assert.match(ui5, /transferFeeKobo\(amountKobo\)/);   // fee comes from the shared integer-kobo helper (5%)
  assert.match(ui5, /Recipient receives/);
  const mig5 = read("supabase/migrations/202612100003_wallet_transfers_and_notifications.sql");
  assert.match(mig5, /v_fee := \(p_amount_kobo \* 5\) \/ 100/);
  assert.match(mig5, /available_balance_kobo - v_total/);
  assert.match(mig5, /available_balance_kobo \+ p_amount_kobo/);
  assert.doesNotMatch(r, /from\("wallets"\)\s*\.update/);
  const ui = read("components/send-money.tsx");
  assert.doesNotMatch(ui, /from\("wallets"\)|\.rpc\(/, "the browser never edits balances");
  const mig = read("supabase/migrations/202612100003_wallet_transfers_and_notifications.sql");
  assert.match(mig, /GRANT EXECUTE ON FUNCTION public\.send_money_by_uid\(uuid, text, bigint, text\) TO service_role/);
  assert.doesNotMatch(mig, /GRANT EXECUTE ON FUNCTION public\.send_money_by_uid[^;]*authenticated;/);
});

test("Pool: 90 s timer, late shots rejected by the server", () => {
  const A = require(path.resolve("lib/pool/authoritative.js"));
  assert.strictEqual(A.TURN_SECONDS, 90);
  const shot = read("app/api/pool/[matchId]/shot/route.ts");
  assert.match(shot, /TURN_SECONDS \* 1000 \+ TURN_GRACE_MS/);
  assert.match(shot, /expired: true/);
});

// ---------- database behaviour (needs a THROWAWAY Postgres) ----------
const pg = process.env.SB_TEST_PG;
function psql(db, args, input) {
  return spawnSync("psql", [...pg.split(" "), "-d", db, "-q", "-X", ...args], { input, encoding: "utf8" });
}
function freshDb(name, files) {
  psql("postgres", ["-c", `drop database if exists ${name}`]);
  psql("postgres", ["-c", `create database ${name}`]);
  for (const f of files) {
    const r = psql(name, ["-v", "ON_ERROR_STOP=1", "-f", f]);
    assert.strictEqual(r.status, 0, `${f}: ${r.stderr}`);
  }
}
const skipDb = !pg && "SB_TEST_PG not set (needs a throwaway Postgres)";

test("DB Pool: single disconnect, reconnect, immediate mutual refund, no duplicates, forfeit once", { skip: skipDb }, () => {
  freshDb("sbt_pool", ["tests/sql/accept-challenge-stubs.sql", "tests/sql/pool-stubs.sql", "supabase/migrations/202612100001_pool_immediate_mutual_refund.sql", "supabase/migrations/202612140001_pool_refund_both_absent.sql", "supabase/migrations/202612140004_pool_deadline_and_cron_fix.sql"]);
  const out = psql("sbt_pool", ["-t", "-A", "-f", "tests/sql/pool-scenarios.sql"]).stdout;
  assert.match(out, /S1 resolve \(deadline in future\): .*"settled": false/);
  assert.match(out, /S1 ledger rows: 0/);
  assert.match(out, /S1b deadline null: true/);
  assert.match(out, /S2 leave p2: .*"result": "refund"/);
  assert.match(out, /avail=95100 reserved=0/);
  assert.match(out, /avail=95200 reserved=0/);
  assert.match(out, /S2 ledger refunds: 2 sum=190000/);
  assert.match(out, /S2 session: settled \/ both_disconnected_refund \/ winner=none/);
  assert.match(out, /S2 match status: cancelled/);
  assert.match(out, /S3 totals: ledger=2 tx=2/);
  assert.match(out, /S3 win payouts: 0/);
  assert.match(out, /S4 forfeit: .*"result": "forfeit"/);
  assert.match(out, /S4 payout rows: 1/);
  assert.match(out, /S4 refund after forfeit: .*"result": "already_settled"/);
  assert.match(out, /S5 silent mutual refund: .*"result": "refund"/);
  assert.match(out, /S5 session: settled \/ both_disconnected_refund/);
});

test("DB UID/username/transfer: uniqueness, case-insensitivity, atomic idempotent transfers", { skip: skipDb }, () => {
  freshDb("sbt_uid", ["tests/sql/accept-challenge-stubs.sql", "tests/sql/uid-transfer-stubs.sql",
    "supabase/migrations/202612100002_squadbet_uid_and_unique_usernames.sql",
    "supabase/migrations/202612100003_wallet_transfers_and_notifications.sql",
    "supabase/migrations/202612110001_transfer_limits_500_to_50000.sql"]);   // the separate limits migration is applied on top, as in production order
  const o = psql("sbt_uid", ["-t", "-A", "-f", "tests/sql/uid-transfer-scenarios.sql"]);
  const out = o.stdout, err = o.stderr;
  assert.match(err, /profiles_username_lower_key/);              // EMMY / "emmy " rejected
  assert.match(err, /Username must be 3-20 characters/);
  assert.match(out, /U2 new user got uid: SB-[A-Z0-9]{4}-[A-Z0-9]{4}/);
  assert.match(out, /U4 own case-change Emmy->EMMY allowed: EMMY/);
  assert.match(out, /U5 free rename ok: Ada2/);
  assert.match(err, /SquadBet UID cannot be changed/);
  assert.match(out, /U7 available.*: false \/ free name: true \/ own excluded: true/);
  assert.match(out, /U8 1000 uids distinct: 1000/);
  assert.match(out, /T1 success: .*"duplicate": false/);
  assert.match(out, /T1 wallets A\/B \(sender pays 5% fee\): 475000\/500000/);   // sender -(500000+25000), recipient +500000 (full amount)
  assert.match(out, /T1 ledger rows: 3/);                          // transfer-out, transfer-fee, transfer-in
  assert.match(out, /T1 fee: 25000 platform_earnings=25000/);
  // 900000 and 480000(+5% fee = 504000) against a 500000 balance are BOTH rejected: the fee counts toward the balance check
  assert.ok((err.match(/Insufficient balance\. You need/g) || []).length >= 2);
  assert.match(out, /T1 notification: Money Received! \| You've received ₦5,000 from @EMMY\./);
  assert.match(out, /T2 duplicate key: .*"duplicate": true/);
  assert.match(out, /T2 balances unchanged A\/B: 475000\/500000 notifs=1 transfers=1/);
  assert.match(err, /Insufficient balance\. You need ₦/);
  assert.match(err, /cannot send money to yourself/);
  assert.match(err, /Recipient UID not found/);
  assert.match(err, /Invalid transfer amount/);
  assert.match(out, /T7 after failures: notifs=1 transfers=1 ledger=3 A=475000 B=500000/);
  assert.match(out, /T8 lookup: tunde_9 self-lookup: none/);

  // ---- limits N500-N50,000 enforced INSIDE the database function (direct calls bypass API/UI) ----
  assert.match(out, /L1 after: C=20000000 transfers\+0 notifs\+0/, "N499 rejected, nothing moved, no notification");
  assert.match(err, /Minimum transfer amount is ₦500\./);
  assert.match(out, /L2 min 50000 \(N500\): .*"duplicate": false/);
  assert.match(out, /L2 fee\/total: 2500\/52500/, "N500 -> fee N25, debit N525");
  assert.match(out, /L3 5000 \(N5,000\): .*"duplicate": false/);
  assert.match(out, /L3 fee: 25000/, "N5,000 -> fee N250");
  assert.match(out, /L4 max 5000000 \(N50,000\): .*"duplicate": false/);
  assert.match(out, /L4 fee: 250000/, "N50,000 -> fee N2,500");
  assert.match(out, /L4 C after three sends .*=> 14172500/);                 // 20,000,000 - 52,500 - 525,000 - 5,250,000
  assert.match(out, /L4 A gained full amounts \(50000\+500000\+5000000\): 5550000/, "recipient receives the FULL amounts");
  assert.match(err, /Maximum transfer amount is ₦50,000\./);
  assert.match(out, /L5 after: transfers\+3 \(expect 3\) C=14172500/, "N50,001 and N500,000 rejected, nothing moved");
  assert.match(out, /L6 repeat key: .*"duplicate": true/);
  assert.match(out, /L6 unchanged: C=true A=true notifs\+0/, "idempotent repeat: no second debit, credit or notification");
  assert.match(err, /Insufficient balance\. You need ₦5,250 to complete this transfer, including the 5% fee\./);
  assert.match(out, /L7 nothing moved: C=524999 transfers\+0 ledger\+0 notifs\+0/, "short by 1 kobo -> rejected, no records");
  assert.match(out, /L8 exact balance: .*"duplicate": false/);
  assert.match(out, /L8 C balance now: 0/);
  assert.match(out, /L9 C balance still: 0 negative wallets=0/, "never negative");
});

// ---------- Whot exhausted pile / Pool automatic expiry ----------
test("Whot: empty draw pile is resolved by exhaustion rule, never by draw/market", () => {
  const w = load("lib/whot/exhaustion.ts");
  assert.strictEqual(w.isDrawPileExhausted({ deck: [] }), true);
  assert.strictEqual(w.isDrawPileExhausted({ deck: [{ id: 1 }] }), false);
  assert.strictEqual(w.isDrawPileExhausted({}), false);
  assert.strictEqual(w.isDrawPileExhausted(null), false);
  assert.ok(w.isDrawLikeAction("market") && w.isDrawLikeAction("draw") && !w.isDrawLikeAction("play"));
  const r = read("app/api/whot/[matchId]/action/route.ts");
  const guard = r.indexOf("isDrawPileExhausted(pileSession.game_state)");
  const resolve = r.indexOf('rpc("whot_resolve_exhaustion"', guard);
  const marketCall = r.indexOf('rpc("whot_market_draw"');
  assert.ok(guard > 0 && resolve > guard && marketCall > resolve, "exhaustion is handled before market draw can be called");
  assert.match(r, /return NextResponse\.json\(exhausted, \{ status: exhausted\?\.success \? 200 : 400 \}\)/, "never falls through to market draw");
  assert.match(r, /settlement_status === "pending"/, "no drawing or resolving after settlement");
});

test("Pool: server expires an overdue turn from DB state and the server clock", async () => {
  const src = read("lib/pool/turn.ts");
  assert.match(src, /TURN_SECONDS \* 1000 \+ GRACE_MS/);
  assert.match(src, /pool_commit_authoritative_shot/);
  assert.match(src, /isPoolPaused\(session\)/);
  assert.doesNotMatch(src.replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, ""), /wallet|refund|platform_earnings/i);
  assert.match(read("app/api/pool/[matchId]/heartbeat/route.ts"), /expireDueTurn\(db, matchId\)/);
  const sweep = read("app/api/pool/sweep/route.ts");
  assert.match(sweep, /CRON_SECRET/);
  assert.match(sweep, /expireDueTurn/);
  assert.match(sweep, /pool_sweep_disconnects/);

  // Behavioural test with a fake DB: due -> expires once; not due / paused / settled -> nothing.
  const js = ts.transpileModule(read("lib/pool/turn.ts"), { compilerOptions: { target: "ES2020", module: "CommonJS" } }).outputText;
  const A = require(path.resolve("lib/pool/authoritative.js"));
  const pause = { isPoolPaused: (s) => Boolean(s && (s.disconnect_deadline || s.player1_disconnected_at || s.player2_disconnected_at)) };
  const mod = { exports: {} };
  new Function("module", "exports", "require", js)(mod, mod.exports, (n) => (n === "./authoritative" ? A : pause));
  function fake(session, matchStatus = "in_progress") {
    const calls = [];
    const rowFor = (t) => (t === "pool_game_sessions" ? session : { player1_id: "P1", player2_id: "P2", status: matchStatus });
    return { calls, from: (t) => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: rowFor(t), error: null }) }) }) }),
      rpc: async (name, args) => { calls.push([name, args]); return { data: { success: true, stateVersion: 8 }, error: null }; } };
  }
  const state = (age) => ({ ...A.initialPoolState(), turnStartedAt: Date.now() - age });
  const base = (age, extra = {}) => ({ game_state: { snapshot: state(age), current_player_id: "P1" }, state_version: 7, settlement_status: "pending", ...extra });

  let db = fake(base(91_500));
  let r = await mod.exports.expireDueTurn(db, "m1");
  assert.strictEqual(r.expired, true);
  assert.strictEqual(db.calls.length, 1);
  assert.strictEqual(db.calls[0][1].p_next_player_id, "P2", "turn passes to the opponent");
  assert.strictEqual(db.calls[0][1].p_expected_version, 7, "versioned commit: cannot double-apply or race a shot");
  assert.strictEqual(db.calls[0][1].p_snapshot.turnStartedAt > Date.now() - 5000, true, "next player's clock restarts");

  db = fake(base(80_000));  r = await mod.exports.expireDueTurn(db, "m1");
  assert.deepStrictEqual([r.expired, r.reason, db.calls.length], [false, "not_due", 0], "89 s old is still within 90 s");
  db = fake(base(120_000, { disconnect_deadline: new Date().toISOString() })); r = await mod.exports.expireDueTurn(db, "m1");
  assert.deepStrictEqual([r.expired, r.reason, db.calls.length], [false, "paused", 0], "no expiry while a player is disconnected");
  db = fake(base(120_000, { settlement_status: "settled" })); r = await mod.exports.expireDueTurn(db, "m1");
  assert.deepStrictEqual([r.expired, r.reason, db.calls.length], [false, "settled", 0]);
  db = fake(base(120_000), "completed"); r = await mod.exports.expireDueTurn(db, "m1");
  assert.strictEqual(r.expired, false);
});

test("migration package: ALL_IN_ORDER contains every migration verbatim and in order", () => {
  const order = ["202612090001_accept_challenge_insufficient_funds", "202612100001_pool_immediate_mutual_refund",
    "202612100002_squadbet_uid_and_unique_usernames", "202612100003_wallet_transfers_and_notifications",
    "202612100004_disable_ludo_challenges", "202612110001_transfer_limits_500_to_50000"];
  const all = read("supabase/migration-package/ALL_IN_ORDER.sql");
  let at = -1;
  for (const f of order) {
    const body = read(`supabase/migrations/${f}.sql`);
    const i = all.indexOf(body);
    assert.ok(i > at, `${f} present and after the previous part`);
    at = i;
  }
  assert.doesNotMatch(all, /202611220002/);
  const diag = read("supabase/diagnostics/inspect_live_schema_READ_ONLY.sql");
  const stmts = diag.replace(/--.*$/gm, "").split(";").map((x) => x.trim()).filter(Boolean);
  for (const st of stmts) assert.match(st, /^select\b/i, "diagnostics are SELECT-only: " + st.slice(0, 40));
});

test("DB package: applies in order on a fresh schema, twice (re-runnable)", { skip: skipDb }, () => {
  freshDb("sbt_all", ["tests/sql/accept-challenge-stubs.sql", "tests/sql/pool-stubs.sql", "tests/sql/uid-transfer-stubs.sql",
    "supabase/migration-package/ALL_IN_ORDER.sql", "supabase/migration-package/ALL_IN_ORDER.sql"]);
  const n = psql("sbt_all", ["-t", "-A", "-c", "select count(*) from profiles where squadbet_uid ~ '^SB-[B-Z0-9]{4}-[B-Z0-9]{4}$'"]).stdout.trim();
  assert.strictEqual(n, "3");
});

// ---------- Send Money limits N500-N50,000 (helper, API, UI, SQL all agree) ----------
test("transfer limits helper: N500-N50,000, exact messages, integer-kobo 5% fee", () => {
  const t = load("lib/transfer-limits.ts");
  assert.strictEqual(t.TRANSFER_MIN_NAIRA, 500);
  assert.strictEqual(t.TRANSFER_MAX_NAIRA, 50000);
  assert.strictEqual(t.TRANSFER_MIN_KOBO, 50000);
  assert.strictEqual(t.TRANSFER_MAX_KOBO, 5000000);
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira(499) }, { ok: false, error: "Minimum transfer amount is ₦500." });
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira("499") }, { ok: false, error: "Minimum transfer amount is ₦500." });
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira(500) }, { ok: true, amountKobo: 50000 });
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira(5000) }, { ok: true, amountKobo: 500000 });
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira(50000) }, { ok: true, amountKobo: 5000000 });
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira(50001) }, { ok: false, error: "Maximum transfer amount is ₦50,000." });
  assert.deepStrictEqual({ ...t.validateTransferAmountNaira(500000) }, { ok: false, error: "Maximum transfer amount is ₦50,000." });
  for (const bad of [0, -5, 500.5, NaN, "abc", "", null, undefined, Infinity]) assert.strictEqual(t.validateTransferAmountNaira(bad).ok, false, String(bad));
  // fee table from the requirement
  for (const [naira, fee, total] of [[500, 25, 525], [5000, 250, 5250], [50000, 2500, 52500]]) {
    assert.strictEqual(t.transferFeeKobo(naira * 100), fee * 100);
    assert.strictEqual(t.transferTotalKobo(naira * 100), total * 100);
  }
  // no floating point drift for awkward whole-naira amounts
  assert.strictEqual(t.transferFeeKobo(50100), 2505);
  assert.strictEqual(t.formatKoboAsNaira(t.transferTotalKobo(50100)), "₦526.05");
  assert.strictEqual(t.insufficientBalanceMessage(500000), "Insufficient balance. You need ₦5,250 to complete this transfer, including the 5% fee.");
});

test("transfer limits: UI, API and SQL contain the new limits and no old ones", () => {
  const ui = read("components/send-money.tsx");
  const api = read("app/api/wallet/transfer/route.ts");
  assert.match(ui, /Minimum ₦500, maximum ₦50,000/);
  assert.match(ui, /validateTransferAmountNaira/);
  assert.match(ui, /insufficientBalanceMessage/);
  assert.match(ui, /Transfer summary/);                                 // amount, fee and total shown before confirming
  assert.match(api, /validateTransferAmountNaira\(body\.amountNaira\)/);
  assert.match(api, /available_balance_kobo/);                          // server-side balance read
  assert.ok(api.indexOf("available_balance_kobo") < api.indexOf('rpc("send_money_by_uid"'), "server balance check runs before the RPC");
  assert.match(api, /error\.code === "SB402"/);
  assert.match(api, /SB405/); assert.match(api, /SB406/);
  const files = ["components/send-money.tsx", "app/api/wallet/transfer/route.ts", "lib/transfer-limits.ts",
    "supabase/migrations/202612100003_wallet_transfers_and_notifications.sql", "supabase/migrations/202612110001_transfer_limits_500_to_50000.sql",
    "supabase/migration-package/ALL_IN_ORDER.sql", "supabase/migration-package/README.md"];
  for (const f of files) {
    const t = read(f);
    assert.doesNotMatch(t, /500,000 sent|N500,000\)|₦500,000|maximum ₦500|:= 50000000|:= 10000;|MAX_NAIRA = 500000|MIN_NAIRA = 100;/, `${f} still mentions an old limit`);
  }
  for (const f of ["supabase/migrations/202612100003_wallet_transfers_and_notifications.sql", "supabase/migrations/202612110001_transfer_limits_500_to_50000.sql"]) {
    const t = read(f);
    assert.match(t, /c_min constant bigint := 50000;/); assert.match(t, /c_max constant bigint := 5000000;/);
    assert.match(t, /ERRCODE = 'SB405'/); assert.match(t, /ERRCODE = 'SB406'/);
    assert.match(t, /v_fee := \(p_amount_kobo \* 5\) \/ 100;/, "integer kobo fee, unchanged 5%");
    assert.match(t, /v_balance < v_total/);
  }
  // the separate review migration carries the SAME function as part 4 (no drift)
  const fn = (t) => t.slice(t.indexOf("CREATE OR REPLACE FUNCTION public.send_money_by_uid("), t.indexOf("REVOKE ALL ON FUNCTION public.send_money_by_uid"));
  assert.strictEqual(fn(read("supabase/migrations/202612110001_transfer_limits_500_to_50000.sql")).trim(), fn(read("supabase/migrations/202612100003_wallet_transfers_and_notifications.sql")).trim());
  // the review migration touches only that function (no table/data statements)
  const mig = read("supabase/migrations/202612110001_transfer_limits_500_to_50000.sql").replace(/--.*$/gm, "");
  assert.doesNotMatch(mig, /\b(create table|alter table|drop|delete from|truncate)\b/i);
  assert.doesNotMatch(mig.replace(/CREATE OR REPLACE FUNCTION[\s\S]*?\$\$;/, ""), /\b(insert|update)\b/i);
});

test("transfer API behaviour: limits and balance enforced server-side, no RPC on rejection", async () => {
  const Module = require("node:module");
  const compile = (p) => ts.transpileModule(read(p), { compilerOptions: { target: "ES2020", module: "CommonJS" } }).outputText;
  const limits = { exports: {} };
  new Function("module", "exports", "require", compile("lib/transfer-limits.ts"))(limits, limits.exports, require);
  const calls = { rpc: [], signIn: 0 };
  let balance = 0, rpcError = null;
  const db = {
    auth: { getUser: async () => ({ data: { user: { id: "u1", email: "a@b.c" } }, error: null }) },
    from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { available_balance_kobo: balance } }) }) }) }),
    rpc: async (name, args) => { calls.rpc.push({ name, args }); return rpcError ? { data: null, error: rpcError } : { data: { success: true, reference: "TRF-X", amountKobo: args.p_amount_kobo, feeKobo: args.p_amount_kobo * 5 / 100 }, error: null }; },
  };
  const mocks = {
    "next/server": { NextResponse: { json: (body, init) => ({ body, status: init?.status ?? 200 }) } },
    "@supabase/supabase-js": { createClient: () => ({ auth: { signInWithPassword: async () => { calls.signIn++; return { error: null }; } } }) },
    "@/utils/supabase/server-admin": { createSupabaseAdmin: () => db },
    "@/lib/transfer-limits": limits.exports,
  };
  const mod = { exports: {} };
  new Function("module", "exports", "require", compile("app/api/wallet/transfer/route.ts"))(mod, mod.exports, (n) => { if (n in mocks) return mocks[n]; throw new Error("unmocked " + n); });
  process.env.NEXT_PUBLIC_SUPABASE_URL = "http://x"; process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY = "k";
  const send = (amountNaira, key = "idem-key-0001") => mod.exports.POST({
    headers: { get: (h) => (h.toLowerCase() === "authorization" ? "Bearer tok" : null) },
    json: async () => ({ action: "send", uid: "SB-BBBB-CCCC", amountNaira, password: "pw", idempotencyKey: key }),
  });
  balance = 100_000_00;
  let r = await send(499);   assert.deepStrictEqual([r.status, r.body.error], [400, "Minimum transfer amount is ₦500."]);
  r = await send(50001);     assert.deepStrictEqual([r.status, r.body.error], [400, "Maximum transfer amount is ₦50,000."]);
  r = await send(500000);    assert.strictEqual(r.status, 400);
  assert.strictEqual(calls.rpc.length, 0, "out-of-range amounts never reach the database");
  assert.strictEqual(calls.signIn, 0, "and never reach the password check");
  for (const [naira, fee] of [[500, 2500], [5000, 25000], [50000, 250000]]) {
    r = await send(naira); assert.strictEqual(r.status, 200, `₦${naira} accepted`);
    assert.strictEqual(calls.rpc.at(-1).args.p_amount_kobo, naira * 100);
    assert.strictEqual(r.body.feeKobo, fee);
  }
  const before = calls.rpc.length;
  balance = 524_999;         // N5,249.99: one kobo short of N5,000 + N250
  r = await send(5000);
  assert.deepStrictEqual([r.status, r.body.error], [400, "Insufficient balance. You need ₦5,250 to complete this transfer, including the 5% fee."]);
  assert.strictEqual(calls.rpc.length, before, "balance check fails before any RPC");
  balance = 1_000_000_00; rpcError = { code: "SB402", message: "x" };   // concurrent spend: the DB lock rejects
  r = await send(5000);
  assert.deepStrictEqual([r.status, r.body.error], [400, "Insufficient balance. You need ₦5,250 to complete this transfer, including the 5% fee."]);
  rpcError = { code: "SB405", message: "x" }; r = await send(1000); assert.strictEqual(r.body.error, "Minimum transfer amount is ₦500.");
  rpcError = { code: "SB406", message: "x" }; r = await send(1000); assert.strictEqual(r.body.error, "Maximum transfer amount is ₦50,000.");
});
