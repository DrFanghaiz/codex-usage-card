import test from 'node:test';
import assert from 'node:assert/strict';
import { createUpdateHint } from '../sync-relay/src/update-hint.mjs';

test('an optional release preserves the independent minimum until withdrawal', async () => {
  let time = 0, floor = 'v3.4.0', calls = 0;
  const hint = createUpdateHint({ now: () => time, fetchMarker: async (url, init) => {
    calls++;
    assert.deepEqual(Object.keys(init), ['signal']);
    if (url.endsWith('/latest/download/codex-usage-card.required-update.txt')) return new Response(null, {status:404});
    assert.equal(url, 'https://github.com/DrFanghaiz/codex-usage-card/releases/download/required-policy/codex-usage-card.required-update.txt');
    return floor ? new Response(floor) : new Response(null, {status:404});
  }});
  assert.deepEqual(await Promise.all([hint(), hint()]), ['3.4.0','3.4.0']);
  assert.equal(calls, 2);
  floor = null;
  time += 60000;
  assert.equal(await hint(), null);
  assert.equal(calls, 4);
});
