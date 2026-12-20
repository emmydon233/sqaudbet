const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const read = (p) => fs.readFileSync(path.join(root, p), 'utf8');

test('Whot disconnect routes use the server-side presence state machine', () => {
  const heartbeat = read('app/api/whot/[matchId]/heartbeat/route.ts');
  const exit = read('app/api/whot/[matchId]/exit/route.ts');
  const action = read('app/api/whot/[matchId]/action/route.ts');
  assert.match(heartbeat, /rpc\("whot_presence"/);
  assert.match(exit, /rpc\("whot_presence"/);
  assert.match(action, /rpc\("whot_resolve_disconnect"/);
  assert.match(action, /status: 423/);
});

test('Whot disconnect migration preserves the five-minute deadline and mutual-refund priority', () => {
  const sql = read('supabase/migrations/202612140002_whot_disconnect_reconnect_settlement.sql');
  assert.match(sql, /interval '5 minutes'/);
  assert.match(sql, /both_disconnected_refund/);
  assert.match(sql, /disconnect_forfeit/);
  assert.match(sql, /whot_sweep_disconnects/);
  assert.match(sql, /settle_whot_match\(p_match_id, NULL, true/);
  assert.match(sql, /settle_whot_match\(p_match_id, v_winner, false/);
});

test('Whot exhaustion migration prevents recycling and resolves an empty deck automatically', () => {
  const sql = read('supabase/migrations/202612140003_whot_auto_resolve_empty_draw_pile.sql');
  assert.match(sql, /IF jsonb_array_length\(v_deck\) = 0 THEN\s+EXIT;/);
  assert.match(sql, /No cards remain in the market/);
  assert.match(sql, /CREATE TRIGGER whot_auto_finish_empty_deck/);
  assert.match(sql, /player1HighestCard/);
  assert.match(sql, /player2HighestCard/);
  assert.match(sql, /whot_settle_finished_game/);
});

test('Pool silent mutual-disconnect migration checks both absences before forfeit resolution', () => {
  const sql = read('supabase/migrations/202612140001_pool_refund_both_absent.sql');
  assert.match(sql, /CREATE OR REPLACE FUNCTION public\.pool_refund_if_both_absent/);
  assert.match(sql, /RETURN public\.pool_refund_both_disconnected\(p_match_id\)/);
  assert.match(sql, /v_refund := public\.pool_refund_if_both_absent\(p_match_id\)/);
  assert.match(sql, /greatest\(v_gone1, v_gone2\) > v_session\.disconnect_deadline/);
});
