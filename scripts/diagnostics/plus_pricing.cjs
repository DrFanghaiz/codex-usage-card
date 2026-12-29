// Use the packaged billing routine without mounting the panel. No raw event,
// account identifier or unrecognized model name goes into the summary.
const fs = require('node:fs');
const vm = require('node:vm');
const bundle = fs.readFileSync('native_patch.js', 'utf8');
const entry = bundle.slice(bundle.indexOf('var __codexQuotaEntry='), bundle.indexOf('return __codexQuotaEntry.installQuotaUI()'));
const { createPricing, billingEstimate } = vm.runInNewContext(
  entry.replace('return __toCommonJS(index_exports)', 'return {createPricing,billingEstimate}') + '__codexQuotaEntry',
  { navigator: {language: 'en-US'} }
);
const pricing = createPricing();
const ui = { pricing, config: {words: (_,en) => en} };
const {day,matched} = JSON.parse(fs.readFileSync('intervals.json','utf8'));
function summarize({start,end,account,billing,reference,local}) {
  const count = local.models.reduce((s,m) => s+m.totalTokens,0);
  const maps = pricing.referenceMaps(billing.planReference ?? reference);
  const {tokens,estimate} = billingEstimate(ui,billing,count,maps);
  if (!tokens) throw new Error('Unbalanced phase totals');
  return {start,end,officialPp:account.usedPercent,coverage:account.status,events:local.eventCount,tokens,
    excluded:estimate?.excluded ?? tokens.plan,estimatePct:estimate?.range ?? null,basis:estimate?.basis ?? null,
    models:local.models.map(row=>({
      model:/^(?:gpt-[\d.]+-(?:astra|sol)|codex-auto-review)$/.test(row.model)?row.model:'other',
      input:row.inputTokens,cached:row.cachedInputTokens,output:row.outputTokens,
      tiers:Object.keys(row.tiers||{}).filter(t=>['fast','ultrafast','default','unknown'].includes(t)),
      apiUsd:pricing.apiPricing([row]).cost
    }))};
}
console.log(JSON.stringify({day:summarize(day),measuredIntervals:matched.map(summarize)}));
