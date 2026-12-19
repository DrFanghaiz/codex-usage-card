import { compactLocalTokens, decimalText, validLocalModels } from "./config.js";

const formatUsd = new Intl.NumberFormat(navigator.language,{style:"currency",currency:"USD",currencyDisplay:"narrowSymbol"}).format;
export const localPercent = value => value>0 && value<.01 ? "<0.01" : decimalText(value);

export const moneyText = value => value > 0 && value < .01 ? "<$0.01" : formatUsd(value);

export function weeklyBasisText(words, estimate) {
  const {basis, suspect} = estimate;
  if (basis === "unverified") return words("缺少周期基准", "Cycle reference unavailable");
  if (basis === "blocked") return words("基准偏差大 · 暂停估算", "Reference mismatch · Estimate paused");
  if (basis === "missing") return words("暂无可用基准", "Reference unavailable");
  const label = basis === "rolling" ? words("滑动校准", "Rolling calibration") :
    basis === "account" ? words("账号校准", "Account calibrated") :
    basis === "mixed" ? words("校准 + 初始参考", "Calibrated + initial") :
    basis === "cycle" ? words("初始参考", "Initial reference") : "";
  if (estimate.blocked) return label + words(" · 部分模型暂停", " · Some models paused");
  return suspect ? label + words(" · 第三方基准偏差大", " · Third-party mismatch") : label;
}

function creditAmount(words, {value, unpriced}, partial) {
  if (!value && unpriced) return words("未计价", "Not priced");
  const amount = value > 0 && value < .01 ? "<0.01" : `≈ ${decimalText(value)}`;
  return amount + (partial || unpriced ? words("（部分）", " (partial)") : "");
}

export function creditEstimateText(ui, models, partial, interval) {
  return creditAmount(ui.config.words, ui.pricing.creditEquivalent(models, interval), partial);
}

export function billingEstimate(ui, billing, total, interval) {
  const {words} = ui.config;
  const {quotaExemptModel, localQuotaEstimate, localEstimateText, creditEquivalent} = ui.pricing;
  const phases = [billing?.included, billing?.credits, billing?.unknown];
  const tokens = rows => rows.reduce((sum, row) => sum + row.totalTokens, 0);
  if (!phases.every(validLocalModels) || phases.reduce((sum, rows) => sum + tokens(rows), 0) !== total)
    return {status:words("计费数据不足", "Billing unavailable")};
  const [included, credits, unknown] = phases.map(rows => rows.filter(row => row.model !== quotaExemptModel && row.totalTokens > 0));
  let plan = "";
  if (included.length) {
    const estimate = localQuotaEstimate(included);
    const partial = estimate.range && estimate.partial ? words("（部分）", " (partial)") : "";
    plan = estimate.range ? localEstimateText(estimate) + partial : compactLocalTokens(tokens(included)).text + " tokens";
  }
  const charge = creditEquivalent(credits, interval);
  const uncertain = creditEquivalent(unknown, interval);
  const covered = charge.value + creditEquivalent(included, interval).value;
  const coverage = uncertain.value ? localPercent(100 * covered / (covered + uncertain.value)) + "%" : "";
  // The two scenarios differ only by assignment of recorded, priceable usage.
  const range = uncertain.value && !charge.unpriced && !uncertain.unpriced
    ? `≈ ${localPercent(charge.value)}–${localPercent(charge.value + uncertain.value)}` : "";
  const paid = credits.length ? range || creditAmount(words, charge, unknown.length > 0) : "";
  const pending = unknown.length ? compactLocalTokens(tokens(unknown)).text + " tokens" : "";
  return {plan, paid, pending, range, coverage, status:plan || paid || pending ? "" : words("免计费", "Exempt")};
}

