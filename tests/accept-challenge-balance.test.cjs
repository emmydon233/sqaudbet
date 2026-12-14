const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const { spawnSync } = require("node:child_process");

const MIG = "supabase/migrations/202612090001_accept_challenge_insufficient_funds.sql";
const mig = fs.readFileSync(MIG, "utf8");
const dash = fs.readFileSync("app/dashboard/page.tsx", "utf8");

test("migration rejects short acceptor first, with the exact message and code", () => {
  const acceptor = mig.indexOf("WHERE user_id = v_challenge.recipient_id) < v_stake_kobo");
  const sender = mig.indexOf("WHERE user_id = v_challenge.sender_id) < v_stake_kobo");
  assert.ok(acceptor > 0 && sender > acceptor);
  assert.match(mig, /Cannot accept challenge due to insufficient funds\.'\s*USING ERRCODE = 'SB402'/);
});

test("both wallets are locked before any balance is read", () => {
  assert.ok(mig.indexOf("FOR UPDATE;", mig.indexOf("ORDER BY user_id")) < mig.indexOf("ERRCODE = 'SB402'"));
});

test("dashboard shows balance, a warning, and maps the server error", () => {
  assert.match(dash, /Your available balance:/);
  assert.match(dash, /availableKobo < Number\(challenge\.stake_amount\) \* 100/);
  assert.match(dash, /error\.code === "SB402"/);
  assert.match(dash, /Cannot accept challenge due to insufficient funds\./);
});

// Database tests: only run when a THROWAWAY Postgres is supplied, e.g.
//   SB_TEST_PG="-h /tmp -p 5544 -U postgres" node --test tests/accept-challenge-balance.test.cjs
const pg = process.env.SB_TEST_PG;
const psql = (db, args, input) =>
  spawnSync("psql", [...pg.split(" "), "-d", db, "-q", "-X", "-t", "-A", ...args], { input, encoding: "utf8" });

test("DB: reject leaves no match/ledger/deduction; success books stake once", { skip: !pg && "SB_TEST_PG not set" }, () => {
  const db = "sbtest_unit";
  psql("postgres", ["-c", `drop database if exists ${db}`]);
  psql("postgres", ["-c", `create database ${db}`]);
  for (const f of ["tests/sql/accept-challenge-stubs.sql", MIG]) {
    const r = psql(db, ["-v", "ON_ERROR_STOP=1", "-f", f]);
    assert.strictEqual(r.status, 0, r.stderr);
  }
  const A = "00000000-0000-0000-0000-00000000000a", B = "00000000-0000-0000-0000-00000000000b";
  const C = "10000000-0000-0000-0000-000000000001";
  psql(db, [], `insert into wallets(user_id,available_balance_kobo) values ('${A}',500000),('${B}',99999);
    insert into challenges(id,sender_id,recipient_id,game,stake_amount) values ('${C}','${A}','${B}','Whot',1000);`);
  const accept = () => psql(db, [], `set test.uid='${B}'; select accept_challenge_and_reserve_stakes('${C}');`);
  const count = (t) => Number(psql(db, ["-c", `select count(*) from ${t}`]).stdout.trim());

  let r = accept();
  assert.match(r.stderr, /Cannot accept challenge due to insufficient funds\./);
  assert.strictEqual(count("matches") + count("wallet_ledger") + count("platform_earnings"), 0);
  assert.strictEqual(psql(db, ["-c", `select available_balance_kobo from wallets where user_id='${B}'`]).stdout.trim(), "99999");

  psql(db, [], `update wallets set available_balance_kobo=100000 where user_id='${B}'`);
  r = accept();
  assert.doesNotMatch(r.stderr, /ERROR/);
  assert.strictEqual(count("matches"), 1);
  assert.strictEqual(count("wallet_ledger"), 4);
  assert.match(accept().stderr, /no longer pending/);
  assert.strictEqual(count("matches"), 1);
  assert.strictEqual(psql(db, ["-c", `select available_balance_kobo||'/'||reserved_balance_kobo from wallets where user_id='${B}'`]).stdout.trim(), "0/95000");
  psql("postgres", ["-c", `drop database ${db}`]);
});
