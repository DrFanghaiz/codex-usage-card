export function createOfficialQuota(ui) {
  const {localOnly, requestEpoch} = ui;
  const {syncInlineAlert, pruneInlineQueue, checkAlerts} = ui.alerts;
  const {staleAfterMs, failureRetryMs, words} = ui.config;
  const {settingsLayout} = ui.motion;
  const {sanitizeNetworkDiagnosis} = ui.settings;
  const {warmSparkbar, requestLocalUsage} = ui.usage;

  let quotaRetryTimer;
  const requestTimers = new Map();
  const adaptiveRefreshDelayMs = (now = Date.now()) => {
    const sinceInteraction = now - Number(globalThis.__codexQuotaLastInteractionAt || 0);
    if (sinceInteraction <= staleAfterMs) return 2 * 60 * 1000;
    if (sinceInteraction <= 60 * 60 * 1000) return staleAfterMs;
    const sinceUsageActivity = now - Number(globalThis.__codexQuotaLastUsageActivityAt || 0);
    if (sinceUsageActivity <= staleAfterMs) return staleAfterMs;
    if (sinceInteraction <= 4 * 60 * 60 * 1000) return 15 * 60 * 1000;
    return 30 * 60 * 1000;
  };

  const quotaUsageFingerprint = (data) => JSON.stringify((data?.windows || []).map(window => [window.label, window.usedPercent]).sort(([a], [b]) => a.localeCompare(b)));

  const officialPresentation = (data) => {
    const planName = typeof data?.planName === "string" ? data.planName.trim().toLowerCase() : "";
    const windows = Array.isArray(data?.windows) ? data.windows : [];
    const valid = planName && windows.length > 0 && windows.every((window) =>
      typeof window?.label === "string" &&
      Number.isFinite(window?.usedPercent) && window.usedPercent >= 0 && window.usedPercent <= 100 &&
      Number.isFinite(window?.resetAt) && window.resetAt >= 0);
    if (!valid) return null;
    const fiveHour = windows.find((window) => window.label === "5h");
    const weekly = windows.find((window) => window.label === "Weekly");
    if (planName === "plus" && windows.length === 2 && fiveHour && weekly) {
      return {kind: "plus-x", planName, planLabel: "Plus", windows: [weekly, fiveHour], fiveHour, weekly};
    }
    if (windows.length === 1 && weekly) {
      return {kind: "weekly", planName, planLabel: planName === "pro" ? "Pro" : "", windows, weekly};
    }
    return {kind: "fallback", planName, windows};
  };

  const quotaErrorCode = () => globalThis.__codexQuotaOfficialErrorCode || (globalThis.__codexQuotaOfficialError ? "UNAVAILABLE" : null);

  const quotaTiming = () => ({
    lastSuccessAt: Number(globalThis.__codexQuotaOfficialLastSuccessAt || 0),
    nextAttemptAt: Number(globalThis.__codexQuotaOfficialNextAutoAttemptAt || 0),
    cooldownUntil: Number(globalThis.__codexQuotaOfficialCooldownUntil || 0),
  });

  const syncQuotaRetry = () => {
    clearTimeout(quotaRetryTimer);
    const status = document.getElementById("cq-quota-retry");
    if (!status) return;
    const seconds = Math.ceil((quotaTiming().cooldownUntil-Date.now()) / 1000);
    if (seconds<=0) {
      if(!status.hidden) settingsLayout(status.parentElement, () => { status.hidden=true; });
      return;
    }
    if (document.visibilityState !== "visible" || status.parentElement.closest("[hidden],[inert]") || !status.closest(":popover-open")) return;
    const reason = globalThis.__codexQuotaOfficialRetryReason;
    const code = quotaErrorCode();
    const label = code === "NETWORK_CONFIG_INVALID"
      ? words("网络代理配置无效或不兼容（不支持 IPv6 字面地址），请运行 configure_network.ps1 更换或切回系统网络", "Network proxy config invalid or unsupported (IPv6 literals disallowed); run configure_network.ps1 to update")
      : reason === "server" ? words("官方要求等待", "Server cooldown") : reason === "network" ? words("网络故障", "Network error") : words("官方额度暂不可用", "Official quota unavailable");
    const duration = seconds < 60 ? words(`${seconds} 秒`, `${seconds}s`) : words(`${Math.ceil(seconds/60)} 分钟`, `${Math.ceil(seconds/60)} min`);
    const text=words(`${label} · ${duration}后重试`, `${label} · Retry in ${duration}`);
    if(status.hidden) settingsLayout(status.parentElement, () => { status.textContent=text; status.hidden=false; });
    else status.textContent=text;
    quotaRetryTimer = setTimeout(syncQuotaRetry, 1000);
  };

  const recordQuotaInteraction = () => {
    const now = Date.now();
    globalThis.__codexQuotaLastInteractionAt = now;
    const {lastSuccessAt} = quotaTiming();
    if (!lastSuccessAt || quotaErrorCode()) return;
    globalThis.__codexQuotaOfficialNextAutoAttemptAt = lastSuccessAt + adaptiveRefreshDelayMs(now);
  };

  const clearQuotaRequest = (kind) => {
    clearTimeout(requestTimers.get(kind));
    requestTimers.delete(kind);
    const prefix = "__codexQuotaOfficial";
    delete globalThis[prefix + "RequestId"];
    delete globalThis[prefix + "RequestDeadline"];
  };

  const armRequestTimeout = (kind) => {
    clearTimeout(requestTimers.get(kind));
    requestTimers.delete(kind);
    const prefix = "__codexQuotaOfficial";
    const requestId = globalThis[prefix + "RequestId"];
    if (!requestId || ui.disposed) return;
    const remaining = Number(globalThis[prefix + "RequestDeadline"] || 0) - Date.now();
    if (remaining <= 0) {
      clearQuotaRequest(kind);
      const receive = globalThis.__codexQuotaUpdateOfficial;
      receive({errorCode: "REQUEST_TIMEOUT"});
      return;
    }
    requestTimers.set(kind, setTimeout(() => armRequestTimeout(kind), remaining));
  };

  const beginQuotaRequest = (kind) => {
    const prefix = "__codexQuotaOfficial";
    const requestId = `${requestEpoch}-${++ui.requestSequence}`;
    globalThis[prefix + "RequestId"] = requestId;
    globalThis[prefix + "RequestDeadline"] = Date.now() + 25000;
    globalThis[prefix + "NeedsData"] = true;
    armRequestTimeout(kind);
    return requestId;
  };

  const acceptQuotaResponse = (kind, requestId) => {
    const pendingId = globalThis.__codexQuotaOfficialRequestId;
    if ((pendingId || requestId != null) && requestId !== pendingId) return false;
    const deadline = globalThis.__codexQuotaOfficialRequestDeadline;
    if (pendingId && Date.now() >= deadline) { armRequestTimeout(kind); return false; }
    clearQuotaRequest(kind);
    return true;
  };

  const requestOfficialData = () => {
    if (localOnly || globalThis.__codexQuotaOfficialNeedsData === true) return;
    const now = Date.now();
    const cooldownUntil = Number(globalThis.__codexQuotaOfficialCooldownUntil || 0);
    if (now < Math.max(cooldownUntil, Number(globalThis.__codexQuotaOfficialNextAutoAttemptAt || 0))) return;
    console.info("__codexQuotaOfficialRequest__", beginQuotaRequest("official"));
  };

  const refreshStaleData = () => {
    const {nextAttemptAt, cooldownUntil} = quotaTiming();
    const nextAt = Math.max(nextAttemptAt, cooldownUntil);
    if (nextAt > 0 && Date.now() >= nextAt) {
      requestOfficialData();
      return;
    }
    scheduleAutoRefresh();
  };

  const scheduleAutoRefresh = () => {
    clearTimeout(globalThis.__codexQuotaAutoRefreshTimer);
    globalThis.__codexQuotaAutoRefreshTimer = null;
    if (localOnly || document.visibilityState !== "visible") return;
    const loaded = globalThis.__codexQuotaOfficialLoaded === true;
    if (!loaded) return;
    const {lastSuccessAt, nextAttemptAt, cooldownUntil} = quotaTiming();
    const fallbackNextAt = lastSuccessAt ? lastSuccessAt + adaptiveRefreshDelayMs() : 0;
    const networkNextAt = Math.max(nextAttemptAt || fallbackNextAt, cooldownUntil);
    const now = Date.now();
    if (!Number.isFinite(networkNextAt) || !networkNextAt) return;
    globalThis.__codexQuotaAutoRefreshTimer = setTimeout(() => {
      globalThis.__codexQuotaAutoRefreshTimer = null;
      if (document.visibilityState !== "visible") return;
      refreshStaleData();
    }, Math.min(2147483647, Math.max(1000, networkNextAt - now)));
  };

  const installAutoRefresh = () => {
    const previous = globalThis.__codexQuotaAutoRefreshHandler;
    if (typeof previous === "function") {
      window.removeEventListener("focus", previous);
      document.removeEventListener("visibilitychange", previous);
    }
    if (localOnly) { scheduleAutoRefresh(); return; }
    const handler = () => {
      if (document.visibilityState !== "visible") {
        clearTimeout(globalThis.__codexQuotaAutoRefreshTimer);
        globalThis.__codexQuotaAutoRefreshTimer = null;
        return;
      }
      armRequestTimeout("official");
      recordQuotaInteraction("official");
      refreshStaleData();
    };
    globalThis.__codexQuotaAutoRefreshHandler = handler;
    window.addEventListener("focus", handler);
    document.addEventListener("visibilitychange", handler);
    armRequestTimeout("official");
    if (document.visibilityState === "visible") recordQuotaInteraction("official");
    scheduleAutoRefresh();
  };

  globalThis.__codexQuotaNetworkChanged = generation => {
    if (ui.disposed || !Number.isSafeInteger(generation) || generation <= (globalThis.__codexQuotaNetworkGeneration || 0)) return;
    globalThis.__codexQuotaNetworkGeneration = generation;
    if (localOnly || globalThis.__codexQuotaOfficialRetryReason !== "network") return;
    globalThis.__codexQuotaOfficialCooldownUntil = 0;
    globalThis.__codexQuotaOfficialNextAutoAttemptAt = Date.now();
    syncQuotaRetry();
    scheduleAutoRefresh();
  };

  globalThis.__codexQuotaUpdateOfficial = (data, requestId) => {
    if (!acceptQuotaResponse("official", requestId)) return;
    const previous = globalThis.__codexQuotaOfficialPayload;
    const previousTurnPlan = previous?.planName;
    if (data && Object.hasOwn(data, "network")) globalThis.__codexQuotaNetworkDiagnosis = sanitizeNetworkDiagnosis(data.network);
    const awaitingSession = globalThis.__codexQuotaAwaitingFreshSession;
    globalThis.__codexQuotaOfficialNeedsData = false;
    globalThis.__codexQuotaOfficialLoaded = true;
    const now = Date.now();
    if (Number.isSafeInteger(data?.networkGeneration)) {
      if (data.retryReason === "network" && data.networkGeneration < (globalThis.__codexQuotaNetworkGeneration || 0)) {
        globalThis.__codexQuotaOfficialCooldownUntil = 0;
        globalThis.__codexQuotaOfficialNextAutoAttemptAt = now;
        scheduleAutoRefresh();
        return;
      }
      globalThis.__codexQuotaNetworkGeneration = Math.max(data.networkGeneration, globalThis.__codexQuotaNetworkGeneration || 0);
    }
    if (data && !data.errorCode && !data.error && officialPresentation(data)) {
      globalThis.__codexQuotaAwaitingFreshSession = false;
      const fingerprint = quotaUsageFingerprint(data);
      const previousFingerprint = globalThis.__codexQuotaOfficialUsageFingerprint;
      if (previousFingerprint && previousFingerprint !== fingerprint) {
        globalThis.__codexQuotaLastUsageActivityAt = now;
      }
      globalThis.__codexQuotaOfficialUsageFingerprint = fingerprint;
      globalThis.__codexQuotaOfficialPayload = data;
      pruneInlineQueue();
      syncInlineAlert();
      void checkAlerts("official", data);
      const changedPlan = previousTurnPlan !== data.planName;
      if (changedPlan) ui.turns.resetTurnUsage();
      const local = document.getElementById("cq-local-usage");
      const result = local?.querySelector(".cq-local-result");
      if (result && (local.cqPendingUsage?.period ?? local.cqPeriod) !== "custom") {
        const capped = windows => windows.filter(w => w.usedPercent === 100).map(w => w.label).sort().join(",");
        const limits = capped(data.windows);
        const prevWindows = previous?.windows || [];
        const resetOrDrop = prevWindows.length > 0 && data.windows.some(w => {
          const prev = prevWindows.find(p => p.label === w.label);
          return prev && (Math.abs(w.resetAt - prev.resetAt) > 1 || w.usedPercent < prev.usedPercent);
        });
        // The panel's evidence check already watches for balance changes under a steady cap.
        if (limits !== capped(prevWindows) || resetOrDrop)
          local.cqBillingDirty = true;
      }
      const panelVisible = Boolean(result && !local.hidden && !result.hidden && local.closest(":popover-open"));
      const settings = document.getElementById("cq-settings");
      const settingsVisible = Boolean(settings && !settings.hidden && settings.closest(":popover-open"));
      if (result?.dataset.loaded && ui.usage.readingUsage && ui.usage.localUsagePlanStale)
        ui.usage.showPendingUsage(local);
      if (result && !ui.usage.readingUsage &&
          ((local.cqBillingDirty && local.cqPeriod !== "custom" && panelVisible) ||
           (ui.usage.localUsagePlanStale && (panelVisible || settingsVisible))))
        requestLocalUsage(local);
      globalThis.__codexQuotaOfficialErrorCode = null;
      globalThis.__codexQuotaOfficialError = null;
      globalThis.__codexQuotaOfficialLastSuccessAt = now;
      globalThis.__codexQuotaOfficialNextAutoAttemptAt = now + adaptiveRefreshDelayMs(now);
      globalThis.__codexQuotaOfficialCooldownUntil = 0;
      delete globalThis.__codexQuotaOfficialRetryReason;
    } else {
      globalThis.__codexQuotaOfficialErrorCode = data?.errorCode || "UNAVAILABLE";
      globalThis.__codexQuotaOfficialError = null;
      const retrySeconds = Number(data?.retryAfterSeconds);
      const retryMs = Number.isFinite(retrySeconds) && retrySeconds > 0
        ? Math.max(failureRetryMs, retrySeconds * 1000)
        : failureRetryMs;
      const retryAt = typeof data?.retryAt === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?Z$/.test(data.retryAt) ? Date.parse(data.retryAt) : NaN;
      const deadline = Number.isFinite(retryAt) ? Math.max(now,retryAt) : now + retryMs;
      globalThis.__codexQuotaOfficialNextAutoAttemptAt = deadline;
      globalThis.__codexQuotaOfficialCooldownUntil = deadline;
      globalThis.__codexQuotaOfficialRetryReason = data?.retryReason || (data?.errorCode === "RATE_LIMITED" ? "server" : null);
    }
    syncQuotaRetry();
    if (awaitingSession && !globalThis.__codexQuotaAwaitingFreshSession) {
      ui.usage.resumeSparkbar();
      ui.layout.installLayout();
    }
    if (!localOnly && previousTurnPlan !== globalThis.__codexQuotaOfficialPayload?.planName) warmSparkbar();
    scheduleAutoRefresh();
  };

  return {
    syncQuotaRetry, requestOfficialData, clearQuotaRequest, installAutoRefresh,
    cancelTimers() {
      clearTimeout(quotaRetryTimer);
      for (const timer of requestTimers.values()) clearTimeout(timer);
    },
  };
}