export function createPricing() {
  let localMaps = [new Map(), new Map()];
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
  // Purchased Credits and included usage have different Ultrafast multipliers.
  const modernSpeedModels = new Set(["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"]);
  const promoModels = new Set(["gpt-6.2-astra", "gpt-6.2-sol"]);
  const ultrafastCreditPromoEndMs = Date.parse("2027-03-01T00:00:00-08:00");
  const speedMultiplier = (model, tier, purchased = false) => {
    if (tier === "default" || model === quotaExemptModel) return 1;
    if (tier === "fast" || tier === "priority") return modernSpeedModels.has(model) ? 2 : 2.5;
    if (tier === "ultrafast") {
      if (promoModels.has(model)) return 6;
      if (model === "gpt-6-astra" || model === "gpt-6.1-sol") return purchased ? 6 : 8;
    }
    return null;
  };
  const rowTierSlices = row => row?.tiers
    ? Object.entries(row.tiers).map(([tier, slice]) => ({...slice, tier}))
    : [{...row, tier: "default"}];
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
  // A tier can lack a speed multiplier even when another tier of the same model is priced.
  // Token-only references need the multiplier, but do not require an API rate.
  const apiPricing = (models, applySpeed = true) => {
    let low = 0, high = 0, weightedTokens = 0, unsupported = 0, unpriced = 0;
    let priced = false, missingWrites = false;
    for (const row of models) {
      const rates = localApiPrices.get(row.model);
      for (const slice of rowTierSlices(row)) {
        if (!slice.totalTokens && row.totalTokens) continue;
        const mult = applySpeed ? speedMultiplier(row.model, slice.tier) : 1;
        if (mult === null) unsupported += slice.totalTokens;
        else weightedTokens += mult * slice.totalTokens;
        if (!rates || mult === null) {
          unpriced += slice.totalTokens;
          continue;
        }
        priced = true;
        missingWrites ||= row.cacheWriteKnown === false || slice.cacheWriteKnown === false;
        const write = slice.cacheWriteInputTokens || 0;
        const ordinary = slice.inputTokens - slice.cachedInputTokens - write;
        const common = ordinary * rates[0] + slice.cachedInputTokens * rates[1] + slice.outputTokens * rates[2];
        low += mult * (common + write * rates[3]) / 1e6;
        high += mult * (common + write * rates[4]) / 1e6;
      }
    }
    return {cost:priced ? [low, high] : null, weightedTokens, unsupported, unpriced, missingWrites,
      partial:missingWrites || unpriced > 0};
  };
  const apiEquivalent = row => apiPricing([row]).cost;
  const apiEquivalentStandard = row => apiPricing([row], false).cost;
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
  const creditSlice = (row, slice, interval) => {
    const rates = localCreditRates.get(row.model);
    const mult = speedMultiplier(row.model, slice.tier, true);
    if (!rates || mult === null) return null;
    const cost = counts => ((counts.inputTokens - counts.cachedInputTokens) * rates[0] +
      counts.cachedInputTokens * rates[1] + counts.outputTokens * rates[2]) / 1e6;
    let total = mult * cost(slice);
    if (slice.tier === "ultrafast" && promoModels.has(row.model)) {
      const promo = row.promoUltrafast;
      if (promo != null) {
        if (!["inputTokens","cachedInputTokens","outputTokens"].every(k =>
          Number.isSafeInteger(promo[k]) && promo[k] >= 0 && promo[k] <= slice[k]) ||
          promo.cachedInputTokens > promo.inputTokens ||
          promo.inputTokens - promo.cachedInputTokens > slice.inputTokens - slice.cachedInputTokens) return null;
        total -= (mult - 3) * cost(promo);
      } else if (Date.parse(interval?.end) < ultrafastCreditPromoEndMs) total -= (mult - 3) * cost(slice);
      else if (!(Date.parse(interval?.start) >= ultrafastCreditPromoEndMs)) return null;
    }
    return total;
  };
  const creditEquivalent = (models, interval) => {
    let value = 0, unpriced = 0;
    for (const row of models) for (const slice of rowTierSlices(row)) {
      const amount = creditSlice(row, slice, interval);
      if (amount === null) unpriced += slice.totalTokens;
      else value += amount;
    }
    return {value, unpriced};
  };
  const localQuotaEstimate = (models, [baselines, apiBaselines, policy] = localMaps) => {
    const exempt = models.filter(row => row.model === quotaExemptModel);
    // Calibration belongs to one model. Never use it to extrapolate another model's allowance.
    const proxyAnchor = name => !policy?.calibrated.has(name) && apiBaselines.get(name);
    const anchors = ['gpt-6-astra', 'gpt-6.1-sol'].map(proxyAnchor);
    const fallback = anchors.every(value => Number.isFinite(value) && value > 0) ? [Math.max(...anchors), Math.min(...anchors)] : null;
    const accelerated = speedTierSummary(models);
    let counted = exempt.length, directCount = 0, excluded = 0, proxy = false, partial = false;
    let tokenTotal = 0, api = [0, 0], range = [0, 0];
    let hasToken = false, hasApi = false;
    let calibrated = 0, rolling = 0, suspect = false, blocked = false;
    for (const row of models) {
      if (row.model === quotaExemptModel) continue;
      const matched = policy?.calibrated.has(row.model);
      if (policy?.suspect.has(row.model)) {
        if (policy.rolling?.get(row.model)?.weights.modeldial !== 0) suspect = true;
        if (!matched) {
          blocked = true;
          excluded += row.totalTokens;
          continue;
        }
      }
      const {cost, weightedTokens, unsupported, missingWrites} = apiPricing([row]);
      if (unsupported && !weightedTokens) { excluded += row.totalTokens; continue; }
      const hasDirect = baselines.has(row.model) || apiBaselines.has(row.model);
      let tokenPct = null, apiPct = null;
      if (hasDirect) {
        if (baselines.has(row.model)) tokenPct = weightedTokens / baselines.get(row.model) * 100;
        if (cost && apiBaselines.has(row.model)) apiPct = cost.map(value => value / apiBaselines.get(row.model) * 100);
      } else {
        const rules = localProxyRules.get(row.model);
        let basis = rules ? null : fallback;
        for (const {anchor, tokenScale, apiScale} of rules || []) {
          if (tokenScale && baselines.has(anchor)) tokenPct = weightedTokens / (baselines.get(anchor) * tokenScale) * 100;
          const ref = proxyAnchor(anchor);
          if (ref) {
            const [low, high] = Array.isArray(apiScale) ? apiScale : [apiScale, apiScale];
            basis = [ref * high, ref * low];
          }
          if (tokenPct !== null || basis) break;
        }
        apiPct = cost && basis ? [cost[0] / basis[0] * 100, cost[1] / basis[1] * 100] : null;
      }
      if (!apiPct && tokenPct === null) { excluded += row.totalTokens; continue; }
      if (hasDirect) {
        directCount++;
        if (matched) calibrated++;
        if (policy?.rolling?.has(row.model)) rolling++;
      } else proxy = true;
      // Missing write counts affect API estimates, not token ratios.
      excluded += unsupported;
      if (unsupported || apiPct && missingWrites) partial = true;
      const primary = apiPct || [tokenPct, tokenPct];
      range[0] += primary[0];
      range[1] += primary[1];
      // Only display method totals when that method covers every estimated row.
      tokenTotal = tokenPct !== null && tokenTotal !== null ? tokenTotal + tokenPct : null;
      api = apiPct && api ? [api[0] + apiPct[0], api[1] + apiPct[1]] : null;
      if (tokenPct !== null) hasToken = true;
      if (apiPct) hasApi = true;
      counted++;
    }
    const exemptOnly = exempt.length > 0 && exempt.length === models.length;
    const estimated = directCount > 0 || proxy;
    const basis = !policy || exemptOnly ? "" : policy.basis === "unverified" ? "unverified" :
      !estimated && models.length ? (blocked ? "blocked" : "missing") :
      !calibrated ? "cycle" : calibrated !== counted - exempt.length ? "mixed" :
      rolling === calibrated ? "rolling" : "account";
    return {
      basis, suspect, blocked,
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
    if (reference.basis == null) return maps;
    const validNames = names => Array.isArray(names) && names.every(name => typeof name === "string" && /^gpt-[a-z0-9.-]{1,60}$/.test(name));
    const {basis, suspect = [], calibrated = []} = reference;
    if (!["account", "cycle", "unverified"].includes(basis) || !validNames(suspect) || !validNames(calibrated)) return null;
    if (basis === "unverified") return [new Map(), new Map(), {basis, suspect:new Set(), calibrated:new Set()}];
    if (calibrated.some(name => basis !== "account" || !maps[1].has(name))) return null;
    // Do not pair calibrated USD values with public token estimates.
    for (const name of [...suspect, ...calibrated]) maps[0].delete(name);
    for (const name of suspect) if (!calibrated.includes(name)) maps[1].delete(name);
    const rolling = new Map();
    for (const name of calibrated) {
      const entry = reference.rollingEvidence?.[name];
      if (!entry?.weights || entry.weekly !== maps[1].get(name)) continue;
      const {recent, history, modeldial} = entry.weights;
      if ([recent, history, modeldial].every(v => Number.isFinite(v) && v >= 0 && v <= 1) &&
          Math.abs(recent + history + modeldial - 1) < 1e-6) rolling.set(name, entry);
    }
    return [...maps, {basis, suspect:new Set(suspect), calibrated:new Set(calibrated), rolling}];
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
    apiPricing, apiEquivalent, apiEquivalentStandard, quotaExemptModel, localCreditRates, creditEquivalent,
    localQuotaEstimate, localEstimateText, referenceMaps, usageReferenceBaselines, turnPlan,
    get localUsageBaselines() { return localMaps[0]; },
    get localApiBaselines() { return localMaps[1]; },
    get localReferencePlan() { return localReferencePlan; },
    selectPlan(value) { localReferencePlan = value; },
    setBaselines(reference) {
      localMaps = reference || [new Map(), new Map()];
      return localMaps;
    },
  };
}
