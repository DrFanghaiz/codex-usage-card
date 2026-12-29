import { releaseDate } from "./config.js";

export const releaseVersion = value => {
  if (typeof value !== "string" || !/^(0|[1-9]\d{0,9})\.(0|[1-9]\d{0,9})\.(0|[1-9]\d{0,9})$/.test(value)) return null;
  const parts=value.split(".").map(Number);return parts.every(part=>part<=2147483647)?parts:null;
};

export const builtinUpdateProxies = ["gh-proxy.com", "gh-proxy.org", "ghfast.top"];

export const normalizeCustomUpdateProxy = raw => {
  if (typeof raw !== "string") return null;
  const value = raw.trim();
  if (!value || value.length > 256 || /[?#\\]/.test(value) || /[\u0000-\u001f\u007f]/.test(value)) return null;
  if (value.split("/").slice(0, 3).some(part => part.includes("@"))) return null;
  try {
    const uri = new URL(value);
    if (uri.protocol !== "https:" || !uri.hostname || uri.hostname.startsWith("[") || uri.username || uri.password) return null;
    return value.replace(/\/+$/, "");
  } catch { return null; }
};

export const normalizeUpdateSettings = raw => {
  if (!raw || typeof raw !== "object") {
    return {route: "auto", proxy: builtinUpdateProxies[0], customProxy: null, revision: 0, warningCode: null, fallbackDirect: false, trustedFallback: false};
  }
  const route = ["auto", "direct", "proxy"].includes(raw.route) ? raw.route : "direct";
  const customProxy = normalizeCustomUpdateProxy(raw.customProxy);
  let proxy = raw.proxy === "custom" || builtinUpdateProxies.includes(raw.proxy) ? raw.proxy : builtinUpdateProxies[0];
  if (proxy === "custom" && !customProxy) proxy = builtinUpdateProxies[0];
  const revision = Number.isSafeInteger(raw.revision) && raw.revision >= 0 ? raw.revision : 0;
  const warningCode = typeof raw.warningCode === "string" && raw.warningCode ? raw.warningCode : null;
  const fallbackDirect = raw.fallbackDirect === true;
  const trustedFallback = raw.trustedFallback === true;
  return {route, proxy, customProxy, revision, warningCode, fallbackDirect, trustedFallback};
};

export const sanitizeUpdateDiagnosis = raw => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const stages = new Set(["idle", "github_api", "policy_api", "tag_api", "manifest_raw", "manifest_release",
    "required_reverify", "local_state", "installer_download", "archive_download", "verify", "install"]);
  const routes = new Set(["direct_api", "direct_raw", "direct_release", "direct_github", "proxy_builtin", "proxy_custom", "none"]);
  const sources = new Set(["github-api", "github-raw-manifest", "github-release-manifest", "cache", "none"]);
  const categories = new Set(["OK", "DNS_FAILED", "TLS_FAILED", "TIMEOUT", "CONNECTION_FAILED", "PROXY_ERROR",
    "RATE_LIMITED", "INVALID_RESPONSE", "MANIFEST_SIGNATURE_INVALID", "LOCAL_IO_ERROR", "REQUIRED_REVERIFY_FAILED"]);
  const details = new Set(["MANIFEST_TRUST_UNCONFIGURED", "MANIFEST_SIGNATURE_INVALID", "MANIFEST_KEY_REVOKED",
    "MANIFEST_KEY_EXPIRED", "MANIFEST_ROLLBACK", "MANIFEST_EXPIRED", "MANIFEST_CONFLICT", "MANIFEST_INVALID",
    "SOURCE_CONFLICT", "REQUIRED_WITHDRAWN", "REQUIRED_REVERIFY_FAILED", "UPDATE_STATE_UNWRITABLE",
    "PROXY_AUTH_REQUIRED", "PROXY_DNS_FAILED", "NETWORK_CONFIG_INVALID"]);
  const safeDetail = v => typeof v === "string" && (details.has(v) || /^HTTP_[1-5]\d{2}$/.test(v)) ? v : null;
  const safeStatus = v => Number.isInteger(v) && v >= 100 && v <= 599 ? v : null;
  const safeMs = v => Number.isInteger(v) && v >= 0 && v <= 600000 ? v : null;
  const attempts = Array.isArray(raw.attempts) ? raw.attempts.slice(0, 6).map(item => {
    if (!item || typeof item !== "object") return null;
    if (!stages.has(item.stage) || !categories.has(item.category)) return null;
    return {
      stage: item.stage,
      route: routes.has(item.route) ? item.route : "none",
      category: item.category,
      detailCode: safeDetail(item.detailCode),
      httpStatus: safeStatus(item.httpStatus),
      durationMs: safeMs(item.durationMs) ?? 0,
    };
  }).filter(Boolean) : [];
  return {
    stage: stages.has(raw.stage) ? raw.stage : "idle",
    route: routes.has(raw.route) ? raw.route : "none",
    source: sources.has(raw.source) ? raw.source : "none",
    category: categories.has(raw.category) ? raw.category : "INVALID_RESPONSE",
    detailCode: safeDetail(raw.detailCode),
    httpStatus: safeStatus(raw.httpStatus),
    durationMs: safeMs(raw.durationMs) ?? 0,
    checkedAt: releaseDate(raw.checkedAt) ? raw.checkedAt : null,
    nextRetryAt: releaseDate(raw.nextRetryAt) ? raw.nextRetryAt : null,
    consecutiveFailures: Number.isInteger(raw.consecutiveFailures) && raw.consecutiveFailures >= 0 && raw.consecutiveFailures <= 100 ? raw.consecutiveFailures : 0,
    stateWritable: raw.stateWritable !== false,
    manifestTrustConfigured: raw.manifestTrustConfigured === true,
    manifestRevision: Number.isSafeInteger(raw.manifestRevision) && raw.manifestRevision > 0 ? raw.manifestRevision : null,
    attempts,
  };
};

export function createRelease(ui) {
  const {uiRevision, requestEpoch} = ui;
  const {words} = ui.config;
  const {settingsLayout} = ui.motion;

  const releaseSeenKey = "codex-usage-card.release-seen.v1";
  const releaseBase = "https://github.com/DrFanghaiz/codex-usage-card/releases/";
  const newerRelease = (a,b) => {
    const left=releaseVersion(a),right=releaseVersion(b);
    if(!left||!right)return false;
    for(let i=0;i<3;i++)if(left[i]!==right[i])return left[i]>right[i];
    return false;
  };
  const highestSeenRelease = (...values) => values.reduce((latest,value)=>releaseVersion(value) && (!latest || newerRelease(value,latest)) ? value : latest,null);
  const validRelease = data => data && releaseVersion(data.currentVersion) &&
    (data.latestVersion===null ? data.releaseUrl===null && data.lastSuccessAt===null : releaseVersion(data.latestVersion) &&
      data.releaseUrl===releaseBase+"tag/v"+data.latestVersion && releaseDate(data.lastSuccessAt)) &&
    (data.lastAttemptAt===null || releaseDate(data.lastAttemptAt)) && releaseDate(data.nextCheckAt) &&
    (data.errorCode===null || data.errorCode==="UPDATE_CHECK_FAILED" || data.errorCode==="UPDATE_OFFLINE");
  let releaseState = validRelease(globalThis.__codexQuotaReleasePayload) ? globalThis.__codexQuotaReleasePayload : null;
  let releaseSeen = globalThis.__codexQuotaReleaseSeen || null;
  try {releaseSeen=localStorage.getItem(releaseSeenKey) || releaseSeen;} catch {}
  const releaseCheckIntervalMs = 3600000;
  let manualCheck=false, checkResult="";
  let releaseTimer=null, releaseDeadline=null, releaseRequest=null, releaseSequence=0;
  let releaseDue=Date.parse(releaseState?.nextCheckAt) || 0, releaseCheckFailed=Boolean(releaseState?.errorCode);
  const hasNewRelease = () => Boolean(releaseState && newerRelease(releaseState.latestVersion,releaseState.currentVersion));
  const selfUpdateStages = {
    checking: {progress:8, step:words("确认","Check"), label:words("正在确认","Checking")},
    downloading: {progress:12, step:words("下载","Download"), label:words("正在下载","Downloading")},
    verifying: {progress:82, step:words("校验","Verify"), label:words("正在校验","Verifying")},
    installing: {progress:90, step:words("安装","Install"), label:words("正在安装","Installing")}
  };
  const updateSteps=Object.keys(selfUpdateStages);
  const updateBytes = bytes => bytes < 1024 ? `${bytes} B` :
    bytes < 1048576 ? `${Math.round(bytes/1024)} KB` : `${(bytes/1048576).toFixed(1)} MB`;
  const selfUpdateErrors = {
    SELF_UPDATE_DEV_CHECKOUT: words("开发副本不能自动更新。", "Updates are disabled in a development checkout."),
    SELF_UPDATE_INVALID_VERSION: words("请选择更新的版本。", "Choose a newer version."),
    SELF_UPDATE_UNCONFIRMED_RELEASE: words("版本未确认，请重新检查。", "Release unconfirmed. Check for updates again."),
    SELF_UPDATE_INVALID_INSTALLER: words("安装程序校验失败。", "Installer validation failed."),
    SELF_UPDATE_UNTRUSTED_HOST: words("下载地址不受信任。", "Untrusted download address."),
    SELF_UPDATE_HASH_MISMATCH: words("安装包校验失败。", "Archive checksum mismatch."),
    SELF_UPDATE_DOWNLOAD_FAILED: words("下载失败，请重试。", "Download failed. Try again."),
    SELF_UPDATE_INSTALL_FAILED: words("安装失败，请重试。", "Installation failed. Try again."),
    SELF_UPDATE_STATE_UNWRITABLE: words("本地状态不可写，仅支持只读检查，已禁止安装。", "Local state is unwritable; read-only check only, installation blocked."),
    SELF_UPDATE_IN_PROGRESS: words("另一个窗口正在更新。", "An update is already running."),
    SELF_UPDATE_TIMEOUT: words("更新响应超时，请重试。", "Update timed out. Try again.")
  };
  const diagStageLabels = {
    idle: words("空闲", "Idle"),
    github_api: words("GitHub 接口", "GitHub API"),
    policy_api: words("必更策略接口", "Policy API"),
    tag_api: words("版本标签接口", "Release tag API"),
    manifest_raw: words("官方 Raw 清单", "Official Raw manifest"),
    manifest_release: words("官方 Releases 策略清单", "Official Releases manifest"),
    required_reverify: words("必更标记直连复核", "Direct required-marker check"),
    local_state: words("本地状态存储", "Local state storage"),
    installer_download: words("安装脚本下载", "Installer download"),
    archive_download: words("安装包下载", "Archive download"),
    verify: words("校验", "Verification"),
    install: words("安装", "Install"),
  };
  const diagRouteLabels = {
    direct_api: words("官方 API 直连", "Direct GitHub API"),
    direct_raw: words("官方 Raw 分支直连", "Direct GitHub Raw"),
    direct_release: words("官方 Releases 附件直连", "Direct GitHub Releases"),
    direct_github: words("GitHub 直连", "Direct GitHub"),
    proxy_builtin: words("内置加速代理", "Built-in mirror"),
    proxy_custom: words("自定义加速代理", "Custom mirror"),
    none: words("无", "None"),
  };
  const diagSourceLabels = {
    "github-api": words("官方 API", "GitHub API"),
    "github-raw-manifest": words("官方 Raw 签名清单", "Signed Raw manifest"),
    "github-release-manifest": words("官方 Releases 签名清单", "Signed Releases manifest"),
    cache: words("本地缓存", "Cache"),
    none: words("未确认", "None"),
  };
  const diagCategoryLabels = {
    OK: words("正常", "OK"),
    DNS_FAILED: words("域名解析失败", "DNS lookup failed"),
    TLS_FAILED: words("TLS 安全连接失败", "TLS handshake failed"),
    TIMEOUT: words("请求超时", "Request timed out"),
    CONNECTION_FAILED: words("网络连接失败", "Connection failed"),
    PROXY_ERROR: words("代理连接或配置异常", "Proxy connection or config error"),
    RATE_LIMITED: words("GitHub 接口限流", "GitHub API rate limited"),
    INVALID_RESPONSE: words("服务端响应异常", "Unexpected server response"),
    MANIFEST_SIGNATURE_INVALID: words("清单签名或校验失败", "Manifest verification failed"),
    LOCAL_IO_ERROR: words("本地状态不可写（只读）", "Local state unwritable (read-only)"),
    REQUIRED_REVERIFY_FAILED: words("必更标记复核未通过（只读）", "Required marker unverified (read-only)"),
  };
  const diagDetailLabels = {
    MANIFEST_TRUST_UNCONFIGURED: words("未配置签名信任根", "Manifest trust root unconfigured"),
    MANIFEST_SIGNATURE_INVALID: words("签名无效", "Invalid signature"),
    MANIFEST_KEY_REVOKED: words("签名密钥已撤销", "Signing key revoked"),
    MANIFEST_KEY_EXPIRED: words("签名密钥已过期", "Signing key expired"),
    MANIFEST_ROLLBACK: words("清单版本回滚被拦截", "Manifest rollback blocked"),
    MANIFEST_EXPIRED: words("清单已过期或尚未生效", "Manifest expired or not yet valid"),
    MANIFEST_CONFLICT: words("清单内容冲突", "Manifest content conflict"),
    MANIFEST_INVALID: words("清单格式无效", "Malformed manifest"),
    SOURCE_CONFLICT: words("多源摘要冲突，已禁止安装", "Source digest conflict; install blocked"),
    REQUIRED_WITHDRAWN: words("必更标记已撤回", "Required marker withdrawn"),
    REQUIRED_REVERIFY_FAILED: words("直连复核失败，已降级只读", "Direct re-verification failed; read-only"),
    UPDATE_STATE_UNWRITABLE: words("状态目录不可写，已禁止安装", "State unwritable; install blocked"),
    PROXY_AUTH_REQUIRED: words("代理要求身份验证", "Proxy auth required"),
    PROXY_DNS_FAILED: words("代理域名解析失败", "Proxy DNS lookup failed"),
    NETWORK_CONFIG_INVALID: words("代理配置无效", "Invalid proxy configuration"),
  };
  const formatDiagDetail = code => !code ? "" : diagDetailLabels[code] || (/^HTTP_[1-5]\d{2}$/.test(code) ? `HTTP ${code.slice(5)}` : "");
  const formatUpdateDiagText = (diag, state = releaseState) => {
    const clean = sanitizeUpdateDiagnosis(diag);
    if (!clean) return "";
    const lines = [
      `${words("阶段", "Stage")}: ${diagStageLabels[clean.stage] || clean.stage}`,
      `${words("线路", "Route")}: ${diagRouteLabels[clean.route] || clean.route}`,
      `${words("类别", "Category")}: ${diagCategoryLabels[clean.category] || clean.category}${clean.detailCode ? ` (${formatDiagDetail(clean.detailCode)})` : ""}`,
    ];
    if (clean.httpStatus) lines.push(`${words("HTTP 状态", "HTTP status")}: ${clean.httpStatus}`);
    lines.push(`${words("耗时", "Duration")}: ${clean.durationMs} ms`);
    const nextIso = clean.nextRetryAt || state?.nextCheckAt;
    if (releaseDate(nextIso)) {
      lines.push(`${words("下次重试", "Next retry")}: ${new Date(nextIso).toLocaleString(navigator.language, {hour12: ui.config.preferences.hour12})}`);
    }
    if (!clean.stateWritable) lines.push(`${words("本地状态", "Local state")}: ${words("不可写（仅只读查询）", "Unwritable (read-only)")}`);
    if (clean.attempts.length > 1) {
      lines.push(`${words("尝试记录", "Attempts")}: ` + clean.attempts.map(a =>
        `${diagStageLabels[a.stage] || a.stage} [${diagCategoryLabels[a.category] || a.category}${a.httpStatus ? ` ${a.httpStatus}` : ""}, ${a.durationMs}ms]`
      ).join(" → "));
    }
    return lines.join("\n");
  };
  let dismissedFailureAt=0;
  let selfUpdate=null, selfUpdateId=null, selfUpdateDeadline=null, selfUpdateNotice=null;
  let selfUpdateStatusRequest=null, selfUpdateStatusTimer=null;
  let updateSettings = normalizeUpdateSettings(globalThis.__codexQuotaUpdateSettings);
  let updateSettingsRequest = null;
  const updateSettingsQueue = [];
  const syncUpdateSettingsUI = (feedbackText = "", source = "broadcast") => {
    document.getElementById("cq-settings")?.cqSyncUpdateSettings?.(updateSettings, feedbackText, source);
  };
  const applyUpdateSettings = (data, source) => {
    if (!data || typeof data !== "object" || data.errorCode) return false;
    const next = normalizeUpdateSettings(data);
    if (updateSettings.revision > 0 && (next.revision === 0 || next.revision < updateSettings.revision)) return false;
    if (next.revision > 0 && next.revision === updateSettings.revision && source !== "reply" &&
        next.warningCode === updateSettings.warningCode && next.fallbackDirect === updateSettings.fallbackDirect &&
        next.trustedFallback === updateSettings.trustedFallback) return false;
    updateSettings = next;
    globalThis.__codexQuotaUpdateSettings = updateSettings;
    syncUpdateSettingsUI("", source);
    return true;
  };
  const flushUpdateSettingsQueue = () => {
    if (ui.disposed || updateSettingsRequest || !updateSettingsQueue.length) return;
    const item = updateSettingsQueue.shift();
    const id = `update-settings-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    const timer = setTimeout(() => {
      if (updateSettingsRequest?.id !== id) return;
      updateSettingsRequest = null;
      item.onResult?.({errorCode: "UPDATE_SETTINGS_UNAVAILABLE"});
      flushUpdateSettingsQueue();
    }, 10000);
    updateSettingsRequest = {id, onResult: item.onResult, timer};
    console.info("__codexQuotaUpdateSettingsRequest__", id, JSON.stringify(item.patch));
  };
  const saveUpdateSettings = (patch, onResult) => {
    if (ui.disposed) return;
    updateSettingsQueue.push({patch, onResult});
    flushUpdateSettingsQueue();
  };
  globalThis.__codexQuotaUpdateSettingsReply = (data, id) => {
    if (ui.disposed || !updateSettingsRequest || updateSettingsRequest.id !== id) return;
    const {onResult, timer} = updateSettingsRequest;
    clearTimeout(timer);
    updateSettingsRequest = null;
    if (data && !data.errorCode) applyUpdateSettings(data, "reply");
    onResult?.(data || {errorCode: "UPDATE_SETTINGS_UNAVAILABLE"});
    flushUpdateSettingsQueue();
  };
  globalThis.__codexQuotaUpdateSettingsChanged = data => {
    if (ui.disposed || !data || data.errorCode) return;
    applyUpdateSettings(data, "broadcast");
  };
  const selfUpdateSeenKey="codex-usage-card.self-update-seen.v1";
  try { globalThis.__codexQuotaSelfUpdateSeen=localStorage.getItem(selfUpdateSeenKey) || globalThis.__codexQuotaSelfUpdateSeen; } catch {}
  const dismissSeenUpdate = () => {
    if(selfUpdate?.status!=="succeeded" || globalThis.__codexQuotaSelfUpdateSeen!==selfUpdate.completedAt)return;
    clearTimeout(selfUpdateNotice);
    selfUpdateNotice=null;
    selfUpdate=null;
  };
  const installedVersion = () => releaseState?.currentVersion || globalThis.__codexQuotaInstalledVersion;
  const isStateUnwritable = () => releaseState?.stateWritable === false || releaseState?.storageWarning === "UPDATE_STATE_UNWRITABLE";
  const selfUpdateTarget = () => isStateUnwritable() || releaseState?.readOnly === true ? null :
    selfUpdate?.stage ? selfUpdate.targetVersion :
    selfUpdate?.status==="succeeded" && (!hasNewRelease() || !newerRelease(releaseState.latestVersion,selfUpdate.targetVersion)) ? null :
    selfUpdate?.errorCode==="SELF_UPDATE_UNCONFIRMED_RELEASE" ? null :
    selfUpdate?.status==="failed" && newerRelease(selfUpdate.targetVersion,installedVersion()) ? selfUpdate.targetVersion :
    hasNewRelease() ? releaseState.latestVersion : null;
  const requestSelfUpdateStatus = () => {
    if (ui.disposed || selfUpdateStatusRequest) return;
    const id = `self-update-status-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    const timer = setTimeout(() => {
      if (selfUpdateStatusRequest?.id !== id) return;
      selfUpdateStatusRequest = null;
      // A lost CDP reply says nothing about the background task.
      scheduleSelfUpdateStatusPoll();
    }, 10000);
    selfUpdateStatusRequest = {id, timer, snapshot: selfUpdate};
    console.info("__codexQuotaSelfUpdateStatusRequest__", id);
  };
  const scheduleSelfUpdateStatusPoll = () => {
    clearTimeout(selfUpdateStatusTimer);
    selfUpdateStatusTimer = null;
    if (ui.disposed || document.visibilityState !== "visible" || !selfUpdate?.stage || selfUpdateStatusRequest) return;
    selfUpdateStatusTimer = setTimeout(() => requestSelfUpdateStatus(), 2000);
  };
  const watchSelfUpdate = () => {
    clearTimeout(selfUpdateDeadline);
    if (!selfUpdate?.stage) return;
    selfUpdateDeadline=setTimeout(()=>{
      requestSelfUpdateStatus();
    }, {checking:55000,downloading:135000,verifying:45000,installing:300000}[selfUpdate.stage]);
  };
  const applySelfUpdateSnapshot = (data, {fromDirect = false, fromStatusQuery = false} = {}) => {
    if (!data || typeof data !== "object" || !releaseVersion(data.targetVersion)) return false;
    const sameTask = !selfUpdate?.taskId || !data.taskId || data.taskId === selfUpdate.taskId;
    // seq is monotonic across tasks for the life of this Helper.
    if (Number.isSafeInteger(data.seq) && Number.isSafeInteger(selfUpdate?.seq) && data.seq <= selfUpdate.seq) return false;
    const stageKey = Object.hasOwn(selfUpdateStages, data.stage) ? data.stage :
      Object.hasOwn(selfUpdateStages, data.status) ? data.status : null;
    if (stageKey) {
      if (data.taskId && data.taskId === selfUpdate?.taskId && selfUpdate.completedAt && selfUpdate.errorCode !== "SELF_UPDATE_IN_PROGRESS") return false;
      if (data.targetVersion === installedVersion()) {
        if (selfUpdate?.stage) { clearTimeout(selfUpdateDeadline); clearTimeout(selfUpdateStatusTimer); selfUpdateId = null; selfUpdate = null; }
        return true;
      }
      const prevStage = selfUpdate?.stage || null;
      const stageChanged = !prevStage || stageKey !== prevStage || data.targetVersion !== selfUpdate.targetVersion || !sameTask;
      if (sameTask && prevStage && stageKey !== prevStage && updateSteps.indexOf(stageKey) < updateSteps.indexOf(prevStage)) return false;
      const floor = selfUpdateStages[stageKey].progress;
      const prevAttempt = Number.isSafeInteger(selfUpdate?.attempt) ? selfUpdate.attempt : 1;
      const nextAttempt = Number.isSafeInteger(data.attempt) ? data.attempt : prevAttempt;
      const switchedAttempt = !stageChanged && stageKey === "downloading" && nextAttempt > prevAttempt;
      if (!stageChanged && !switchedAttempt && Number.isSafeInteger(data.receivedBytes) && Number.isSafeInteger(selfUpdate?.receivedBytes) &&
          data.receivedBytes < selfUpdate.receivedBytes) return false;
      const rawProgress = Number.isInteger(data.progress) ? Math.min(100, data.progress) : 0;
      const progress = stageChanged || switchedAttempt
        ? Math.max(floor, rawProgress)
        : Math.max(floor, selfUpdate?.progress ?? 0, rawProgress);
      const next = stageChanged || switchedAttempt ? {...data, stage: stageKey, status: stageKey, progress} : {...selfUpdate, ...data, stage: stageKey, status: stageKey, progress};
      if (switchedAttempt) {
        next.attempt = nextAttempt;
        if (!Number.isSafeInteger(data.receivedBytes)) delete next.receivedBytes;
        if (!(data.totalBytes > 0)) delete next.totalBytes;
      }
      selfUpdate = next;
      if (stageChanged || fromStatusQuery) watchSelfUpdate();
      return true;
    }
    if (data.status === "failed" || data.status === "succeeded") {
      if (!fromDirect) {
        if (!releaseDate(data.completedAt)) return false;
        if (data.status === "failed" && Date.parse(data.completedAt) <= dismissedFailureAt) return false;
        const age = Date.now() - Date.parse(data.completedAt);
        if (age < -60000 || age > (data.status === "succeeded" ? 600000 : 86400000) ||
            (selfUpdate?.completedAt && Date.parse(selfUpdate.completedAt) >= Date.parse(data.completedAt))) return false;
        if (data.status === "succeeded" && (data.targetVersion !== installedVersion() ||
            globalThis.__codexQuotaSelfUpdateSeen === data.completedAt)) return false;
      }
      clearTimeout(selfUpdateDeadline);
      clearTimeout(selfUpdateStatusTimer);
      selfUpdateId = null;
      if (data.status === "succeeded" && releaseState) {
        releaseState = {...releaseState, currentVersion: data.targetVersion};
        globalThis.__codexQuotaReleasePayload = releaseState;
      }
      selfUpdate = {...data, stage: null};
      return true;
    }
    return false;
  };
  const restoreSelfUpdate = data => {
    if (selfUpdateId) return;
    applySelfUpdateSnapshot(data, {fromDirect: false});
  };

  const syncReleaseUI = () => {
    const available=hasNewRelease(), panel=document.getElementById("cq-settings"),link=panel?.querySelector(".cq-release-link");
    if(available && link && document.visibilityState==="visible" && !panel.hidden && !panel.inert && panel.getAttribute("aria-hidden")!=="true" && panel.closest(":popover-open") && Number(getComputedStyle(panel).opacity)>.99 && ui.layout.visible(link)) {
      let stored=null;
      try {stored=localStorage.getItem(releaseSeenKey);} catch {}
      releaseSeen=highestSeenRelease(releaseSeen,stored,releaseState.latestVersion);globalThis.__codexQuotaReleaseSeen=releaseSeen;
      try {if(stored!==releaseSeen)localStorage.setItem(releaseSeenKey,releaseSeen);} catch {}
    }
    for(const button of document.querySelectorAll(".cq-settings-button")) {
      const unseen=available && (!releaseVersion(releaseSeen) || newerRelease(releaseState.latestVersion,releaseSeen));
      button.toggleAttribute("data-cq-update",unseen);
      button.title=words("插件设置","Plugin settings")+(unseen?words(" · 有新版本"," · Update available"):"");
      button.setAttribute("aria-label",button.title);
    }
    const trigger=document.getElementById("codex-quota-trigger");
    if(trigger) {
      const base=words("本机用量","Local usage")+(available?words(` · 可更新 v${releaseState.latestVersion}`,` · Update v${releaseState.latestVersion}`):"");
      trigger.cqBaseLabel=base;
      trigger.cqBaseTitle=trigger.hasAttribute("data-cq-collapsed") && typeof HTMLElement.prototype.showPopover === "function" ? "" : base;
      trigger.toggleAttribute("data-cq-update",available);
      const badge=trigger.querySelector(".cq-trigger-update");
      if(badge) badge.hidden=!available;
      if(!trigger.hasAttribute("data-cq-alert")) { trigger.title=trigger.cqBaseTitle; trigger.setAttribute("aria-label",base); }
      if (trigger.hasAttribute("aria-describedby")) ui.usage.showSparkbarSummary(trigger);
    }
    if(link) {
      const diag = sanitizeUpdateDiagnosis(releaseState?.diagnosis);
      const diagSummary = diag && diag.category !== "OK" ? diagCategoryLabels[diag.category] : "";
      link.href=available?releaseBase+"tag/v"+releaseState.latestVersion:releaseBase+"latest";
      link.firstElementChild.textContent=releaseVersion(installedVersion()) ? `v${installedVersion()}` : words("版本更新","Updates");
      link.lastElementChild.textContent=checkResult && releaseCheckFailed ? checkResult : available ? words(`发现新版本 v${releaseState.latestVersion}`, `New version v${releaseState.latestVersion}`) : checkResult || (releaseCheckFailed && diagSummary) || words("版本说明","Release notes");
      link.title=isStateUnwritable() ? words("本地状态不可写，仅支持只读版本查询，已禁止安装。","Local state is unwritable; read-only version query only, installation disabled.")
        : releaseCheckFailed?words("更新检查未完成，显示最近确认的版本。","Check incomplete. Showing the last verified release.")
        :releaseState?.lastSuccessAt && Date.now()<Date.parse(releaseState.nextCheckAt)?available?words("查看更新说明与安装方式","View release notes and installation instructions")
        :newerRelease(releaseState.currentVersion,releaseState.latestVersion)?words("当前版本较新","Current version is newer")
        :words("已是最新稳定版","Latest stable version"):words("暂未确认最新版本","Latest version not confirmed");
      link.setAttribute("aria-label",`${link.firstElementChild.textContent} · ${link.lastElementChild.textContent} · ${link.title}`);
    }
    const diagBox = panel?.querySelector(".cq-update-diag");
    if (diagBox) {
      const diag = sanitizeUpdateDiagnosis(releaseState?.diagnosis);
      const abnormal = Boolean(diag && (releaseCheckFailed || isStateUnwritable() || diag.category !== "OK"));
      diagBox.hidden = !abnormal;
      if (abnormal) {
        const title = diagCategoryLabels[diag.category] || words("更新检查异常", "Update check issue");
        diagBox.querySelector(".cq-update-diag-summary").textContent = title;
        diagBox.querySelector(".cq-update-diag-body").textContent = formatUpdateDiagText(diag, releaseState);
      }
    }
    const check = panel?.querySelector(".cq-check-release");
    if (check) {
      check.disabled = Boolean(releaseRequest || selfUpdate?.stage);
      check.textContent = releaseRequest ? words("正在检查…","Checking…") : words("检查更新","Check for updates");
      check.title = releaseState && releaseDue>Date.now() ? words(`下次检查 ${new Date(releaseDue).toLocaleString()}`, `Next check ${new Date(releaseDue).toLocaleString()}`) : "";
    }
    const release=panel?.querySelector(".cq-release");
    if(!release)return;
    const stage=selfUpdate?.stage, succeeded=selfUpdate?.status==="succeeded";
    const mode=stage ? "running" : selfUpdate?.status || "idle";
    const progress=release.querySelector(".cq-self-update-progress");
    const bytes=stage==="downloading" && Number.isSafeInteger(selfUpdate.receivedBytes)
      ? " · "+updateBytes(selfUpdate.receivedBytes)+(selfUpdate.totalBytes>0 ? " / "+updateBytes(selfUpdate.totalBytes) : "") : "";
    // A byte readout may wrap on narrow cards. Animate its arrival and removal, not every tick.
    const layoutChanged=release.dataset.mode!==mode ||
      Boolean(bytes)!==Boolean(progress.querySelector(".cq-self-update-bytes").textContent);
    const render=()=>{
      release.dataset.mode=mode;
      const row=release.querySelector(".cq-release-row"), update=row.querySelector(".cq-self-update");
      row.hidden=Boolean(stage || succeeded);
      progress.hidden=!row.hidden;
      update.hidden=!selfUpdateTarget();
      check.toggleAttribute("data-cq-secondary",!update.hidden);
      update.disabled=Boolean(stage || releaseRequest);
      update.textContent=mode==="failed" && selfUpdateTarget()===selfUpdate.targetVersion ? words("重试更新","Retry update") : words("立即更新","Update now");
      const message=stage ? `${selfUpdateStages[stage].label} v${selfUpdate.targetVersion}` :
        succeeded ? words(`已更新至 v${selfUpdate.targetVersion}`,`Updated to v${selfUpdate.targetVersion}`) :
        mode==="failed" ? selfUpdateErrors[selfUpdate.errorCode] || selfUpdateErrors.SELF_UPDATE_INSTALL_FAILED : "";
      const status=release.querySelector(".cq-self-update-status");
      if(status.textContent!==message) status.textContent=message;
      if(progress.hidden) {
        progress.querySelector(".cq-self-update-bytes").textContent="";
        return;
      }
      const value=succeeded ? 100 : selfUpdate.progress ?? selfUpdateStages[stage].progress;
      progress.dataset.stage=stage || "succeeded";
      progress.querySelector(".cq-self-update-label").textContent=message;
      progress.querySelector(".cq-self-update-bytes").textContent=bytes;
      progress.querySelector(".cq-self-update-percent").textContent=value+"%";
      const track=progress.querySelector(".cq-self-update-track");
      track.setAttribute("aria-label",message+bytes);
      track.setAttribute("aria-valuenow",value);
      track.querySelector(".cq-self-update-fill").style.width=value+"%";
      const active=succeeded ? updateSteps.length : updateSteps.indexOf(stage);
      progress.querySelectorAll(".cq-self-update-steps span").forEach((step,index)=>{
        step.dataset.state=index<active ? "done" : index===active ? "active" : "pending";
      });
    };
    if(release.dataset.mode && layoutChanged) settingsLayout(release,render);
    else render();
    if(succeeded && !selfUpdateNotice && !ui.motion.localLayout && !ui.motion.paneMotion && !ui.disposed && document.visibilityState==="visible" &&
       !panel.inert && panel.closest(":popover-open") && ui.layout.visible(progress)) {
      globalThis.__codexQuotaSelfUpdateSeen=selfUpdate.completedAt;
      try {localStorage.setItem(selfUpdateSeenKey,selfUpdate.completedAt);} catch {}
      selfUpdateNotice=setTimeout(()=>{dismissSeenUpdate();syncReleaseUI();},3000);
    }
  };
  const scheduleReleaseCheck = () => {
    clearTimeout(releaseTimer);releaseTimer=null;
    if(ui.disposed || document.visibilityState!=="visible" || releaseRequest || selfUpdateId)return;
    if (selfUpdate?.stage) {
      scheduleSelfUpdateStatusPoll();
      return;
    }
    releaseTimer=setTimeout(()=>requestReleaseCheck(),Math.min(releaseCheckIntervalMs,Math.max(0,releaseDue-Date.now())));
  };
  const requestReleaseCheck = (force=false) => {
    if(ui.disposed || document.visibilityState!=="visible" || releaseRequest || selfUpdateId || force && selfUpdate?.stage)return;
    manualCheck=force;
    checkResult="";
    releaseRequest=`release-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    syncReleaseUI();
    const id=releaseRequest;
    // Latest release, policy and minimum tag each have a 15s helper deadline.
    releaseDeadline=setTimeout(()=>{
      if(releaseRequest!==id)return;
      if(manualCheck)checkResult=words("检查超时，请重试","Check timed out");
      releaseRequest=null;releaseCheckFailed=true;releaseDue=Date.now()+15*60*1000;
      if(releaseState) {releaseState={...releaseState,errorCode:"UPDATE_CHECK_FAILED",nextCheckAt:new Date(releaseDue).toISOString()};globalThis.__codexQuotaReleasePayload=releaseState;}
      syncReleaseUI();scheduleReleaseCheck();
    },50000);
    if(force) console.info("__codexQuotaReleaseRequest__",id,"force");
    else console.info("__codexQuotaReleaseRequest__",id);
  };
  globalThis.__codexQuotaUpdateRelease = (data,id) => {
    if(ui.disposed || id!==releaseRequest || !validRelease(data))return;
    clearTimeout(releaseDeadline);releaseDeadline=null;releaseRequest=null;
    if(data.errorCode && releaseState?.latestVersion && (!data.lastSuccessAt || Date.parse(data.lastSuccessAt)<Date.parse(releaseState.lastSuccessAt)))
      data={...data,latestVersion:releaseState.latestVersion,releaseUrl:releaseState.releaseUrl,lastSuccessAt:releaseState.lastSuccessAt};
    releaseState={...data};globalThis.__codexQuotaReleasePayload=releaseState;
    releaseCheckFailed=Boolean(data.errorCode || data.readOnly || isStateUnwritable());releaseDue=Math.max(Date.now()+60000,Date.parse(data.nextCheckAt));
    if(manualCheck) {
      const diag = sanitizeUpdateDiagnosis(data.diagnosis);
      checkResult = releaseCheckFailed ? (diag && diag.category !== "OK" && diagCategoryLabels[diag.category]) ||
        (data.errorCode==="UPDATE_OFFLINE" ? words("网络连接失败","Connection failed") : words("检查失败，请重试","Check failed"))
      : !data.lastSuccessAt ? words("检查失败，请重试","Check failed")
      : data.cachedCheck===true ? words("刚刚已检查","Just checked")
      : newerRelease(data.currentVersion,data.latestVersion) ? words("当前版本较新","Current version is newer")
      : words("已是最新版","Up to date");
    }
    if(manualCheck && !data.errorCode && !data.cachedCheck && selfUpdate?.errorCode==="SELF_UPDATE_UNCONFIRMED_RELEASE"){
      dismissedFailureAt=Date.parse(selfUpdate.completedAt) || Date.now();
      selfUpdate=null;
    }
    if (data.updateSettings && typeof data.updateSettings === "object") {
      applyUpdateSettings(data.updateSettings, "background");
    }
    restoreSelfUpdate(data.selfUpdate);
    syncReleaseUI();scheduleReleaseCheck();
  };
  const requestSelfUpdate = event => {
    const targetVersion=selfUpdateTarget();
    if(!event.isTrusted || ui.disposed || !targetVersion || selfUpdate?.stage || releaseRequest)return;
    clearTimeout(releaseTimer);clearTimeout(selfUpdateStatusTimer);clearTimeout(selfUpdateNotice);selfUpdateNotice=null;
    selfUpdateId=`update-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    const retry=selfUpdate?.status==="failed" && selfUpdate.targetVersion===targetVersion;
    selfUpdate={stage:"checking",status:"checking",targetVersion};
    watchSelfUpdate();syncReleaseUI();
    console.info("__codexQuotaSelfUpdateRequest__",selfUpdateId,targetVersion,...(retry ? ["retry"] : []));
  };
  globalThis.__codexQuotaUpdateSelfUpdate = (data,id) => {
    if(ui.disposed || !selfUpdateId || id!==selfUpdateId || data?.targetVersion!==selfUpdate?.targetVersion)return;
    // A second click gets an unsequenced busy reply, not the running task's result.
    if (data.errorCode === "SELF_UPDATE_IN_PROGRESS" && !Number.isSafeInteger(data.seq)) {
      selfUpdateId = null;
      selfUpdate = {...selfUpdate, taskId: data.taskId};
      requestSelfUpdateStatus();
      return;
    }
    if (!applySelfUpdateSnapshot(data, {fromDirect: true})) return;
    syncReleaseUI();scheduleReleaseCheck();
  };
  globalThis.__codexQuotaSelfUpdateStatusReply = (data, id) => {
    if (ui.disposed || !selfUpdateStatusRequest || selfUpdateStatusRequest.id !== id) return;
    const {timer, snapshot} = selfUpdateStatusRequest;
    clearTimeout(timer);
    selfUpdateStatusRequest = null;
    if (snapshot !== selfUpdate) {
      scheduleSelfUpdateStatusPoll();
      return;
    }
    if (data && typeof data === "object" && applySelfUpdateSnapshot(data, {fromDirect: data.status === "succeeded" || data.status === "failed", fromStatusQuery: true})) {
      syncReleaseUI();
      if (selfUpdate?.stage) scheduleSelfUpdateStatusPoll();
      else scheduleReleaseCheck();
      return;
    }
    // Identical or out-of-order snapshots are normal. Only an explicit absence
    // for the still-current snapshot confirms the task disappeared.
    if (data === null && selfUpdate?.stage) {
      clearTimeout(selfUpdateDeadline);
      clearTimeout(selfUpdateStatusTimer);
      selfUpdateId = null;
      selfUpdate = {targetVersion: selfUpdate.targetVersion, status: "failed", errorCode: "SELF_UPDATE_TIMEOUT", completedAt: new Date().toISOString()};
      syncReleaseUI();
      scheduleReleaseCheck();
    } else {
      scheduleSelfUpdateStatusPoll();
    }
  };
  globalThis.__codexQuotaSelfUpdateStatusChanged = data => {
    if (ui.disposed || !data || typeof data !== "object") return;
    if (selfUpdateId && data.taskId && data.taskId !== selfUpdate?.taskId) return;
    if (!applySelfUpdateSnapshot(data, {fromDirect: false})) return;
    syncReleaseUI();
    scheduleReleaseCheck();
  };
  restoreSelfUpdate(globalThis.__codexQuotaSelfUpdateStatus);
  const releaseVisibility = () => {
    if(document.visibilityState!=="visible"){clearTimeout(releaseTimer);releaseTimer=null;clearTimeout(selfUpdateStatusTimer);selfUpdateStatusTimer=null;return;}
    syncReleaseUI();scheduleReleaseCheck();
  };
  const releaseStorage = event => {if(event.key===releaseSeenKey || event.key===null){releaseSeen=highestSeenRelease(releaseSeen,event.newValue);syncReleaseUI();}};
  document.addEventListener("visibilitychange",releaseVisibility);
  window.addEventListener("storage",releaseStorage);
  globalThis.__codexQuotaReleaseCleanup = () => {
    clearTimeout(releaseTimer);clearTimeout(releaseDeadline);releaseRequest=null;
    clearTimeout(selfUpdateDeadline);clearTimeout(selfUpdateNotice);clearTimeout(selfUpdateStatusTimer);selfUpdateId=null;
    if (selfUpdateStatusRequest) { clearTimeout(selfUpdateStatusRequest.timer); selfUpdateStatusRequest = null; }
    if (updateSettingsRequest) { clearTimeout(updateSettingsRequest.timer); updateSettingsRequest = null; }
    updateSettingsQueue.length = 0;
    document.removeEventListener("visibilitychange",releaseVisibility);window.removeEventListener("storage",releaseStorage);
    delete globalThis.__codexQuotaUpdateRelease;
    delete globalThis.__codexQuotaUpdateSelfUpdate;
    delete globalThis.__codexQuotaSelfUpdateStatusReply;
    delete globalThis.__codexQuotaSelfUpdateStatusChanged;
    delete globalThis.__codexQuotaUpdateSettingsReply;
    delete globalThis.__codexQuotaUpdateSettingsChanged;
  };

  return {
    hasNewRelease, selfUpdateStages, updateSteps, dismissSeenUpdate, syncReleaseUI,
    scheduleReleaseCheck, requestReleaseCheck, requestSelfUpdate, saveUpdateSettings,
    diagStageLabels, diagRouteLabels, diagSourceLabels, diagCategoryLabels, formatDiagDetail,
    get updateSettings() { return updateSettings; },
    get hasPendingUpdateSettings() { return Boolean(updateSettingsRequest || updateSettingsQueue.length); },
    get selfUpdate() { return selfUpdate; },
  };
}
