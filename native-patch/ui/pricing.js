import { compactLocalTokens, decimalText, validLocalModels } from "./config.js";

const formatUsd = new Intl.NumberFormat(navigator.language,{style:"currency",currency:"USD",currencyDisplay:"narrowSymbol"}).format;
export const localPercent = value => value>0 && value<.01 ? "<0.01" : decimalText(value);

export const moneyText = value => value > 0 && value < .01 ? "<$0.01" : formatUsd(value);

function quoteIssue(words, code) {
  if (code === "cycle_pending") return words("当前周期待确认", "Cycle pending confirmation");
  if (code === "history_unavailable") return words("官方历史不可用", "Official history unavailable");
  if (code === "boundary") return words("跨界用量待确认", "Unconfirmed boundary");
  if (code === "quote_missing") return words("缺少适用报价", "No applicable quote");
}

export function unpricedHint(words, {excluded, boundary, reasons}) {
  if (!excluded) return "";
  const amount = compactLocalTokens(excluded).text;
  let note = words(`套餐内 ${amount} tokens 未计入估算`, `${amount} plan tokens excluded from estimate`);
  if (boundary && boundary < excluded) {
    const across = compactLocalTokens(boundary).text;
    note += words(`（含跨界用量 ${across}）`, ` (including ${across} across pricing boundaries)`);
  }
  return [note, ...reasons].join(" · ");
}

export function weeklyBasisText(words, estimate) {
  const {basis, suspect} = estimate;
  if (basis === "unverified") return estimate.reasons?.[0] || words("缺少周期基准", "Cycle reference unavailable");
  if (basis === "blocked") return words("基准偏差大 · 暂停估算", "Reference mismatch · Estimate paused");
  if (basis === "missing") return words("模型暂无可用基准", "Reference unavailable for this model");
  const label = basis === "rolling" && estimate.carried ? words("沿用上次校准", "Previous calibration") :
    estimate.carried ? words("含上次校准值", "Includes previous calibration") :
    basis === "rolling" ? words("滑动校准", "Rolling calibration") :
    basis === "modeldial" ? "ModelDial" :
    basis === "account" ? words("账号校准", "Account calibrated") :
    basis === "mixed" ? words("校准 + 初始参考", "Calibrated + initial") :
    basis === "cycle" ? words("初始参考", "Initial reference") : "";
  if (estimate.blocked) return label + words(" · 部分模型暂停", " · Some models paused");
  return suspect ? label + words(" · 第三方基准偏差大", " · Third-party mismatch") : label;
}

