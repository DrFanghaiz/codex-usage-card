import { moneyText, localPercent, weeklyBasisText } from "./pricing.js";
import { compactLocalTokens, validLocalModels } from "./config.js";

export function createTurns(ui) {
  const {localOnly, requestEpoch} = ui;
  const {isChinese, words, validLocalIssues} = ui.config;
  const {applyHostTheme, getHostTheme, popoverBounds, themeAttributes} = ui.layout;
  const {toolIcon} = ui.motion;
  const {apiPricing, localQuotaEstimate, localEstimateText, usageReferenceBaselines, turnPlan} = ui.pricing;
  const {openSettings} = ui.settings;

  // Native duration and previous-message summaries share the same turn key.
  const turnRows = new Map();
  let turnObserver, turnTextObserver, turnThemeObserver, turnScanTimer, turnRequestTimer, turnRefreshTimer;
  let turnTextTargets = [], observedTitle;
  let turnPending = null, turnGeneration = 0, turnSequence = 0, turnInstalled = false, turnScope;
  let conversationRead = null, conversationTitle, conversationTitleText;
  const toolbarSelector = '[data-app-shell-header-toolbar="true"]';
  const conversationTitleSelector = `${toolbarSelector} .text-conversation-title`;
  const turnKeySelector = '[data-content-search-turn-key]';
  const conversationTrigger = document.createElement("button");
  const conversationText = document.createElement("span");
  const conversationOutput = document.createElement("div");
  const maxConversationAnchors = 50;
  const conversationName = words("本对话累计用量", "Conversation usage total");
  const conversationLabel = words("累计用量", "Total usage");
  const turnDisclosure = 'button[data-turn-disclosure-button]';
  const turnSelector = `${turnKeySelector} :is(${turnDisclosure}, .text-size-chat.text-secondary > button)`;
  const turnDescription = localOnly ? words("本机记录，金额为 API 等值估算","Local records with estimated API equivalents") :
    words("按本机全部用量折算，含 Credits 和待确认用量。实际套餐用量见分账。","Full local equivalent includes Credits and unassigned usage. See the plan breakdown for usage by phase.");
  const turnButtons = (candidates = document.querySelectorAll(turnSelector)) => {
    const seen = new Set(), visible = [];
    for (const button of candidates) {
      const id = button.closest('[data-content-search-turn-key]')?.getAttribute('data-content-search-turn-key');
      if (seen.has(id) || !/^[a-zA-Z0-9-]{1,80}$/.test(id || '') || !/^(?:(?:用时|worked\s+for|worked)\s*\d|上\s*\d[\d,，]*\s*条消息(?:\s|$)|\d[\d,]*\s+previous\s+messages?(?:\s|$))/i.test(button.textContent.trim())) continue;
      const rect = button.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0 || rect.bottom < -300 || rect.top > innerHeight + 300) continue;
      seen.add(id);
      visible.push(button);
      if (visible.length === 50) break;
    }
    return visible;
  };
  const scheduleTurnScan = (delay = 200) => {
    if (!turnInstalled) return;
    clearTimeout(turnScanTimer);
    turnScanTimer = setTimeout(scanTurns, delay);
  };
  const setConversationSummary = (summary = '') => {
    conversationText.textContent=summary || conversationLabel;
    conversationTrigger.setAttribute("aria-label",summary ? `${conversationName} · ${summary}` : conversationName);
  };
  const positionConversation = () => {
    if (!conversationOutput.matches(":popover-open")) return;
    const {scale, edge, right, bottom} = popoverBounds(conversationOutput);
    const rect = conversationTrigger.getBoundingClientRect();
    // Select the roomier side independently of wrapping and scrollbar width.
    const above = rect.top + rect.bottom > innerHeight;
    const inset = Math.max(edge, (above ? innerHeight - rect.top : rect.bottom) / scale + 6);
    const room = Math.max(0, bottom - inset);
    conversationOutput.style.setProperty("--cq-edge", edge + "px");
    conversationOutput.toggleAttribute("data-cq-short", room < 160);
    conversationOutput.toggleAttribute("data-cq-above", above);
    conversationOutput.style.maxHeight = room + "px";
    if (!CSS.supports("top: anchor(bottom)")) {
      const left = Math.min(rect.left / scale, right - conversationOutput.getBoundingClientRect().width / scale);
      conversationOutput.style.left = Math.max(edge, left) + "px";
      conversationOutput.style.top = above ? "auto" : inset + "px";
      conversationOutput.style.bottom = above ? inset + "px" : "auto";
    }
    const tabIndex = conversationOutput.scrollHeight > conversationOutput.clientHeight ? 0 : -1;
    if (conversationOutput.tabIndex !== tabIndex) conversationOutput.tabIndex = tabIndex;
  };
  const resetConversationUsage = () => {
    conversationRead=null;
    if (conversationOutput.matches(':popover-open')) conversationOutput.hidePopover();
    conversationOutput.textContent="";
    setConversationSummary();
    conversationTrigger.setAttribute("aria-expanded","false");
  };
  const conversationHostAnchor = title => {
    const toolbar = title.closest(toolbarSelector);
    if (!toolbar) return title;
    let node = title;
    while (node && node.parentElement && node.parentElement !== toolbar) {
      const parent = node.parentElement;
      const parentStyle = getComputedStyle(parent);
      if (parentStyle.display.includes("flex") && !parentStyle.flexDirection.startsWith("column")) return node;
      const hostChildren = [...parent.children].filter(child => child !== conversationTrigger);
      if (hostChildren.length > 1) break;
      node = parent;
    }
    return node || title;
  };
  const mountConversationUsage = () => {
    const title=[...document.querySelectorAll(conversationTitleSelector)].find(node=>node.getClientRects().length);
    if(title!==conversationTitle || title?.textContent!==conversationTitleText) {
      resetConversationUsage();
      conversationTitle=title;
      conversationTitleText=title?.textContent;
    }
    if (!title) {
      conversationTrigger.remove();conversationOutput.remove();
    } else {
      const anchor = conversationHostAnchor(title);
      if (anchor.nextElementSibling!==conversationTrigger) {
        applyHostTheme(conversationTrigger, getHostTheme());
        anchor.after(conversationTrigger);
      }
      if (!conversationOutput.isConnected) {
        applyHostTheme(conversationOutput, getHostTheme());
        document.body.append(conversationOutput);
      }
      positionConversation();
    }
  };
  const resetTurnUsage = () => {
    turnGeneration++;
    turnRows.clear();
    turnPending = null;
    resetConversationUsage();
    clearTimeout(turnRequestTimer);
    clearTimeout(turnRefreshTimer);
    delete globalThis.__codexQuotaTurnUsageQuery;
    document.querySelectorAll('.cq-turn-usage').forEach(node => node.remove());
    scheduleTurnScan();
  };
  const turnStyleProperties = ['fontFamily','fontSize','fontWeight','fontStyle','lineHeight','letterSpacing','fontVariantNumeric','fontFeatureSettings','fontVariationSettings','color'];
  const turnLabel = (button, item, native) => {
    let label = button.nextElementSibling;
    const chooseReference = item?.chooseReference && !item?.display?.[ui.config.preferences.turnUnit];
    const labelTag = chooseReference ? 'button' : 'span';
    const existing = label?.classList.contains('cq-turn-usage');
    if (!existing || label.localName !== labelTag) {
      if (existing) label.remove();
      label = document.createElement(labelTag);
      label.className = 'cq-turn-usage';
      Object.assign(label.style,{display:'inline-flex',marginLeft:'8px',maxWidth:'100%'});
      if (chooseReference) {
        label.type = 'button';
        Object.assign(label.style,{padding:'0',border:'0',background:'transparent',textDecoration:'underline',cursor:'pointer'});
        label.onclick = () => {
          const popup = document.getElementById('codex-quota-popover');
          if (!popup) return;
          if (!popup.matches(':popover-open')) popup.showPopover();
          requestAnimationFrame(() => {
            const opener = popup.querySelector('#cq-local-usage .cq-settings-button');
            if (opener && popup.matches(':popover-open')) openSettings(opener, '.cq-local-reference-plan');
          });
        };
      }
      button.after(label);
    }
    if (label.style.verticalAlign !== native.verticalAlign) label.style.verticalAlign = native.verticalAlign;
    for (const property of turnStyleProperties) if (label.style[property] !== native[property]) label.style[property] = native[property];
    const text = item?.display?.[ui.config.preferences.turnUnit] || item?.text || words('估算中', 'Estimating');
    if (label.textContent !== text) label.textContent = text;
    const title = item?.title || turnDescription, accessible = turnDescription + words('，', ', ') + text;
    if (label.title !== title) label.title = title;
    if (label.getAttribute('aria-label') !== accessible) label.setAttribute('aria-label', accessible);
  };
  const renderTurns = () => {
    // The conversation total follows title changes even when per-turn badges are off.
    const candidates = ui.config.preferences.turnBadges ? [...document.querySelectorAll(turnSelector)] : [];
    if (observedTitle !== conversationTitle || candidates.length !== turnTextTargets.length ||
        candidates.some((button,index) => button !== turnTextTargets[index])) {
      turnTextObserver.disconnect();
      for (const button of candidates) turnTextObserver.observe(button,{characterData:true,subtree:true});
      if (conversationTitle) turnTextObserver.observe(conversationTitle,{childList:true,characterData:true,subtree:true});
      observedTitle = conversationTitle;
      turnTextTargets = candidates;
    }
    const buttons = turnButtons(candidates);
    const styles = buttons.map(button => {
      const walker = document.createTreeWalker(button, NodeFilter.SHOW_TEXT);
      let text = walker.nextNode();
      while (text && !text.data.trim()) text = walker.nextNode();
      const control = getComputedStyle(button);
      const native = text?.parentElement && text.parentElement !== button ? getComputedStyle(text.parentElement) : control;
      const styles = Object.fromEntries(turnStyleProperties.map(property=>[property,native[property]]));
      styles.fontFamily = native.getPropertyValue("--font-ui-family").trim() ||
        native.getPropertyValue("--default-font-family").trim() || styles.fontFamily;
      styles.verticalAlign = control.verticalAlign;
      return styles;
    });
    const live = new Set(buttons);
    document.querySelectorAll('.cq-turn-usage').forEach(label => {
      if (!live.has(label.previousElementSibling)) label.remove();
    });
    const ids = buttons.map((button,index) => {
      const id = button.closest('[data-content-search-turn-key]').getAttribute('data-content-search-turn-key');
      const row = turnRows.get(id);
      if (row) {
        turnRows.delete(id);
        turnRows.set(id, row);
      }
      turnLabel(button, row, styles[index]);
      return id;
    });
    while (turnRows.size > 100) turnRows.delete(turnRows.keys().next().value);
    return ids;
  };
  const turnUnavailable = () => ({text:words('估算暂不可用','Estimate unavailable'),title:turnDescription});
  const storeUnavailableTurn = id => {
    // A missing record may still be flushing. Retry once while the turn remains visible.
    const retryAt = turnRows.get(id)?.unavailable ? Infinity : Date.now() + 30000;
    turnRows.set(id,{...turnUnavailable(),unavailable:true,retryAt,referenceRetries:turnRows.get(id)?.referenceRetries});
  };
  const showConversationUnavailable = () => {
    setConversationSummary();
    conversationOutput.textContent=words("本对话用量暂不可用","Conversation usage unavailable");
  };
  const requestConversationUsage = () => {
    const transcripts=[...document.querySelectorAll('[data-thread-find-target]')].filter(node=>node.getClientRects().length);
    const nodes=transcripts.length===1 ? [...transcripts[0].querySelectorAll(turnKeySelector)].slice(-maxConversationAnchors) :
      transcripts.length===0 ? turnButtons().map(button=>button.closest(turnKeySelector)) : [];
    const anchors=new Map(nodes.filter(node=>/^[a-zA-Z0-9-]{1,80}$/.test(node.dataset.contentSearchTurnKey))
      .map(node=>[node.dataset.contentSearchTurnKey,node]));
    if (!anchors.size || !globalThis.__codexQuotaSessionScope) {
      conversationRead=null;
      showConversationUnavailable();
      return;
    }
    conversationRead={anchors,transcript:transcripts[0],queued:true};
    conversationOutput.textContent=words("正在读取…","Reading…");
    scheduleTurnScan(0);
  };
  const conversationCurrent = read => conversationTitle?.isConnected && conversationTitle.textContent===conversationTitleText &&
    (!read.transcript || read.transcript.getClientRects().length) &&
    [...read.anchors].every(([id,node])=>node.isConnected && node.dataset.contentSearchTurnKey===id);
  const showConversationUsage = (read,data,baselines) => {
    if (conversationRead!==read || !conversationOutput.matches(":popover-open") || !conversationCurrent(read)) return;
    if (!data || !validLocalModels(data.models) || !data.models.length || !Number.isSafeInteger(data.eventCount) || data.eventCount<1 ||
        typeof data.partial!=="boolean" || !validLocalIssues(data.issues)) {showConversationUnavailable();return;}
    const tokens=data.models.reduce((sum,row)=>sum+row.totalTokens,0);
    if (!Number.isSafeInteger(tokens)) {showConversationUnavailable();return;}
    const estimate=localQuotaEstimate(data.models,baselines);
    const {cost,partial:apiPartial}=apiPricing(data.models);
    const tokenText=(data.partial ? "≥ " : "")+compactLocalTokens(tokens,isChinese).text;
    const range=estimate.range ? localEstimateText(estimate) : "";
    const fields=[];
    if(range) fields.push([data.partial || estimate.partial ? words("部分周额度等值","Partial weekly equiv.") :
      estimate.proxy ? words("间接周额度等值","Proxy weekly equiv.") : words("全量周额度等值","Full weekly equiv."),range,"cq-conversation-estimate"]);
    fields.push(["Token",tokenText,""]);
    if(cost) {
      const equivalent=moneyText(cost[0])+(cost[1]>cost[0] ? `–${moneyText(cost[1])}` : "");
      const partialPrice=data.partial || apiPartial;
      const priceLabel=partialPrice ? words("部分 API 等值","Partial API equivalent") : words("API 等值","API equivalent");
      fields.push([priceLabel,`≈ ${equivalent}`,""]);
    }
    const readings=document.createElement("dl");
    for (const [label,value,className] of fields) {
      const row=document.createElement("div"), name=document.createElement("dt"), number=document.createElement("dd");
      row.className=className;
      if (className) row.title=turnDescription;
      name.textContent=label;
      // A range may wrap at the dash, never between a value and its sign or unit.
      for (const part of value.split(/(?<=–)/)) {
        const group=document.createElement("span");
        group.textContent=part;
        number.append(group);
      }
      row.append(name,number);
      readings.append(row);
    }
    conversationOutput.replaceChildren(readings);
    const basis = weeklyBasisText(words, estimate);
    if (basis) {
      const note=document.createElement("p");
      note.textContent=basis;
      conversationOutput.append(note);
    }
    if (data.partial || estimate.partial && !estimate.blocked) {
      const note=document.createElement("p");
      note.textContent=data.partial ? words("统计不完整","Incomplete usage data") : words("估算不完整","Partial estimate");
      conversationOutput.append(note);
    }
    setConversationSummary(range && !data.partial && !estimate.partial ? words("周等值 ","Weekly equiv. ")+range : `${tokenText} token`);
    positionConversation();
  };
  const scanTurns = () => {
    if (!turnInstalled || document.visibilityState === 'hidden') return;
    clearTimeout(turnScanTimer);
    const plan = turnPlan(), scope = globalThis.__codexQuotaSessionScope;
    if (turnScope !== scope) { resetTurnUsage(); turnScope = scope; }
    mountConversationUsage();
    const ids = renderTurns();
    if (conversationRead && !conversationCurrent(conversationRead)) {
      resetConversationUsage();
    }
    const now = Date.now();
    const next = Math.min(...ids.map(id=>turnRows.get(id)?.retryAt ?? Infinity).filter(at=>at>now));
    clearTimeout(turnRefreshTimer);
    if (Number.isFinite(next)) turnRefreshTimer = setTimeout(()=>scheduleTurnScan(0),next-now);
    if (!scope || turnPending) return;
    const conversation=conversationRead?.queued ? conversationRead : null;
    const needed = conversation ? [] : ids.filter(id => !turnRows.has(id) || turnRows.get(id).retryAt <= now);
    if (!conversation && !needed.length) return;
    if (conversation) conversation.queued=false;
    const requestId = `${requestEpoch}-turn-${++turnSequence}`;
    const generation = turnGeneration;
    turnPending = {requestId,scope,plan,generation,ids:needed,conversation};
    globalThis.__codexQuotaTurnUsageQuery = conversation ? {conversationTurnIds:[...conversation.anchors.keys()],referencePlan:plan}
      : {turnIds:needed,referencePlan:plan};
    console.info('__codexQuotaTurnUsageRequest__', requestId, JSON.stringify(globalThis.__codexQuotaTurnUsageQuery));
    clearTimeout(turnRequestTimer);
    turnRequestTimer = setTimeout(() => {
      if (turnPending?.requestId !== requestId) return;
      if (conversation) showConversationUsage(conversation,null);
      for (const id of needed) storeUnavailableTurn(id);
      turnPending = null;
      delete globalThis.__codexQuotaTurnUsageQuery;
      scanTurns();
    }, 60000);
  };
  globalThis.__codexQuotaUpdateTurnUsage = (payload, requestId) => {
    const pending = turnPending;
    if (!pending || pending.requestId !== requestId || pending.generation !== turnGeneration) return;
    if (pending.scope !== globalThis.__codexQuotaSessionScope || pending.plan !== turnPlan()) { resetTurnUsage(); return; }
    clearTimeout(turnRequestTimer);
    turnPending = null;
    delete globalThis.__codexQuotaTurnUsageQuery;
    const baselines = usageReferenceBaselines(payload?.reference, pending.plan) || [new Map(), new Map()];
    if (pending.conversation) {
      showConversationUsage(pending.conversation,payload?.conversation,baselines);
      scheduleTurnScan();
      return;
    }
    const rows = Array.isArray(payload?.turns) ? payload.turns : [];
    for (const id of pending.ids) {
      const matches = rows.filter(row => row?.turnId === id);
      const row = matches.length === 1 ? matches[0] : null;
      const retryAt = row?.status === 'running' ? Date.now() + 10000 : Infinity;
      if (!row || !['complete','running','unavailable'].includes(row.status) || !validLocalModels(row.models) ||
          !Number.isSafeInteger(row.eventCount) || row.eventCount < 0 || typeof row.partial !== 'boolean' || !validLocalIssues(row.issues) ||
          row.status === 'unavailable' || !row.eventCount) {
        if (row?.status === 'running') turnRows.set(id,{text:words('估算中','Estimating'),title:turnDescription,retryAt});
        else storeUnavailableTurn(id);
        continue;
      }
      const tokens = row.models.reduce((sum,model)=>sum+model.totalTokens,0);
      const {cost, partial:apiPartial} = apiPricing(row.models);
      const api = cost ? moneyText(cost[0])+(cost[1]>cost[0] ? " – "+moneyText(cost[1]) : "") : "";
      const tokenText = `${compactLocalTokens(tokens,isChinese).text} token`;
      const partialApi = row.partial || apiPartial;
      const running = row.status === 'running';
      const localSuffix = running ? words(" · 进行中"," · In progress") : partialApi ? words(" · 部分"," · Partial") : "";
      const display = {tokens:tokenText+(running ? localSuffix : row.partial ? words(" · 部分"," · Partial") : ""),
        api:api ? api+localSuffix : words("API 等值不可用","API equivalent unavailable")};
      const input = row.models.reduce((sum,model)=>sum+model.inputTokens,0);
      const cached = row.models.reduce((sum,model)=>sum+model.cachedInputTokens,0);
      const cache = input ? words(`缓存命中 ${localPercent(cached/input*100)}%`,`Cache hit ${localPercent(cached/input*100)}%`) : "";
      let title = [display.tokens,cache,api ? words(`${partialApi ? "部分 " : ""}API 等值 ≈ ${api}`,`${partialApi ? "Partial " : ""}API equivalent ≈ ${api}`) : display.api]
        .filter(Boolean).join(" · ") + "\n" + turnDescription;
      if (localOnly) {
        turnRows.set(id,{text:[tokenText,api].filter(Boolean).join(" · ")+localSuffix,display,title,retryAt});
        continue;
      }
      const turnBaselines = row.reference ? usageReferenceBaselines(row.reference, pending.plan) : baselines;
      const estimate = localQuotaEstimate(row.models, turnBaselines || [new Map(), new Map()]);
      const basis = weeklyBasisText(words, estimate);
      if (basis) title += " · " + basis;
      if (!estimate.range) {
        const reference = row.reference ?? payload?.reference;
        const chooseReference = globalThis.__codexQuotaOfficialPayload?.planName === 'pro' && !pending.plan;
        // Completed turns can arrive before the first background calibration.
        // Allow one startup retry and one after the five-minute background scan.
        const retries = turnRows.get(id)?.referenceRetries ?? 0;
        const retryReference = !running && !chooseReference && retries < 2 &&
          (reference?.basis === "unverified" || reference?.status === "unavailable");
        turnRows.set(id, {text:estimate.basis === "blocked" ? words("周基准异常","Weekly mismatch") :
          words('周等值缺少基准','Weekly equivalent needs reference'),display,title,chooseReference,
          referenceRetries:retryReference ? retries + 1 : retries,
          retryAt:retryReference ? Date.now() + (retries ? 300000 : 30000) : retryAt});
      } else {
        const partial = row.partial || estimate.partial;
        const state = running ? words('进行中','In progress') : '';
        const label = partial ? words('部分周等值','Partial weekly equiv.') :
          estimate.proxy ? words('间接周等值','Proxy weekly equiv.') : words('全量周等值','Full weekly equiv.');
        const text = `${label} ${localEstimateText(estimate)}${state ? ` · ${state}` : ''}`;
        const speedParts = [];
        if (estimate.accelerated?.ultrafastTokens) speedParts.push("Ultrafast");
        if (estimate.accelerated?.fastTokens) speedParts.push("Fast");
        const speedSuffix = speedParts.length ? words(` · 加速档 ${speedParts.join("/")}`, ` · Speed ${speedParts.join("/")}`) : "";
        turnRows.set(id, {text,display,retryAt,title:`${title}${speedSuffix}${estimate.proxy ? words(' · 按官方额度比例与 API 等值间接换算',' · Estimated from official allowance ratios and API equivalents') : ''}${estimate.exempt ? words(' · 自动审核不占周额度',' · Automatic review uses no weekly quota') : ''}${partial ? words(' · 部分记录或参考缺失',' · Incomplete records or reference') : ''}`});
      }
    }
    scanTurns();
  };
  const installTurnUsage = () => {
    if (turnInstalled) return;
    turnInstalled = true;
    conversationTrigger.id="cq-conversation-trigger";
    conversationTrigger.type="button";
    conversationTrigger.setAttribute("popovertarget","cq-conversation-total");
    conversationTrigger.title=conversationName;
    conversationTrigger.replaceChildren(toolIcon("usage",""),conversationText);
    conversationOutput.id="cq-conversation-total";
    conversationOutput.setAttribute("popover","auto");
    conversationOutput.setAttribute("role","status");
    resetConversationUsage();
    const popupResize = new ResizeObserver(positionConversation);
    conversationOutput.addEventListener("toggle",({newState})=>{
      if(!turnInstalled) return;
      const open=newState==="open";
      conversationTrigger.setAttribute("aria-expanded",String(open));
      if (open) {
        requestConversationUsage();
        positionConversation();
        popupResize.observe(conversationTrigger);
        popupResize.observe(conversationOutput);
      } else {
        popupResize.disconnect();
        if (conversationRead) conversationRead.queued=false;
      }
    });
    turnTextObserver = new MutationObserver(() => scheduleTurnScan());
    turnObserver = new MutationObserver(records => {
      for (const record of records) {
        if (record.type === 'attributes') { scheduleTurnScan(); break; }
        if (record.target.closest?.('.cq-turn-usage,#codex-quota-popover,#codex-quota-trigger,#cq-conversation-trigger,#cq-conversation-total')) continue;
        const target = record.target;
        if (target.closest?.(turnSelector) || target.matches?.('.text-size-chat.text-secondary') && [...record.addedNodes,...record.removedNodes].some(node => !node.classList?.contains('cq-turn-usage')) ||
            [...record.addedNodes,...record.removedNodes].some(node => node.nodeType === 1 && (node.matches('[data-content-search-turn-key]') || node.querySelector('[data-content-search-turn-key]') ||
              node.matches(toolbarSelector) || node.querySelector(toolbarSelector) || target.closest?.(toolbarSelector) && (node.matches('.text-conversation-title') || node.querySelector('.text-conversation-title')) ||
              target.closest?.(turnKeySelector) && (node.matches(`${turnDisclosure}, .text-size-chat.text-secondary`) || node.querySelector(`${turnDisclosure}, .text-size-chat.text-secondary`))))) {
          scheduleTurnScan();
          break;
        }
      }
    });
    turnObserver.observe(document.body,{childList:true,subtree:true,attributes:true,attributeFilter:['data-content-search-turn-key']});
    const onTurnEnvironmentChange = () => { positionConversation(); scheduleTurnScan(); };
    turnThemeObserver = new MutationObserver(onTurnEnvironmentChange);
    turnThemeObserver.observe(document.documentElement,{attributes:true,attributeFilter:themeAttributes});
    turnThemeObserver.observe(document.body,{attributes:true,attributeFilter:themeAttributes});
    const turnColorScheme = matchMedia('(prefers-color-scheme: dark)');
    const onTurnScroll = event => {
      if (event.target === document || event.target.contains?.(conversationTrigger)) positionConversation();
      if (event.target === document || turnTextTargets.some(button=>event.target.contains?.(button))) scheduleTurnScan();
    };
    turnColorScheme.addEventListener('change', onTurnEnvironmentChange);
    document.addEventListener('scroll', onTurnScroll, true);
    window.addEventListener('resize', onTurnEnvironmentChange);
    document.addEventListener('visibilitychange', onTurnEnvironmentChange);
    globalThis.__codexQuotaTurnUsageCleanup = () => {
      turnInstalled = false;
      popupResize.disconnect();
      turnObserver.disconnect(); turnTextObserver.disconnect(); turnTextTargets = []; observedTitle = undefined; turnThemeObserver.disconnect();
      turnColorScheme.removeEventListener('change', onTurnEnvironmentChange);
      document.removeEventListener('scroll', onTurnScroll, true);
      window.removeEventListener('resize', onTurnEnvironmentChange);
      document.removeEventListener('visibilitychange', onTurnEnvironmentChange);
      clearTimeout(turnScanTimer); clearTimeout(turnRequestTimer); clearTimeout(turnRefreshTimer);
      resetTurnUsage();
      conversationTrigger.remove();conversationOutput.remove();
      delete globalThis.__codexQuotaUpdateTurnUsage;
    };
    scheduleTurnScan(0);
  };

  return {
    renderTurns, scheduleTurnScan, resetTurnUsage, installTurnUsage,
  };
}
