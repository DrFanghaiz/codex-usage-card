import { decimalText } from "./config.js";

const formatUsd = new Intl.NumberFormat(navigator.language,{style:"currency",currency:"USD",currencyDisplay:"narrowSymbol"}).format;
export const localPercent = value => value>0 && value<.01 ? "<0.01" : decimalText(value);

export const moneyText = value => value > 0 && value < .01 ? "<$0.01" : formatUsd(value);

export function createPricing() {
  // Only the helper's matched public references can produce a weekly estimate.
  let localUsageBaselines = new Map(), localApiBaselines = new Map();
  const proReferencePlans = ["pro100", "pro200", "pro500"];
  const savedReferencePlan = () => {
    const plan = globalThis.__codexQuotaReferencePlan;
    return plan === "pro200-current" ? "pro200" : proReferencePlans.includes(plan) ? plan : "";
  };
  let localReferencePlan=savedReferencePlan(), localReferenceScope=globalThis.__codexQuotaSessionScope;
  // OpenAI Standard short-context USD per million tokens.
  const localApiPriceCheckedAt = "2026-12-13";
  const localApiPrices = new Map([
    ["gpt-6.3-astra", [8, .4, 40, 10, 20]],
    ["gpt-6.2-astra", [8, .4, 40, 10, 20]], ["gpt-6.2-sol", [2, .1, 10, 2.5, 5]],
    ["gpt-6-astra", [10, 1, 50, 12.5, 25]], ["gpt-6.1-sol", [2, .1, 10, 2.5, 5]],
    ["gpt-6.1-terra", [1, .05, 5, 1.25, 2.5]], ["gpt-6-luna", [.1, .01, .5, .125, .25]],
    ["gpt-6-sol", [2, .2, 10, 2.5, 5]], ["gpt-5.6-sol", [5, .5, 30, 6.25, 12.5]],
    ["gpt-5.6-terra", [2, .2, 12, 2.5, 5]], ["gpt-5.6-luna", [.2, .02, 1.2, .25, .5]],
  ]);
  // Official Codex speed-tier multipliers (checked 2026-12-13):
  // - Fast (priority): 2x on GPT-6.2/6.3, 2.5x on older models.
  // - Ultrafast: 6x weekly quota (8x older); GPT-6.3 Astra does not support Ultrafast (degrades to Fast 2x).
  // - Purchased-credit overages for GPT-6.2 Astra/Sol Ultrafast are billed at promotional 3x through 2027-02-28 UTC.
  const modernSpeedModels = new Set(["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"]);
  const noUltrafastModels = new Set(["gpt-6.3-astra"]);
  const ultrafastCreditPromoEndMs = Date.parse("2027-03-01T00:00:00Z");
  const speedMultiplier = (model, tier, kind = "quota", nowMs = Date.now()) => {
    if (!tier || tier === "default" || model === quotaExemptModel) return 1;
    if (tier === "fast" || tier === "priority") return modernSpeedModels.has(model) ? 2 : 2.5;
    if (tier === "ultrafast") {
      if (noUltrafastModels.has(model)) return 2;
      if (kind === "credit" && (model === "gpt-6.2-astra" || model === "gpt-6.2-sol") && nowMs < ultrafastCreditPromoEndMs) return 3;
      return modernSpeedModels.has(model) ? 6 : 8;
    }
    return 1;
  };
  const rowTierSlices = row => row?.tiers
    ? Object.entries(row.tiers).map(([tier, slice]) => ({tier, ...slice}))
    : [{tier: "default", ...row}];
  const speedTierSummary = models => {
    let fastTokens = 0, ultrafastTokens = 0, totalTokens = 0;
    for (const row of models || []) {
      if (row.model === quotaExemptModel) continue;
      for (const slice of rowTierSlices(row)) {
        totalTokens += slice.totalTokens;
        if (slice.tier === "fast") fastTokens += slice.totalTokens;
        else if (slice.tier === "ultrafast") ultrafastTokens += slice.totalTokens;
      }
    }
    return {
      hasAccelerated: fastTokens > 0 || ultrafastTokens > 0,
      fastTokens,
      ultrafastTokens,
      totalTokens,
      fastShare: totalTokens ? fastTokens / totalTokens * 100 : 0,
      ultrafastShare: totalTokens ? ultrafastTokens / totalTokens * 100 : 0,
    };
  };
  // Project the official 5h allowance ratio (18/6 = 150/50) onto weekly
  // references at identical prices. Older Astra metering gives a wider USD bracket.
  const localProxyRules = new Map([
    ["gpt-6.3-astra", [{anchor:"gpt-6.2-astra",tokenScale:3,apiScale:3}, {anchor:"gpt-6-astra",apiScale:[2.14,2.88]}]],
    ["gpt-6.2-astra", [{anchor:"gpt-6-astra",apiScale:1}]],
    ["gpt-6.2-sol", [{anchor:"gpt-6.1-sol",apiScale:1}]],
    ["gpt-6.1-terra", [{anchor:"gpt-6.1-sol",apiScale:1}]],
    ["gpt-6-luna", [{anchor:"gpt-6-sol",apiScale:1}, {anchor:"gpt-6.1-sol",apiScale:1}]],
    ["gpt-5.6-terra", [{anchor:"gpt-5.6-sol",apiScale:1}]],
    ["gpt-5.6-luna", [{anchor:"gpt-5.6-sol",apiScale:1}]],
  ]);
  const computeApiEquivalent = (row, applySpeed) => {
    const rates = localApiPrices.get(row.model);
    if (!rates) return null;
    let low = 0, high = 0;
    for (const slice of rowTierSlices(row)) {
      const mult = applySpeed ? speedMultiplier(row.model, slice.tier, "quota") : 1;
      const write = slice.cacheWriteInputTokens || 0;
      const ordinary = slice.inputTokens - slice.cachedInputTokens - write;
      const common = ordinary * rates[0] + slice.cachedInputTokens * rates[1] + slice.outputTokens * rates[2];
      low += mult * (common + write * rates[3]) / 1e6;
      high += mult * (common + write * rates[4]) / 1e6;
    }
    return [low, high];
  };
  const apiEquivalent = row => computeApiEquivalent(row, true);
  const apiEquivalentStandard = row => computeApiEquivalent(row, false);
  const quotaExemptModel = 'codex-auto-review';
  // Codex purchased-credit Standard rates per million tokens, checked 2026-12-13.
  const localCreditRates = new Map([
    ["gpt-6.3-astra", [200, 10, 1000]],
    ["gpt-6.2-astra", [200, 10, 1000]], ["gpt-6-astra", [250, 25, 1250]],
    ["gpt-6.2-sol", [50, 2.5, 250]], ["gpt-6.1-sol", [50, 2.5, 250]],
    ["gpt-6.1-terra", [25, 1.25, 125]], ["gpt-6-sol", [50, 5, 250]], ["gpt-6-luna", [2.5, .25, 12.5]],
    ["gpt-5.6-sol", [125, 12.5, 750]], ["gpt-5.6-terra", [50, 5, 300]], ["gpt-5.6-luna", [5, .5, 30]],
    [quotaExemptModel, [0, 0, 0]],
  ]);
  const computeCreditEquivalent = (row, nowMs) => {
    const rates = localCreditRates.get(row.model);
    if (!rates) return null;
    let total = 0;
    for (const slice of rowTierSlices(row)) {
      const mult = speedMultiplier(row.model, slice.tier, "credit", nowMs);
      total += mult * ((slice.inputTokens - slice.cachedInputTokens) * rates[0] + slice.cachedInputTokens * rates[1] + slice.outputTokens * rates[2]) / 1e6;
    }
    return total;
  };
  const creditEquivalent = row => computeCreditEquivalent(row, Date.now());
  const localQuotaEstimate = (models, baselines = localUsageBaselines, apiBaselines = localApiBaselines) => {
    const exempt = models.filter(row => row.model === quotaExemptModel);
    const anchors = ['gpt-6-astra', 'gpt-6.1-sol'].map(name => apiBaselines.get(name));
    const fallback = anchors.every(value => Number.isFinite(value) && value > 0) ? [Math.max(...anchors), Math.min(...anchors)] : null;
    const accelerated = speedTierSummary(models);
    let counted = exempt.length, directCount = 0, excluded = 0, proxy = false, partial = false;
    let tokenTotal = 0, api = [0, 0], range = [0, 0];
    let hasToken = false, hasApi = false;
    for (const row of models) {
      if (row.model === quotaExemptModel) continue;
      const cost = apiEquivalent(row);
      const weightedTokens = rowTierSlices(row).reduce((sum, slice) =>
        sum + slice.totalTokens * speedMultiplier(row.model, slice.tier, "quota"), 0);
      const hasDirect = baselines.has(row.model) || apiBaselines.has(row.model);
      if (hasDirect) {
        const tokenPct = baselines.has(row.model) ? weightedTokens / baselines.get(row.model) * 100 : null;
        const apiPct = cost && apiBaselines.has(row.model)
          ? [cost[0] / apiBaselines.get(row.model) * 100, cost[1] / apiBaselines.get(row.model) * 100] : null;
        if (!apiPct && tokenPct === null) { excluded += row.totalTokens; continue; }
        // Primary estimate uses weighted API cost x speed tier; fall back to Token ratio only when API pricing/baseline is absent.
        const primary = apiPct || [tokenPct, tokenPct];
        range[0] += primary[0];
        range[1] += primary[1];
        tokenTotal = tokenPct !== null && tokenTotal !== null ? tokenTotal + tokenPct : null;
        api = apiPct && api ? [api[0] + apiPct[0], api[1] + apiPct[1]] : null;
        if (tokenPct !== null) hasToken = true;
        if (apiPct) hasApi = true;
        counted++;
        directCount++;
        continue;
      }
      const rules = localProxyRules.get(row.model);
      let tokenPct = null, basis = rules ? null : fallback;
      for (const {anchor, tokenScale, apiScale} of rules || []) {
        if (tokenScale && baselines.has(anchor)) tokenPct = weightedTokens / (baselines.get(anchor) * tokenScale) * 100;
        const ref = apiBaselines.get(anchor);
        if (ref) {
          const [low, high] = Array.isArray(apiScale) ? apiScale : [apiScale, apiScale];
          basis = [ref * high, ref * low];
        }
        if (tokenPct !== null || basis) break;
      }
      const apiPct = cost && basis ? [cost[0] / basis[0] * 100, cost[1] / basis[1] * 100] : null;
      if (!apiPct && tokenPct === null) { excluded += row.totalTokens; continue; }
      const primary = apiPct || [tokenPct, tokenPct];
      range[0] += primary[0];
      range[1] += primary[1];
      // Only display method totals when that method covers every estimated row.
      tokenTotal = tokenPct !== null && tokenTotal !== null ? tokenTotal + tokenPct : null;
      api = apiPct && api ? [api[0] + apiPct[0], api[1] + apiPct[1]] : null;
      if (tokenPct !== null) hasToken = true;
      if (apiPct) hasApi = true;
      counted++;
      proxy = true;
      partial ||= row.cacheWriteKnown === false;
    }
    const exemptOnly = exempt.length > 0 && exempt.length === models.length;
    const estimated = directCount > 0 || proxy;
    return {
      token: estimated && hasToken ? tokenTotal : null,
      api: estimated && hasApi ? api : null,
      range: estimated || exemptOnly ? range : null,
      accelerated,
      partial: partial || counted < models.length,
      proxy,
      covered: counted,
      excluded,
      exempt: exempt.length > 0,
      exemptOnly,
    };
  };
  const localEstimateText = estimate => {
    if(!estimate.range)return "—";
    const [low,high]=estimate.range.map(localPercent);return `≈ ${low}${low===high ? "" : `–${high}`}%`;
  };
  const referenceMaps = reference => {
    if (![null,"plus",...proReferencePlans].includes(reference.selectedPlan) ||
        reference.selectedPlan==="pro200" && !["legacy20x","current"].includes(reference.referenceKind) ||
        reference.referenceCheckFailed!=null && typeof reference.referenceCheckFailed!=="boolean") return null;
    const maps=[];
    for(const [values,limit] of [[reference.models,1e14],[reference.apiModels,1e9]]) {
      if(values!=null && (typeof values!=="object" || Array.isArray(values))) return null;
      const entries=Object.entries(values ?? {});
      if(entries.length>16 || !entries.every(([model,value])=>/^gpt-[a-z0-9.-]{1,60}$/.test(model) && Number.isFinite(value) && value>0 && value<limit)) return null;
      maps.push(new Map(entries));
    }
    return maps;
  };
  const usageReferenceBaselines = (reference, selectedPlan) => {
    if (!["ok","stale","snapshot"].includes(reference?.status) ||
        reference.planName==="pro" && (!selectedPlan || reference.selectedPlan!==selectedPlan)) return null;
    return referenceMaps(reference);
  };

  const turnPlan = () => {
    if (localReferenceScope !== globalThis.__codexQuotaSessionScope) {
      localReferenceScope = globalThis.__codexQuotaSessionScope;
      localReferencePlan = savedReferencePlan();
    }
    return localReferencePlan;
  };

  return {
    localApiPriceCheckedAt, localApiPrices, speedMultiplier, rowTierSlices, speedTierSummary,
    apiEquivalent, apiEquivalentStandard, quotaExemptModel, localCreditRates, creditEquivalent,
    localQuotaEstimate, localEstimateText, referenceMaps, usageReferenceBaselines, turnPlan,
    get localUsageBaselines() { return localUsageBaselines; },
    get localApiBaselines() { return localApiBaselines; },
    get localReferencePlan() { return localReferencePlan; },
    selectPlan(value) { localReferencePlan = value; },
    setBaselines(reference) {
      [localUsageBaselines, localApiBaselines] = reference || [new Map(), new Map()];
      return [localUsageBaselines, localApiBaselines];
    },
  };
}