export function billingEstimate(ui, billing, total, planMaps, quotaByModel) {
  const {words} = ui.config;
  const {quotaExemptModel, localQuotaEstimate, localEstimateText} = ui.pricing;
  const phases = [billing?.included, billing?.credits, billing?.unknown];
  const tokens = rows => rows.reduce((sum, row) => sum + row.totalTokens, 0);
  const unavailable = {status:words("计费数据不足", "Billing unavailable"), breakdown:[]};
  if (!phases.every(validLocalModels) || phases.reduce((sum, rows) => sum + tokens(rows), 0) !== total)
    return unavailable;
  const [included, credits, unknown] = phases.map(rows => rows.filter(row => row.model !== quotaExemptModel && row.totalTokens > 0));
  const planTokens = tokens(included);
  const creditsTokens = tokens(credits);
  const pendingTokens = tokens(unknown);
  const exemptTokens = phases.reduce((sum, rows) =>
    sum + rows.reduce((part, row) => part + (row.model === quotaExemptModel && row.totalTokens > 0 ? row.totalTokens : 0), 0), 0);
  let plan = "", estimate = null;
  if (included.length) {
    const reasons = new Set();
    const modelIssues = item => {
      if (item.blocked) reasons.add(words("模型基准偏差大", "Model reference mismatch"));
      if (item.missingModel) reasons.add(words("模型缺少周额度参考", "Model has no weekly reference"));
      if (item.missingSpeed) reasons.add(words("缺少速度档倍率", "Speed multiplier unavailable"));
    };
    if (billing.planSlices !== undefined || billing.unpricedTokens != null) {
      if (!Array.isArray(billing.planSlices)) return unavailable;
      // Identical totals can mask duplicated windows or a different mix of speeds and cached input.
      const windows = new Set(), remaining = new Map();
      const counts = r => [r.inputTokens - r.cachedInputTokens - (r.cacheWriteInputTokens || 0),
        r.cachedInputTokens, r.cacheWriteInputTokens || 0, r.outputTokens];
      for (const row of included) for (const tier of ui.pricing.rowTierSlices(row))
        remaining.set(tier.tier + ":" + row.model, counts(tier));
      let unsliced = planTokens;
      for (const slice of billing.planSlices) {
        if (!validLocalModels(slice?.models) || new Set(slice.models.map(row => row.model)).size !== slice.models.length)
          return unavailable;
        if (slice.window !== undefined) {
          if (!Number.isSafeInteger(slice.window) || slice.window < 0 || windows.has(slice.window)) return unavailable;
          windows.add(slice.window);
        }
        for (const row of slice.models) {
          if (row.model === quotaExemptModel || !row.totalTokens) continue;
          unsliced -= row.totalTokens;
          for (const tier of ui.pricing.rowTierSlices(row)) {
            const left = remaining.get(tier.tier + ":" + row.model);
            if (!left) return unavailable;
            const amounts = counts(tier);
            for (let i=0; i<amounts.length; i++) {
              if (amounts[i] > left[i]) return unavailable;
              left[i] -= amounts[i];
            }
          }
        }
      }
      const boundary = billing.boundaryTokens ?? 0;
      if ((billing.unpricedTokens != null && billing.unpricedTokens !== unsliced) ||
          !Number.isSafeInteger(boundary) || boundary < 0 || boundary > unsliced) return unavailable;
      // A missing-window reason does not apply to models inside a priced window.
      if (unsliced) reasons.add(quoteIssue(words, boundary === unsliced ? "boundary" : billing.estimateReason) ||
        quoteIssue(words, "quote_missing"));
      // Price each window at its pinned rate, even after switching tiers. Round only the final total.
      const range = [0, 0], bases = new Set();
      let assigned = 0, partial = false, suspect = false, blocked = false, proxy = false, carried = false;
      let api = [0, 0], token = 0;
      for (const slice of billing.planSlices) {
        const rows = slice.models.filter(row => row.model !== quotaExemptModel && row.totalTokens > 0);
        if (!rows.length) continue;
        const matched = slice.plan === undefined || slice.plan && slice.plan === slice.reference?.selectedPlan;
        const maps = matched && ui.pricing.usageReferenceBaselines(slice.reference, slice.plan ?? ui.pricing.turnPlan());
        if (!maps || maps[2]?.basis === "unverified") {
          reasons.add(quoteIssue(words, "quote_missing"));
          continue;
        }
        const day = localQuotaEstimate(rows, maps, quotaByModel);
        modelIssues(day);
        blocked ||= day.blocked;
        suspect ||= day.suspect;
        if (!day.range) continue;
        assigned += tokens(rows) - day.excluded;
        partial ||= day.partial;
        carried ||= day.carried;
        proxy ||= day.proxy;
        bases.add(day.basis);
        token = token !== null && day.token !== null ? token + day.token : null;
        api = api && day.api ? [api[0] + day.api[0], api[1] + day.api[1]] : null;
        range[0] += day.range[0];
        range[1] += day.range[1];
      }
      estimate = {
        range:assigned ? range : null, partial:partial || assigned < planTokens, blocked, suspect, api, token, proxy, carried,
        excluded:planTokens - assigned, boundary,
        accelerated:ui.pricing.speedTierSummary(included),
        basis:!assigned ? (blocked ? "blocked" : "unverified") : bases.size===1 ? [...bases][0] : "mixed",
      };
    } else {
      estimate = localQuotaEstimate(included, planMaps, quotaByModel);
      if (estimate.basis === "unverified")
        reasons.add(quoteIssue(words, billing.estimateReason) || weeklyBasisText(words, estimate));
      else modelIssues(estimate);
    }
    estimate.reasons = [...reasons];
    const partial = estimate.range && estimate.partial ? words("（部分）", " (partial)") : "";
    plan = estimate.range ? localEstimateText(estimate) + partial : compactLocalTokens(planTokens).text + " tokens";
  }
  const pending = pendingTokens ? compactLocalTokens(pendingTokens).text + " tokens" : "";
  const breakdown = [
    ["plan", words("套餐内", "Plan"), planTokens],
    ["credits", "Credits", creditsTokens],
    ["pending", words("待确认", "Pending"), pendingTokens],
    ["exempt", words("免计费", "Exempt"), exemptTokens],
  ].filter(([,, count]) => count > 0).map(([key, label, count]) => {
    const compact = compactLocalTokens(count).text;
    return {key, label, tokens:count, text:`${compact} tokens`};
  });
  return {
    plan, estimate, hasPaid:creditsTokens > 0, pending,
    tokens:{plan:planTokens, credits:creditsTokens, pending:pendingTokens, exempt:exemptTokens, total},
    breakdown,
    status:plan || creditsTokens || pendingTokens ? "" : words("免计费", "Exempt"),
  };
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
  const modernSpeedModels = new Set(["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"]);
  const promoModels = new Set(["gpt-6.2-astra", "gpt-6.2-sol"]);
  const speedMultiplier = (model, tier) => {
    if (tier === "default" || model === quotaExemptModel) return 1;
    if (tier === "fast" || tier === "priority") return modernSpeedModels.has(model) ? 2 : 2.5;
    if (tier === "ultrafast") {
      if (promoModels.has(model)) return 6;
      if (model === "gpt-6-astra" || model === "gpt-6.1-sol") return 8;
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
  const localQuotaEstimate = (models, [baselines, apiBaselines, policy] = localMaps, quotaByModel) => {
    const exempt = models.filter(row => row.model === quotaExemptModel);
    // Calibration belongs to one model. Never use it to extrapolate another model's allowance.
    const proxyAnchor = name => !policy?.calibrated.has(name) && apiBaselines.get(name);
    const anchors = ['gpt-6-astra', 'gpt-6.1-sol'].map(proxyAnchor);
    const fallback = anchors.every(value => Number.isFinite(value) && value > 0) ? [Math.max(...anchors), Math.min(...anchors)] : null;
    const accelerated = speedTierSummary(models);
    let counted = exempt.length, directCount = 0, excluded = 0, proxy = false, partial = false;
    let tokenTotal = 0, api = [0, 0], range = [0, 0];
    let hasToken = false, hasApi = false;
    let calibrated = 0, rolling = 0, suspect = false, blocked = false, carried = false;
    let missingModel = false, missingSpeed = false;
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
      if (unsupported) missingSpeed = true;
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
      if (!apiPct && tokenPct === null) { missingModel = true; excluded += row.totalTokens; continue; }
      if (hasDirect) {
        directCount++;
        if (matched) calibrated++;
        const fit = policy?.rolling?.get(row.model);
        if (fit) rolling++;
        carried ||= fit?.carried === true;
      } else proxy = true;
      // Missing write counts affect API estimates, not token ratios.
      excluded += unsupported;
      if (unsupported || apiPct && missingWrites) partial = true;
      const primary = apiPct || [tokenPct, tokenPct];
      range[0] += primary[0];
      range[1] += primary[1];
      // Only the member chart needs a scalar. Keep the full range for every readout.
      if (quotaByModel) {
        const weight = (primary[0] + primary[1]) / 2;
        if (weight > 0) quotaByModel.set(row.model, (quotaByModel.get(row.model) || 0) + weight);
      }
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
      !calibrated ? (policy.website ? "modeldial" : "cycle") : calibrated !== counted - exempt.length ? "mixed" :
      rolling === calibrated ? "rolling" : "account";
    return {
      basis, suspect, blocked, carried, missingModel, missingSpeed,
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
  const localEstimateText = (estimate, prefix = "≈ ") => {
    if (!estimate.range) return "—";
    const [low, high] = estimate.range.map(localPercent);
    return `${prefix}${low}${low === high ? "" : `–${high}`}%`;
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
    const website = basis === "cycle" && reference.estimateMode === "modeldial";
    return [...maps, {basis, suspect:new Set(suspect), calibrated:new Set(calibrated), rolling, website}];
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
    apiPricing, apiEquivalent, apiEquivalentStandard, quotaExemptModel,
    localQuotaEstimate, localEstimateText, referenceMaps, usageReferenceBaselines, turnPlan,
    get localUsageBaselines() { return localMaps[0]; },
    get localApiBaselines() { return localMaps[1]; },
    get localReferencePlan() { return localReferencePlan; },
    selectPlan(value) {
      localReferencePlan = proReferencePlans.includes(value) ? value : "";
      globalThis.__codexQuotaReferencePlan = localReferencePlan;
    },
    setBaselines(reference) {
      localMaps = reference || [new Map(), new Map()];
      return localMaps;
    },
  };
}
