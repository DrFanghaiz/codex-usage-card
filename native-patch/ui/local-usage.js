import { releaseDate, compactLocalTokens, decimalText, numberText, localDayIndex, localDayKey, validLocalModels } from "./config.js";
import { billingEstimate, moneyText, localPercent, unpricedHint, weeklyBasisText } from "./pricing.js";
import { renderSyncMembers } from "./sync-members.js";

export function createLocalUsage(ui) {
  const {localOnly, uiRevision, requestEpoch} = ui;
  const {notifySystem} = ui.alerts;
  const {installLocalCalendar, installIntervalControls} = ui.calendar;
  const {syncLocalClock, localBarSnapshots, localShortStamp, syncLocalPeriod, showLocalPlaceholder,
    renderLocalComposition, renderLocalModelRows, renderLocalDaily} = ui.charts;
  const {compactClass, words, localIssueLabels, localWallStamp, localDate, usageZoneId, localDayStart,
    validLocalIssues, validLocalDaily} = ui.config;
  const {reducedMotion, motions, showTriggerHint, stopMotion, move, finishLocalLayout, toolIcon,
    animateLocalLayout, localDetailBodies, installLocalDetails, stopLocalMotions} = ui.motion;
  const {localApiPriceCheckedAt, apiPricing, localQuotaEstimate,
    localEstimateText, referenceMaps, usageReferenceBaselines, turnPlan} = ui.pricing;
  const {hasNewRelease, syncReleaseUI} = ui.release;
  const {openSettings} = ui.settings;

  // The Helper may send a cached result and a later correction under the same request ID.
  // Keep the requested interval for validation, separate from the resolved interval on screen.
  let localUsageTimer, usageRequest, displayedUsage, localUsageSequence = 0;
  let sparkbar, sparkbarRequestId, sparkbarRange, sparkbarResetScope, turnReferenceKey;
  const sparkbarOfficialPlan = () => globalThis.__codexQuotaOfficialPayload?.planName?.toLowerCase() || "";
  const sparkbarPlanKey = () => localOnly ? "" : `${sparkbarOfficialPlan()}:${turnPlan()}`;
  const localUsagePlanStale = () => Boolean(usageRequest && usageRequest.plan !== sparkbarPlanKey());
  const currentDisplay = () => displayedUsage && displayedUsage.scope === globalThis.__codexQuotaSessionScope &&
    displayedUsage.plan === sparkbarPlanKey() && displayedUsage.zone === usageZoneId() &&
    (displayedUsage.range.timeZone || "") === ui.config.preferences.timeZone;
  const sparkbarDays = () => {
    const scope = globalThis.__codexQuotaSessionScope, timeZone = usageZoneId();
    if (!sparkbar || sparkbar.scope !== scope || sparkbar.timeZone !== timeZone || sparkbar.preference !== ui.config.preferences.timeZone) {
      if (scope !== sparkbarResetScope) sparkbarResetScope = null;
      sparkbar = {scope, timeZone, preference: ui.config.preferences.timeZone, days: new Map(), requestedAt: null};
      sparkbarRequestId = null;
    }
    const today = localDayIndex(localDate(new Date()));
    const dates = Array.from({length: 5}, (_, index) => localDayKey(today - 4 + index));
    for (const day of sparkbar.days.keys()) if (!dates.includes(day)) sparkbar.days.delete(day);
    return dates;
  };
  const showSparkbarSummary = trigger => {
    if (!trigger.matches('[data-cq-collapsed][aria-expanded="false"]:not([data-cq-alert-visible])') || !ui.layout.visible(trigger)) return;
    const days = sparkbarDays().map(date => sparkbar.days.get(date));
    const today = days.at(-1);
    const estimate = today?.plan === sparkbarPlanKey() && today.estimate;
    const primary = today?.tokens
      ? words("今日 ", "Today ") + (today.partial ? "≥ " : "") + compactLocalTokens(today.tokens).text +
        (estimate ? words(" · 周额度等值 ", " · Weekly equiv. ") + estimate : today.price ? " · " + today.price : "")
      : today?.partial ? words("今日用量暂不可用", "Today's usage unavailable")
      : today ? words("今日暂无本机记录", "No local usage today") : words("本机用量", "Local usage");
    const total = days.reduce((sum, day) => sum + (day?.tokens || 0), 0);
    const context = days.some(Boolean)
      ? words("近 5 日 ", "Last 5 days ") + (days.every(day => day && !day.partial) ? "" : "≥ ") + compactLocalTokens(total).text
      : words("点开查看本机用量统计", "Open to view local usage");
    const price = estimate && today.price ? today.price + " · " : "";
    const basis = today?.plan === sparkbarPlanKey() && today.basis;
    showTriggerHint(trigger, primary, price + context + (basis ? " · " + basis : "") + (hasNewRelease() ? words(" · 有新版本可用", " · Update available") : ""));
  };
  const renderSparkbar = () => {
    if (!ui.layout.quotaShell) return;
    const {trigger, gauge, fallback, bars} = ui.layout.quotaShell;
    const tokens = sparkbarDays().map(date => sparkbar.days.get(date)?.tokens || 0);
    const peak = Math.max(...tokens);
    if (peak) {
      if (gauge.firstChild === fallback) gauge.replaceChildren(bars);
      [...bars.querySelectorAll(".cq-spark-bar")].forEach((bar, index) => {
        const value = tokens[index];
        const height = value ? Math.max(2.6, Math.round((value / peak) * 11 * 10) / 10) : 1.85;
        bar.setAttribute("height", height);
        bar.setAttribute("y", (14.4 - height).toFixed(2));
        bar.setAttribute("opacity", value ? 1 : index === 4 ? .65 : .45);
      });
    } else if (gauge.firstChild !== fallback) gauge.replaceChildren(fallback);
    if (trigger.hasAttribute("aria-describedby")) showSparkbarSummary(trigger);
  };
  const mergeSparkbarDays = (data, requestPlan, interval, includesToday, todayEstimate) => {
    const dates = sparkbarDays(), today = dates.at(-1);
    const unknownDayPartial = Boolean(data.issues?.some(issue => issue.dateUnknown && issue.affectsTotals)) ||
      Boolean(data.partial && !data.daily.some(row => row.partial));
    let mergedToday = false;
    for (const date of dates) {
      if (date < data.start || date > data.end) continue;
      // Exact-interval rows can omit usage on the first or last day. Prefer the Helper's calendar totals.
      if (interval && (date === data.start && !localWallStamp(new Date(interval.start)).endsWith("T00:00:00") ||
          date === data.end && (!includesToday || date !== today))) continue;
      const day = data.daily.find(row => row.date === date);
      const tokens = day?.models.reduce((sum, row) => sum + row.totalTokens, 0) || 0;
      const partial = unknownDayPartial || Boolean(day?.partial);
      const pricing = !partial && tokens ? apiPricing(day.models) : null;
      let price = "";
      if (pricing?.cost && !pricing.partial) {
        const [low, high] = pricing.cost;
        price = "≈ " + moneyText(low) + (high > low ? " – " + moneyText(high) : "");
      }
      const entry = {tokens, partial, price};
      if (date === today) {
        mergedToday = true;
        // Calendar-only reads have no billing split. Never infer plan usage from all tokens.
        if (!partial && tokens && todayEstimate) {
          entry.plan = requestPlan;
          entry.basis = weeklyBasisText(words, todayEstimate);
          if (todayEstimate.range && (!todayEstimate.partial || todayEstimate.blocked))
            entry.estimate = localEstimateText(todayEstimate) + (todayEstimate.partial ? words("（部分）", " (partial)") : "");
        }
      }
      sparkbar.days.set(date, entry);
    }
    if (mergedToday && dates.every(date => sparkbar.days.has(date))) {
      sparkbar.requestedAt = Date.now();
      sparkbar.requestedDay = today;
      sparkbar.requestedPlan = requestPlan;
    }
    renderSparkbar();
  };
  const warmSparkbar = () => {
    renderSparkbar();
    if (!sparkbar?.scope || sparkbar.scope === sparkbarResetScope || document.visibilityState !== "visible" ||
        !ui.layout.visible(ui.layout.quotaShell?.trigger) || ui.layout.quotaShell.trigger.matches('[aria-expanded="true"]') ||
        (localUsageTimer && usageRequest?.scope === sparkbar.scope)) return;
    const dates = sparkbarDays();
    const today = dates.at(-1), now = Date.now(), plan = sparkbarPlanKey();
    if (sparkbar.requestedAt !== null && now - sparkbar.requestedAt < 60000 &&
        (sparkbar.requestedDay === today || sparkbar.days.has(today)) && sparkbar.requestedPlan === plan) return;
    sparkbar.requestedAt = now;
    sparkbar.requestedDay = today;
    sparkbar.requestedPlan = plan;
    sparkbarRequestId = "sparkbar-" + requestEpoch + "-" + (++ui.requestSequence);
    sparkbarRange = {start: dates[0], end: today, ...(ui.config.preferences.timeZone ? {timeZone: ui.config.preferences.timeZone} : {}),
      ...(localOnly ? {} : {referencePlan: turnPlan()})};
    // The inline query belongs to this ID. The panel owns __codexQuotaLocalUsageRange.
    console.info("__codexQuotaSparkbarRequest__", sparkbarRequestId, JSON.stringify(sparkbarRange));
  };

  const closeLocalUsage = () => {
    const popup = document.getElementById("codex-quota-popover");
    if (popup?.matches(":popover-open")) popup.hidePopover();
    ui.layout.quotaShell?.trigger.focus({preventScroll:true});
  };
  const syncLocalRefresh = panel => {
    const button=panel.querySelector(".cq-local-refresh"), glyph=button.firstElementChild;
    const busy=panel.querySelector(".cq-local-result").getAttribute("aria-busy")==="true";
    button.disabled=busy || !panel.querySelector(".cq-interval-controls").hidden;
    button.setAttribute("aria-busy",String(busy));
    if(busy && ui.layout.quotaShell?.trigger.getAttribute("aria-expanded")==="true" && !reducedMotion.matches && document.visibilityState==="visible" && glyph.getClientRects().length) {
      if(!motions.has(glyph))move(glyph,{transform:["rotate(0deg)","rotate(360deg)"]},{duration:.9,ease:"linear",repeat:Infinity},()=>glyph.style.removeProperty("transform"));
    } else if (motions.get(glyph)?.looping || !ui.layout.quotaShell?.trigger.matches('[aria-expanded="true"]') || reducedMotion.matches) stopMotion(glyph);
  };
  globalThis.__codexQuotaLocalUsageCleanup = () => {
    clearTimeout(localUsageTimer);
    clearTimeout(memberTimer);
    memberTimer = memberRequestId = null;
    document.getElementById("cq-settings")?.cqCloseSync?.();
    finishLocalLayout();
    const panel = document.getElementById("cq-local-usage");
    if (panel) {stopLocalMotions(panel);panel.remove();}
    delete globalThis.__codexQuotaLocalUsageRange;
    delete globalThis.__codexQuotaUpdateLocalUsage;
    delete globalThis.__codexQuotaReferenceUpdated;
  };
  let memberTimer, memberRequestId, invalidatedGroupRequest;
  const visibleUsagePanel = () => {
    if (ui.disposed || localOnly || document.visibilityState !== "visible") return null;
    const panel = document.querySelector("#codex-quota-popover:popover-open #cq-local-usage:not([hidden]):not([inert])");
    return panel?.querySelector(".cq-local-result:not([hidden])[data-loaded='true']") ? panel : null;
  };
  const visibleMembers = () => visibleUsagePanel()?.querySelector(".cq-group-usage[open]") || null;
  const restoreMemberFocus = (panel, focused, next) => {
    if (!focused) return;
    let target;
    if (!next) target = panel.querySelector(".cq-local-refresh");
    else if (focused.matches(".cq-group-track")) {
      const member = focused.firstElementChild.dataset.member;
      target = next.querySelector(`.cq-group-track[tabindex] > i[data-member="${CSS.escape(member)}"]`)?.parentElement;
    } else if (focused.dataset.model) {
      target = next.querySelector(`button[data-model="${CSS.escape(focused.dataset.model)}"]:not([hidden])`)
        || next.querySelector(".cq-group-legend-more:not([hidden])");
    } else if (focused.matches(".cq-group-legend-more,.cq-group-more")) target = next.querySelector("." + focused.className);
    if (next && (!target || target.closest("[hidden]"))) target = next.querySelector("summary");
    target.focus({preventScroll:true});
  };
  const scheduleMembers = () => {
    clearTimeout(memberTimer);
    if (!visibleUsagePanel()) {
      memberRequestId = null;
      return;
    }
    memberTimer = setTimeout(() => {
      scheduleMembers();
      const panel = visibleUsagePanel();
      if (!panel || localUsageTimer || !currentDisplay()) return;
      const range = {...displayedUsage.range, cacheOnly:true, membersOpen:Boolean(visibleMembers())};
      memberRequestId = `members-${uiRevision}-${++localUsageSequence}-${Date.now()}`;
      console.info("__codexQuotaLocalUsageRequest__", memberRequestId, JSON.stringify(range));
    }, 60000);
  };
  document.addEventListener("visibilitychange", scheduleMembers);
  const buildLocalUsageRange = (panel, period, interval, {saveReferencePlan, refreshReference, skipSync}) => {
    if(period!=="custom") {
      const end=new Date(), today=localDayIndex(localDate(end));
      const weekday=new Date(today*86400000).getUTCDay();
      const start=period==="hour" ? new Date(end.getTime()-600000) :
        localDayStart(period==="week" ? today-(weekday+6)%7 : today);
      interval={intervalStart:start.toISOString(),intervalEnd:end.toISOString()};
    }
    const start=localDate(new Date(interval.intervalStart)),end=localDate(new Date(interval.intervalEnd));
    const weeklyResetAt = !localOnly && period === "week"
      ? globalThis.__codexQuotaOfficialPayload?.windows?.find(w => w?.label === "Weekly")?.resetAt : null;
    return {start, end, intervalStart:interval.intervalStart, intervalEnd:interval.intervalEnd,
      ...(period === "custom" ? {period:"custom"} : {}),
      ...(period === "week" && !localOnly ? {period:"cycle", ...(Number.isFinite(weeklyResetAt) && weeklyResetAt > 0 ? {cycleResetAt:weeklyResetAt} : {})} : {}),
      ...(ui.config.preferences.timeZone ? {timeZone:ui.config.preferences.timeZone} : {}),
      referencePlan:saveReferencePlan ? panel.cqReferenceRow.querySelector("select").value : turnPlan(),
      ...(saveReferencePlan ? {saveReferencePlan:true} : {}),
      ...(refreshReference ? {refreshReference:true} : {}),
      ...(skipSync ? {skipSync:true} : {})};
  };
  const clearDisplayedUsage = panel => {
    displayedUsage = null;
    const result = panel.querySelector(".cq-local-result");
    stopLocalMotions(result);
    result.replaceChildren();
    delete result.dataset.loaded;
    delete panel.cqLastReadAt;
    delete panel.cqClearMembers;
    delete panel.cqUpdateMembers;
    panel.querySelector(".cq-local-footer").hidden = true;
    const stamp = panel.querySelector(".cq-local-result-stamp");
    delete stamp.dataset.updatedAt;
    delete stamp.dataset.appliedInterval;
    stamp.textContent = stamp.title = "";
    panel.querySelector(".cq-local-refresh").title = words("刷新本机日志", "Refresh local logs");
    const status = panel.querySelector(".cq-local-status");
    status.textContent = status.title = "";
  };
  const showPendingUsage = (panel, select = false) => {
    const {period} = usageRequest;
    if (displayedUsage && !currentDisplay()) clearDisplayedUsage(panel);
    animateLocalLayout(panel,()=>{
      panel.querySelector(".cq-local-read-error").hidden=true;
      panel.querySelector(".cq-local-result").setAttribute("aria-busy", "true");
      if (select) panel.cqSetIntervalEditor(false);
      else panel.cqSyncPeriod();
      if (!displayedUsage) showLocalPlaceholder(panel,true);
      const target=panel.querySelector(`[data-period="${period}"]`);
      panel.querySelector(".cq-local-estimate-tag").textContent=words(`正在读取${target.textContent}用量`, `Reading usage · ${target.textContent}`);
      syncLocalRefresh(panel);
    });
  };
  const requestLocalUsage = (panel, options = {}) => {
    const {period = panel.cqPeriod, interval = panel.cqAppliedInterval, refreshReference, skipSync} = options;
    memberRequestId = null;
    panel.cqBillingDirty = false;
    panel.cqReferenceDirty = false;
    panel.cqCloseCalendar?.(false);
    clearTimeout(localUsageTimer);
    sparkbarRequestId = null;
    const id = `local-${uiRevision}-${++localUsageSequence}-${Date.now()}`;
    const range = buildLocalUsageRange(panel, period, interval, options);
    usageRequest = {id, period, range, scope:globalThis.__codexQuotaSessionScope, plan:sparkbarPlanKey(), zone:usageZoneId()};
    globalThis.__codexQuotaLocalUsageRange = {...range};
    localUsageTimer = setTimeout(() => globalThis.__codexQuotaUpdateLocalUsage?.({errorCode:"TIMEOUT"}, id), 60000);
    // Evidence checks and reference retries leave an existing reading interactive.
    if ((!refreshReference && !skipSync) || !currentDisplay()) showPendingUsage(panel,options.select);
    console.info("__codexQuotaLocalUsageRequest__", id, JSON.stringify(range));
  };
  globalThis.__codexQuotaReferenceUpdated = () => {
    if (ui.disposed) return;
    if (!localOnly) ui.turns.resetTurnUsage();
    if (sparkbar) {
      sparkbar.requestedAt = null;
      warmSparkbar();
    }
    const panel = document.getElementById("cq-local-usage");
    if (!panel) return;
    const result = panel.querySelector(".cq-local-result");
    const panelVisible = Boolean(result && !result.hidden && !panel.hidden && panel.closest(":popover-open"));
    const settings = document.getElementById("cq-settings");
    const settingsVisible = Boolean(settings && !settings.hidden && settings.closest(":popover-open"));
    if (panelVisible || settingsVisible) {
      if (!localUsageTimer) requestLocalUsage(panel);
      else panel.cqReferenceDirty = true;
    } else {
      panel.cqReferenceDirty = true;
    }
  };
  globalThis.__codexQuotaUpdateLocalUsage = (reply, requestId) => {
    if (memberRequestId && requestId === memberRequestId) {
      memberRequestId = null;
      if (!currentDisplay()) return;
      if (reply?.unchanged === true) return;
      const panel = visibleUsagePanel();
      if (reply?.refreshInterval === true) {
        if (!panel) {
          const existing = document.getElementById("cq-local-usage");
          if (existing && existing.cqPeriod !== "custom") existing.cqBillingDirty = true;
          return;
        }
        if (localUsageTimer) {
          if (panel.cqPeriod !== "custom") panel.cqBillingDirty = true;
          return;
        }
        // Recompute with new local or synced evidence; auto periods roll forward while custom stays fixed.
        requestLocalUsage(panel,{skipSync:true});
      } else if (reply?.interval) {
        const fold = visibleMembers();
        if (fold) fold.closest("#cq-local-usage").cqUpdateMembers(fold, reply.interval);
      }
      return;
    }
    const previousSparkbar = sparkbar;
    sparkbarDays();
    if (sparkbar !== previousSparkbar) renderSparkbar();
    const validCalendarDays = (data, range) => data && !data.errorCode && data.start === range.start && data.end === range.end &&
      Array.isArray(data.daily) && validLocalModels(data.models) &&
      Number.isSafeInteger(data.eventCount) && data.eventCount >= 0 && typeof data.partial === "boolean" &&
      validLocalIssues(data.issues) && validLocalDaily(data);
    if (sparkbarRequestId && requestId === sparkbarRequestId) {
      sparkbarRequestId = null;
      if (validCalendarDays(reply, sparkbarRange)) mergeSparkbarDays(reply, sparkbar.requestedPlan);
      return;
    }
    const panel = document.getElementById("cq-local-usage");
    if (!panel || !usageRequest || usageRequest.closed || requestId !== usageRequest.id || usageRequest.scope !== globalThis.__codexQuotaSessionScope) return;
    const {period,range,scope,zone} = usageRequest;
    clearTimeout(localUsageTimer);
    localUsageTimer = null;
    const result = panel.querySelector(".cq-local-result"), status = panel.querySelector(".cq-local-status");
    const error = panel.querySelector(".cq-local-read-error");
    panel.querySelector('[data-period][aria-busy]')?.removeAttribute("aria-busy");
    panel.querySelector(".cq-local-estimate-tag").textContent="";
    if (!localOnly && !localUsagePlanStale() && (range.saveReferencePlan || typeof reply?.persistedReferencePlan === "string")) {
      const current = turnPlan();
      const failed = reply?.referencePlanSaveError || reply?.referencePlanSaved === false;
      const saved = !failed && (reply?.referencePlanSaved === true || !reply?.errorCode && reply?.interval?.local);
      const confirmed = reply?.persistedReferencePlan ?? (saved ? range.referencePlan : current);
      ui.pricing.selectPlan(confirmed);
      panel.cqReferenceRow.querySelector("select").value = ui.pricing.localReferencePlan;
      if (ui.pricing.localReferencePlan !== current) ui.turns.resetTurnUsage();
      usageRequest.plan = sparkbarPlanKey();
      if (range.saveReferencePlan) panel.cqPlanStatus.textContent = saved ? "" : failed
        ? words("套餐保存失败，请重新选择。", "Could not save tier. Choose it again.")
        : words("套餐保存状态未知，请重新选择。", "Tier save status unknown. Choose it again.");
    }
    const panelVisible = !result.hidden && !panel.hidden && panel.closest(":popover-open");
    const settingsPane = document.getElementById("cq-settings");
    const settingsVisible = Boolean(settingsPane && !settingsPane.hidden && settingsPane.closest(":popover-open"));
    if ((panel.cqBillingDirty && period !== "custom" && panelVisible) ||
        (panel.cqReferenceDirty && (panelVisible || settingsVisible)) || localUsagePlanStale() || usageZoneId() !== zone) {
      requestLocalUsage(panel,{period,interval:range});
      return;
    }
    const cycleStart = range?.period === "cycle" && releaseDate(reply?.cycle?.startAt) ? reply.cycle.startAt : null;
    const expectedIntervalStart = cycleStart || range?.intervalStart;
    const expectedStartDate = cycleStart ? localDate(new Date(cycleStart)) : range?.start;
    const data=reply?.interval?.local && {...reply.interval.local,reference:reply.reference,todayReference:reply.todayReference,interval:reply.interval,cycle:reply.cycle};
    const valid = reply && !reply.errorCode && reply.start===expectedStartDate && reply.end===range?.end && data && data.start===expectedStartDate && data.end===range?.end &&
      reply.interval.start===expectedIntervalStart && reply.interval.end===range.intervalEnd &&
      releaseDate(reply.interval.start) && releaseDate(reply.interval.end) && Date.parse(reply.interval.start)<Date.parse(reply.interval.end) &&
      validLocalModels(data.models) &&
      Number.isSafeInteger(data.eventCount) && data.eventCount >= 0 && typeof data.partial === "boolean" &&
      validLocalIssues(data.issues) && validLocalDaily(data);
    if (!valid) {
      // A failed first read is terminal. A successfully displayed snapshot can still be corrected.
      if (range.refreshReference || (reply?.errorCode && displayedUsage?.id !== requestId)) usageRequest.closed = true;
      if (displayedUsage && !currentDisplay()) clearDisplayedUsage(panel);
      if (displayedUsage) globalThis.__codexQuotaLocalUsageRange = {...displayedUsage.range};
      const retry = document.querySelector(".cq-reference-retry");
      if (retry) {
        retry.disabled = false;
        retry.textContent = words("重试", "Retry");
      }
      if (range.refreshReference) {
        const note = document.querySelector(".cq-local-reference-status");
        if (note) {
          note.textContent = reply?.errorCode === "TIMEOUT" ? words("核对超时", "Check timed out") : words("刷新失败", "Refresh failed");
          note.setAttribute("data-cq-warning", "");
        }
        if (displayedUsage) return;
      }
      animateLocalLayout(panel,()=>{
        result.setAttribute("aria-busy", "false");
        syncLocalRefresh(panel);
        if (!displayedUsage) {
          showLocalPlaceholder(panel,false,reply?.errorCode);
          return;
        }
        panel.querySelector(".cq-local-footer").dataset.state="error";
        const label = panel.querySelector(`[data-period="${period}"]`).textContent;
        const reason = reply?.errorCode === "TIMEOUT" ? words("读取超时","timed out")
          : reply?.errorCode === "INVALID_RANGE" ? words("时段无效","invalid range")
          : words("读取失败","read failed");
        error.hidden = false;
        error.querySelector("span").textContent=words(`${label}${reason}，显示上次结果`,`${label} ${reason}. Showing previous results.`);
        const retryRead = error.querySelector("button");
        retryRead.setAttribute("aria-label",words(`重试读取${label}`,`Retry ${label}`));
        retryRead.onclick=()=>{
          panel.querySelector(`[data-period="${period}"]`).focus({preventScroll:true});
          requestLocalUsage(panel,{period,interval:range});
        };
        error.scrollIntoView({block:"nearest",behavior:"instant",container:"nearest"});
      });
      return;
    }
    const actual = {...range,start:expectedStartDate,intervalStart:expectedIntervalStart,referencePlan:turnPlan()};
    delete actual.saveReferencePlan;
    delete actual.refreshReference;
    delete actual.skipSync;
    const {plan} = usageRequest;
    const sameChart = displayedUsage?.period === period && displayedUsage.range.intervalStart === actual.intervalStart &&
      (period !== "custom" || displayedUsage.range.intervalEnd === actual.intervalEnd);
    const selectedDay = sameChart && result.querySelector(".cq-local-day[aria-pressed=true]")?.dataset.date;
    displayedUsage = {id:requestId,period,range:actual,plan,scope,zone};
    globalThis.__codexQuotaLocalUsageRange = {...actual};
    const activeEl = document.activeElement;
    const memberFocus = activeEl?.closest(".cq-group-usage") ? activeEl : null;
    let resultFocus = null;
    if (!memberFocus && activeEl && result.contains(activeEl)) {
      if (activeEl.matches(".cq-range-dates")) resultFocus = ".cq-range-dates";
      else if (activeEl.matches(".cq-local-usage-details > summary")) resultFocus = ".cq-local-usage-details > summary";
      else if (activeEl.matches(".cq-account-sampling > summary")) resultFocus = ".cq-account-sampling > summary";
      else if (activeEl.matches(".cq-local-issues > summary")) resultFocus = ".cq-local-issues > summary";
      else if (activeEl.matches(".cq-official-usage-link")) resultFocus = ".cq-official-usage-link";
      else if (activeEl.matches(".cq-choose-reference")) resultFocus = ".cq-choose-reference";
      else if (activeEl.matches(".cq-local-day-models > summary")) resultFocus = ".cq-local-day-models > summary";
      else if (activeEl.matches(".cq-local-chart-nav button")) resultFocus = activeEl.matches(":first-child")
        ? ".cq-local-chart-nav button:first-child" : ".cq-local-chart-nav button:last-child";
      else if (activeEl.matches(".cq-local-day[data-date]")) resultFocus = `.cq-local-day[data-date="${CSS.escape(activeEl.dataset.date)}"]`;
      else if (activeEl.matches(".cq-local-report-actions button")) {
        const idx = [...result.querySelectorAll(".cq-local-report-actions button")].indexOf(activeEl);
        if (idx >= 0) resultFocus = `.cq-local-report-actions button:nth-of-type(${idx + 1})`;
      }
    }
    const foldStates = new Map([...result.querySelectorAll("details")].map(node=>[node.className,node.open]));
    const previousBars = localBarSnapshots(result);
    const shares = new Map();
    if (!reducedMotion.matches) for (const fill of result.querySelectorAll(".cq-group-usage[open] .cq-group-track i")) {
      const width = fill.parentElement.getBoundingClientRect().width;
      if (width) shares.set(fill.dataset.member, fill.getBoundingClientRect().width * 100 / width);
    }
    stopLocalMotions(result);
    result.dataset.loaded = "true";
    panel.cqLastReadAt = Date.now();
    const settings=document.getElementById("cq-settings");
    animateLocalLayout(settings && !settings.hidden ? settings : panel, () => {
    error.hidden=true;
    panel.cqSyncPeriod();
    result.setAttribute("aria-busy", "false");
    syncLocalRefresh(panel);
    const reference=document.querySelector("#codex-quota-popover .cq-reference-pane");
    reference.querySelector(".cq-local-estimate-methods")?.remove();
    reference.querySelectorAll(".cq-local-excluded").forEach(node=>node.remove());
    const source=data.reference || {models:null,status:"unavailable",selectedPlan:null,planName:""};
    const validReference=["ok","stale","snapshot","needs_plan","unavailable"].includes(source.status) && referenceMaps(source);
    const [localUsageBaselines, localApiBaselines, policy] = ui.pricing.setBaselines(validReference);
    const unsupportedPlan=source.status === "unavailable" && ["team","business","enterprise","go"].includes(source.planName?.toLowerCase());
    {
      // Completed turns are cached indefinitely. Re-read them when the helper activates a new baseline.
      if (policy && policy.basis !== "unverified" && data.end === localDate(new Date())) {
        const key = JSON.stringify([scope, plan, source.models, source.apiModels, source.calibrated, source.suspect]);
        if (key !== turnReferenceKey) {
          turnReferenceKey = key;
          ui.turns.resetTurnUsage();
        }
      }
      const modelNames=new Set([...localUsageBaselines.keys(),...localApiBaselines.keys()]);
      const weekly=reference.querySelector(".cq-local-weekly-reference"), table=weekly.querySelector("dl");
      reference.querySelector(".cq-local-reference > summary > span").textContent = policy
        ? words("周额度基准", "Weekly baselines") : words("ModelDial 周基准", "ModelDial weekly baseline");
      table.replaceChildren();
      table.hidden=!modelNames.size;
      const heading=weekly.querySelector(".cq-local-reference-heading");
      heading.hidden=!modelNames.size;
      heading.querySelector(".cq-baseline-usd").hidden=!localApiBaselines.size;
      weekly.toggleAttribute("data-api",localApiBaselines.size>0);
      for(const model of modelNames) {
        const tokens=localUsageBaselines.get(model);
        const row=document.createElement("div"),name=document.createElement("dt"),value=document.createElement("dd");
        name.textContent=model.replace(/^gpt-/,"GPT-");value.textContent=tokens ? compactLocalTokens(tokens).text : "—";if(tokens)value.title=`${numberText(tokens)} token`;row.append(name,value);
        if (policy) {
          const calibrated = policy.calibrated.has(model);
          const evidence = source.evidence?.[model];
          const rolling = policy.rolling?.get(model);
          const basis=document.createElement("span");
          basis.textContent = rolling?.carried === true && /^\d{4}-\d{2}-\d{2}$/.test(rolling.asOf)
            ? words(`沿用 ${rolling.asOf} 校准值`, `Using ${rolling.asOf} estimate`) :
            rolling ? words("滑动校准", "Rolling calibration") :
            calibrated ? words("账号校准","Account calibrated") : "ModelDial";
          if (policy.website && source.standalone && /^\d{4}-\d{2}-\d{2}$/.test(source.referenceSnapshotAt))
            basis.title=words(`本机估算 · 基准核对日期 ${source.referenceSnapshotAt}`,
              `Local estimate · Reference checked ${source.referenceSnapshotAt}`);
          name.append(basis);
          if (rolling) {
            const {recent, history, modeldial} = rolling.weights;
            const weights = document.createElement("small");
            weights.textContent = [
              words("近期", "Recent") + " " + localPercent(100 * recent) + "%",
              words("历史", "History") + " " + localPercent(100 * history) + "%",
              "ModelDial " + localPercent(100 * modeldial) + "%",
            ].join(" · ");
            name.append(weights);
            if (Number.isSafeInteger(rolling.days) && Number.isFinite(rolling.points))
              name.title = words(`${rolling.days} 天 · 加权 ${decimalText(rolling.points)} 个百分点`,
                `${rolling.days} days · ${decimalText(rolling.points)} weighted pp`);
          } else if (calibrated && Number.isFinite(evidence?.points) && Number.isSafeInteger(evidence.windows))
            name.title = words(`${evidence.windows} 段用量 · ${decimalText(evidence.points)} 个百分点`,
              `${evidence.windows} windows · ${decimalText(evidence.points)} pp`);
        }
        if(localApiBaselines.size){
          const api=document.createElement("dd");
          api.textContent=localApiBaselines.has(model) ? moneyText(localApiBaselines.get(model)) : "—";
          api.title=words("每周 API 等值参考","Weekly API-equivalent reference");
          row.append(api);
        }
        table.append(row);
      }
      const planRow=panel.cqReferenceRow;
      planRow.hidden=(source.planName || globalThis.__codexQuotaOfficialPayload?.planName)?.toLowerCase()!=="pro";
      planRow.querySelector("select").value=ui.pricing.localReferencePlan;
      const retry=reference.querySelector(".cq-reference-retry");
      const referenceFailed=source.status==="stale" || Boolean(source.referenceCheckFailed || source.referenceErrorCode);
      const reason=source.referenceErrorCode==="REFERENCE_NETWORK" ? words("网络异常","Network error")
        : source.referenceErrorCode==="REFERENCE_SOURCE" ? words("未找到数据源","Source not found")
        : source.referenceErrorCode==="REFERENCE_INVALID" ? words("校验失败","Invalid data")
        : words("更新失败","Update failed");
      if(retry) {
        retry.hidden=Boolean(unsupportedPlan) || !(!validReference || source.status==="unavailable" || referenceFailed);
        retry.disabled=false;
        retry.textContent=words("重试","Retry");
      }
      const link=reference.querySelector(".cq-modeldial-status");
      link.toggleAttribute("data-cq-warning",referenceFailed);
      const checked=releaseDate(source.lastSuccessAt) ? localWallStamp(new Date(source.lastSuccessAt)).slice(5,10).replace("-",".") : "";
      const snapshot=source.status==="snapshot" && /^\d{4}-\d\d-\d\d$/.test(source.referenceSnapshotAt || "") ? source.referenceSnapshotAt : "";
      link.textContent=[referenceFailed ? reason : "",
        checked ? words(`${referenceFailed ? "上次核对" : "已核对"} ${checked}`,`${referenceFailed ? "Last checked" : "Checked"} ${checked}`)
          : snapshot ? words(`参考快照 ${snapshot}`,`Snapshot ${snapshot}`) : ""].filter(Boolean).join(" · ");
      link.title=[releaseDate(source.lastSuccessAt) ? words(`上次成功 ${new Date(source.lastSuccessAt).toLocaleString()}`, `Last success ${new Date(source.lastSuccessAt).toLocaleString()}`) : "",referenceFailed && releaseDate(source.lastAttemptAt) ? words(`上次尝试 ${new Date(source.lastAttemptAt).toLocaleString()}`, `Last attempt ${new Date(source.lastAttemptAt).toLocaleString()}`) : "",releaseDate(source.nextCheckAt) ? words(`下次检查 ${new Date(source.nextCheckAt).toLocaleString()}`, `Next check ${new Date(source.nextCheckAt).toLocaleString()}`) : ""].filter(Boolean).join(" · ");
    }
    result.replaceChildren();
    const totals = data.models.reduce((sum,row) => ({input:sum.input+row.inputTokens, cache:sum.cache+row.cachedInputTokens,
      output:sum.output+row.outputTokens, tokens:sum.tokens+row.totalTokens}), {input:0,cache:0,output:0,tokens:0});
    const hasBaselines=localUsageBaselines.size || localApiBaselines.size;
    const overall=localQuotaEstimate(data.models);
    const excluded=overall.excluded;
    const {cost, unpriced, unsupported, missingWrites, partial:apiPartial} = apiPricing(data.models);
    const issues = data.issues || [];
    const addText = (tag, className, text, parent = result) => {const node = document.createElement(tag); node.className = className; node.textContent = text; parent.append(node); return node;};
    const recent = addText("section", "cq-local-recent", "");

    recent.setAttribute("aria-label",words("区间额度摘要", "Interval quota summary"));
    const row = requestId === invalidatedGroupRequest ? {...data.interval, group:null} : data.interval;
    const billing = !localOnly && row.billing;
    const inRange = seconds => Number.isSafeInteger(seconds) && seconds >= Math.floor(Date.parse(row.start)/1000) &&
      seconds <= Date.parse(row.end)/1000;
    // The Helper resolves the badge from recent evidence, independently of the usage split.
    const lastState = billing && inRange(billing.stateAt) ? billing.state : null;
    const planMaps = (billing?.planReference && data.reference?.basis === "unverified" &&
      billing.planReference.selectedPlan === data.reference.selectedPlan && usageReferenceBaselines(billing.planReference, turnPlan())) || undefined;
    const memberMaps = planMaps || (billing?.groupPlanReference && data.reference?.basis === "unverified" &&
      billing.groupPlanReference.selectedPlan === data.reference.selectedPlan && usageReferenceBaselines(billing.groupPlanReference, turnPlan())) || undefined;
    const split = billing && data.eventCount ? billingEstimate(ui, billing, totals.tokens, planMaps) : null;
    const planView = lastState === "included" || (split?.plan && !split.hasPaid && !split.pending &&
      lastState !== "credits" && lastState !== "capped");
    const planEstimate = planView ? split?.estimate : null;
    const primary = billing ? planEstimate : overall;
    const sliced = billing?.planSlices !== undefined || billing?.unpricedTokens != null;
    const estimate = sliced || planMaps ? split?.estimate || {basis:"unverified", token:null} : overall;
    const needsProTier = !localOnly && !ui.pricing.localReferencePlan && (data.reference?.status === "needs_plan" ||
      globalThis.__codexQuotaOfficialPayload?.planName?.toLowerCase() === "pro");
    const coverageNote = !needsProTier && !unsupportedPlan && split?.estimate && unpricedHint(words, split.estimate);
    // Only the allowlisted reason labels belong in the copyable self-check.
    displayedUsage.estimateIssue = coverageNote ? split.estimate.reasons.join(" · ") : "";
    // A single reference can be unavailable even when the interval has valid prices.
    const referenceStatus=reference.querySelector(".cq-local-reference-status");
    const warnings = [...(policy?.suspect || [])].map(name=>name.replace(/^gpt-/,""));
    referenceStatus.textContent=unsupportedPlan
        ? words("该套餐暂无可核验的周额度参考。", "No verified weekly reference for this plan.")
      : coverageNote ? coverageNote
      : policy?.basis === "unverified" ? ""
      : warnings.length ? words("基准偏差较大 · ", "Reference mismatch · ") + warnings.join(", ")
      : !validReference || source.status==="unavailable" ? words("参考数据暂不可用", "References unavailable") : "";
    referenceStatus.toggleAttribute("data-cq-warning",Boolean(referenceStatus.textContent));
    const tokenHeadline = billing && !planEstimate?.range;
    const {budgetPeriod,budgetUnit,budgetLimit,timeZone} = ui.config.preferences;
    const budgetAmount = budgetUnit === "api" ? cost?.[0] : totals.tokens;
    if (["today","week"].includes(budgetPeriod) && panel.cqPeriod === budgetPeriod &&
        localDate(new Date(row.end)) === localDate(new Date()) && budgetLimit > 0 && budgetAmount >= budgetLimit) {
      const label = budgetUnit === "api" ? moneyText(budgetLimit) : `${numberText(budgetLimit)} token`;
      const message = budgetPeriod === "today" ? words(`已达到今日预算 ${label}`,`Daily budget reached: ${label}`) :
        data.cycle?.startAt ? words(`已达到本周期预算 ${label}`,`Cycle budget reached: ${label}`) :
        words(`已达到本周预算 ${label}`,`Weekly budget reached: ${label}`);
      const banner=addText("p","cq-local-budget-status",message,result);
      recent.before(banner);
      banner.prepend(toolIcon("warning",""));
      banner.setAttribute("role","status");
      const periodStart = budgetPeriod === "week" && data.cycle?.startAt ? Date.parse(row.start) : localDate(new Date(row.start));
      const periodKey = `${budgetPeriod}/${periodStart}/${budgetUnit}/${budgetLimit}`;
      if (ui.config.preferences.system && navigator.locks) void navigator.locks.request("codex-usage-card.local-budget", () => {
        if (ui.disposed || timeZone !== ui.config.preferences.timeZone || budgetPeriod !== ui.config.preferences.budgetPeriod ||
            budgetUnit !== ui.config.preferences.budgetUnit || budgetLimit !== ui.config.preferences.budgetLimit) return;
        const key = "codex-usage-card.local-budget.v1" + (timeZone ? "/" + timeZone : "");
        try {
          if (localStorage.getItem(key) !== periodKey && notifySystem(message, "codex-usage-card-budget")) localStorage.setItem(key,periodKey);
        } catch { /* The result still displays the budget when cross-window storage is unavailable. */ }
      });
    }
    let partialShown=false;
    const timeOptions={hour:"2-digit",minute:"2-digit",second:"2-digit",hour12:ui.config.preferences.hour12,timeZone:ui.config.preferences.timeZone || undefined};
    // Reformat the current snapshot without repeating the query or resetting expanded rows.
    const clockFields=[];
    const bindClock=draw=>{clockFields.push(draw);draw();};
    recent.cqSyncClock=()=>{
      if (timeOptions.hour12===ui.config.preferences.hour12) return;
      timeOptions.hour12=ui.config.preferences.hour12;
      for (const draw of clockFields) draw();
    };
    const stamp=value=>new Date(value).toLocaleString(navigator.language,{year:"numeric",month:"2-digit",day:"2-digit",...timeOptions});
    const intervalStamp=(start,end)=>localDate(new Date(start))===localDate(new Date(end))
      ? `${stamp(start)} — ${new Date(end).toLocaleTimeString(navigator.language,timeOptions)}`
      : `${stamp(start)} — ${stamp(end)}`;
    const topRow=addText("div","cq-local-top-row","",recent);
    const intervalLabel=addText("div","cq-local-interval-range","",topRow);
    const editRange=addText("button","cq-range-dates","",intervalLabel);
    editRange.type="button";
    editRange.setAttribute("aria-controls","cq-interval-controls");
    editRange.setAttribute("aria-expanded",panel.querySelector('[data-period="custom"]').getAttribute("aria-expanded"));
    const cycleActive = Boolean(panel.cqPeriod === "week" && data.cycle?.startAt);
    const cycleKindText = data.cycle?.kind === "in_cycle" ? words("周期内重置","In-cycle reset") :
      data.cycle?.kind === "early" ? words("提前重置","Early reset") : words("自然重置","Weekly reset");
    const periodName = {hour:words("近 10 分钟","Last 10 min"),today:words("今日","Today"),
      week:words("本周","This week")}[period];
    const showDates = period === "custom" || (period === "hour" && data.start !== data.end);
    const caption=addText("span","cq-range-caption","",editRange);
    const calendar=toolIcon("calendar","");
    const rangeValue=addText("span","cq-range-value","",editRange);
    editRange.onclick=event=>panel.cqEditInterval({intervalStart:row.start,intervalEnd:row.end},event.detail===0);
    const foot=panel.querySelector(".cq-local-result-stamp");
    foot.dataset.updatedAt = new Date().toISOString();
    // Allow a line break between the date and the clock, keeping each value intact.
    const datedTime=(value,label)=>{
      const time=document.createElement("time"), space=label.indexOf(" ");
      time.dateTime=value;
      addText("span","",label.slice(0,space),time);
      time.append(" ");
      addText("span","",label.slice(space+1),time);
      return time;
    };
    bindClock(()=>{
      const startText=localShortStamp(row.start), endText=localShortStamp(row.end);
      const startTime=startText.slice(startText.indexOf(" ")+1),endTime=endText.slice(endText.indexOf(" ")+1);
      const dateText=data.start===data.end ? `${startText}–${endTime}` : `${startText} – ${endText}`;
      editRange.setAttribute("aria-label",words(`编辑查询时间：${dateText}`, `Edit time range: ${dateText}`));
      if (cycleActive) caption.replaceChildren(calendar);
      else if (periodName) caption.replaceChildren(periodName,calendar);
      else caption.replaceChildren(calendar,datedTime(row.start,startText));
      const days = period === "week" && (!cycleActive || data.start !== data.end);
      if (days) rangeValue.textContent=`${data.start.slice(5).replace("-",".")}–${data.end.slice(5).replace("-",".")}`;
      else if (period === "custom") rangeValue.replaceChildren("– ",data.start===data.end ? endTime : datedTime(row.end,endText));
      else if (showDates) rangeValue.replaceChildren(datedTime(row.start,startText)," – ",datedTime(row.end,endText));
      else rangeValue.textContent=`${startTime}–${endTime}`;
      topRow.toggleAttribute("data-long-range",showDates || (!days && timeOptions.hour12));
      intervalLabel.title=cycleActive
        ? `${cycleKindText} · ${intervalStamp(row.start,row.end)} · ${usageZoneId()}`
        : `${row.start} — ${row.end} · ${usageZoneId()}`;
      foot.dataset.appliedInterval = intervalLabel.title;
    });
    const footer=panel.querySelector(".cq-local-footer");
    if (footer) {
      footer.dataset.state = data.partial ? "partial" : "ready";
      footer.hidden = !panel.querySelector(".cq-interval-controls").hidden;
    }
    syncLocalClock();
    if (period === "today" && Array.isArray(data.daily)) {
      const official = sparkbarOfficialPlan();
      const matched = !needsProTier && data.reference?.planName === official &&
        (official === "plus" ? data.reference.selectedPlan === "plus" : official === "pro" && data.reference.selectedPlan === turnPlan());
      mergeSparkbarDays(data, plan, row, true, matched && !split?.pending ? planEstimate : null);
    } else if (validCalendarDays(reply, actual)) mergeSparkbarDays(reply, plan);
    else if (Array.isArray(data.daily)) mergeSparkbarDays(data, plan, row, period === "week");
    const heroRow=addText("div","cq-local-hero-row","",recent);
    const intervalValue=addText("strong","cq-local-primary-estimate","",heroRow);
    intervalValue.hidden=localOnly && Boolean(data.eventCount);
    if (tokenHeadline && data.eventCount) {
      const amount=addText("span","cq-reading-amount",compactLocalTokens(totals.tokens).text,intervalValue);
      amount.title=`${numberText(totals.tokens)} token` + (coverageNote ? " · " + coverageNote : "");
      addText("span", "cq-local-estimate-unit", "tokens", amount);
    } else if(needsProTier) {
      intervalValue.textContent="—";
      intervalValue.dataset.unavailable="";
    } else if(primary?.range) {
      const [low,high]=primary.range.map(localPercent);
      let amount=addText("span","cq-reading-amount","",intervalValue);
      addText("span","cq-local-approx","≈ ",amount);
      amount.append(low);
      if(low!==high) {
        amount=addText("span","cq-reading-amount","",intervalValue);
        addText("span","cq-local-estimate-dash","–",amount);
        amount.append(high);
        intervalValue.dataset.range="";
      }
      addText("span","cq-local-estimate-unit","%",amount);
    } else {
      intervalValue.textContent=data.eventCount ? "—" : data.partial ? words("暂不可用","Unavailable") : words("暂无记录","No records");
      intervalValue.dataset.unavailable="";
      partialShown=!data.eventCount && data.partial;
      if (data.eventCount && !localOnly) intervalValue.title=words("无可比基准","No comparable reference");
    }
    if(needsProTier) {
      const choose=addText("button","cq-choose-reference",words("选择 Pro 参考档位以开启估算","Choose Pro reference tier"),recent);
      choose.type="button";
      choose.append(toolIcon("chevron","cq-local-detail-arrow"));
      choose.onclick=()=>openSettings(choose,".cq-local-reference-plan");
    }
    if(primary?.exemptOnly) intervalValue.title=words("自动审核不占周额度","Automatic review uses no weekly quota");
    const partialEstimate=!localOnly && !needsProTier && data.eventCount && (hasBaselines || planMaps || planEstimate?.range || coverageNote) && primary?.partial;
    if (primary && (partialEstimate || primary.range && (data.partial || primary.partial || split?.pending))) {
      const count=(billing ? billing.included : data.models).length;
      let note=coverageNote;
      if (split?.pending) note=[note,words("仅计已确认的套餐用量","Confirmed plan usage only")].filter(Boolean).join(" · ");
      if (!note) note=primary.covered<count
        ? words(`${primary.covered} / ${count} 个模型可估算`,`${primary.covered} / ${count} models estimated`) +
          (data.partial ? words(" · 日志不完整"," · Incomplete logs") : "")
        : words("统计不完整","Incomplete");
      intervalValue.title=note;
      if(partialEstimate || split?.pending || data.partial) addText("small","cq-mini-tag",words("部分","Partial"),intervalValue).title=note;
    }
    if(intervalValue.title)intervalValue.setAttribute("aria-description",intervalValue.title);
    const account = row.account?.mergedFromSync && (row.group?.enabled !== true || row.group.lastError === "SYNC_AUTH_FAILED")
      ? null : row.account;
    const used = account?.usedPercent;
    const sampledStart = Date.parse(account?.sampledStartAt), sampledEnd = Date.parse(account?.sampledEndAt);
    const validBounds = releaseDate(account?.sampledStartAt) && releaseDate(account?.sampledEndAt) &&
      sampledStart >= Date.parse(row.start) && sampledStart < sampledEnd && sampledEnd <= Date.parse(row.end);
    const segments=account?.segments;
    let previousEnd=sampledStart, sum=0;
    const validSegments=validBounds && Array.isArray(segments) && segments.length>0 &&
      Date.parse(segments[0]?.startAt)===sampledStart && segments.every(segment=>{
        const start=Date.parse(segment?.startAt), end=Date.parse(segment?.endAt), amount=segment?.usedPercent;
        if(!releaseDate(segment?.startAt) || !releaseDate(segment?.endAt) || start<previousEnd || start>=end || end>sampledEnd ||
            !Number.isFinite(amount) || amount<0 || amount>100) return false;
        previousEnd=end;
        sum+=amount;
        return true;
      }) && previousEnd===sampledEnd;
    const accountAvailable=!localOnly && validBounds && ["ok","partial"].includes(account?.status) && Number.isFinite(used) && used>=0 &&
      (account.crossReset===true || segments?.length
        ? account.status==="partial" && account.fullWindow!==true && validSegments && Math.abs(sum-used)<=1e-8*Math.max(1,sum)
        : used<=100);
    const peers = billing && row.group?.enabled === true && row.group.lastError !== "SYNC_AUTH_FAILED" &&
      Array.isArray(row.group.members) && validLocalModels(row.group.combined?.models)
      ? row.group.members.filter(member=>member?.isLocal === false && validLocalModels(member.models)) : [];
    const memberTotal=addText("div","cq-member-estimate-total","",heroRow);
    memberTotal.setAttribute("role","img");
    const renderSampling = showWeekly => {
      const label = lastState === "credits" ? "Credits" :
        lastState === "capped" ? words("已达限额","Limit reached") : "";
      if (!showWeekly && !label) return;
      const change = showWeekly ? (used > 0 ? "+" : "") + localPercent(used) : "";
      if (label) {
        const badge=addText("span","cq-account-sampling cq-local-recent-account",label,topRow);
        badge.dataset.coverage=lastState;
        if (showWeekly && used > 0) {
          badge.title=words("账号周额度变化 ","Weekly change ")+change+" pp"+
            (account.status==="partial" ? words("（部分采样）"," (partial samples)") : "");
          badge.setAttribute("aria-description",badge.title);
        }
        return label;
      }
      const coverage=addText("details","cq-account-sampling","",topRow);
      coverage.open=foldStates.get("cq-account-sampling") ?? false;
      const accountRow=addText("summary","cq-local-recent-account","",coverage);
      const sampling=addText("div","cq-account-coverage","",coverage);
      accountRow.title=source.standalone && policy?.website
        ? words("账号周用量变化，可能包含其他客户端","Account weekly usage change, including possible activity on other clients")
        : words("官方周进度实测变化","Measured change in official weekly usage");
      const incomplete = account.status === "partial";
      const measurement = (incomplete ? words("部分实测 ","Partial ") : billing ? words("周实测 ","Week ") : words("实测 ","Measured "))+
        change+(billing ? " pp" : "%");
      accountRow.dataset.coverage = account.hasGaps || account.clockChanged ? "gap" : account.status;
      addText("strong","",measurement,accountRow).dataset.cqMeasured="";
      const sameDay = localDate(new Date(sampledStart)) === localDate(new Date(sampledEnd));
      const sampleTimes=addText("span","","",sampling);
      const notes=[];
      if (account.crossReset===true) {
        notes.push(words("跨周期","Cross-cycle"));
        const hasEarly = account.earlyReset === true || (account.resetAdjusted === true && account.inCycleReset !== true);
        const kinds = [];
        if (account.weeklyReset === true) kinds.push(words("周重置","Weekly"));
        if (hasEarly) kinds.push(words("提前重置","Early"));
        if (account.inCycleReset === true) kinds.push(words("周期内重置","In-cycle"));
        if (kinds.length === 1) {
          notes.push(account.weeklyReset === true
            ? words("周自动重置","Weekly reset")
            : hasEarly ? words("含提前重置","Early reset") : words("含周期内重置","In-cycle reset"));
        } else if (kinds.length > 1) {
          notes.push(words(`含${kinds.join("与")}`, `${kinds.join(" & ")} reset`));
        }
        notes.push(words(`计入 ${account.segments.length} 段`,`${account.segments.length} sampled segments`));
      }
      if (account.status==="partial" && !account.hasGaps && !account.clockChanged) notes.push(words("部分","Partial"));
      if (account.mergedFromSync === true) notes.push(words("含成员采样", "Includes member samples"));
      if (account.clockChanged === true) notes.push(words("仅计时钟回拨后","After clock change only"));
      if (account.hasGaps) notes.push(words("采样有间断","Sampling gaps"));
      if (notes.length) addText("span","",notes.join(" · "),sampling);
      bindClock(()=>{
        const bounds = intervalStamp(account.sampledStartAt,account.sampledEndAt);
        const times = sameDay ? [sampledStart,sampledEnd].map(t=>new Date(t).toLocaleTimeString(navigator.language,timeOptions)).join("–") : bounds;
        sampleTimes.textContent=words("账号采样 ","Account ")+times;
        sampleTimes.title=bounds;
        accountRow.setAttribute("aria-description",[accountRow.title,bounds,...notes].join(" · "));
      });
    };
    const billingLabel = renderSampling(accountAvailable);
    let logQuota;
    const observed = row.logQuota;
    if (!billingLabel && lastState !== "included" && observed && releaseDate(observed.firstAt) && releaseDate(observed.lastAt) &&
        Date.parse(row.start) <= Date.parse(observed.firstAt) && Date.parse(observed.firstAt) <= Date.parse(observed.lastAt) &&
        Date.parse(observed.lastAt) <= Date.parse(row.end) &&
        (observed.latestUsedPercent === null || Number.isFinite(observed.latestUsedPercent) && observed.latestUsedPercent >= 0 && observed.latestUsedPercent <= 100)) {
      logQuota = addText("div", "cq-local-log-quota", "", recent);
      addText("span", "cq-local-metric-label", words("日志末次记录", "Last log reading"), logQuota);
      const used = observed.latestUsedPercent;
      addText("strong", "", used === null ? "—" : words(`周已用 ${localPercent(used)}%`,`${localPercent(used)}% weekly used`), logQuota);
      const context=addText("div","cq-interval-coverage cq-log-context","",logQuota);
      addText("span", "", used === null ? words("读数不一致 · 账号未核验", "Conflicting readings · account unverified") : words("账号未核验", "Account unverified"), context);
      const logTime=addText("span","","",context);
      bindClock(()=>{
        const first = localShortStamp(observed.firstAt), last = localShortStamp(observed.lastAt);
        logTime.title = intervalStamp(observed.firstAt, observed.lastAt);
        logTime.textContent = Date.parse(observed.firstAt) === Date.parse(observed.lastAt) ? last : first === last ? logTime.title : `${first} — ${last}`;
      });
    }
    const methods=addText('details','cq-local-estimate-methods','');methods.hidden=localOnly || !estimate.range;
    const methodsLabel=data.partial || estimate.partial ? words('部分周额度等值','Partial weekly equivalent') : words('全量周额度等值','Full weekly equivalent');
    const methodsSummary=addText('summary','',estimate!==overall ? words('套餐估算明细','Plan estimate details') : billing ? methodsLabel : words('估算明细','Estimate details'),methods);methodsSummary.append(toolIcon("chevron","cq-local-detail-arrow"));
    const methodValues=addText('dl','cq-local-method-values','',methods);
    for(const [label,value] of [[words('加权估算','Weighted est.'),estimate.api ? localEstimateText({range:estimate.api}) : '—'],[words('Token 参考','Token ref.'),estimate.token===null ? '—' : `≈ ${localPercent(estimate.token)}%`]]) {
      const pair=addText('div','','',methodValues);addText('dt','',label,pair);addText('dd','',value,pair);
    }
    if (estimate.accelerated?.hasAccelerated) {
      const parts = [];
      if (estimate.accelerated.ultrafastTokens) parts.push(`Ultrafast ${localPercent(estimate.accelerated.ultrafastShare)}%`);
      if (estimate.accelerated.fastTokens) parts.push(`Fast ${localPercent(estimate.accelerated.fastShare)}%`);
      addText("p", "cq-local-method-note", words(`含加速档倍率：${parts.join(" · ")}`, `Includes speed tiers: ${parts.join(" · ")}`), methods);
    }
    if(partialEstimate && unsupported) addText("p","cq-local-method-note",
      words("未计入缺少倍率的用量","Usage without a speed multiplier is excluded"),methods);
    else if(partialEstimate && estimate.covered<data.models.length) addText("p","cq-local-method-note",
      words("部分模型暂无周额度参考，未计入估算","Models without a weekly reference are excluded"),methods);
    if(estimate.proxy)addText("p","cq-local-method-note",words("部分模型按官方额度比例与 API 等值间接换算","Some models use indirect estimates from official allowance ratios and API equivalents"),methods);
    if(estimate.exemptOnly)addText("p","cq-local-method-note",words("自动审核不占周额度","Automatic review uses no weekly quota"),methods);
    const cacheRate = totals.input ? totals.cache / totals.input * 100 : null;
    const cacheLabel = cacheRate === null ? "—" : `${localPercent(cacheRate)}%`;
    let costRow;
    if (data.eventCount && (billing || !needsProTier)) {
      const support=addText("div",tokenHeadline && !planView ? "cq-local-billing" : "cq-local-highlight-metrics","",recent);
      if (tokenHeadline && !planView) {
        if (split.status) support.textContent = split.status;
        if (split.plan) {
          const line = addText("div", "cq-billing-plan", "", support);
          if (coverageNote) line.title = coverageNote;
          addText("span", "", words("套餐内", "Plan"), line);
          addText("strong", "", split.plan, line);
        }
        costRow=addText("span","cq-local-cost","",support);
        addText("span","","API ",costRow);
      } else {
        if (!tokenHeadline) {
          const tokenCell=addText("span","cq-kpi-cell","",support);
          addText("span","cq-kpi-label",words("总 Tokens","Total tokens"),tokenCell);
          const tokenRow=addText("span","cq-local-total","",tokenCell);
          const totalValue=addText("strong","",compactLocalTokens(totals.tokens).text,tokenRow);
          totalValue.title=`${numberText(totals.tokens)} token`;
        }
        const costCell=addText("span","cq-kpi-cell","",support);
        addText("span","cq-kpi-label",words("API 等值","API equiv."),costCell);
        costRow=addText("span","cq-local-cost","",costCell);
      }
      const costValue=addText("span","cq-price",cost ? `≈ ${moneyText(cost[0])}` : words("未计价","Not priced"),costRow);
      if (cost && cost[1]>cost[0]) addText("span","",` – ${moneyText(cost[1])}`,costValue);
      if (cost) costValue.title=costValue.textContent.slice(2)+" USD";
      if (apiPartial && cost || data.partial) {
        addText("span","cq-local-partial",words("（部分）"," (partial)"),costRow);
        partialShown=!billing && data.partial;
      }
    }
    if (!localOnly && (data.reference?.basis || sliced) && !needsProTier) {
      const models = billing ? [billing, ...peers.map(member=>member.billing)]
        .flatMap(part => validLocalModels(part?.included) ? part.included : []) : row.group?.enabled && row.group.combined?.models;
      const basis = split?.estimate || (validLocalModels(models) ? localQuotaEstimate(models) : estimate);
      const label = billing && (!models.length || sliced && !split?.estimate) ? "" : weeklyBasisText(words, basis);
      if (label) addText("div","cq-weekly-basis",label,recent)
        .toggleAttribute("data-cq-warning",basis.suspect || basis.basis === "unverified");
    }
    let balanceLine;
    if (billing) {
      const {firstAt, lastAt, balanceDrop} = billing;
      const measured = inRange(firstAt) && inRange(lastAt) && firstAt < lastAt && Number.isFinite(balanceDrop);
      if (measured && (balanceDrop !== 0 || lastState === "credits" || lastState === "capped")) {
        const line = addText("div","cq-billing-account","",recent);
        balanceLine = line;
        const label = addText("span","",words("账号 Credits","Account Credits"),line);
        if (billing.partial) addText("small","cq-mini-tag",words("部分","Partial"),label);
        const sign = balanceDrop > 0 ? "−" : balanceDrop < 0 ? "+" : "";
        addText("strong","",sign + localPercent(Math.abs(balanceDrop)),line);
        bindClock(()=>{
          line.title = words("余额净变化 · ","Net balance change · ") + intervalStamp(firstAt*1000,lastAt*1000);
          line.setAttribute("aria-description",line.title);
        });
      }
    }
    if ((panel.cqPeriod==="week" || panel.cqPeriod==="custom" && data.start!==data.end) && !needsProTier) {
      renderLocalDaily(data,result,addText,previousBars,selectedDay,foldStates.get("cq-local-day-models"));
    }
    const rows=addText("div","rows","");
    const inset=addText("div","inset-group","",rows);
    let usageDetails;
    if (data.eventCount) {
      usageDetails=addText("details","cq-local-usage-details","",inset);
      usageDetails.open=foldStates.get("cq-local-usage-details") ?? false;
      const highlights=addText("summary","cq-local-highlights","",usageDetails);
      addText("span","",words("用量明细","Details"),highlights);
      const modelCount = data.models.length > 1 ? words(` · ${data.models.length} 个模型`,` · ${data.models.length} models`) : "";
      const detailSummary=addText("span","cq-local-details-action",words(`缓存命中 ${cacheLabel}`,`Cache hit ${cacheLabel}`) + modelCount,highlights);
      detailSummary.append(toolIcon("chevron","cq-local-detail-arrow"));
      const usageGroup=addText("div","cq-local-usage-group","",usageDetails);
      renderLocalComposition(totals,usageGroup,addText);
      const cacheDetail=words(`缓存命中 ${cacheLabel} · 缓存输入 ${numberText(totals.cache)} token`,
        `Cache hit rate ${cacheLabel} · ${numberText(totals.cache)} cached input tokens`);
      detailSummary.title=cacheDetail;
      usageGroup.querySelector(".cq-local-composition-track").setAttribute("aria-description",cacheDetail);
      const breakdown=addText("div","cq-local-models","",usageDetails);
      renderLocalModelRows(data.models,breakdown,addText);
      const billingDetail = (key,label,value,parent=usageDetails) => {
        const line=addText("div","cq-billing-detail cq-billing-" + key,"",parent);
        addText("span","",label,line);
        addText("span","",value,line);
        return line;
      };
      if (planView && balanceLine) usageDetails.append(balanceLine);
      if (split?.breakdown?.length) {
        const list = addText("div","cq-billing-breakdown","",usageDetails);
        for (const item of split.breakdown) {
          const line = billingDetail(item.key === "pending" ? "pending" : "split-" + item.key, item.label, item.text, list);
          line.dataset.billingPhase = item.key;
          line.dataset.tokens = String(item.tokens);
          line.title = item.key === "pending"
            ? words(`已计入总量，等待余额或额度证据确认 · ${numberText(item.tokens)} token`,
                `Included in total tokens, waiting for balance or quota confirmation · ${numberText(item.tokens)} tokens`)
            : item.key === "exempt"
              ? words(`自动审核不占周额度 · ${numberText(item.tokens)} token`,
                  `Automatic review uses no weekly quota · ${numberText(item.tokens)} tokens`)
              : `${numberText(item.tokens)} token`;
          if (item.key === "plan" && coverageNote) line.title += " · " + coverageNote;
          line.setAttribute("aria-description",line.title);
        }
      }
      if (split && !split.status) {
        const trial=(!sliced || data.reference?.basis!=="unverified" && !coverageNote) && data.reference?.trialApiModels;
        const included=billing.included.filter(item=>item.model!==ui.pricing.quotaExemptModel && item.totalTokens>0);
        if (trial && included.length && !data.partial && included.every(item=>
          Number.isFinite(trial[item.model]) && trial[item.model]>0 && trial[item.model]<1e9 && !item.cacheWriteInputTokens)) {
          const estimate=localQuotaEstimate(included,[new Map(),new Map(Object.entries(trial))]);
          if (estimate.api && !estimate.partial)
            billingDetail("trial",words("套餐周额度试算","Weekly plan trial"),localEstimateText(estimate));
        }
      }
      const detailFoot=addText("div","cq-local-detail-foot","",usageDetails);
      if (!localOnly) {
        const credits=addText("div","cq-local-credits","",detailFoot);
        if (tokenHeadline && !planView) credits.append(costRow);
        const creditRow=addText("div","cq-local-credit-row","",credits);
        const officialUsage=addText("a","cq-official-usage-link",words("查看账号用量","View account usage"),creditRow);
        officialUsage.href="https://chatgpt.com/codex/settings/usage";
        officialUsage.target="_blank";
        officialUsage.rel="noopener noreferrer";
      }
      const reports = addText("div","cq-local-reports","",detailFoot);
      reports.setAttribute("role","group");
      reports.setAttribute("aria-label",words("导出用量","Export usage"));
      const actions = addText("div","cq-local-report-actions","",reports);
      const feedback = addText("span","cq-copy-feedback","",reports);
      feedback.setAttribute("role","status");
      feedback.setAttribute("data-cq-quiet","");
      const modelRecord = row => {
        const pricing = apiPricing([row]);
        return {
          model:row.model, inputTokens:row.inputTokens, cachedInputTokens:row.cachedInputTokens,
          cacheWriteInputTokens:row.cacheWriteKnown === true ? row.cacheWriteInputTokens ?? 0 : null,
          outputTokens:row.outputTokens, totalTokens:row.totalTokens, apiEquivalentUsd:pricing.cost,
          apiEquivalentPartial:pricing.partial || !pricing.cost,
          ...(row.tiers ? {tiers:row.tiers} : {})
        };
      };
      const createReport = () => ({
        intervalStart:row.start, intervalEnd:row.end, timeZone:zone, partial:data.partial,
        apiEquivalentPartial:apiPartial,
        models:data.models.map(modelRecord),
        daily:data.daily?.map(day=>({date:day.date,eventCount:day.eventCount,partial:day.partial,models:day.models.map(modelRecord)})) ?? null
      });
      const copy = addText("button","",words("复制","Copy"),actions);
      copy.setAttribute("aria-label",words("复制摘要","Copy summary"));
      copy.type = "button";
      let copyTimer;
      copy.onclick = async () => {
        const api = cost ? moneyText(cost[0])+(cost[1]>cost[0] ? " – "+moneyText(cost[1]) : "") : words("未计价", "Not priced");
        const text = ["# Codex Usage Card", `${row.start} – ${row.end} · ${zone}`,
          `- Token: ${numberText(totals.tokens)}${data.partial ? words("（部分）"," (partial)") : ""}`,
          `- ${words("API 等值估算","Estimated API equivalent")}: ${api}${apiPartial && cost ? words("（部分）"," (partial)") : ""}`].join("\n");
        try {
          await navigator.clipboard.writeText(text);
          feedback.setAttribute("data-cq-quiet","");
          feedback.removeAttribute("data-cq-warning");
          feedback.textContent=words("已复制","Copied");
          copy.dataset.copied="true";
          copy.replaceChildren(toolIcon("done","cq-copy-done"),document.createTextNode(words("已复制","Copied")));
          clearTimeout(copyTimer);
          copyTimer=setTimeout(()=>{
            if(!copy.isConnected)return;
            delete copy.dataset.copied;
            copy.textContent=words("复制","Copy");
          },1500);
        } catch {
          feedback.removeAttribute("data-cq-quiet");
          feedback.setAttribute("data-cq-warning","");
          feedback.textContent=words("无法写入剪贴板","Clipboard unavailable");
        }
      };
      for (const format of ["CSV","JSON"]) {
        const button = addText("button","",format,actions);
        button.type = "button";
        button.onclick = () => {
          const report = createReport();
          let contents = JSON.stringify(report,null,2);
          if (format === "CSV") {
            const cell = value => {
              const safe = typeof value === "string" && /^\s*[=+@-]/.test(value) ? "'"+value : value;
              return `"${String(safe ?? "").replaceAll('"','""')}"`;
            };
            const rows = [["start","end","day","model","input_tokens","cached_input_tokens","cache_write_input_tokens",
              "output_tokens","total_tokens","api_usd_low","api_usd_high","partial","api_equivalent_partial","time_zone"]];
            const append = (date,partial,models) => {
              for (const model of models.length ? models : [{}]) rows.push([report.intervalStart,report.intervalEnd,date,model.model,
                model.inputTokens,model.cachedInputTokens,model.cacheWriteInputTokens,model.outputTokens,model.totalTokens,
                model.apiEquivalentUsd?.[0],model.apiEquivalentUsd?.[1],partial,model.apiEquivalentPartial,report.timeZone]);
            };
            append("",report.partial,report.models);
            for (const day of report.daily || []) append(day.date,day.partial,day.models);
            contents = "\uFEFF"+rows.map(row=>row.map(cell).join(",")).join("\r\n");
          }
          const url = URL.createObjectURL(new Blob([contents],{type:format === "CSV" ? "text/csv;charset=utf-8" : "application/json"}));
          const link = document.createElement("a");
          link.href = url;
          link.download = `codex-usage-${data.start}-${data.end}.${format.toLowerCase()}`;
          link.click();
          setTimeout(()=>URL.revokeObjectURL(url),60000);
        };
      }
    }
    // Reference coverage never changes which recorded tokens are counted.
    if(excluded && hasBaselines && !sliced && !coverageNote) {
      const tokens = compactLocalTokens(excluded).text;
      addText("p","cq-local-excluded",unsupported ? words(`${tokens} token 未计入周估算`,`${tokens} tokens excluded from weekly estimate`) :
        words(`${tokens} token 无周参考`,`${tokens} tokens without weekly references`),reference.querySelector(".cq-local-weekly-reference"));
    }
    if(unpriced) addText("p","cq-local-excluded",words(`${compactLocalTokens(unpriced).text} token 未计价`,`${compactLocalTokens(unpriced).text} tokens not priced`),reference.querySelector(".cq-local-api-reference"));
    if(missingWrites) addText("p","cq-local-excluded",words("写缓存计数不完整，等值可能偏低。","Cache-write counts are incomplete; equivalent may be understated."),reference.querySelector(".cq-local-api-reference"));
    const missing = issues.filter(issue => issue.affectsTotals);
    status.textContent = data.partial ? words("统计不完整", "Incomplete") : !data.eventCount ? words("无记录", "No records") : "";
    status.title = data.partial ? missing.map(issue=>`${localIssueLabels[issue.code]} ${numberText(issue.count)}`).join(" · ") : "";
    status.toggleAttribute("data-cq-quiet", partialShown || !data.partial);
    status.removeAttribute("data-cq-warning");
    if(logQuota) (usageDetails || result).append(logQuota);
    if (issues.length) {
      const details = addText("details", "cq-local-issues", "", usageDetails || result);
      details.open = foldStates.get("cq-local-issues") ?? false;
      const summary = addText("summary", "", words("统计说明", "Coverage details"), details);
      summary.append(toolIcon("chevron","cq-local-detail-arrow"));
      for (const issue of issues) addText("p", "", `${localIssueLabels[issue.code]}: ${numberText(issue.count)}${issue.missingTokens ? ` · ${numberText(issue.missingTokens)} token` : ""}${issue.dateUnknown ? words("（日期未知）", " (date unknown)") : ""}`, details);
    }
    renderSyncMembers(ui, {
      panel, result, foldStates, shares, hasBaselines, addText, row, inset, memberTotal, planMaps:memberMaps,
    });
    panel.cqClearMembers = () => {
      const fold = inset.querySelector(".cq-group-usage");
      if (fold) {
        ui.motion.hideRefreshMessage(fold);
        fold.remove();
        if (!inset.childElementCount) rows.remove();
        scheduleMembers();
      }
      memberTotal.remove();
      if (account?.mergedFromSync === true) {
        recent.querySelector(".cq-account-sampling")?.remove();
        renderSampling(false);
        localDetailBodies(recent);
      }
    };
    panel.cqUpdateMembers = (fold, interval) => {
      if (interval.start !== row.start || interval.end !== row.end || !fold.parentElement) return;
      const staging = document.createElement("div");
      renderSyncMembers(ui, {panel, result, foldStates:new Map([["cq-group-usage",true]]), shares:new Map(),
        hasBaselines, addText, row:interval, inset:staging, memberTotal, planMaps:memberMaps});
      const body = panel.querySelector(".cq-local-body");
      const top = body.scrollTop;
      const focused = fold.contains(document.activeElement) ? document.activeElement : null;
      const next = staging.firstElementChild;
      if (next) {
        ui.motion.hideRefreshMessage(fold);
        fold.replaceWith(next);
        localDetailBodies(inset);
      } else panel.cqClearMembers();
      ui.layout.positionPopover();
      body.scrollTop = top;
      restoreMemberFocus(panel, focused, next);
    };
    if (!inset.childElementCount) rows.remove();
    localDetailBodies(result);
    panel.cqSyncFooterScroll?.();
    reference.querySelector(".cq-local-weekly-reference").after(methods);
    if (memberFocus) {
      restoreMemberFocus(panel, memberFocus, result.querySelector(".cq-group-usage"));
      // Restoring keyboard focus must not reopen the breakdown on a full refresh.
      ui.motion.hideRefreshMessage(result);
    } else if (resultFocus) {
      (result.querySelector(resultFocus) || panel.querySelector(".cq-local-refresh"))?.focus({preventScroll:true});
    }
    });
    scheduleMembers();
  };

  const openLocalUsage = opener => {
    const popup = document.getElementById("codex-quota-popover");
    if (!popup) return;
    let panel = document.getElementById("cq-local-usage");
    if (panel) return panel;
    panel = document.createElement("section");
    panel.id = "cq-local-usage";
    Object.defineProperties(panel,{
      cqPeriod:{get:()=> (displayedUsage || usageRequest)?.period},
      cqAppliedInterval:{get:()=> (displayedUsage || usageRequest)?.range},
      cqPendingUsage:{get:()=> localUsageTimer ? usageRequest : null},
    });
    panel.className = compactClass; panel.cqOpener = opener;
    panel.setAttribute("role", "region");
    panel.setAttribute("aria-labelledby", "cq-local-title");
    panel.innerHTML = `<header><h2 id="cq-local-title"></h2></header>
      <div class="cq-local-periods" role="group"><span class="cq-local-period-marker" aria-hidden="true"></span><button type="button" data-period="hour"></button><button type="button" data-period="today"></button><button type="button" data-period="week"></button><button type="button" data-period="custom" aria-controls="cq-interval-controls" aria-expanded="false"></button></div>
      <form id="cq-interval-controls" class="cq-interval-controls" hidden>
        <div class="cq-interval-presets" role="group"></div><div class="cq-interval-presets" role="group"></div>
        <div class="cq-interval-endpoints">
          <div class="cq-interval-endpoint"><div class="cq-interval-heading"><label for="cq-interval-start-date"></label><button type="button" data-date-field="intervalStart"></button></div><input id="cq-interval-start-date" name="intervalStart" type="text" placeholder="YYYY-MM-DD" autocomplete="off" inputmode="numeric" required><input name="intervalStartTime" type="text" placeholder="HH:mm:ss" autocomplete="off" inputmode="numeric" required></div>
          <div class="cq-interval-endpoint"><div class="cq-interval-heading"><label for="cq-interval-end-date"></label><button type="button" data-date-field="intervalEnd"></button></div><input id="cq-interval-end-date" name="intervalEnd" type="text" placeholder="YYYY-MM-DD" autocomplete="off" inputmode="numeric" required><input name="intervalEndTime" type="text" placeholder="HH:mm:ss" autocomplete="off" inputmode="numeric" required></div>
          <div class="cq-interval-actions"><output></output><button type="submit"></button></div>
        </div>
      </form>
      <div class="cq-local-result" role="region" aria-busy="false"></div><p class="cq-local-status" role="status"></p>
      <footer class="cq-local-footer" hidden><span class="cq-footer-status"><i class="cq-footer-dot" aria-hidden="true"></i><span class="cq-local-result-stamp"></span></span><span class="cq-local-version"></span></footer>
      <section class="cq-reference-pane" hidden><div class="cq-reference-links"></div><div class="cq-reference-status-row"><p class="cq-local-reference-status" role="status"></p><button type="button" class="cq-reference-retry" hidden></button></div><details class="cq-local-reference"><summary></summary><p></p></details></section>`;
    const body=document.createElement("div");body.className="cq-local-body";
    const readError = document.createElement("div");
    readError.className="cq-local-read-error";
    readError.hidden=true;
    readError.innerHTML='<span role="status"></span><button type="button"></button>';
    readError.querySelector("button").textContent=words("重试","Retry");
    body.append(panel.querySelector("form"),readError,panel.querySelector(".cq-local-result"),panel.querySelector(".cq-local-status"));
    panel.querySelector(".cq-local-periods").after(body);
    const footer=panel.querySelector(".cq-local-footer");
    footer.querySelector(".cq-local-version").textContent=`v${__codexQuotaBuild.version}`;
    panel.cqSyncFooterScroll=()=>{
      if(!footer.isConnected)return;
      footer.toggleAttribute("data-cq-scrolled",body.scrollHeight-body.clientHeight-body.scrollTop>1);
    };
    body.addEventListener("scroll",panel.cqSyncFooterScroll,{passive:true});
    panel.addEventListener("toggle",panel.cqSyncFooterScroll,true);
    panel.querySelector("h2").textContent = localOnly ? words("仅本机统计", "Local data only") : words("本机用量", "Local usage");
    const tag = document.createElement("span");tag.className = "cq-local-estimate-tag";tag.setAttribute("role","status");
    panel.querySelector("h2").after(tag);
    const refresh = document.createElement("button");refresh.type="button";refresh.className="cq-local-refresh";
    refresh.title = words("刷新本机日志", "Refresh local logs");refresh.setAttribute("aria-label",refresh.title);
    refresh.addEventListener("pointerenter",syncLocalClock);
    refresh.addEventListener("focus",syncLocalClock);
    refresh.append(toolIcon("refresh", ""));refresh.onclick=()=>{
      const glyph=refresh.firstElementChild;
      move(glyph,{transform:["rotate(0deg)","rotate(360deg)"]},{duration:.52,ease:[.3,.8,.3,1]},()=>{
        glyph.style.removeProperty("transform");
        queueMicrotask(()=>{if(panel.isConnected)syncLocalRefresh(panel);});
      });
      requestLocalUsage(panel);
    };
    const settings = document.createElement("button"); settings.type = "button"; settings.className = "cq-settings-button";
    settings.append(toolIcon("settings", "")); settings.onclick = () => openSettings(settings);
    panel.querySelector("header").append(refresh,settings); syncReleaseUI();
    panel.querySelector(".cq-local-result").setAttribute("aria-label", words("用量统计结果", "Usage statistics results"));
    panel.querySelector("details p").textContent = words(
      "估算按 API 费率和速度档位加权，Token 占比仅供对照。",
      "Estimates use API rates and speed tiers. Token shares are for comparison.");
    const retryRef=panel.querySelector(".cq-reference-retry");
    retryRef.textContent=words("重试","Retry");
    retryRef.onclick=()=>{
      if (localUsageTimer) return;
      retryRef.disabled=true;
      retryRef.textContent=words("刷新中…","Refreshing…");
      if(!localOnly && !globalThis.__codexQuotaOfficialPayload?.planName) ui.official.requestOfficialData();
      requestLocalUsage(panel,{refreshReference:true});
    };
    const reference=panel.querySelector(".cq-local-reference"), explanation=reference.querySelector("p");
    const referenceText=(tag,className,text,parent=reference)=>{const node=document.createElement(tag);node.className=className;node.textContent=text;parent.append(node);return node;};
    const weeklyReference=referenceText("section","cq-local-reference-section cq-local-weekly-reference","");
    const weeklyHeading=referenceText("div","cq-local-reference-heading","",weeklyReference);
    referenceText("strong","",words("模型", "Model"),weeklyHeading);
    referenceText("span","","Tokens",weeklyHeading);
    referenceText("span","cq-baseline-usd","USD",weeklyHeading).hidden=true;
    weeklyHeading.hidden=true;
    const baselineTable=referenceText("dl","cq-local-baselines","",weeklyReference);
    const links=panel.querySelector(".cq-reference-links");
    const planRow=document.createElement("label");
    planRow.className="cq-setting-row";
    planRow.textContent=words("Pro 参考档位","Pro reference tier");
    panel.cqReferenceRow=planRow;
    planRow.hidden=globalThis.__codexQuotaOfficialPayload?.planName?.toLowerCase()!=="pro";
    const planChoice=referenceText("select","cq-local-reference-plan","",planRow);
    planChoice.setAttribute("aria-label",words("Pro 参考套餐", "Pro reference tier"));
    panel.cqPlanStatus=document.createElement("p");
    panel.cqPlanStatus.className="cq-plan-save-status";
    panel.cqPlanStatus.setAttribute("role","status");
    for(const [value,label] of [["",words("请选择", "Select tier")],["pro100","Pro $100"],["pro200","Pro $200"],["pro500","Pro $500"]]) {
      const option=document.createElement("option");option.value=value;option.textContent=label;
      if(!value){option.disabled=true;option.hidden=true;}
      planChoice.append(option);
    }
    planChoice.value=ui.pricing.localReferencePlan;
    planChoice.onchange=()=>{
      panel.cqPlanStatus.textContent="";
      requestLocalUsage(panel,{saveReferencePlan:true});
    };
    referenceText("section","cq-local-reference-section cq-local-api-reference","");
    links.append(reference);
    const referenceSummary=reference.querySelector("summary");
    referenceText("span","",words("ModelDial 周基准","ModelDial weekly baseline"),referenceSummary);
    referenceText("span","cq-modeldial-status","",referenceSummary);
    referenceSummary.append(toolIcon("chevron","cq-local-detail-arrow"));
    const modeldial=referenceText("a","cq-modeldial-link",words("查看 ModelDial","View ModelDial"),reference);
    modeldial.href="https://modeldial.com/subscriptions?period=week&view=insights";
    modeldial.target="_blank";modeldial.rel="noopener noreferrer";
    const pricing=referenceText("a","cq-local-price-link","",links);
    pricing.href="https://developers.openai.com/api/docs/pricing";
    pricing.target="_blank";pricing.rel="noopener noreferrer";
    referenceText("span","",words("OpenAI API 价格","OpenAI API pricing"),pricing);
    referenceText("span","cq-local-price-date",localApiPriceCheckedAt.replaceAll("-","."),pricing);
    pricing.append(toolIcon("chevron","cq-local-detail-arrow"));
    const caveats=referenceText("details","cq-local-caveats","");
    const caveatSummary=referenceText("summary","",words("口径与限制", "Scope and limitations"),caveats);
    caveatSummary.append(toolIcon("chevron","cq-local-detail-arrow"));caveats.append(explanation);
    referenceText("p","",localOnly
      ? words("本机日志可能含旧账号或导入记录。", "Local logs may include old accounts or imported records.")
      : words("仅统计可确认属于当前账号的本机记录。", "Only local records verified for this account are counted."),caveats);
    const form=panel.querySelector(".cq-interval-controls");
    form.tabIndex=-1;
    const periods=[...panel.querySelectorAll("[data-period]")];
    const custom=panel.querySelector('[data-period="custom"]');
    panel.cqSyncPeriod=()=>{
      const busy = panel.querySelector(".cq-local-result").getAttribute("aria-busy")==="true" && panel.cqPendingUsage?.period;
      for (const button of periods) {
        button.setAttribute("aria-pressed",String(button.dataset.period===(form.hidden ? panel.cqPeriod : "custom")));
        if (button.dataset.period===busy) button.setAttribute("aria-busy","true");
        else button.removeAttribute("aria-busy");
      }
      syncLocalPeriod(panel);
    };
    panel.cqSetIntervalEditor=open=>{
      const restoreFocus=!open && form.contains(document.activeElement);
      form.hidden=!open;
      const resultNode=panel.querySelector(".cq-local-result");
      resultNode.hidden=open;
      panel.querySelector(".cq-local-status").hidden=open;
      panel.querySelector(".cq-local-estimate-tag").hidden=open;
      const footerNode=panel.querySelector(".cq-local-footer");
      if(footerNode)footerNode.hidden=open || !resultNode.dataset.loaded;
      custom.setAttribute("aria-expanded",String(open));
      panel.querySelector(".cq-range-dates")?.setAttribute("aria-expanded",String(open));
      panel.cqSyncPeriod();
      syncLocalRefresh(panel);
      panel.cqSyncFooterScroll?.();
      scheduleMembers();
      if(restoreFocus)custom.focus({preventScroll:true});
    };
    const choose = (period, range = panel.cqAppliedInterval, focusEditor = false) => {
      panel.cqCloseCalendar?.(false);
      if(period==="custom") {
        const open=form.hidden;
        animateLocalLayout(panel,()=>{
          panel.cqSetIntervalEditor(open);
          if(open)panel.cqSetInterval(range);
        });
        if(open) {
          if(focusEditor) form.elements.intervalStart.focus({preventScroll:true});
          else if(!panel.contains(document.activeElement) || document.activeElement.closest(".cq-local-result"))
            form.focus({preventScroll:true});
        }
        else if(((panel.cqBillingDirty && panel.cqPeriod !== "custom") || localUsagePlanStale() || panel.cqReferenceDirty) && !localUsageTimer) requestLocalUsage(panel);
        return;
      }
      requestLocalUsage(panel,{period,select:true});
    };
    panel.cqEditInterval=(range,focusEditor=false)=>choose("custom",range,focusEditor);
    for(const button of periods) {
      button.textContent={hour:words("10 分钟","10 min"),today:words("今日","Today"),week:words("本周期","Cycle"),custom:words("自选","Custom")}[button.dataset.period];
      if(button.dataset.period==="week")button.title=words("从上次重置开始统计；无重置记录时从本地周一开始","Starts from the last reset; falls back to Monday in local time");
      button.onclick=event=>choose(button.dataset.period,undefined,event.detail===0);
    }
    installLocalDetails(panel);
    panel.addEventListener("toggle", scheduleMembers, true);
    popup.append(panel);
    ui.layout.applyHostTheme(panel, ui.layout.getHostTheme());
    syncReleaseUI();
    installIntervalControls(panel);
    installLocalCalendar(panel);
    choose("today");
    return panel;
  };

  const resetLocalUsage = () => {
    clearTimeout(localUsageTimer); localUsageTimer = usageRequest = displayedUsage = null;
    clearTimeout(memberTimer); memberTimer = memberRequestId = null;
    sparkbarResetScope = globalThis.__codexQuotaSessionScope;
    sparkbar = null;
    sparkbarRequestId = null;
    renderSparkbar();
    document.getElementById("cq-local-usage")?.remove();
    delete globalThis.__codexQuotaLocalUsageRange;
  };

  return {
    get readingUsage() { return !!localUsageTimer; },
    get estimateIssue() { return currentDisplay() ? displayedUsage.estimateIssue : ""; },
    get localUsagePlanStale() { return localUsagePlanStale(); },
    syncLocalRefresh, warmSparkbar, showSparkbarSummary, requestLocalUsage, showPendingUsage, sparkbarPlanKey,
    sparkbarDays, renderSparkbar, openLocalUsage,
    get sparkbar() { return sparkbar; },
    resetLocalUsage, scheduleMembers,
    invalidateMembers() {
      // A pre-revocation reply can still supply local statistics, never group data.
      invalidatedGroupRequest = usageRequest?.id;
      memberRequestId = null;
      document.getElementById("cq-local-usage")?.cqClearMembers?.();
    },
    stopMembers() {
      clearTimeout(memberTimer);
      document.removeEventListener("visibilitychange", scheduleMembers);
    },
    resumeSparkbar() { sparkbarResetScope = null; },
    cancelSparkbarRequest() { sparkbarRequestId = null; },
  };
}
