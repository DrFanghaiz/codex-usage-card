export const localPercent = value => value>0 && value<.01 ? "<0.01" : new Intl.NumberFormat(navigator.language,{maximumFractionDigits:2}).format(value);

export const moneyText = value => value > 0 && value < .01 ? "<$0.01" : new Intl.NumberFormat(navigator.language,{style:"currency",currency:"USD",currencyDisplay:"narrowSymbol"}).format(value);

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
  const localApiPriceCheckedAt = "2026-12-12";
  const localApiPrices = new Map([
    ["gpt-6.3-astra", [8, .4, 40, 10, 20]],
    ["gpt-6.2-astra", [8, .4, 40, 10, 20]], ["gpt-6.2-sol", [2, .1, 10, 2.5, 5]],
    ["gpt-6-astra", [10, 1, 50, 12.5, 25]], ["gpt-6.1-sol", [2, .1, 10, 2.5, 5]],
    ["gpt-6.1-terra", [1, .05, 5, 1.25, 2.5]], ["gpt-6-luna", [.1, .01, .5, .125, .25]],
    ["gpt-6-sol", [2, .2, 10, 2.5, 5]], ["gpt-5.6-sol", [5, .5, 30, 6.25, 12.5]],
    ["gpt-5.6-terra", [2, .2, 12, 2.5, 5]], ["gpt-5.6-luna", [.2, .02, 1.2, .25, .5]],
  ]);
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
  const apiEquivalent = row => {
    const rates = localApiPrices.get(row.model);
    if (!rates) return null;
    const write = row.cacheWriteInputTokens || 0;
    const ordinary = row.inputTokens - row.cachedInputTokens - write;
    const common = ordinary * rates[0] + row.cachedInputTokens * rates[1] + row.outputTokens * rates[2];
    return [(common + write * rates[3]) / 1e6, (common + write * rates[4]) / 1e6];
  };
  const quotaExemptModel = 'codex-auto-review';
  // Codex purchased-credit Standard rates per million tokens, checked 2026-12-12.
  const localCreditRates = new Map([
    ["gpt-6.3-astra", [200, 10, 1000]],
    ["gpt-6.2-astra", [200, 10, 1000]], ["gpt-6-astra", [250, 25, 1250]],
    ["gpt-6.2-sol", [50, 2.5, 250]], ["gpt-6.1-sol", [50, 2.5, 250]],
    ["gpt-6.1-terra", [25, 1.25, 125]], ["gpt-6-sol", [50, 5, 250]], ["gpt-6-luna", [2.5, .25, 12.5]],
    ["gpt-5.6-sol", [125, 12.5, 750]], ["gpt-5.6-terra", [50, 5, 300]], ["gpt-5.6-luna", [5, .5, 30]],
    [quotaExemptModel, [0, 0, 0]],
  ]);
  const localQuotaEstimate = (models, baselines = localUsageBaselines, apiBaselines = localApiBaselines) => {
    const exempt=models.filter(row=>row.model===quotaExemptModel);
    const covered=models.filter(row=>row.model!==quotaExemptModel && baselines.has(row.model));
    const token=covered.length ? covered.reduce((sum,row)=>sum+row.totalTokens/baselines.get(row.model)*100,0) : null;
    const priced=covered.map(row=>({row,cost:apiEquivalent(row)}));
    const directApi=covered.length && priced.every(({row,cost})=>cost && apiBaselines.has(row.model))
      ? priced.reduce((sum,{row,cost})=>[sum[0]+cost[0]/apiBaselines.get(row.model)*100,sum[1]+cost[1]/apiBaselines.get(row.model)*100],[0,0]) : null;
    const anchors=['gpt-6-astra','gpt-6.1-sol'].map(name=>apiBaselines.get(name));
    const fallback=anchors.every(value=>Number.isFinite(value) && value>0) ? [Math.max(...anchors),Math.min(...anchors)] : null;
    let counted=covered.length+exempt.length, excluded=0, proxy=false, partial=false;
    let tokenTotal=covered.length ? token : 0, api=covered.length ? directApi : [0,0];
    const range=token===null ? [0,0] : directApi ? [Math.min(token,directApi[0]),Math.max(token,directApi[1])] : [token,token];
    for(const row of models) {
      if(row.model===quotaExemptModel || baselines.has(row.model)) continue;
      const cost=apiEquivalent(row), rules=localProxyRules.get(row.model);
      let tokenPct=null, basis=rules ? null : fallback;
      for(const {anchor,tokenScale,apiScale} of rules || []) {
        if(tokenScale && baselines.has(anchor)) tokenPct=row.totalTokens/(baselines.get(anchor)*tokenScale)*100;
        const ref=apiBaselines.get(anchor);
        if(ref) {
          const [low,high]=Array.isArray(apiScale) ? apiScale : [apiScale,apiScale];
          basis=[ref*high,ref*low];
        }
        if(tokenPct!==null || basis) break;
      }
      if(!cost || (!basis && tokenPct===null)) { excluded+=row.totalTokens; continue; }
      const usd=basis && [cost[0]/basis[0]*100,cost[1]/basis[1]*100];
      range[0]+=Math.min(tokenPct ?? Infinity,usd?.[0] ?? Infinity);
      range[1]+=Math.max(tokenPct ?? 0,usd?.[1] ?? 0);
      // Only display method totals when that method covers every estimated row.
      tokenTotal=tokenPct!==null && tokenTotal!==null ? tokenTotal+tokenPct : null;
      api=usd && api ? [api[0]+usd[0],api[1]+usd[1]] : null;
      counted++;
      proxy=true;
      partial ||= row.cacheWriteKnown===false;
    }
    const exemptOnly=exempt.length>0 && exempt.length===models.length;
    const estimated=covered.length || proxy;
    return {token:estimated ? tokenTotal : null,api:estimated ? api : null,range:estimated || exemptOnly ? range : null,
      partial:partial || counted<models.length,proxy,covered:counted,excluded,exempt:exempt.length>0,exemptOnly};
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
    localApiPriceCheckedAt, localApiPrices, apiEquivalent, quotaExemptModel, localCreditRates,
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
