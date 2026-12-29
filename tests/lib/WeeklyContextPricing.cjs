const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { runInNewContext } = require('node:vm');

// Take the packaged entry as-is, exporting the pricing functions instead of mounting the UI.
const [script, payload] = process.argv.slice(2);
const source = readFileSync(script, 'utf8');
const entry = source.slice(source.indexOf('var __codexQuotaEntry='), source.indexOf('return __codexQuotaEntry.installQuotaUI()'));
const { createPricing, billingEstimate, weeklyBasisText } = runInNewContext(
  entry.replace('return __toCommonJS(index_exports)', 'return {createPricing,billingEstimate,weeklyBasisText}') + '__codexQuotaEntry',
  { navigator: { language: 'en-US' } }
);
const pricing = createPricing();
const words = (zh, en) => en;
const ui = { pricing, config: { words } };
const cases = JSON.parse(readFileSync(payload, 'utf8'));
const rows = cases[0].billing.included;
const usd = 0.401;
assert.ok(Math.abs(pricing.apiPricing(rows).cost[0] - usd) < 1e-12);

// An unverified whole-window reference without a priced slice must still show no estimate.
const missing = pricing.referenceMaps({ selectedPlan: 'plus', basis: 'unverified', apiModels: { 'gpt-6.2-sol': 52.80 } });
const before = billingEstimate(ui, { included: rows, credits: [], unknown: [] }, 997000, missing).estimate;
assert.equal(before.range, null);
assert.equal(before.blocked, false);
assert.equal(before.excluded, 997000);
assert.equal(weeklyBasisText(words, before), 'Cycle reference unavailable');

for (const { name, billing, reference } of cases) {
  const maps = pricing.referenceMaps(billing.planReference ?? reference);
  const { plan, tokens, estimate } = billingEstimate(ui, billing, 997000, maps);
  assert.equal(tokens.plan, 997000, name);
  assert.equal(estimate.excluded, 0, name);
  assert.equal(estimate.partial, false, name);
  assert.equal(estimate.blocked, false, name);
  assert.equal(weeklyBasisText(words, estimate), name.includes('-sync/') ? 'Initial reference' : 'ModelDial', name);
  for (const value of estimate.range) assert.ok(Math.abs(value - usd / 52.80 * 100) < 1e-12, name);
  assert.equal(plan, '≈ 0.76%', name);
}
console.log(`PASS packaged pricing for ${cases.length} pages, fixed 997000 included tokens, initial 0.76%, separate from account delta`);
