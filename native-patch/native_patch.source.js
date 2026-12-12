(function installQuotaUI() {
  if (globalThis.__codexQuotaDomReadyHandler) document.removeEventListener("DOMContentLoaded", globalThis.__codexQuotaDomReadyHandler);
  delete globalThis.__codexQuotaDomReadyHandler;
  if (!document.head || !document.body) {
    globalThis.__codexQuotaDomReadyHandler = installQuotaUI;
    document.addEventListener("DOMContentLoaded", installQuotaUI, {once: true});
    return false;
  }
  const {animate, spring, createElement, ChevronUp} = __codexQuotaLibraries;
  const localOnly = globalThis.__codexQuotaMode === "local";
  delete globalThis.__codexQuotaUiBuild;
  const restoreOpen = Boolean(document.getElementById("codex-quota-popover")?.matches(":popover-open"));
  globalThis.__codexQuotaReleaseCleanup?.();
  globalThis.__codexQuotaMotionCleanup?.();
  globalThis.__codexQuotaNoticeCleanup?.();
  globalThis.__codexQuotaLocalUsageCleanup?.();
  globalThis.__codexQuotaTurnUsageCleanup?.();
  for (const key of Object.keys(globalThis)) if (key.startsWith("__codexQuotaApi") || key === "__codexQuotaUpdateApi") delete globalThis[key];
  document.getElementById("cq-settings")?.remove();
  globalThis.__codexQuotaGeometryCleanup?.();
  for (const id of ["codex-quota-trigger", "codex-quota-footer", "codex-quota-popover", "codex-official-usage-host", "codex-api-usage-host", "cq-inline-announcement"]) document.getElementById(id)?.remove();
  clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
  delete globalThis.__codexQuotaNetworkDiagnosis;
  const uiRevision = String(globalThis.__codexQuotaUiRevision = (globalThis.__codexQuotaUiRevision || 0) + 1);
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
  const motions = new Map();
  let sharedPopover = null;
  let paneMotion = null;
  let localLayout = null;
  const requestTimers = new Map();
  const requestEpoch = crypto.getRandomValues(new Uint32Array(2)).join("-");
  let requestSequence = 0;
  let diagnosisRequest = null;
  let alertGeneration = 0;
  let installRetryTimer = null;
  let quotaRetryTimer, summaryFocusFrame;
  const hideRefreshMessage = (root) => {
    if (!root || root.id === "codex-quota-trigger") cancelAnimationFrame(summaryFocusFrame);
    const message = document.getElementById("cq-refresh-message");
    if (message && (!root || root.contains(message.cqOwner))) {
      if (message.hasAttribute("data-cq-summary")) {
        message.cqOwner.removeAttribute("aria-describedby");
        window.removeEventListener("keydown", dismissSummaryOnEscape);
      }
      message.remove();
    }
  };
  const showTriggerHint = (button, text, detail) => {
    if (!text || !button.isConnected || !button.getClientRects().length || document.visibilityState !== "visible" ||
        typeof HTMLElement.prototype.showPopover !== "function") return;
    let message = document.getElementById("cq-refresh-message");
    const footer = button.dataset.cqPlacement === "footer";
    if (message?.cqOwner !== button || message.hasAttribute("data-cq-summary") !== (detail !== undefined) || message.hasAttribute("data-cq-breakdown")) {
      hideRefreshMessage();
      message = document.createElement("div");
      message.id = "cq-refresh-message";
      message.popover = "manual";
      message.setAttribute("role", "tooltip");
      message.cqOwner = button;
      if (detail !== undefined) {
        message.setAttribute("data-cq-summary", "");
        message.append(document.createElement("div"), document.createElement("div"));
      }
      document.body.append(message);
    }
    if (detail === undefined) {
      if (message.textContent !== text) message.textContent = text;
    } else {
      if (message.firstChild.textContent !== text) message.firstChild.textContent = text;
      if (message.lastChild.textContent !== detail) message.lastChild.textContent = detail;
      button.setAttribute("aria-describedby", message.id);
      window.addEventListener("keydown", dismissSummaryOnEscape);
    }
    applyHostTheme(message, getHostTheme());
    if (!message.matches(":popover-open")) message.showPopover();
    const scale = message.currentCSSZoom || 1;
    const rect = button.getBoundingClientRect();
    const gap = 8 * (button.currentCSSZoom || 1);
    const bottom = rect.top - gap;
    if (footer && bottom <= 8) { hideRefreshMessage(button); return; }
    message.style.maxWidth = Math.min(280, (innerWidth - 16) / scale) + "px";
    message.style.maxHeight = (footer ? bottom - 8 : innerHeight - 16) / scale + "px";
    const {width, height} = message.getBoundingClientRect();
    const side = rect.right + gap + width <= innerWidth - 8;
    const left = footer ? rect.left + (rect.width - width) / 2 : side ? rect.right + gap : rect.right - width;
    const top = footer ? bottom - height : side ? rect.top + (rect.height - height) / 2 :
      bottom - height >= 8 ? bottom - height : rect.bottom + gap;
    message.style.left = Math.max(8, Math.min(innerWidth - width - 8, left)) / scale + "px";
    message.style.top = Math.max(8, Math.min(innerHeight - height - 8, top)) / scale + "px";
  };
  const showBreakdownHint = (track, anchor, items) => {
    if (!items.length || !track.isConnected || !track.getClientRects().length || document.visibilityState !== "visible" ||
        typeof HTMLElement.prototype.showPopover !== "function") return;
    let message = document.getElementById("cq-refresh-message");
    if (message?.cqOwner !== track || !message.hasAttribute("data-cq-breakdown")) {
      hideRefreshMessage();
      message = document.createElement("div");
      message.id = "cq-refresh-message";
      message.popover = "manual";
      message.setAttribute("role", "tooltip");
      message.setAttribute("data-cq-summary", "");
      message.cqOwner = track;
      document.body.append(message);
    }
    message.setAttribute("data-cq-breakdown", items.length === 1 ? "single" : "list");
    message.replaceChildren(...items.map(item => {
      const row = document.createElement("div");
      row.className = "cq-tip-row";
      row.style.setProperty("--cq-model-color", item.color);
      const label = document.createElement("span");
      label.className = "cq-tip-name";
      label.textContent = item.label;
      const value = document.createElement("span");
      value.className = "cq-tip-val";
      value.textContent = item.value;
      row.append(label, value);
      return row;
    }));
    track.setAttribute("aria-describedby", message.id);
    window.addEventListener("keydown", dismissSummaryOnEscape);
    applyHostTheme(message, getHostTheme());
    if (!message.matches(":popover-open")) message.showPopover();
    const scale = message.currentCSSZoom || 1;
    const trackRect = track.getBoundingClientRect();
    const anchorRect = (anchor || track).getBoundingClientRect();
    const cardRect = track.closest("#codex-quota-popover")?.getBoundingClientRect();
    const gap = 3 * (track.currentCSSZoom || 1);
    const maxW = cardRect ? Math.min(cardRect.width - 12, innerWidth - 16) : Math.min(240, innerWidth - 16);
    message.style.maxWidth = maxW / scale + "px";
    message.style.maxHeight = (innerHeight - 16) / scale + "px";
    const {width, height} = message.getBoundingClientRect();
    const minLeft = cardRect ? Math.max(8, cardRect.left + 6) : 8;
    const maxLeft = cardRect ? Math.min(innerWidth - width - 8, cardRect.right - width - 6) : innerWidth - width - 8;
    const centered = anchorRect.left + (anchorRect.width - width) / 2;
    const left = maxLeft >= minLeft ? Math.max(minLeft, Math.min(maxLeft, centered)) : Math.max(8, Math.min(innerWidth - width - 8, centered));
    const below = trackRect.bottom + gap;
    const top = below + height <= innerHeight - 8 ? below : trackRect.top - gap - height;
    message.style.left = left / scale + "px";
    message.style.top = Math.max(8, Math.min(innerHeight - height - 8, top)) / scale + "px";
    const scroller = track.closest(".cq-local-body");
    if (scroller && document.activeElement === track && Math.abs(scroller.scrollTop - (lastScrollTop.get(scroller) ?? 0)) > 0.5) {
      message.cqPendingFocusScroll = {node: scroller, top: scroller.scrollTop};
      requestAnimationFrame(() => { if (message.cqPendingFocusScroll?.node === scroller) message.cqPendingFocusScroll = null; });
    } else {
      message.cqPendingFocusScroll = null;
    }
  };
  let disposed = false;
  const stopMotion = (element) => {
    const current = motions.get(element);
    if (!current) return;
    motions.delete(element);
    // Hidden/detached elements cannot commit an animation's presentation styles.
    if (current.looping || reducedMotion.matches || document.visibilityState!=="visible" || !element.getClientRects().length) current.control.cancel();
    else current.control.stop();
    current.cleanup?.();
  };
  const finalStyle = (element, frames) => {
    for (const [key, value] of Object.entries(frames)) element.style[key] = String(Array.isArray(value) ? value[value.length - 1] : value);
  };
  const move = (element, frames, options = {}, cleanup) => {
    stopMotion(element);
    const instant = reducedMotion.matches || document.visibilityState !== "visible" || !element.getClientRects().length;
    if (instant) { finalStyle(element, frames); cleanup?.(); return Promise.resolve(); }
    const control = animate(element, frames, {...options, ...(options.type === "spring" ? {type: spring} : {})});
    const record = {control, cleanup, frames, looping: options.repeat === Infinity};
    motions.set(element, record);
    const done = () => {
      if (motions.get(element) !== record) return;
      motions.delete(element);
      cleanup?.();
    };
    control.then(done);
    return control;
  };
  const slideSelection = (marker, index, animated) => {
    const target = `translateX(${index * 100}%)`;
    if (animated) {
      move(marker, {transform:[getComputedStyle(marker).transform,target]}, {duration:.24,ease:[.22,1,.36,1]}, () => {marker.style.transform=target;});
    } else {
      stopMotion(marker);
      marker.style.transform=target;
    }
  };
  const finishMotion = () => {
    finishLocalLayout();
    finishPaneMotion();
    finishSharedPopover();
    for (const [element, record] of [...motions]) {
      stopMotion(element);
      if (!record.looping && !record.cleanup) finalStyle(element, record.frames);
    }
  };
  const icon = (definition, className) => createElement(definition, {
    class: className, "aria-hidden": "true", focusable: "false", "stroke-width": "1.8",
  });
  // Optical drawings for a 16px tool slot, rather than downscaling a 24px icon.
  const toolIcons = {
    refresh: [["path", {d: "M13.3 8a5.3 5.3 0 1 1-1.3-3.5"}], ["path", {d: "M13.3 2.7v2.4h-2.4"}]],
    usage: [["path", {d: "M2.5 12.5h11M4 9V5.5M8 9V2.5M12 9V7"}]],
    // Six teeth, symmetric about (8,8). Bounds x=[2.29,13.71], y=[2.1,13.9].
    settings: [["circle", {cx:"8",cy:"8",r:"2.25"}], ["path", {d:"M6.8 2.1H9.2L9.5 3.7Q10.35 3.98 10.97 4.55L12.51 4.01 13.71 6.09 12.47 7.15Q12.65 8 12.47 8.85L13.71 9.91 12.51 11.99 10.97 11.45Q10.35 12.02 9.5 12.3L9.2 13.9H6.8L6.5 12.3Q5.65 12.02 5.03 11.45L3.49 11.99 2.29 9.91 3.53 8.85Q3.35 8 3.53 7.15L2.29 6.09 3.49 4.01 5.03 4.55Q5.65 3.98 6.5 3.7Z"}]],
    done: [["path", {d: "m3.5 8.25 3 3 6.25-6.5"}]],
    warning: [["circle", {cx: "8", cy: "8", r: "5.5"}], ["path", {d: "M8 4.75v3.5M8 11.25h.01"}]],
    back: [["path", {d: "M10 3.5 5.5 8 10 12.5"}]],
    chevron: [["path", {d: "M6.2 3.8 10.4 8l-4.2 4.2"}]],
    close: [["path", {d: "m4 4 8 8M12 4l-8 8"}]],
    calendar: [["rect", {x:"2.2",y:"3.2",width:"11.6",height:"10.6",rx:"2"}], ["path", {d:"M5.2 1.8v2.4M10.8 1.8v2.4M2.2 6.5h11.6"}]],
  };
  const toolIcon = (name, className) => createElement(toolIcons[name], {
    class: className, viewBox: "0 0 16 16", width: "16", height: "16",
    "aria-hidden": "true", focusable: "false", "stroke-width": "1.5",
  });
  const pressFeedback = (button) => {
    // Keep tiny vector strokes at their optical size; tool buttons use :active color.
    if (button.matches(".cq-settings-button,.cq-local-usage-button")) return;
    let pressed = false;
    const press = () => {
      if (button.disabled || pressed) return;
      pressed = true;
      if (!reducedMotion.matches) move(button, {transform: "scale(.94)"}, {duration: .08});
    };
    const release = () => {
      if (!pressed) return;
      pressed = false;
      move(button, {transform: "scale(1)"}, {duration: .12}, () => button.style.removeProperty("transform"));
    };
    button.cqRelease = release;
    button.addEventListener("pointerdown", press);
    for (const event of ["pointerup", "pointercancel", "pointerleave", "blur"]) button.addEventListener(event, release);
    button.addEventListener("keydown", event => { if (event.key === " " || event.key === "Enter") press(); });
    button.addEventListener("keyup", release);
  };
  const onMotionPreference = () => {
    for (const id of ["codex-quota-trigger", "codex-quota-popover"]) document.getElementById(id)?.toggleAttribute("data-cq-instant", document.visibilityState !== "visible");
    hideRefreshMessage();
    suspendInlineAlert();
    finishMotion();
    syncInlineAlert();
    syncQuotaRetry();
    document.querySelectorAll('#cq-settings button, #cq-settings a').forEach(button => button.cqRelease?.());
    document.querySelectorAll("#cq-local-usage").forEach(syncLocalRefresh);
  };
  reducedMotion.addEventListener("change", onMotionPreference);
  document.addEventListener("visibilitychange", onMotionPreference);
  window.addEventListener("blur", onMotionPreference);
  globalThis.__codexQuotaMotionCleanup = () => {
    disposed = true;
    removeNotice();
    clearInterval(installRetryTimer);
    clearTimeout(quotaRetryTimer);
    for (const timer of requestTimers.values()) clearTimeout(timer);
    hideRefreshMessage();
    finishMotion();
    reducedMotion.removeEventListener("change", onMotionPreference);
    document.removeEventListener("visibilitychange", onMotionPreference);
    window.removeEventListener("blur", onMotionPreference);
    window.removeEventListener("focus", warmSparkbar);
    document.removeEventListener("visibilitychange", warmSparkbar);
    window.removeEventListener("keydown", dismissSummaryOnEscape);
    window.removeEventListener("resize", hideRefreshMessageOnMove);
    window.removeEventListener("scroll", hideRefreshMessageOnMove, true);
    const panel = document.getElementById("cq-settings");
    if (panel) { panel.cqCloseSync?.(); panel.onclose = null; panel.remove(); }
  };
  const dismissSummaryOnEscape = event => {
    if (event.key === "Escape" && document.querySelector("#cq-refresh-message[data-cq-summary]")) hideRefreshMessage();
  };
  const lastScrollTop = new WeakMap();
  const hideRefreshMessageOnMove = (event) => {
    const message = document.getElementById("cq-refresh-message"), owner = message?.cqOwner;
    if (event.type === "scroll" && event.target instanceof Element) {
      const pending = message?.cqPendingFocusScroll;
      lastScrollTop.set(event.target, event.target.scrollTop);
      if (pending && pending.node === event.target && Math.abs(event.target.scrollTop - pending.top) <= 0.5) {
        message.cqPendingFocusScroll = null;
        return;
      }
    }
    if (message?.hasAttribute("data-cq-summary") || event.type === "resize" || event.target === document || event.target === window ||
        (event.target instanceof Element && owner && event.target.contains(owner))) hideRefreshMessage();
  };
  window.addEventListener("resize", hideRefreshMessageOnMove);
  window.addEventListener("scroll", hideRefreshMessageOnMove, true);
  const compactClass = "codex-native-compact-usage";
  const styleId = "codex-native-compact-usage-style";
  const staleAfterMs = 5 * 60 * 1000;
  const failureRetryMs = 60 * 1000;
  const isChinese = /^zh\b/i.test(navigator.language || "");
  const settingsKey = "codex-usage-card.settings.v2";
  const usageTimeZones = new Map([
    ["", ["跟随系统", "Follow system"]],
    ["UTC", ["协调世界时", "UTC"]],
    ["Asia/Shanghai", ["北京时间", "Beijing"]],
    ["Asia/Tokyo", ["日本", "Japan"]],
    ["Asia/Singapore", ["新加坡", "Singapore"]],
    ["Asia/Kolkata", ["印度", "India"]],
    ["Europe/London", ["英国", "United Kingdom"]],
    ["Europe/Paris", ["欧洲中部", "Central Europe"]],
    ["America/New_York", ["美东", "US Eastern"]],
    ["America/Chicago", ["美中", "US Central"]],
    ["America/Denver", ["美国山地", "US Mountain"]],
    ["America/Phoenix", ["亚利桑那", "Arizona"]],
    ["America/Los_Angeles", ["美西", "US Pacific"]],
    ["Australia/Sydney", ["澳东（悉尼）", "Sydney"]],
    ["Pacific/Auckland", ["新西兰", "New Zealand"]],
  ]);
  const defaults = {compact:false, alerts:false, thresholds:"20,10", recovery:false, system:false, hour12:false, timeZone:"", transparency:"blur",
    turnBadges:true, turnUnit:"weekly", budgetPeriod:"off", budgetUnit:"tokens", budgetLimit:0};
  const readSettings = () => {
    try {
      const value = JSON.parse(localStorage.getItem(settingsKey) || "{}");
      const saved = Object.fromEntries(Object.entries(defaults).map(([key, fallback]) => [key,
        typeof value?.[key] === typeof fallback ? value[key] : fallback]));
      if (!["weekly","tokens","api"].includes(saved.turnUnit)) saved.turnUnit = defaults.turnUnit;
      if (!usageTimeZones.has(saved.timeZone)) saved.timeZone = defaults.timeZone;
      if (!["off","today","week"].includes(saved.budgetPeriod)) saved.budgetPeriod = defaults.budgetPeriod;
      if (!["tokens","api"].includes(saved.budgetUnit)) saved.budgetUnit = defaults.budgetUnit;
      return saved;
    } catch { return {...defaults}; }
  };
  let preferences = readSettings();
  const words = (zh, en) => isChinese ? zh : en;
  const releaseSeenKey = "codex-usage-card.release-seen.v1";
  const releaseBase = "https://github.com/DrFanghaiz/codex-usage-card/releases/";
  const releaseVersion = value => {
    if (typeof value !== "string" || !/^(0|[1-9]\d{0,9})\.(0|[1-9]\d{0,9})\.(0|[1-9]\d{0,9})$/.test(value)) return null;
    const parts=value.split(".").map(Number);return parts.every(part=>part<=2147483647)?parts:null;
  };
  const newerRelease = (a,b) => {
    const left=releaseVersion(a),right=releaseVersion(b);
    if(!left||!right)return false;
    for(let i=0;i<3;i++)if(left[i]!==right[i])return left[i]>right[i];
    return false;
  };
  const highestSeenRelease = (...values) => values.reduce((latest,value)=>releaseVersion(value) && (!latest || newerRelease(value,latest)) ? value : latest,null);
  const releaseDate = value => typeof value === "string" && value.length<=40 && /^\d{4}-\d\d-\d\dT/.test(value) && Number.isFinite(Date.parse(value));
  const validRelease = data => data && releaseVersion(data.currentVersion) &&
    (data.latestVersion===null ? data.releaseUrl===null && data.lastSuccessAt===null : releaseVersion(data.latestVersion) &&
      data.releaseUrl===releaseBase+"tag/v"+data.latestVersion && releaseDate(data.lastSuccessAt)) &&
    (data.lastAttemptAt===null || releaseDate(data.lastAttemptAt)) && releaseDate(data.nextCheckAt) &&
    (data.errorCode===null || data.errorCode==="UPDATE_CHECK_FAILED" || data.errorCode==="UPDATE_OFFLINE");
  let releaseState = validRelease(globalThis.__codexQuotaReleasePayload) ? globalThis.__codexQuotaReleasePayload : null;
  let releaseSeen = globalThis.__codexQuotaReleaseSeen || null;
  try {releaseSeen=localStorage.getItem(releaseSeenKey) || releaseSeen;} catch {}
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
    SELF_UPDATE_IN_PROGRESS: words("另一个窗口正在更新。", "An update is already running."),
    SELF_UPDATE_TIMEOUT: words("更新响应超时，请重试。", "Update timed out. Try again.")
  };
  let selfUpdate=null, selfUpdateId=null, selfUpdateDeadline=null, selfUpdateNotice=null;
  const selfUpdateSeenKey="codex-usage-card.self-update-seen.v1";
  try { globalThis.__codexQuotaSelfUpdateSeen=localStorage.getItem(selfUpdateSeenKey) || globalThis.__codexQuotaSelfUpdateSeen; } catch {}
  const dismissSeenUpdate = () => {
    if(selfUpdate?.status!=="succeeded" || globalThis.__codexQuotaSelfUpdateSeen!==selfUpdate.completedAt)return;
    clearTimeout(selfUpdateNotice);
    selfUpdateNotice=null;
    selfUpdate=null;
  };
  const installedVersion = () => releaseState?.currentVersion || globalThis.__codexQuotaInstalledVersion;
  const selfUpdateTarget = () => selfUpdate?.stage ? selfUpdate.targetVersion :
    selfUpdate?.status==="succeeded" && (!hasNewRelease() || !newerRelease(releaseState.latestVersion,selfUpdate.targetVersion)) ? null :
    hasNewRelease() ? releaseState.latestVersion :
    selfUpdate?.status==="failed" && newerRelease(selfUpdate.targetVersion,installedVersion()) ? selfUpdate.targetVersion : null;
  const watchSelfUpdate = () => {
    clearTimeout(selfUpdateDeadline);
    selfUpdateDeadline=setTimeout(()=>{
      selfUpdateId=null;
      selfUpdate={targetVersion:selfUpdate.targetVersion,status:"failed",errorCode:"SELF_UPDATE_TIMEOUT",completedAt:new Date().toISOString()};
      syncReleaseUI();scheduleReleaseCheck();
    }, {checking:45000,downloading:135000,verifying:45000,installing:300000}[selfUpdate.stage]);
  };
  const restoreSelfUpdate = data => {
    if(selfUpdateId || !releaseVersion(data?.targetVersion))return;
    if(data.status==="installing") {
      if(data.targetVersion===installedVersion()) {
        if(selfUpdate?.stage==="installing") { clearTimeout(selfUpdateDeadline); selfUpdate=null; }
        return;
      }
      if(selfUpdate?.stage!=="installing") {
        selfUpdate={...data,stage:"installing"};
        watchSelfUpdate();
      }
      return;
    }
    if(!releaseDate(data.completedAt) || !["succeeded","failed"].includes(data.status))return;
    const age=Date.now()-Date.parse(data.completedAt);
    if(age < -60000 || age > (data.status==="succeeded" ? 600000 : 86400000) ||
      (selfUpdate?.completedAt && Date.parse(selfUpdate.completedAt)>=Date.parse(data.completedAt)))return;
    if(data.status==="succeeded" && (data.targetVersion!==installedVersion() ||
      globalThis.__codexQuotaSelfUpdateSeen===data.completedAt))return;
    clearTimeout(selfUpdateDeadline);
    selfUpdate={...data,stage:null};
  };
  const settingsLayout = (node,change) => {
    const panel=node.closest("#cq-settings");
    if(panel && !paneMotion && !panel.inert && node.getClientRects().length) animateLocalLayout(panel,change);
    else change();
  };
  const syncReleaseUI = () => {
    const available=hasNewRelease(), panel=document.getElementById("cq-settings"),link=panel?.querySelector(".cq-release-link");
    if(available && link && document.visibilityState==="visible" && !panel.hidden && !panel.inert && panel.getAttribute("aria-hidden")!=="true" && panel.closest(":popover-open") && Number(getComputedStyle(panel).opacity)>.99 && visible(link)) {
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
      if (trigger.hasAttribute("aria-describedby")) showSparkbarSummary(trigger);
    }
    if(link) {
      link.href=available?releaseBase+"tag/v"+releaseState.latestVersion:releaseBase+"latest";
      link.firstElementChild.textContent=releaseVersion(installedVersion()) ? `v${installedVersion()}` : words("版本更新","Updates");
      link.lastElementChild.textContent=available ? words(`发现新版本 v${releaseState.latestVersion}`, `New version v${releaseState.latestVersion}`) : words("版本说明","Release notes");
      link.title=releaseCheckFailed?words("暂未确认最新版本；保留上次成功结果。","Latest version not confirmed; previous result retained.")
        :releaseState?.lastSuccessAt && Date.now()<Date.parse(releaseState.nextCheckAt)?available?words("查看更新说明与安装方式","View release notes and installation instructions")
        :newerRelease(releaseState.currentVersion,releaseState.latestVersion)?words("当前版本较新","Current version is newer")
        :words("已是最新稳定版","Latest stable version"):words("暂未确认最新版本","Latest version not confirmed");
      link.setAttribute("aria-label",`${link.firstElementChild.textContent} · ${link.lastElementChild.textContent} · ${link.title}`);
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
      update.textContent=mode==="failed" ? words("重试更新","Retry update") : words("立即更新","Update now");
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
    if(succeeded && !selfUpdateNotice && !localLayout && !paneMotion && !disposed && document.visibilityState==="visible" &&
       !panel.inert && panel.closest(":popover-open") && visible(progress)) {
      globalThis.__codexQuotaSelfUpdateSeen=selfUpdate.completedAt;
      try {localStorage.setItem(selfUpdateSeenKey,selfUpdate.completedAt);} catch {}
      selfUpdateNotice=setTimeout(()=>{dismissSeenUpdate();syncReleaseUI();},3000);
    }
  };
  const scheduleReleaseCheck = () => {
    clearTimeout(releaseTimer);releaseTimer=null;
    if(disposed || document.visibilityState!=="visible" || releaseRequest || selfUpdateId)return;
    releaseTimer=setTimeout(()=>requestReleaseCheck(),selfUpdate?.stage==="installing" ? 2000 :
      Math.min(86400000,Math.max(0,releaseDue-Date.now())));
  };
  const requestReleaseCheck = (force=false) => {
    if(disposed || document.visibilityState!=="visible" || releaseRequest || selfUpdateId || force && selfUpdate?.stage)return;
    releaseRequest=`release-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    syncReleaseUI();
    const id=releaseRequest;
    releaseDeadline=setTimeout(()=>{
      if(releaseRequest!==id)return;
      releaseRequest=null;releaseCheckFailed=true;releaseDue=Date.now()+86400000;
      if(releaseState) {releaseState={...releaseState,errorCode:"UPDATE_CHECK_FAILED",nextCheckAt:new Date(releaseDue).toISOString()};globalThis.__codexQuotaReleasePayload=releaseState;}
      syncReleaseUI();scheduleReleaseCheck();
    },20000);
    if(force) console.info("__codexQuotaReleaseRequest__",id,"force");
    else console.info("__codexQuotaReleaseRequest__",id);
  };
  globalThis.__codexQuotaUpdateRelease = (data,id) => {
    if(disposed || id!==releaseRequest || !validRelease(data))return;
    clearTimeout(releaseDeadline);releaseDeadline=null;releaseRequest=null;
    if(data.errorCode && releaseState?.latestVersion && (!data.lastSuccessAt || Date.parse(data.lastSuccessAt)<Date.parse(releaseState.lastSuccessAt)))
      data={...data,latestVersion:releaseState.latestVersion,releaseUrl:releaseState.releaseUrl,lastSuccessAt:releaseState.lastSuccessAt};
    releaseState={...data};globalThis.__codexQuotaReleasePayload=releaseState;
    releaseCheckFailed=Boolean(data.errorCode);releaseDue=Math.max(Date.now()+60000,Date.parse(data.nextCheckAt));
    restoreSelfUpdate(data.selfUpdate);
    syncReleaseUI();scheduleReleaseCheck();
  };
  const requestSelfUpdate = event => {
    const targetVersion=selfUpdateTarget();
    if(!event.isTrusted || disposed || !targetVersion || selfUpdate?.stage || releaseRequest)return;
    clearTimeout(releaseTimer);clearTimeout(selfUpdateNotice);selfUpdateNotice=null;
    selfUpdateId=`update-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    selfUpdate={stage:"checking",targetVersion};
    watchSelfUpdate();syncReleaseUI();
    console.info("__codexQuotaSelfUpdateRequest__",selfUpdateId,targetVersion);
  };
  globalThis.__codexQuotaUpdateSelfUpdate = (data,id) => {
    if(disposed || !selfUpdateId || id!==selfUpdateId || data?.targetVersion!==selfUpdate?.targetVersion)return;
    if(Object.hasOwn(selfUpdateStages,data.stage)) {
      const changed=data.stage!==selfUpdate.stage;
      if(changed && updateSteps.indexOf(data.stage)<updateSteps.indexOf(selfUpdate.stage))return;
      const floor=selfUpdateStages[data.stage].progress;
      const progress=Math.max(floor,selfUpdate.progress ?? 0,Number.isInteger(data.progress) ? Math.min(100,data.progress) : 0);
      if(!changed && data.receivedBytes<selfUpdate.receivedBytes)return;
      selfUpdate=changed ? {...data,progress} : {...selfUpdate,...data,progress};
      if(changed)watchSelfUpdate();
    } else if(data.status==="failed" || data.status==="succeeded") {
      clearTimeout(selfUpdateDeadline);selfUpdateId=null;
      if(data.status==="succeeded" && releaseState) {
        releaseState={...releaseState,currentVersion:data.targetVersion};
        globalThis.__codexQuotaReleasePayload=releaseState;
      }
      selfUpdate={...data,stage:null};
    } else return;
    syncReleaseUI();scheduleReleaseCheck();
  };
  restoreSelfUpdate(globalThis.__codexQuotaSelfUpdateStatus);
  const releaseVisibility = () => {
    if(document.visibilityState!=="visible"){clearTimeout(releaseTimer);releaseTimer=null;return;}
    syncReleaseUI();scheduleReleaseCheck();
  };
  const releaseStorage = event => {if(event.key===releaseSeenKey || event.key===null){releaseSeen=highestSeenRelease(releaseSeen,event.newValue);syncReleaseUI();}};
  document.addEventListener("visibilitychange",releaseVisibility);
  window.addEventListener("storage",releaseStorage);
  globalThis.__codexQuotaReleaseCleanup = () => {
    clearTimeout(releaseTimer);clearTimeout(releaseDeadline);releaseRequest=null;
    clearTimeout(selfUpdateDeadline);clearTimeout(selfUpdateNotice);selfUpdateId=null;
    document.removeEventListener("visibilitychange",releaseVisibility);window.removeEventListener("storage",releaseStorage);
    delete globalThis.__codexQuotaUpdateRelease;
    delete globalThis.__codexQuotaUpdateSelfUpdate;
  };
  const requestErrorReasons = {
    AUTH_REQUIRED: words("请重新登录", "Sign in again"),
    RATE_LIMITED: words("服务端限流", "Rate limited"),
    REQUEST_TIMEOUT: words("刷新超时，可重试", "Refresh timed out; retry"),
    NETWORK_CONFIG_INVALID: words("网络配置无效，请检查设置", "Invalid network configuration; check settings"),
    NETWORK_CONFIG_UNREADABLE: words("无法读取网络配置", "Cannot read network configuration"),
    PROXY_CONNECTION_FAILED: words("无法连接代理，请检查代理服务", "Cannot connect to proxy; check the proxy service"),
    PROXY_AUTH_REQUIRED: words("代理要求身份验证", "Proxy authentication required"),
    CONNECTION_FAILED: words("无法连接额度服务", "Cannot connect to the quota service"),
    DNS_FAILED: words("域名解析失败，请检查网络", "DNS lookup failed; check the network"),
    TLS_FAILED: words("安全连接失败，请检查证书或代理", "Secure connection failed; check certificates or proxy"),
    ACCESS_DENIED: words("额度服务拒绝访问", "Quota service denied access"),
    NETWORK_ERROR: words("网络请求失败，可重试", "Network request failed; retry"),
    INVALID_RESPONSE: words("额度响应无效，可重试", "Invalid quota response; retry"),
  };
  const networkSources = {
    default: words("默认设置", "Default setting"), explicit: words("用户设置", "User setting"),
    "legacy-process-https": words("已迁移：进程 HTTPS 代理", "Migrated: process HTTPS proxy"),
    "legacy-user-https": words("已迁移：用户 HTTPS 代理", "Migrated: user HTTPS proxy"),
    "legacy-process-http": words("已迁移：进程 HTTP 代理", "Migrated: process HTTP proxy"),
    "legacy-user-http": words("已迁移：用户 HTTP 代理", "Migrated: user HTTP proxy"),
    "legacy-file": words("已迁移：旧代理文件", "Migrated: legacy proxy file"),
    "legacy-default": words("已迁移：旧默认代理", "Migrated: legacy default proxy"),
    unknown: words("未知", "Unknown"),
  };
  const sanitizeNetworkDiagnosis = (value) => {
    if (!value || !["system", "proxy", "unknown"].includes(value.NetworkMode) ||
        typeof value.ProxySource !== "string" || !Object.hasOwn(networkSources, value.ProxySource) ||
        (value.LastRequestError != null && (typeof value.LastRequestError !== "string" || !Object.hasOwn(requestErrorReasons, value.LastRequestError))) ||
        typeof value.NetworkCheckedAt !== "string" ||
        !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|\+00:00)$/.test(value.NetworkCheckedAt) ||
        !Number.isFinite(Date.parse(value.NetworkCheckedAt)) ||
        new Date(value.NetworkCheckedAt).toISOString().slice(0, 19) !== value.NetworkCheckedAt.slice(0, 19)) return null;
    let endpoint = null;
    if (value.NetworkMode === "proxy" && value.ProxyEndpoint !== null) {
      if (typeof value.ProxyEndpoint !== "string") return null;
      try {
        const url = new URL(value.ProxyEndpoint);
        if (url.protocol !== "http:" || !url.hostname) return null;
        endpoint = `${url.protocol}//${url.hostname}:${url.port || "80"}`;
      } catch { return null; }
    }
    return {NetworkMode: value.NetworkMode, ProxySource: value.ProxySource, ProxyEndpoint: endpoint,
      LastRequestError: value.LastRequestError ?? null, NetworkCheckedAt: new Date(value.NetworkCheckedAt).toISOString()};
  };
  const thresholds = () => [...new Set(preferences.thresholds.split(",").map(Number))]
    .filter(value => Number.isFinite(value) && value > 0 && value < 100).sort((a, b) => b - a);

  let inlineAlert = null;
  const inlineQueue = [];
  const pauseInlineTimer = () => {
    if (!inlineAlert) return;
    if (inlineAlert.started != null) inlineAlert.remaining = Math.max(0, inlineAlert.remaining - (performance.now() - inlineAlert.started));
    clearTimeout(inlineAlert.timer);
    inlineAlert.started = null;
  };
  const clearInlineVisual = () => {
    const trigger = document.getElementById("codex-quota-trigger");
    const visual = inlineAlert?.visual;
    for (const animation of visual?.animations || []) { animation.onfinish = null; animation.cancel(); }
    if (inlineAlert) inlineAlert.visual = null;
    trigger?.removeAttribute("data-cq-alert-visible");
    const layer = trigger?.querySelector(".cq-inline-alert");
    if (layer) { layer.hidden = true; layer.querySelector(".cq-inline-source")?.remove(); }
    const surface = trigger?.querySelector(".cq-inline-surface");
    if (surface) { surface.hidden = true; surface.style.removeProperty("opacity"); }
  };
  const captureInlineAlert = () => {
    const visual = inlineAlert?.visual, trigger = document.getElementById("codex-quota-trigger");
    if (!visual || reducedMotion.matches || document.visibilityState !== "visible") return null;
    const layer = trigger.querySelector(".cq-inline-alert"), surface = trigger.querySelector(".cq-inline-surface");
    const clone = layer.cloneNode(true);
    const originals = [layer, ...layer.querySelectorAll("*")], copies = [clone, ...clone.querySelectorAll("*")];
    // Freeze only our small owned layer, including the current WAAPI presentation frame.
    originals.forEach((node, index) => {
      const css = getComputedStyle(node), copy = copies[index];
      for (const name of ["display", "position", "left", "top", "right", "bottom", "width", "height", "box-sizing", "padding", "margin", "gap", "align-items", "justify-content", "flex", "font-family", "font-size", "font-weight", "font-style", "line-height", "font-variant-numeric", "font-feature-settings", "letter-spacing", "white-space", "color", "background", "border", "border-radius", "opacity", "transform", "transform-origin", "overflow", "visibility", "fill", "stroke", "stroke-width", "stroke-dasharray", "stroke-dashoffset"]) copy.style.setProperty(name, css.getPropertyValue(name));
      copy.removeAttribute("id");
      copy.style.transition = "none";
      copy.style.pointerEvents = "none";
    });
    const rect = layer.getBoundingClientRect(), css = getComputedStyle(surface);
    Object.assign(clone.style, {left: "0", top: "0", transformOrigin: "0 0", transform: `scale(${rect.width / layer.offsetWidth})`});
    const elapsed = Number(visual.animations?.[0]?.currentTime || 0);
    return {clone, rect, color: css.backgroundColor, border: css.borderColor, opacity: Number(css.opacity),
      progress: visual.generator ? visual.generator.next(elapsed).value : visual.initial,
      velocity: visual.generator ? visual.generator.velocity(elapsed) : 0};
  };
  const suspendInlineAlert = () => {
    pauseInlineTimer();
    clearInlineVisual();
    const trigger = document.getElementById("codex-quota-trigger");
    if (trigger) hideRefreshMessage(trigger);
  };
  const syncRailAlertHint = trigger => {
    if (trigger.matches('[data-cq-collapsed][data-cq-alert-visible]:is(:hover,:focus-visible)')) {
      showTriggerHint(trigger, inlineAlert?.announced);
    } else if (!trigger.hasAttribute("aria-describedby")) hideRefreshMessage(trigger);
  };
  const removeNotice = () => {
    suspendInlineAlert();
    inlineAlert = null;
    inlineQueue.length = 0;
    const trigger = document.getElementById("codex-quota-trigger");
    trigger?.removeAttribute("data-cq-alert");
    if (trigger?.cqBaseLabel) { trigger.setAttribute("aria-label", trigger.cqBaseLabel); trigger.title = trigger.cqBaseTitle; }
    const announcement = document.getElementById("cq-inline-announcement");
    if (announcement) announcement.textContent = "";
  };
  // Also disposes reminders from the previous UI revision during hot injection.
  globalThis.__codexQuotaNoticeCleanup = removeNotice;
  const nextInlineAlert = () => {
    suspendInlineAlert();
    inlineAlert = null;
    const next = inlineQueue.shift();
    if (next) inlineAlert = {item: next, remaining: 6000, started: null, visual: null, leaving: false};
    syncInlineAlert();
  };
  const updateInlineTimer = () => {
    pauseInlineTimer();
    const state = inlineAlert, trigger = document.getElementById("codex-quota-trigger");
    if (!state || state.leaving || !trigger || !visible(trigger) || document.visibilityState !== "visible" ||
        trigger.matches(":hover") || trigger.contains(document.activeElement) ||
        trigger.getAttribute("aria-expanded") === "true" || quotaShell?.popup.matches(":popover-open") || sharedPopover || paneMotion ||
        state.visual?.animations?.length) return;
    state.started = performance.now();
    state.timer = setTimeout(() => {
      pauseInlineTimer();
      if (inlineAlert !== state) return;
      state.leaving = true;
      animateInlineAlert(0);
    }, state.remaining);
  };
  const animateInlineAlert = target => {
    const state = inlineAlert, visual = state?.visual;
    if (!state) return;
    if (!visual) { if (!target) nextInlineAlert(); else updateInlineTimer(); return; }
    pauseInlineTimer();
    visual.target = target;
    const complete = () => {
      if (inlineAlert !== state || state.visual !== visual) return;
      for (const animation of visual.animations || []) { animation.onfinish = null; animation.cancel(); }
      visual.animations = [];
      visual.generator = null;
      visual.initial = target;
      for (const [node, frame] of visual.framesAt(target)) finalStyle(node, frame);
      if (!target) nextInlineAlert(); else updateInlineTimer();
    };
    if (reducedMotion.matches || document.visibilityState !== "visible") complete();
    else playSpring(visual, target, complete);
  };
  const isMidCycleReset = (previousUsed, currentUsed) =>
    Number.isFinite(previousUsed) && Number.isFinite(currentUsed) && currentUsed < previousUsed &&
    (currentUsed === 0 || (previousUsed - currentUsed >= 20 && currentUsed <= 10));
  const isInlineAlertStale = (item, latest) => {
    if (!latest || !Number.isFinite(latest.usedPercent) || !Number.isFinite(latest.resetAt) ||
        latest.resetAt <= Date.now() / 1000 || Math.abs(latest.resetAt - item.resetAt) > 1) return true;
    const latestRemaining = 100 - latest.usedPercent;
    if (item.recovered) return latestRemaining < item.remaining - 10 || (preferences.alerts && thresholds().some(limit => latestRemaining <= limit));
    return isMidCycleReset(100 - item.remaining, latest.usedPercent);
  };
  const pruneInlineQueue = () => {
    const windows = globalThis.__codexQuotaOfficialPayload?.windows || [];
    for (let i = inlineQueue.length - 1; i >= 0; i--) {
      const latest = windows.find(item => item.label === inlineQueue[i].window);
      if (isInlineAlertStale(inlineQueue[i], latest)) inlineQueue.splice(i, 1);
    }
  };
  const syncInlineAlert = () => {
    const trigger = document.getElementById("codex-quota-trigger");
    if (!trigger || disposed) return;
    const state = inlineAlert;
    if (!state) {
      trigger.removeAttribute("data-cq-alert");
      if (trigger.cqBaseLabel) { trigger.setAttribute("aria-label", trigger.cqBaseLabel); trigger.title = trigger.cqBaseTitle; }
      return;
    }
    const latest = globalThis.__codexQuotaOfficialPayload?.windows?.find(item => item.label === state.item.window);
    // Never continue an old reset cycle's reminder or reversed recovery banner with stale semantics.
    if (isInlineAlertStale(state.item, latest)) { pruneInlineQueue(); nextInlineAlert(); return; }
    state.item.remaining = 100 - latest.usedPercent;
    const item = state.item;
    const label = `${item.label}${words(item.recovered ? "已恢复" : "剩余", item.recovered ? " replenished" : " remaining")}`;
    const text = `${label} ${formatPercent(item.remaining)}%`;
    trigger.dataset.cqAlert = item.recovered ? "recovery" : "low";
    trigger.setAttribute("aria-label", `${trigger.cqBaseLabel || ""} · ${text}`);
    trigger.title = trigger.hasAttribute("data-cq-collapsed") ? "" : `${trigger.cqBaseTitle || ""} · ${text}`;
    const announcement = document.getElementById("cq-inline-announcement");
    if (announcement && state.announced !== text) { announcement.textContent = text; state.announced = text; }
    if (!visible(trigger) || trigger.getAttribute("aria-expanded") === "true" || quotaShell?.popup.matches(":popover-open") || sharedPopover || paneMotion) {
      suspendInlineAlert(); return;
    }
    const layer = trigger.querySelector(".cq-inline-alert"), surface = trigger.querySelector(".cq-inline-surface");
    if (trigger.hasAttribute("data-cq-collapsed")) {
      clearInlineVisual(); trigger.setAttribute("data-cq-alert-visible", ""); syncRailAlertHint(trigger); updateInlineTimer(); return;
    }
    const normal = trigger.querySelector(trigger.hasAttribute("data-cq-graphical") ? ":scope > .cq-trigger-graphics" : ":scope > .cq-trigger-copy");
    const box = normal.getBoundingClientRect(), origin = trigger.getBoundingClientRect();
    const scale = origin.width / trigger.offsetWidth || 1;
    const width = box.width / scale;
    const key = [text, box.left, box.top, box.width, box.height, origin.left, origin.top, normal.innerHTML].join("|");
    if (state.visual?.key === key) { updateInlineTimer(); return; }
    const old = state.visual;
    const elapsed = Number(old?.animations?.[0]?.currentTime || 0);
    const initial = old?.generator ? old.generator.next(elapsed).value : old?.initial ?? state.resume?.progress ?? 0;
    const velocity = old?.generator ? old.generator.velocity(elapsed) : state.resume?.velocity || 0;
    state.resume = null;
    pauseInlineTimer(); clearInlineVisual();
    layer.hidden = false; surface.hidden = false;
    layer.style.left = ((box.left - origin.left) / scale - trigger.clientLeft) + "px";
    layer.style.top = ((trigger.clientHeight - 24) / 2) + "px";
    layer.style.width = width + "px";
    layer.querySelector(".cq-inline-label").textContent = label;
    layer.querySelector(".cq-inline-digits").textContent = formatPercent(item.remaining);
    const source = normal.cloneNode(true);
    source.removeAttribute("aria-hidden");
    source.classList.add("cq-inline-source");
    source.style.fontFamily = getComputedStyle(normal).fontFamily;
    layer.prepend(source);
    const incomingLabel = layer.querySelector(".cq-inline-label"), incomingValue = layer.querySelector(".cq-inline-value");
    const fromLabel = source.querySelector(item.window === "Weekly" ? ".cq-trigger-week-label" : ".cq-trigger-window-label");
    const fromValue = [...source.querySelectorAll("[data-cq-window]")].find(node => node.dataset.cqWindow === item.window);
    const labelX = fromLabel ? (fromLabel.getBoundingClientRect().left - box.left) / scale : 0;
    const valueX = fromValue ? (fromValue.getBoundingClientRect().left - box.left) / scale : width - incomingValue.offsetWidth;
    const destinationX = width - incomingValue.offsetWidth;
    const smooth = (p, start, end) => { const n = Math.max(0, Math.min(1, (p - start) / (end - start))); return n * n * (3 - 2 * n); };
    const framesAt = progress => {
      const p = Math.max(0, Math.min(1, progress));
      const frames = new Map([
        [surface, {opacity: smooth(p, .02, .85)}],
        [incomingLabel, {opacity: smooth(p, .15, .85), transform: `translate3d(${labelX * (1-p)}px,0,0)`}],
        [incomingValue, {opacity: smooth(p, .35, 1), transform: `translate3d(${(valueX-destinationX)*(1-p)}px,0,0) scale(${1-.07*(1-p)})`}],
      ]);
      for (const child of source.children.length ? source.children : [source]) {
        let transform = `translate3d(${-4*p}px,0,0)`;
        if (child === fromLabel) transform = `translate3d(${-labelX*p}px,0,0)`;
        if (child === fromValue) transform = `translate3d(${(destinationX-valueX)*p}px,0,0) scale(${1+.07*p})`;
        if (child.classList.contains("cq-trigger-weekly-bar")) transform = `scaleX(${1-p})`;
        frames.set(child, {opacity: 1-smooth(p, 0, .65), transform});
      }
      return frames;
    };
    state.visual = {key, initial, velocity, framesAt, target: state.leaving ? 0 : 1};
    trigger.setAttribute("data-cq-alert-visible", "");
    if (initial === 1 && !state.leaving) {
      for (const [node, frame] of framesAt(1)) finalStyle(node, frame);
      updateInlineTimer();
    } else animateInlineAlert(state.leaving ? 0 : 1);
  };
  const announceQuota = (message, details) => {
    if (document.visibilityState === "visible") {
      for (const detail of details) {
        for (let i = inlineQueue.length - 1; i >= 0; i--) if (inlineQueue[i].window === detail.window) inlineQueue.splice(i, 1);
        if (inlineAlert?.item.window === detail.window) {
          inlineAlert.item = detail;
          inlineAlert.remaining = 6000;
          inlineAlert.started = null;
          inlineAlert.leaving = false;
          if (inlineAlert.visual) inlineAlert.visual.key = "";
        } else inlineQueue.push(detail);
      }
      if (!inlineAlert) nextInlineAlert(); else syncInlineAlert();
    }
    notifySystem(message, "codex-usage-card");
  };

  const notifySystem = (body, tag) => {
    if (!preferences.system || typeof Notification === "undefined" || Notification.permission !== "granted") return false;
    try { new Notification("Codex Usage Card", {body, tag, silent:true}); return true; }
    catch { return false; }
  };

  const checkAlerts = async (kind, data) => {
    const canNotify = () => preferences.system && typeof Notification !== "undefined" && Notification.permission === "granted";
    if ((!preferences.alerts && !preferences.recovery) || (document.visibilityState !== "visible" && !canNotify())) return;
    const scope = globalThis.__codexQuotaSessionScope;
    const generation = alertGeneration;
    if (!scope) return;
    const windows = data.windows;
    const run = () => {
      if (disposed || generation !== alertGeneration || scope !== globalThis.__codexQuotaSessionScope ||
          (document.visibilityState !== "visible" && !canNotify())) return;
      const key = "codex-usage-card.alerts.v2";
      let rawStored;
      try { rawStored = localStorage.getItem(key); }
      catch { return; } // Shared storage is required to guarantee cross-window deduplication.
      let stored = {};
      if (rawStored) {
        try { const parsed = JSON.parse(rawStored); if (parsed && typeof parsed === "object") stored = parsed; }
        catch { stored = {}; }
      }
      const rawRecords = stored?.scope === scope && stored.records && typeof stored.records === "object" ? stored.records : {};
      const records = {};
      for (const [k, v] of Object.entries(rawRecords)) {
        if (v && typeof v === "object" && Number.isFinite(v.remaining) && v.remaining >= 0 && v.remaining <= 100 &&
            Number.isFinite(v.resetAt) && v.resetAt > 0) {
          records[k] = {remaining: v.remaining, resetAt: v.resetAt, sent: Array.isArray(v.sent) ? v.sent.filter(Number.isFinite) : []};
        }
      }
      const messages = [];
      const details = [];
      const nowSec = Date.now() / 1000;
      for (const item of windows || []) {
        if (!Number.isFinite(item.usedPercent) || item.usedPercent < 0 || item.usedPercent > 100 ||
            !Number.isFinite(item.resetAt) || item.resetAt <= nowSec) continue;
        const remaining = 100 - item.usedPercent;
        const label = item.label === "Weekly" ? words("本周", "Weekly") : item.label === "5h" ? words("5 小时", "5h") : item.label;
        const detail = {label, window: item.label, remaining, resetAt: item.resetAt};
        const previous = records[item.label] || null;
        const previousUsed = previous ? 100 - previous.remaining : null;
        const resetShifted = Boolean(previous && Math.abs(item.resetAt - previous.resetAt) > 1);
        const inCycleReset = Boolean(previous && isMidCycleReset(previousUsed, item.usedPercent));
        const cycleChanged = resetShifted || inCycleReset;
        const replenished = Boolean(previous && remaining > previous.remaining && cycleChanged);
        const sent = cycleChanged ? [] : previous?.sent || [];
        const crossed = preferences.alerts ? thresholds().filter(limit => remaining <= limit && !sent.includes(limit)) : [];
        if (crossed.length) {
          messages.push(`${item.label}: ${words("额度偏低，剩余", "Low quota, remaining")} ${formatPercent(remaining)}%`);
          details.push(detail);
          sent.push(...crossed);
        } else if (preferences.recovery && replenished) {
          messages.push(`${item.label}: ${words("额度已恢复，剩余", "Quota replenished, remaining")} ${formatPercent(remaining)}%`);
          details.push({...detail, recovered: true});
        }
        records[item.label] = {remaining, resetAt: item.resetAt, sent};
      }
      try { localStorage.setItem(key, JSON.stringify({scope, records})); }
      catch { return; }
      if (messages.length) announceQuota(messages.join(" · "), details);
    };
    // Web Locks serialize the read/write across Codex windows without another timer.
    if (navigator.locks) await navigator.locks.request("codex-usage-card.alerts", run);
  };

  globalThis.__codexQuotaUpdateDiagnosis = (data, requestId) => {
    if (!diagnosisRequest || diagnosisRequest.id !== requestId || diagnosisRequest.scope !== globalThis.__codexQuotaSessionScope) return;
    diagnosisRequest = null;
    data ??= {errorCode:"DIAGNOSIS_UNAVAILABLE"};
    const output = document.getElementById("cq-diagnosis");
    if (!output) return;
    clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
    const unknown = words("未记录", "Not recorded");
    const buildLines = releaseVersion(data?.HelperVersion) ? [
      [words("后台版本", "Helper version"), `v${data.HelperVersion}`],
      [words("已加载界面", "Loaded UI"), releaseVersion(data.UiVersion) ? `v${data.UiVersion}` : unknown],
      [words("版本一致性", "Build match"), data.UiBuildMatches === true ? words("匹配", "Matched") :
        data.UiBuildMatches === false ? words("不匹配", "Mismatch") : words("无法核对", "Unverified")],
    ].map(([label, value]) => `${label}: ${value}`).join("\n") : "";
    const showDiagnosis = text => settingsLayout(output.parentElement, () => {
      output.closest("#cq-settings").querySelector(".cq-copy").hidden=Boolean(data.errorCode && !buildLines);
      output.textContent=text;
    });
    if (data?.errorCode) {
      const message = data.errorCode === "PWSH7_NOT_FOUND" ? words("请安装 PowerShell 7 或将 pwsh.exe 加入 PATH，再运行自检。", "Install PowerShell 7 or add pwsh.exe to PATH, then retry.") :
        words("自检未完成，请重试或运行 doctor.ps1。", "Diagnosis unavailable. Retry or run doctor.ps1.");
      showDiagnosis([message, buildLines].filter(Boolean).join("\n"));
      return;
    }
    const labels = {TaskActionMatches: words("启动任务", "Startup task"), HelperWindowless: words("无窗口 Helper", "Windowless helper"),
      CdpEndpointFound: words("调试连接", "Debug connection"), MainPageFound: words("主页面", "Main page"), CardVisible: words("入口可见", "Entry visible")};
    const network = sanitizeNetworkDiagnosis(data);
    const networkLines = [
      [words("网络模式", "Network mode"), network?.NetworkMode === "system" ? words("系统网络", "System network") : network?.NetworkMode === "proxy" ? words("指定代理", "Explicit proxy") : unknown],
      [words("代理来源", "Proxy source"), network ? networkSources[network.ProxySource] : unknown],
      [words("代理地址", "Proxy endpoint"), network?.ProxyEndpoint || (network?.NetworkMode === "system" ? words("由 Windows 决定", "Managed by Windows") : unknown)],
      [words("最近请求错误", "Last request error"), network?.LastRequestError ? requestErrorReasons[network.LastRequestError] : network ? words("无", "None") : unknown],
      [words("网络记录时间", "Network checked at"), network ? new Date(network.NetworkCheckedAt).toLocaleString(navigator.language, {hour12: preferences.hour12}) : unknown],
    ];
    showDiagnosis(Object.entries(labels).map(([key, label]) => `${label}: ${data[key] === true
      ? words("正常", "OK") : data[key] === false ? words("未就绪", "Not ready") : words("未检查", "Not checked")}`).join("\n") +
      (Number.isInteger(data.WindowCount) ? `\n${words("可见入口／主窗口", "Visible entries / main windows")}: ${data.VisibleCardCount} / ${data.WindowCount}${data.UninspectedWindowCount ? ` (${words("未检查", "not checked")}: ${data.UninspectedWindowCount})` : ""}` : "") +
      (Array.isArray(data.StageCodes) && data.StageCodes.length ? "\n" + data.StageCodes.join(", ") : "") +
      "\n" + networkLines.map(([label, value]) => `${label}: ${value}`).join("\n") +
      (buildLines ? "\n" + buildLines : ""));
  };

  const syncAge = stamp => {
    if (!releaseDate(stamp)) return words("待同步", "Pending sync");
    const minutes = Math.max(0, Math.floor((Date.now() - Date.parse(stamp)) / 60000));
    if (!minutes) return words("刚刚", "Just now");
    if (minutes < 60) return words(`${minutes}分钟前`, `${minutes} min ago`);
    return new Intl.RelativeTimeFormat(navigator.language).format(
      -Math.floor(minutes / (minutes < 1440 ? 60 : 1440)), minutes < 1440 ? "hour" : "day");
  };
  const syncPresence = value => value === "active" || value === "online" || value === "offline" ? value : null;
  const syncPresenceLabel = state => state === "active" ? words("运行中", "Running")
    : state === "online" ? words("在线", "Online")
    : state === "offline" ? words("离线", "Offline") : "";
  const appendPresenceDot = (parent, state) => {
    if (!state) return;
    const dot = document.createElement("span");
    dot.className = "cq-presence-dot";
    dot.dataset.presence = state;
    dot.title = syncPresenceLabel(state);
    dot.setAttribute("aria-hidden", "true");
    parent.prepend(dot);
  };
  const syncError = code => {
    switch (code) {
      case "SYNC_ACCOUNT_REQUIRED": return words("请先登录 ChatGPT 账号", "Sign in to ChatGPT first");
      case "SYNC_ACCOUNT_MISMATCH": return words("与当前账号不匹配", "Wrong ChatGPT account");
      case "SYNC_INVITE_INVALID": return words("邀请码无效", "Invalid invite code");
      case "SYNC_RELAY_URL_INVALID": return words("请输入 HTTPS 地址", "Use an HTTPS URL");
      case "SYNC_AUTH_FAILED": return words("密钥无效或已移出", "Invalid key or removed");
      case "SYNC_MEMBER_LIMIT": return words("成员数已达上限", "Member limit reached");
      case "SYNC_DISABLED": return words("同步已关闭", "Sync is off");
      case "SYNC_NETWORK_ERROR": case "REQUEST_TIMEOUT": case "TIMEOUT":
        return words("连接失败，请检查网络或代理", "Connection failed; check network");
      default: return words("同步失败", "Sync failed");
    }
  };
  const createSyncSection = panel => {
    const section = document.createElement("section");
    section.className = "cq-sync";
    const controls = document.createElement("fieldset"), feedback = document.createElement("p");
    controls.setAttribute("aria-label", words("合用同步", "Shared sync"));
    feedback.setAttribute("role", "status");
    section.append(controls, feedback);
    const add = (parent, tag, text) => {
      const el = document.createElement(tag);
      if (text) el.textContent = text;
      parent.append(el);
      return el;
    };
    const field = (parent, name, label, placeholder = "", type = "text") => {
      const wrap = add(parent, "label", label);
      wrap.className = "cq-sync-field";
      const input = add(wrap, "input");
      input.type = type;
      input.name = name;
      input.placeholder = placeholder;
      input.autocomplete = "off";
      return input;
    };
    const button = (parent, label, click, fields = []) => {
      const el = add(parent, "button", label);
      el.type = "button";
      el.onclick = click;
      for (const input of fields) input.onkeydown = event => {
        if (event.key === "Enter" && !event.isComposing) { event.preventDefault(); el.click(); }
      };
      return el;
    };
    const confirmAction = (trigger, warning, confirm, commit) => {
      const strip = document.createElement("div");
      strip.className = "cq-sync-confirm";
      if (warning) add(strip, "span", warning);
      const actions = add(strip, "div");
      const close = () => {
        strip.remove();
        trigger.hidden = false;
      };
      const cancel = button(actions, words("取消", "Cancel"), () => {
        animateLocalLayout(panel, close);
        (trigger.querySelector("input") || trigger).focus({preventScroll:true});
      });
      const accept = button(actions, confirm, event => {
        if (event.detail > 1) return;
        animateLocalLayout(panel, close);
        commit();
      });
      accept.dataset.confirm = "";
      // A second click at the old Remove position lands on Cancel.
      if (!warning) actions.prepend(accept);
      animateLocalLayout(panel, () => {
        controls.querySelector(".cq-sync-confirm")?.cqCancel();
        strip.cqCancel = close;
        trigger.hidden = trigger.tagName === "BUTTON";
        trigger.after(strip);
      });
      cancel.focus({preventScroll:true});
    };
    let pending, timer, inviteCode = "", syncChanged = false, membersExpanded = false;
    const send = query => {
      if (pending || localOnly || !section.isConnected || !globalThis.__codexQuotaUpdateSync) return;
      const id = `sync-${requestEpoch}-${++requestSequence}`;
      pending = id;
      controls.dataset.pending = query.action;
      controls.disabled = true;
      if(feedback.textContent) settingsLayout(section,()=>{feedback.textContent="";});
      timer = setTimeout(() => globalThis.__codexQuotaUpdateSync?.({ok:false, errorCode:"TIMEOUT"}, id), 20000);
      // The console retains arguments. Pass credentials only to the Helper's one-time read.
      globalThis.__codexQuotaTakeSyncRequest = requestId => {
        if (id !== requestId || pending !== id || !query) return null;
        delete globalThis.__codexQuotaTakeSyncRequest;
        const text = JSON.stringify(query);
        query = null;
        return text;
      };
      console.debug("__codexQuotaSyncRequest__", id);
    };
    const copyInvite = async (output, status, automatic = false) => {
      try { await navigator.clipboard.writeText(output.value); }
      catch { if (output.isConnected) { output.select(); status.textContent = words("请手动复制", "Select and copy"); } return; }
      if (output.isConnected) status.textContent = words(automatic ? "邀请码已自动复制" : "已复制邀请码", "Invite copied");
    };
    const render = data => {
      const moreOpen = controls.querySelector(".cq-sync-more")?.open;
      const adminOpen = controls.querySelector(".cq-sync-admin-fold")?.open ?? true;
      controls.replaceChildren();
      if (!data.configured) {
        inviteCode = "";
        const modes = add(controls, "div");
        modes.className = "cq-sync-modes";
        modes.setAttribute("role", "group");
        modes.setAttribute("aria-label", words("加入或创建组", "Join or create a group"));
        const marker = add(modes, "i");
        marker.setAttribute("aria-hidden", "true");
        const area = add(controls, "div");
        const join = document.createElement("div"), create = document.createElement("div");
        join.className = create.className = "cq-sync-form-card";
        const invite = field(join, "sync-invite", words("邀请码", "Invite code"), words("粘贴邀请码", "Paste invite code"));
        button(join, words("加入合用组", "Join group"), () => send({action:"join_invite", inviteCode:invite.value.trim()}), [invite]).className = "cq-sync-primary";
        const relay = field(create, "sync-relay-url", words("中继地址", "Relay URL"), "https://...");
        const secret = field(create, "sync-admin-secret", words("管理员密钥", "Admin secret"), "", "password");
        const owner = field(create, "sync-owner-nickname", words("我的昵称", "Nickname"), words("房主", "Owner"));
        button(create, words("创建并启用", "Create & enable"), () => send({action:"create_group", relayUrl:relay.value.trim(),
          adminSecret:secret.value, nickname:owner.value.trim()}), [relay, secret, owner]).className = "cq-sync-primary";
        add(controls, "p", words("仅加密同步用量，不同步对话与凭据。", "Usage synced encrypted. Chats stay local.")).className = "cq-sync-privacy";
        const select = (index, animate) => {
          area.replaceChildren(index ? create : join);
          [...modes.querySelectorAll("button")].forEach((el, i) => el.setAttribute("aria-pressed", String(i === index)));
          slideSelection(marker, index, animate);
        };
        [words("加入组", "Join"), words("创建组", "Create")].forEach((label, index) => {
          button(modes, label, () => animateLocalLayout(panel, () => select(index, true)));
        });
        select(0, false);
        localDetailBodies(controls);
        return;
      }
      const members = data.members.filter(member => member && !member.revokedAt);
      const save = () => send({action:"update_settings", enabled:enabled.checked, shareSamples:samples.checked,
        nickname:nickname.value.trim(), syncIntervalMinutes:Number(interval.value)});
      const toggle = (parent, name, label, checked) => {
        const row = add(parent, "label", label);
        row.className = "cq-setting-row";
        const wrap = add(row, "span");
        wrap.className = "cq-switch";
        const input = add(wrap, "input");
        input.type = "checkbox";
        input.name = name;
        input.setAttribute("role", "switch");
        input.defaultChecked = checked === true;
        input.onchange = save;
        const track = add(wrap, "span");
        track.className = "cq-switch-track";
        track.setAttribute("aria-hidden", "true");
        return input;
      };
      add(controls,"h3",words("合用组","Sharing group"));
      const card = add(controls, "div");
      card.className = "cq-sync-card";
      const enabled = toggle(card, "sync-enabled", "", data.enabled);
      const top = enabled.closest("label");
      enabled.onchange = () => {
        if (enabled.checked) { save(); return; }
        enabled.checked = true;
        confirmAction(top, words("暂停后将停止上传并从合用合计中移除本机","Pausing stops uploads and excludes this device"),
          words("确认关闭","Turn off"), () => { enabled.checked = false; save(); });
      };
      const title = document.createElement("span");
      top.prepend(title);
      const dot = add(title, "i");
      dot.className = "cq-sync-dot";
      dot.dataset.state = data.lastError ? "error" : data.enabled ? "on" : "off";
      add(title, "span", words("合用同步", "Shared sync"));
      add(title, "small", words(`${members.length} 人`, `${members.length} member${members.length === 1 ? "" : "s"}`));
      const nickRow = add(card, "label", words("我的昵称", "Nickname"));
      nickRow.className = "cq-setting-row";
      const nickname = add(nickRow, "input");
      nickname.name = "sync-nickname";
      nickname.setAttribute("aria-label", words("我的昵称", "Nickname"));
      nickname.value = data.nickname || "";
      nickname.onblur = () => { if (nickname.value.trim() !== (data.nickname || "")) save(); };
      nickname.onkeydown = event => { if (event.key === "Enter" && !event.isComposing) { event.preventDefault(); nickname.blur(); } };
      const cadenceRow = add(card, "label");
      cadenceRow.className = "cq-setting-row";
      add(cadenceRow, "span", words("同步节奏", "Sync cadence"));
      const interval = add(cadenceRow, "select");
      interval.name = "sync-interval";
      interval.setAttribute("aria-label", words("同步节奏", "Sync cadence"));
      for (const [value, zh, en] of [[0,"仅打开时","On open"],[2,"每 2 分钟","Every 2 min"],[5,"每 5 分钟","Every 5 min"],[15,"每 15 分钟","Every 15 min"],[30,"每 30 分钟","Every 30 min"]])
        interval.add(new Option(words(zh, en), String(value)));
      const confirmedInterval = String([0, 2, 5, 15, 30].includes(data.syncIntervalMinutes) ? data.syncIntervalMinutes : 5);
      interval.value = confirmedInterval;
      interval.dataset.confirmed = confirmedInterval;
      interval.onchange = save;
      const bottom = add(card, "div");
      bottom.className = "cq-setting-row";
      const lastSync = add(bottom, "small", data.lastError ? syncError(data.lastError) :
        releaseDate(data.lastSyncAt) ? words("上次同步 ", "Last sync ") + syncAge(data.lastSyncAt) : syncAge(data.lastSyncAt));
      lastSync.toggleAttribute("data-cq-warning", !!data.lastError);
      const refresh = (parent, label, action, iconOnly) => {
        const btn = button(parent, iconOnly ? "" : label, event => {
          event.preventDefault();
          event.stopPropagation();
          send({action});
        });
        btn.setAttribute("aria-label", label);
        btn.dataset.action = action;
        btn.prepend(toolIcon("refresh", "cq-sync-refresh"));
      };
      refresh(bottom, words("立即同步", "Sync"), "sync_now", false);
      {
        const isAdmin=data.role==="admin";
        const admin = add(controls, "section");
        admin.className = "cq-sync-admin";
        const fold = add(admin, "details");
        fold.className = "cq-sync-admin-fold";
        fold.open = adminOpen;
        const head = add(fold, "summary");
        add(head, "span", words("成员","Members") + ` (${members.length})`);
        if(isAdmin)refresh(head,words("刷新成员","Refresh members"),"list_members",true);
        head.append(toolIcon("chevron","cq-local-detail-arrow"));
        const adminCard = add(fold, "div");
        adminCard.className = "cq-sync-admin-card";
        if(isAdmin) {
          const bar = add(adminCard, "div");
          bar.className = "cq-sync-composer";
          const label = add(bar, "input");
          label.name = "sync-new-member";
          label.placeholder = words("新成员昵称", "New member nickname");
          label.setAttribute("aria-label", label.placeholder);
          button(bar, words("邀请", "Invite"), () => send({action:"create_invite", label:label.value.trim()}), [label]).className = "cq-sync-primary";
          if (inviteCode) {
            const result = add(adminCard, "div");
            result.className = "cq-sync-invite-bar";
            const status = add(result, "small", words("邀请码", "Invite code"));
            status.setAttribute("role", "status");
            const row = add(result, "div");
            const output = add(row, "input");
            output.name = "sync-created-invite";
            output.setAttribute("aria-label", words("邀请码", "Invite code"));
            output.readOnly = true;
            output.value = inviteCode;
            button(row, words("复制", "Copy"), () => copyInvite(output, status), [output]);
            if (data.action === "create_invite") copyInvite(output, status, true);
          }
        }
        const ordered = [...members].sort((a, b) => Number(b.isLocal === true) - Number(a.isLocal === true));
        const limit = 4;
        if (ordered.length <= limit) membersExpanded = false;
        const shown = membersExpanded || ordered.length <= limit ? ordered : ordered.slice(0, limit);
        for (const member of shown) {
          const item = add(adminCard, "div");
          item.className = "cq-sync-member";
          const presence = syncPresence(member.presence);
          const name = add(item, "span", member.nickname);
          appendPresenceDot(name, presence);
          if (member.isLocal) add(name, "span", words("本机", "You")).className = "cq-mini-tag";
          const ageText = syncAge(member.updatedAt);
          const subtitle = presence ? (releaseDate(member.updatedAt) ? `${syncPresenceLabel(presence)} · ${ageText}` : syncPresenceLabel(presence)) : ageText;
          const status=add(item,"small",presence==="active" || presence==="online" ? syncPresenceLabel(presence) : ageText);
          status.title=subtitle;
          if(presence==="active")status.dataset.presence=presence;
          if (isAdmin && !member.isLocal) button(item, words("移出", "Remove"), event =>
            confirmAction(event.currentTarget, "", words("确认移出", "Confirm removal"),
              () => send({action:"revoke_member", memberId:member.memberId})));
        }
        if (ordered.length > limit) {
          const hiddenCount = ordered.length - limit;
          const toggleMore = button(adminCard,
            membersExpanded ? words("收起成员", "Show fewer") : words(`展开其余 ${hiddenCount} 人`, `Show ${hiddenCount} more`),
            () => { membersExpanded = !membersExpanded; animateLocalLayout(panel, () => render({...data, action:"toggle_members"})); });
          toggleMore.className = "cq-sync-members-toggle";
          toggleMore.setAttribute("aria-expanded", String(membersExpanded));
        }
      }
      const more = add(controls, "details");
      more.className = "cq-sync-more";
      more.open = moreOpen || false;
      add(more, "summary", words("更多", "More")).append(toolIcon("chevron","cq-local-detail-arrow"));
      const samples = toggle(more, "sync-share-samples", words("合并官方采样", "Merge official samples"), data.shareSamples);
      button(more, words("退出合用组", "Leave group"), event =>
        confirmAction(event.currentTarget, words("退出后需重新获取邀请码才能再次加入","You will need a new invite code to rejoin"),
          words("确认退出","Leave group"), () => send({action:"leave_group"}))).className="cq-sync-leave";
      localDetailBodies(controls);
    };
    section.cqOpen = () => {
      if (localOnly) { feedback.textContent = syncError("SYNC_ACCOUNT_REQUIRED"); return; }
      const skeleton = add(controls, "div");
      skeleton.className = "cq-sync-skeleton";
      skeleton.setAttribute("aria-hidden", "true");
      add(skeleton, "i"); add(skeleton, "i");
      const scope = globalThis.__codexQuotaSessionScope;
      globalThis.__codexQuotaUpdateSync = (data, id) => {
        if (disposed || !section.isConnected || !pending || id !== pending || scope !== globalThis.__codexQuotaSessionScope) return;
        clearTimeout(timer);
        pending = null;
        delete controls.dataset.pending;
        delete globalThis.__codexQuotaTakeSyncRequest;
        controls.disabled = false;
        if (data?.ok !== true || typeof data.configured !== "boolean" || !Array.isArray(data.members)) {
          settingsLayout(section, () => {
            feedback.textContent = syncError(data?.errorCode);
            for (const toggle of controls.querySelectorAll('[role="switch"]')) toggle.checked = toggle.defaultChecked;
            for (const select of controls.querySelectorAll("select[data-confirmed]")) select.value = select.dataset.confirmed;
            skeleton.remove();
            if (!controls.children.length) button(controls, words("重试", "Retry"), () => send({action:"status"}));
          });
          return;
        }
        feedback.textContent = "";
        if (["create_group", "join_invite", "update_settings", "sync_now", "revoke_member", "leave_group"].includes(data.action)) syncChanged = true;
        if (data.action === "create_invite") inviteCode = data.inviteCode;
        else if (data.action === "revoke_member") inviteCode = "";
        animateLocalLayout(panel, () => render(data));
      };
      send({action:"status"});
    };
    panel.cqSyncDirty = () => { const dirty = syncChanged; syncChanged = false; return dirty; };
    panel.cqCloseSync = () => {
      clearTimeout(timer);
      pending = null;
      inviteCode = "";
      membersExpanded = false;
      delete globalThis.__codexQuotaTakeSyncRequest;
      delete globalThis.__codexQuotaUpdateSync;
      controls.replaceChildren();
      delete controls.dataset.pending;
      controls.disabled = false;
      feedback.textContent = "";
    };
    return section;
  };

  const openSettings = (opener, referenceTarget) => {
    const existing = document.getElementById("cq-settings");
    const popup = document.getElementById("codex-quota-popover");
    const host = opener.closest("#cq-local-usage");
    if (!popup || !host) return;
    const reveal = panel => {
      const body = panel.querySelector(".cq-settings-body");
      const back = panel.querySelector("header button");
      const tab = [".cq-doctor", ".cq-release-link", ".cq-modeldial-link"].includes(referenceTarget) ||
        !referenceTarget && opener.hasAttribute("data-cq-update") ? "tools" : "display";
      panel.cqShowSettings(tab);
      animatePane(host, panel, true);
      syncReleaseUI();
      syncQuotaRetry();
      const target = referenceTarget && panel.querySelector(referenceTarget);
      if(target?.closest("details"))target.closest("details").open=true;
      body.scrollTop = 0;
      const scale = body.offsetWidth && body.getBoundingClientRect().width/body.offsetWidth || 1;
      if (target) body.scrollTop = (target.getBoundingClientRect().top - body.getBoundingClientRect().top)/scale - 8;
      (target || back).focus({preventScroll: true});
    };
    if (existing) { reveal(existing); return; }
    const panel = document.createElement("div");
    panel.id = "cq-settings";
    panel.innerHTML = `<form method="dialog"><header><h2 id="cq-settings-title"></h2><button value="close" formnovalidate></button></header>
      <section class="cq-general-pane"><h3></h3><div class="cq-display-options" role="group"></div><h3></h3><div class="cq-time-options"></div></section>
      <section class="cq-alert-pane"><h3></h3><div class="cq-alert-options" role="group"></div></section>
      <div class="cq-tools"><button type="button" class="cq-doctor"></button><button type="button" class="cq-copy"></button>
        <div class="cq-release"><div class="cq-release-row"><a class="cq-release-link" target="_blank" rel="noopener noreferrer" href="https://github.com/DrFanghaiz/codex-usage-card/releases/latest"><span></span><span></span></a>
          <button type="button" class="cq-self-update" hidden></button></div>
          <div class="cq-self-update-progress" hidden>
            <div class="cq-self-update-progress-head" aria-hidden="true"><span><span class="cq-self-update-label"></span><span class="cq-self-update-bytes"></span></span><span class="cq-self-update-percent"></span></div>
            <div class="cq-self-update-track" role="progressbar" aria-valuemin="0" aria-valuemax="100"><div class="cq-self-update-fill"></div></div>
            <div class="cq-self-update-steps" aria-hidden="true">${updateSteps.map(key=>`<span>${selfUpdateStages[key].step}</span>`).join("")}</div>
          </div>
          <p class="cq-self-update-status" role="status"></p></div>
      </div>
      <p class="cq-settings-feedback" role="status"></p>
      <pre id="cq-diagnosis" role="status"></pre></form>`;
    panel.querySelector("h2").textContent = words("设置", "Settings");
    const back = panel.querySelector("header button");
    back.title = words("返回统计", "Back to statistics");
    back.setAttribute("aria-label", back.title);
    back.append(toolIcon("back", "cq-back-icon"));
    panel.querySelector("header").prepend(back);
    const feedback = panel.querySelector(".cq-settings-feedback");
    const save = () => {
      try { localStorage.setItem(settingsKey, JSON.stringify(preferences)); feedback.textContent = words("已保存", "Saved"); }
      catch { feedback.textContent = words("无法保存设置，本次窗口内有效。", "Storage unavailable; settings apply to this window only."); }
      animateLocalLayout(panel,()=>panel.cqSyncOptions());
      renderTurns();
      scheduleTurnScan(0);
      syncLocalClock();
      installLayout();
    };
    const displayOptions = panel.querySelector(".cq-display-options");
    const alertOptions = panel.querySelector(".cq-alert-options");
    displayOptions.previousElementSibling.textContent = words("显示与口径", "Display and estimates");
    displayOptions.nextElementSibling.textContent = words("时间格式", "Time format");
    alertOptions.previousElementSibling.textContent = words("额度提醒", "Quota alerts");
    displayOptions.setAttribute("aria-label", words("通用", "General"));
    alertOptions.setAttribute("aria-label", words("提醒", "Alerts"));
    const rowClass = "cq-setting-row";
    for (const [key, label] of [["alerts", words("低额度提醒", "Low quota alerts")],
      ["recovery", words("额度恢复提醒", "Quota recovery alerts")], ["system", words("系统通知", "System notifications")],
      ["turnBadges", words("逐条回复用量", "Reply usage")], ["hour12", words("12 小时制", "12-hour clock")]]) {
      const row = document.createElement("label");
      row.className = rowClass;
      row.textContent = label;
      row.hidden = localOnly && (key === "alerts" || key === "recovery");
      const input = document.createElement("input");
      input.type = "checkbox";
      input.setAttribute("role", "switch");
      input.checked = preferences[key];
      input.name = key;
      let changeSequence = 0;
      input.onchange = async () => {
        const sequence = ++changeSequence;
        if (key === "system" && input.checked) {
          let granted = false;
          try { granted = typeof Notification !== "undefined" && await Notification.requestPermission() === "granted"; }
          catch { /* Keep the switch off when the host rejects permission. */ }
          if (disposed || !panel.isConnected || sequence !== changeSequence || !input.checked) return;
          input.checked = granted;
        }
        preferences[key] = input.checked;
        save();
        if (key === "system" && !input.checked) feedback.textContent = words("系统通知未启用，卡内提醒仍可使用。", "System notifications are off; in-app alerts remain available.");
      };
      const toggle = document.createElement("span");
      toggle.className = "cq-switch";
      const track = document.createElement("span");
      track.className = "cq-switch-track";
      track.setAttribute("aria-hidden", "true");
      toggle.append(input, track);
      row.append(toggle);
      (key === "hour12" ? panel.querySelector(".cq-time-options") : key === "turnBadges" ? displayOptions : alertOptions).append(row);
    }
    const addChoice = (area, key, title, options) => {
      const label = document.createElement("label"), select = document.createElement("select");
      label.className = rowClass;
      label.textContent = title;
      select.name = key;
      for (const [value, text] of options) select.add(new Option(text,value));
      select.onchange = () => { preferences[key] = select.value; save(); };
      label.append(select); area.append(label);
      return select;
    };
    const turnUnit = addChoice(displayOptions, "turnUnit", words("回复显示口径","Reply usage unit"),
      [["weekly", localOnly ? words("本机用量","Local usage") : words("周额度 %","Weekly %")],
        ["tokens","Token"],["api",words("API 等值","API equivalent")]]);
    const turnUnitRow=turnUnit.closest("label");
    turnUnitRow.classList.add("cq-setting-subrow");
    displayOptions.firstElementChild.after(turnUnitRow);
    const timeZone = addChoice(displayOptions, "timeZone", words("统计时区", "Statistics time zone"),
      [...usageTimeZones].map(([id, label]) => [id, words(...label)]));
    timeZone.onchange = () => {
      preferences.timeZone = timeZone.value;
      refreshUsageTimeZone();
      save();
    };
    const budget = document.createElement("details"), budgetHeading = document.createElement("summary");
    budget.className = "cq-budget";
    const budgetLabel = document.createElement("span"), budgetSummary = document.createElement("span");
    budgetLabel.textContent = words("本机预算","Local budget");
    budgetHeading.append(budgetLabel,budgetSummary,toolIcon("chevron","cq-local-detail-arrow"));
    budget.append(budgetHeading);
    const budgetPeriod = addChoice(budget, "budgetPeriod", words("周期","Period"),
      [["off",words("关闭","Off")],["today",words("每日","Daily")],["week",words("每周","Weekly")]]);
    const budgetUnit = addChoice(budget, "budgetUnit", words("单位","Unit"), [["tokens","Token"],["api",words("USD 等值","USD equivalent")]]);
    const budgetRow = document.createElement("label"), budgetLimit = document.createElement("input");
    budgetRow.className = rowClass;
    budgetRow.textContent = words("阈值","Limit");
    budgetLimit.type = "number"; budgetLimit.min = "0"; budgetLimit.max = "1000000000000000"; budgetLimit.step = "any"; budgetLimit.name = "budgetLimit";
    budgetLimit.onchange = () => {
      if (!budgetLimit.reportValidity()) return;
      preferences.budgetLimit = Number(budgetLimit.value);
      save();
    };
    budgetRow.append(budgetLimit); budget.append(budgetRow); alertOptions.after(budget);
    const testNotification = document.createElement("button");
    testNotification.type = "button";
    testNotification.className = rowClass + " cq-setting-subrow";
    testNotification.textContent = words("发送测试通知", "Send test notification");
    testNotification.onclick = () => {
      const sent = notifySystem(words("这是一条测试提醒。", "This is a test notification."), "codex-usage-card-test");
      feedback.textContent = sent ? words("已发送", "Sent") : words("系统通知不可用", "System notification unavailable");
    };
    const systemRow = alertOptions.querySelector('input[name="system"]').closest("label");
    systemRow.after(testNotification);
    const thresholdRow = document.createElement("label");
    thresholdRow.className = rowClass;
    thresholdRow.classList.add("cq-setting-subrow");
    thresholdRow.textContent = words("提醒阈值", "Thresholds");
    const input = document.createElement("input");
    input.name = "thresholds";
    input.setAttribute("aria-label", words("提醒阈值，百分比，逗号分隔", "Alert thresholds, percent, comma-separated"));
    input.value = preferences.thresholds;
    input.placeholder = "20,10";
    input.oninput = () => input.setCustomValidity("");
    input.onchange = () => {
      input.value = input.value.trim().replaceAll("，", ",");
      if (!/^\d{1,2}(\s*,\s*\d{1,2}){0,3}$/.test(input.value) || input.value.split(",").some(value => Number(value) <= 0)) {
        input.setCustomValidity(words("输入 1–99，逗号分隔，最多四档。", "Enter 1–99, comma-separated, up to four thresholds."));
        input.reportValidity(); return;
      }
      input.setCustomValidity(""); preferences.thresholds = input.value; save();
    };
    const field = document.createElement("span");
    field.className = "cq-threshold-field";
    const unit = document.createElement("span");
    unit.textContent = "%";
    unit.setAttribute("aria-hidden", "true");
    field.append(input, unit);
    thresholdRow.append(field); alertOptions.querySelector("label").after(thresholdRow);
    panel.cqSyncOptions=()=>{
      thresholdRow.hidden=localOnly || !preferences.alerts;
      systemRow.hidden=!((!localOnly && (preferences.alerts || preferences.recovery)) || preferences.budgetPeriod !== "off");
      testNotification.hidden = systemRow.hidden || !preferences.system;
      turnUnit.value = ["weekly","tokens","api"].includes(preferences.turnUnit) ? preferences.turnUnit : "weekly";
      timeZone.value = preferences.timeZone;
      turnUnit.parentElement.hidden = !preferences.turnBadges;
      budgetPeriod.value = ["today","week"].includes(preferences.budgetPeriod) ? preferences.budgetPeriod : "off";
      budgetUnit.value = preferences.budgetUnit === "api" ? "api" : "tokens";
      budgetUnit.parentElement.hidden = budgetRow.hidden = budgetPeriod.value === "off";
      budgetLimit.value = preferences.budgetLimit > 0 ? String(preferences.budgetLimit) : "";
      budgetSummary.textContent = budgetPeriod.value === "off" ? "" : budgetPeriod.selectedOptions[0].textContent +
        (preferences.budgetLimit > 0 ? " · " + (budgetUnit.value === "api" ? moneyText(preferences.budgetLimit) : compactLocalTokens(preferences.budgetLimit).text + " token") : "");
    };
    panel.cqSyncOptions();
    const doctor = panel.querySelector(".cq-doctor");
    doctor.textContent = words("运行自检", "Run diagnosis");
    doctor.append(toolIcon("chevron","cq-local-detail-arrow"));
    doctor.onclick = () => {
      settingsLayout(doctor, () => {
        copyButton.hidden=true;
        panel.querySelector("pre").textContent = words("正在检查…", "Checking…");
      });
      const id = `${requestEpoch}-diagnosis-${++requestSequence}`;
      diagnosisRequest = {id,scope:globalThis.__codexQuotaSessionScope};
      console.debug("__codexQuotaDoctorRequest__", id);
      clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
      globalThis.__codexQuotaDiagnosisTimer = setTimeout(() => globalThis.__codexQuotaUpdateDiagnosis({errorCode: "TIMEOUT"}, id), 20000);
    };
    const copyButton = panel.querySelector(".cq-copy");
    copyButton.textContent = words("复制诊断", "Copy diagnosis");copyButton.hidden=true;
    copyButton.onclick = async () => {
      try { await navigator.clipboard.writeText(panel.querySelector("pre").textContent); feedback.textContent = words("已复制", "Copied"); }
      catch { feedback.textContent = words("复制失败，请选中文字手动复制。", "Copy failed; select the diagnostic text to copy manually."); }
    };
    panel.cqReturn = () => {
      dismissSeenUpdate();
      const refreshAfterSync = panel.cqSyncDirty?.();
      panel.cqCloseSync();
      clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
      diagnosisRequest = null;
      animatePane(host, panel, false);
      if (refreshAfterSync) requestLocalUsage(host);
      (opener.isConnected ? opener : host.querySelector(".cq-settings-button"))?.focus({preventScroll: true});
    };
    panel.querySelector("form").onsubmit = event => {
      event.preventDefault();
      panel.cqReturn();
    };
    const form=panel.querySelector("form"), reference=host.querySelector(".cq-reference-pane");
    const tabs=document.createElement("div"), body=document.createElement("div");
    tabs.className="cq-settings-tabs";tabs.setAttribute("role","group");tabs.setAttribute("aria-label",words("设置分组","Settings sections"));
    body.className="cq-settings-body";
    body.addEventListener("scroll",syncReleaseUI,{passive:true});
    const tools=document.createElement("section");
    tools.className = "cq-more-pane";
    const release = panel.querySelector(".cq-release");
    tools.append(release, reference, panel.querySelector(".cq-tools"), panel.querySelector("pre"));
    reference.hidden = false;
    displayOptions.prepend(host.cqReferenceRow);
    const quotaRetry = document.createElement("p");
    quotaRetry.id = "cq-quota-retry";
    quotaRetry.hidden = true;
    if (!localOnly) tools.append(quotaRetry);
    const checkRelease = document.createElement("button");
    checkRelease.type = "button";
    checkRelease.className = "cq-check-release";
    checkRelease.onclick = () => requestReleaseCheck(true);
    release.querySelector(".cq-release-row").append(checkRelease);
    tools.querySelector(".cq-self-update").onclick = requestSelfUpdate;
    const network = document.createElement("section");
    network.className = "cq-network";
    network.innerHTML = '<h3></h3><div class="cq-network-card"><label class="cq-setting-row"><span></span><select name="proxy-mode"></select></label><p class="cq-network-hint"></p><label class="cq-setting-row"><span></span><input name="proxy-endpoint" type="text" placeholder="http://127.0.0.1:8080" autocomplete="off"></label><div class="cq-network-actions"><p role="status"></p><button type="button"></button></div></div>';
    network.querySelector("h3").textContent = words("连接与诊断", "Connection and diagnosis");
    const proxyMode = network.querySelector("select"), proxyAddress = network.querySelector("input");
    const proxySave = network.querySelector("button"), proxyStatus = network.querySelector("[role=status]");
    const proxyHint = network.querySelector(".cq-network-hint");
    proxyMode.previousElementSibling.textContent = words("网络连接", "Network connection");
    proxyMode.add(new Option(words("系统网络", "System network"), "system"));
    proxyMode.add(new Option(words("HTTP 代理", "HTTP proxy"), "proxy"));
    proxyAddress.previousElementSibling.textContent = words("代理地址", "Proxy address");
    proxySave.textContent = words("保存", "Save");
    let confirmedMode, confirmedAddress;
    const syncNetworkFields = () => {
      const usesProxy=proxyMode.value==="proxy";
      proxyHint.textContent=usesProxy
        ? words("仅为本插件指定独立 HTTP 代理，不影响系统与其他应用","Uses a dedicated HTTP proxy for this plugin only; system and other apps stay unchanged.")
        : words("跟随 Windows 系统代理设置；未设代理时直连网络","Follows Windows system proxy settings, or connects directly if none is set.");
      proxyAddress.parentElement.hidden=!usesProxy;
      proxySave.hidden=confirmedMode===proxyMode.value && (!usesProxy || proxyAddress.value===confirmedAddress);
    };
    proxyMode.onchange=()=>settingsLayout(network, () => {
      if(!networkPending) proxyStatus.textContent="";
      syncNetworkFields();
    });
    proxyAddress.oninput=()=>{
      if(proxySave.hidden!==(confirmedMode==="proxy" && proxyAddress.value===confirmedAddress)) settingsLayout(network,syncNetworkFields);
    };
    let networkPending, networkSequence = 0, networkTimeout;
    const requestNetwork = query => {
      if (networkPending) return;
      const id = `network-${requestEpoch}-${uiRevision}-${++networkSequence}`;
      networkPending = id;
      proxySave.disabled = true;
      proxyStatus.textContent = words("正在读取…", "Reading…");
      networkTimeout = setTimeout(() => globalThis.__codexQuotaUpdateNetwork?.(null, id), 20000);
      console.debug("__codexQuotaNetworkRequest__", id, JSON.stringify(query));
    };
    globalThis.__codexQuotaUpdateNetwork = (data, id) => {
      if (disposed || !panel.isConnected || !networkPending || networkPending !== id) return;
      clearTimeout(networkTimeout);
      networkPending = null;
      settingsLayout(network, () => {
        proxySave.disabled = false;
        if (!["system", "proxy"].includes(data?.NetworkMode)) {
          proxyStatus.textContent = words("无法读取或保存网络设置。", "Could not read or save network settings.");
          return;
        }
        proxyMode.value=confirmedMode=data.NetworkMode;
        proxyAddress.value=confirmedAddress=data.NetworkMode === "proxy" && typeof data.ProxyEndpoint === "string" ? data.ProxyEndpoint : "";
        syncNetworkFields();
        proxyStatus.textContent="";
        proxyAddress.title=words("带凭据的代理请用命令行设置。", "Use the command line for proxies that require credentials.");
      });
    };
    proxySave.onclick = () => {
      if (proxyMode.value === "system") { requestNetwork({mode:"system"}); return; }
      const text = proxyAddress.value.trim();
      let url;
      try { url = new URL(text); } catch {}
      if (text.length > 512 || !url || url.protocol !== "http:" || !url.hostname || text.includes("@") || url.port === "0" ||
          url.pathname !== "/" || url.search || url.hash) {
        settingsLayout(network, () => { proxyStatus.textContent = words("请输入不含凭据的 HTTP 代理地址。", "Enter an HTTP proxy address without credentials."); });
        return;
      }
      requestNetwork({mode:"proxy",endpoint:url.origin});
    };
    syncNetworkFields();
    const connectionCard=document.createElement("div");
    connectionCard.className="cq-connection-card";
    tools.querySelector(".cq-tools").before(network.querySelector("h3"),connectionCard);
    connectionCard.append(network,tools.querySelector(".cq-tools"));
    const syncSection = createSyncSection(panel);
    const choices=[
      ["display",words("通用","General"),displayOptions.parentElement],
      ["alerts",words("提醒","Alerts"),alertOptions.parentElement],
      ["sync",words("同步","Sync"),syncSection],
      ["tools",words("更多","More"),tools],
    ];
    tabs.style.setProperty("--cq-period-count", String(choices.length));
    const marker=document.createElement("i");marker.setAttribute("aria-hidden","true");tabs.append(marker);
    panel.cqShowSettings=active=>{
      for(const [key,,area] of choices)if(area)area.hidden=key!==active;
      const index=choices.findIndex(([key])=>key===active);
      slideSelection(marker,index,!panel.hidden);
      for(const button of tabs.querySelectorAll("button"))button.setAttribute("aria-pressed",String(button.dataset.settings===active));
      body.scrollTop=0;
      feedback.textContent=active==="alerts" && (!navigator.locks || !globalThis.__codexQuotaSessionScope)
        ? words("提醒等待兼容的 Helper 与浏览器连接。", "Alerts require a compatible helper and browser connection.") : "";
      if (active === "tools") requestNetwork({});
      if (active === "sync") syncSection.cqOpen();
      else panel.cqCloseSync();
    };
    for(const [key,label,area] of choices) {
      if(!area)continue;
      const button=document.createElement("button");button.type="button";button.dataset.settings=key;button.textContent=label;
      button.onclick=()=>{
        if(button.getAttribute("aria-pressed")==="true")return;
        animateLocalLayout(panel,()=>panel.cqShowSettings(key));syncQuotaRetry();syncReleaseUI();
      };
      tabs.append(button);body.append(area);
    }
    body.append(feedback);form.append(tabs,body);
    installLocalDetails(panel);
    panel.hidden = true;
    popup.append(panel);
    reveal(panel);
  };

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
  const localIssueLabels = {
    SOURCE_UNCONFIRMED: words("来源未确认", "Unconfirmed source"),
    ACCOUNT_UNCONFIRMED: words("账号归属未确认", "Account ownership unconfirmed"),
    BASELINE_MISSING: words("历史起点缺失", "Missing history baseline"),
    INVALID_TOKEN_EVENT: words("计数记录损坏", "Invalid token record"),
    INVALID_TIMESTAMP: words("记录日期无效", "Invalid timestamp"),
    FILE_UNREADABLE: words("日志无法读取", "Unreadable log"),
    CACHE_WRITE_UNRECORDED: words("写缓存计数缺失", "Cache-write count missing"),
  };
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
  const localPercent = value => value>0 && value<.01 ? "<0.01" : new Intl.NumberFormat(navigator.language,{maximumFractionDigits:2}).format(value);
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
  const moneyText = value => value > 0 && value < .01 ? "<$0.01" : new Intl.NumberFormat(navigator.language,{style:"currency",currency:"USD",currencyDisplay:"narrowSymbol"}).format(value);
  let wallFormatter, wallFormatterZone;
  const localWallStamp = date => {
    const timeZone = preferences.timeZone;
    if (!timeZone) {
      const pad = value => String(value).padStart(2, "0");
      return `${date.getFullYear()}-${pad(date.getMonth()+1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
    }
    if (wallFormatterZone !== timeZone) {
      wallFormatter = new Intl.DateTimeFormat("en-GB", {timeZone, year:"numeric", month:"2-digit", day:"2-digit",
        hour:"2-digit", minute:"2-digit", second:"2-digit", hourCycle:"h23"});
      wallFormatterZone = timeZone;
    }
    const {year,month,day,hour,minute,second} = Object.fromEntries(
      wallFormatter.formatToParts(date).map(({type,value}) => [type,value]));
    return `${year}-${month}-${day}T${hour}:${minute}:${second}`;
  };
  const localDate = date => localWallStamp(date).slice(0,10);
  const usageZoneId = () => preferences.timeZone || Intl.DateTimeFormat().resolvedOptions().timeZone;
  const localWallTime = stamp => {
    if (!preferences.timeZone) return new Date(stamp);
    const utc = Date.parse(stamp + "Z");
    if (!Number.isFinite(utc)) return null;
    // Test the offsets on both sides of a DST transition, earlier occurrence first.
    for (const shift of [-86400000, 86400000]) {
      const probe = utc + shift;
      const offset = Date.parse(localWallStamp(new Date(probe)) + "Z") - probe;
      const date = new Date(utc - offset);
      if (localWallStamp(date) === stamp) return date;
    }
    return null;
  };
  let localUsageTimer, localUsageRequestId, localUsageRequestScope, localUsageRequestPlan, localUsageSequence = 0;
  const numberText = value => new Intl.NumberFormat(navigator.language, {maximumFractionDigits: 0}).format(value);
  const compactLocalTokens = (value, localUnits = false) => {
    const units = localUnits ? [[1e8,"亿"],[1e4,"万"]] : [[1e9,"B"],[1e6,"M"],[1e3,"K"]];
    const [scale,unit] = units.find(([scale]) => value >= scale) || [1,""];
    const number = new Intl.NumberFormat(navigator.language,{maximumFractionDigits:scale === 1 ? 0 : value / scale >= 100 ? 1 : 2}).format(value / scale);
    return {number,unit,text:number + unit};
  };
  const localDayIndex = key => Date.parse(`${key}T00:00:00Z`) / 86400000;
  const localDayKey = index => new Date(index * 86400000).toISOString().slice(0,10);
  const localDayStart = index => localWallTime(localDayKey(index) + "T00:00:00");
  const validLocalModels = models => Array.isArray(models) && models.every(row => typeof row?.model === "string" &&
    ["inputTokens","cachedInputTokens","outputTokens","totalTokens"].every(key => Number.isSafeInteger(row[key]) && row[key] >= 0) &&
    (row.cacheWriteInputTokens == null || Number.isSafeInteger(row.cacheWriteInputTokens) && row.cacheWriteInputTokens >= 0) &&
    (row.cacheWriteKnown == null || typeof row.cacheWriteKnown === "boolean") &&
    row.cachedInputTokens + (row.cacheWriteInputTokens || 0) <= row.inputTokens && row.totalTokens === row.inputTokens + row.outputTokens);
  const validLocalIssues = issues => issues == null || Array.isArray(issues) && issues.every(issue => Object.hasOwn(localIssueLabels,issue?.code) &&
    Number.isSafeInteger(issue.count) && issue.count >= 0 && typeof issue.affectsTotals === "boolean" && typeof issue.dateUnknown === "boolean" &&
    (issue.missingTokens === null || Number.isSafeInteger(issue.missingTokens) && issue.missingTokens >= 0));
  const validLocalDaily = data => {
    if (data.daily == null) return true;
    if (!Array.isArray(data.daily)) return false;
    const dates = new Set();
    for (const day of data.daily) {
      if (typeof day?.date !== "string" || !/^\d{4}-\d\d-\d\d$/.test(day.date) || !Number.isFinite(localDayIndex(day.date)) ||
          localDayKey(localDayIndex(day.date)) !== day.date || day.date < data.start || day.date > data.end || dates.has(day.date) ||
          !validLocalModels(day.models) || !Number.isSafeInteger(day.eventCount) || day.eventCount < 0 || typeof day.partial !== "boolean" || !validLocalIssues(day.issues)) return false;
      dates.add(day.date);
    }
    const aggregate = models => {
      const totals = new Map();
      for (const row of models) {
        const sum = totals.get(row.model) || [0,0,0,0];
        [row.inputTokens,row.cachedInputTokens,row.cacheWriteInputTokens || 0,row.outputTokens].forEach((value,index)=>sum[index]+=value);
        totals.set(row.model,sum);
      }
      return totals;
    };
    const expected=aggregate(data.models), actual=aggregate(data.daily.flatMap(day=>day.models));
    return actual.size === expected.size && [...expected].every(([model,values])=>actual.has(model) &&
      values.every((value,index)=>Number.isSafeInteger(value) && value === actual.get(model)[index])) &&
      data.daily.reduce((sum,day)=>sum+day.eventCount,0) === data.eventCount;
  };
  let sparkbar, sparkbarRequestId, sparkbarRange, sparkbarResetScope;
  const sparkbarOfficialPlan = () => globalThis.__codexQuotaOfficialPayload?.planName?.toLowerCase() || "";
  const sparkbarPlanKey = () => localOnly ? "" : `${sparkbarOfficialPlan()}:${turnPlan()}`;
  const sparkbarDays = () => {
    const scope = globalThis.__codexQuotaSessionScope, timeZone = usageZoneId();
    if (!sparkbar || sparkbar.scope !== scope || sparkbar.timeZone !== timeZone || sparkbar.preference !== preferences.timeZone) {
      if (scope !== sparkbarResetScope) sparkbarResetScope = null;
      sparkbar = {scope, timeZone, preference: preferences.timeZone, days: new Map(), requestedAt: null};
      sparkbarRequestId = null;
    }
    const today = localDayIndex(localDate(new Date()));
    const dates = Array.from({length: 5}, (_, index) => localDayKey(today - 4 + index));
    for (const day of sparkbar.days.keys()) if (!dates.includes(day)) sparkbar.days.delete(day);
    return dates;
  };
  const showSparkbarSummary = trigger => {
    if (!trigger.matches('[data-cq-collapsed][aria-expanded="false"]:not([data-cq-alert-visible])') || !visible(trigger)) return;
    const days = sparkbarDays().map(date => sparkbar.days.get(date));
    const today = days.at(-1);
    const estimate = today?.plan === sparkbarPlanKey() && today.estimate;
    const primary = today?.tokens
      ? words("今日 ", "Today ") + (estimate ? estimate + " · " : "") + compactLocalTokens(today.tokens).text +
        (!estimate && today.price ? " · " + today.price : "")
      : today?.partial ? words("今日用量暂不可用", "Today's usage unavailable")
      : today ? words("今日暂无本机记录", "No local usage today") : words("本机用量", "Local usage");
    const total = days.reduce((sum, day) => sum + (day?.tokens || 0), 0);
    const context = days.some(Boolean)
      ? words("近 5 日 ", "Last 5 days ") + (days.every(day => day && !day.partial) ? "" : "≥ ") + compactLocalTokens(total).text
      : words("点开查看本机用量统计", "Open to view local usage");
    const price = estimate && today.price ? today.price + " · " : "";
    showTriggerHint(trigger, primary, price + context + (hasNewRelease() ? words(" · 有新版本可用", " · Update available") : ""));
  };
  const renderSparkbar = () => {
    if (!quotaShell) return;
    const {trigger, gauge, fallback, bars} = quotaShell;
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
  const mergeSparkbarDays = (data, requestPlan, interval, includesToday) => {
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
      const partial = day ? day.partial : unknownDayPartial;
      const costs = day?.models.filter(row => row.totalTokens > 0).map(apiEquivalent) || [];
      let price = "";
      if (costs.length && costs.every(Boolean)) {
        const [low, high] = costs.reduce(([low, high], cost) => [low + cost[0], high + cost[1]], [0, 0]);
        price = "≈ " + moneyText(low) + (high > low ? " – " + moneyText(high) : "");
      }
      const entry = {tokens, partial, price};
      if (date === today) {
        mergedToday = true;
        const officialPlan = sparkbarOfficialPlan();
        const reference = data.reference;
        const baselines = !localOnly && tokens && (officialPlan === "plus" || officialPlan === "pro") &&
          reference?.planName === officialPlan &&
          (officialPlan !== "plus" || reference.selectedPlan === "plus") ? usageReferenceBaselines(reference, turnPlan()) : null;
        if (baselines?.some(map => map.size)) {
          const estimate = localQuotaEstimate(day.models, ...baselines);
          if (estimate.range && !estimate.partial) Object.assign(entry, {estimate: localEstimateText(estimate), plan: sparkbarPlanKey()});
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
        !visible(quotaShell?.trigger) || quotaShell.trigger.matches('[aria-expanded="true"]') ||
        (localUsageTimer && localUsageRequestScope === sparkbar.scope)) return;
    const dates = sparkbarDays();
    const today = dates.at(-1), now = Date.now(), plan = sparkbarPlanKey();
    if (sparkbar.requestedAt !== null && now - sparkbar.requestedAt < 60000 &&
        (sparkbar.requestedDay === today || sparkbar.days.has(today)) && sparkbar.requestedPlan === plan) return;
    sparkbar.requestedAt = now;
    sparkbar.requestedDay = today;
    sparkbar.requestedPlan = plan;
    sparkbarRequestId = "sparkbar-" + requestEpoch + "-" + (++requestSequence);
    sparkbarRange = {start: dates[0], end: today, ...(preferences.timeZone ? {timeZone: preferences.timeZone} : {}),
      ...(localOnly ? {} : {referencePlan: turnPlan()})};
    // The inline query belongs to this ID. The panel owns __codexQuotaLocalUsageRange.
    console.info("__codexQuotaSparkbarRequest__", sparkbarRequestId, JSON.stringify(sparkbarRange));
  };
  const stopLocalMotions = root => {
    hideRefreshMessage(root);
    for (const node of [...motions.keys()]) if (node === root || root.contains(node)) stopMotion(node);
  };
  const finishLocalLayout = (retargeting=false) => {
    const state = localLayout;
    if (!state) return;
    localLayout = null;
    for (const animation of state.animations) {animation.onfinish = null;animation.cancel();}
    for (const [node, styles] of state.styles) for (const [name,value,priority] of styles) {
      if (value) node.style.setProperty(name,value,priority);else node.style.removeProperty(name);
    }
    for (const ghost of state.ghosts) ghost.remove();
    state.popup.scrollTop=state.scroll;
    positionPopover();
    if(!retargeting && !disposed && selfUpdate?.status==="succeeded") syncReleaseUI();
  };
  const localBlocks = panel => [...(panel.id === "cq-settings" ? panel.querySelector("form") : panel).children]
    .flatMap(node => node.matches(".cq-local-body,.cq-settings-body") ? [...node.children] : [node])
    .flatMap(node => node.matches(".cq-local-result,.cq-more-pane") ? [...node.children] :
      node.matches(".cq-sync") ? [...node.querySelector("fieldset").children,node.lastElementChild] : [node]);
  const verticalClip = popup => {
    const clip = getComputedStyle(popup).clipPath;
    const edges = /^inset\(([^)]*?)(?: round|\))/.exec(clip)?.[1].split(" ").map(parseFloat);
    return {top:edges?.[0] || 0,bottom:edges?.[2] ?? edges?.[0] ?? 0};
  };
  const localDetailBodies = panel => {
    for (const details of panel.querySelectorAll("details")) {
      if (!details.querySelector(":scope > .cq-local-detail-body")) {
        const body = document.createElement("div");body.className = "cq-local-detail-body";
        body.append(...[...details.children].filter(node => node.tagName !== "SUMMARY"));details.append(body);
      }
      if (details.open) details.cqFitLegend?.();
    }
  };
  const animateLocalLayout = (panel, change) => {
    if (paneMotion?.panel === panel) {
      if (paneMotion.open && paneMotion.settings) animatePane(paneMotion.host,panel,true,true,()=>{change();localDetailBodies(panel);});
      else {change();localDetailBodies(panel);}
      return;
    }
    const popup = panel.parentElement;
    const enabled = !panel.hidden && !paneMotion && popup?.matches(":popover-open") && !reducedMotion.matches && document.visibilityState === "visible";
    if (!enabled) {finishLocalLayout();change();localDetailBodies(panel);positionPopover();return;}
    const oldBox = popup.getBoundingClientRect(), clip = verticalClip(popup);
    const before = new Map(localBlocks(panel).filter(node=>node.getClientRects().length && !node.hasAttribute("data-cq-quiet"))
      .map(node => [node, node.getBoundingClientRect()]));
    const arrows = new Map([...panel.querySelectorAll(".cq-local-detail-arrow")].map(node => [node,getComputedStyle(node).transform]));
    const bodies = [...panel.querySelectorAll("details[open] > .cq-local-detail-body"),...(localLayout?.ghosts || [])]
      .filter(body=>body.getClientRects().length)
      .map(visible => {
        const css=getComputedStyle(visible);
        return {node:visible.cqSource || visible,box:visible.getBoundingClientRect(),copy:visible.cloneNode(true),opacity:css.opacity,clipPath:css.clipPath,padding:css.padding};
      });
    finishLocalLayout(true);
    change();localDetailBodies(panel);positionPopover();
    if (!panel.isConnected) return;
    const end = popup.getBoundingClientRect(), targets = new Map(localBlocks(panel).map(node=>[node,node.getBoundingClientRect()]));
    const panelBox = panel.getBoundingClientRect(), css = getComputedStyle(popup);
    const scale = end.width/(parseFloat(css.width) || end.width || 1) || 1;
    const oldTop = oldBox.top + clip.top*scale, oldBottom = oldBox.bottom - clip.bottom*scale;
    const state = {popup,scroll:popup.scrollTop,animations:[],ghosts:[],styles:[[popup,["height","top","overflow"]],[panel,["position","left","top","width"]]]
      .map(([node,names])=>[node,names.map(name=>[name,node.style.getPropertyValue(name),node.style.getPropertyPriority(name)])])};
    const canvasTop=Math.min(oldTop,end.top), canvasBottom=Math.max(oldBottom,end.bottom);
    popup.style.height = (canvasBottom-canvasTop)/scale + "px";
    // The opening spring's translation is already included in the measured rectangles.
    const sharedY = sharedPopover ? new DOMMatrixReadOnly(css.transform).m42 : 0;
    popup.style.top = (canvasTop/scale - sharedY) + "px";
    popup.style.overflow = "clip";
    const box = popup.getBoundingClientRect(), from = (oldTop-box.top)/scale, to = (end.top-box.top)/scale;
    Object.assign(panel.style,{position:"absolute",left:css.paddingLeft,top:(parseFloat(css.paddingTop)-state.scroll)+"px",width:panelBox.width/scale+"px"});
    localLayout = state;
    const run = (node,frames,duration=220) => {
      const animation = node.animate(frames,{duration,easing:"cubic-bezier(.22,1,.36,1)",fill:"both"});
      state.animations.push(animation);return animation;
    };
    const inset = (top, bottom) => `inset(${Math.max(0,top)}px 0 ${Math.max(0,(box.bottom-bottom)/scale)}px 0 round ${css.borderTopLeftRadius})`;
    const clock = run(popup,{clipPath:[inset(from,oldBottom),inset(to,end.bottom)]});
    if (Math.abs(from-to)>.05)run(panel,{transform:[`translateY(${from}px)`,`translateY(${to}px)`]});
    for (const [node, target] of targets) {
      const old = before.get(node);
      if (old && target.height) {
        const offset=(old.top-target.top-oldTop+end.top)/scale;
        if (Math.abs(offset)>.05)run(node,{transform:[`translateY(${offset}px)`,"translateY(0px)"]});
      }
      else if (target.height && !node.hasAttribute("data-cq-quiet")) run(node,{opacity:[.4,1],clipPath:["inset(0 0 100% 0)","inset(0)"]});
    }
    for (const [arrow, transform] of arrows) if (arrow.isConnected) {
      const target=getComputedStyle(arrow).transform;
      if (transform!==target)run(arrow,{transform:[transform,target]},200);
    }
    for (const {node,box:bodyBox,copy,opacity,clipPath,padding} of bodies) if (node.isConnected && !node.parentElement.open &&
        !node.parentElement.parentElement.closest("details:not([open])") && !node.closest(".cq-local-page")?.inert) {
      copy.setAttribute("aria-hidden","true");copy.inert=true;copy.cqSource=node;
      copy.className=node.className+" "+node.parentElement.className;
      const scroller=node.closest(".cq-local-body,.cq-settings-body") || panel, area=scroller.getBoundingClientRect();
      Object.assign(copy.style,{position:"absolute",left:(bodyBox.left-area.left)/scale+"px",top:((bodyBox.top-area.top)/scale+scroller.scrollTop)+"px",width:bodyBox.width/scale+"px",pointerEvents:"none",margin:"0",padding,boxSizing:"border-box",border:"0"});
      scroller.append(copy);state.ghosts.push(copy);
      run(copy,{opacity:[opacity,0],clipPath:[clipPath==="none"?"inset(0)":clipPath,"inset(0 0 100% 0)"]});
    }
    for (const body of panel.querySelectorAll("details[open] > .cq-local-detail-body")) if (body.getClientRects().length && !body.closest(".cq-local-page")?.inert) {
      const prior = bodies.find(item=>item.node===body);
      if (!prior || Number(prior.opacity)<1 || prior.clipPath!=="none") run(body,{opacity:[prior?.opacity || .4,1],clipPath:[prior?.clipPath || "inset(0 0 100% 0)","inset(0)"]});
    }
    clock.onfinish = () => {if (localLayout===state) finishLocalLayout();};
  };
  const installLocalDetails = panel => {
    panel.addEventListener("click", event => {
      const summary = event.target.closest("summary");
      if (!summary || !panel.contains(summary)) return;
      event.preventDefault();
      if (summary.parentElement.hasAttribute("data-empty")) return;
      animateLocalLayout(panel,()=>{summary.parentElement.open=!summary.parentElement.open;});
    });
    panel.addEventListener("toggle", () => {if (!paneMotion && !localLayout) positionPopover();},true);
    localDetailBodies(panel);
  };
  const localBarSnapshots = root => {
    const days=root.querySelectorAll(".cq-local-day");
    if (!days.length) return [];
    const scale=root.getBoundingClientRect().width/parseFloat(getComputedStyle(root).width) || 1;
    return [...days].map(day=>{
      return day.querySelector(".cq-local-day-bar").getBoundingClientRect().height/scale;
    });
  };
  const localShortStamp = value => {
    const date=new Date(value), wall=localWallStamp(date), day=wall.slice(0,10);
    const time = preferences.hour12 ? date.toLocaleTimeString(navigator.language,{hour:"numeric",minute:"2-digit",hour12:true,timeZone:preferences.timeZone || undefined}) :
      wall.slice(11,16);
    return `${day.slice(0,4)===localDate(new Date()).slice(0,4) ? day.slice(5) : day} ${time}`;
  };
  const syncLocalClock = () => {
    const foot = document.querySelector("#cq-local-usage .cq-local-result-stamp[data-updated-at]");
    if (!foot) return;
    const updated = new Date(foot.dataset.updatedAt);
    const timeZone = preferences.timeZone || undefined;
    const time = updated.toLocaleTimeString(navigator.language,{hour:"2-digit",minute:"2-digit",hour12:preferences.hour12,timeZone});
    foot.textContent = words(`${time} 更新`,`Updated ${time}`);
    foot.title = `${foot.dataset.appliedInterval} · ${updated.toLocaleString(navigator.language,{hour12:preferences.hour12,timeZone})}`;
    const refresh=foot.closest("#cq-local-usage").querySelector(".cq-local-refresh");
    refresh.title=(Date.now()-updated.getTime() < 60000 ? words("刚刚更新", "Updated just now") : foot.textContent) +
      words(" · 点击刷新", " · Click to refresh");
  };
  const syncLocalPeriod = panel => {
    const selected=panel.querySelector('[data-period][aria-pressed="true"]'),marker=panel.querySelector('.cq-local-period-marker');
    if(!selected || !marker)return;
    const index=[...panel.querySelectorAll('[data-period]')].indexOf(selected);
    slideSelection(marker,index,Boolean(panel.closest(":popover-open")));
  };
  const showLocalPlaceholder = (panel, loading, errorCode) => {
    const result=panel.querySelector(".cq-local-result");result.replaceChildren();
    const placeholder=document.createElement("div");placeholder.className="cq-local-placeholder";placeholder.setAttribute("role","status");
    if(loading) {
      placeholder.setAttribute("aria-label",words("正在读取本机日志…","Reading local logs…"));
      const skeleton=document.createElement("div");skeleton.className="cq-local-skeleton";skeleton.setAttribute("aria-hidden","true");
      const reading='<span class="cq-local-metric-label">&nbsp;</span><strong>&nbsp;</strong>';
      const {start,end}=globalThis.__codexQuotaLocalUsageRange;
      const showDays=panel.cqPeriod==="week" || panel.cqPeriod==="custom" && start!==end;
      skeleton.innerHTML=`<section class="cq-local-recent">${localOnly ? '<i class="cq-local-skeleton-meta"></i>' : `<div class="cq-local-recent-row"><div class="cq-local-recent-local">${reading}</div><div class="cq-local-recent-account">${reading}</div></div>`}</section>
        <i class="cq-local-skeleton-meta"></i>
        ${showDays ? '<i class="cq-local-skeleton-chart"></i><i class="cq-local-skeleton-meta"></i>' : '<i class="cq-local-skeleton-mix"></i>'}`;
      placeholder.append(skeleton);
    } else {
      const label=document.createElement("p");label.textContent=words("本机用量暂不可用","Local usage unavailable");
      const reason=document.createElement("p");reason.className="cq-local-failure-reason";
      reason.textContent=errorCode==="TIMEOUT" ? words("读取超时，请重试或运行自检。","Reading timed out. Retry or run diagnosis.") : words("未能读取统计结果，请重试或运行自检。","Usage could not be read. Retry or run diagnosis.");
      const retry=document.createElement("button");retry.type="button";retry.textContent=words("重试","Retry");retry.onclick=()=>requestLocalUsage(panel);
      const diagnosis=document.createElement("button");diagnosis.type="button";diagnosis.textContent=words("运行自检","Run diagnosis");diagnosis.onclick=()=>{openSettings(diagnosis,".cq-doctor");document.querySelector('#cq-settings .cq-doctor').click();};
      placeholder.append(label,reason,retry,diagnosis);
    }
    result.append(placeholder);
  };
  const renderLocalComposition = (totals,chart,addText) => {
    chart.classList.add("cq-local-composition");
    const values=[["input",words("非缓存输入","Uncached input"),totals.input-totals.cache],
      ["cache",words("缓存输入","Cached input"),totals.cache],["output",words("输出","Output"),totals.output]];
    const total=totals.input+totals.output;
    const track=addText("div","cq-local-composition-track","",chart);
    track.setAttribute("role","img");
    track.setAttribute("aria-label",words("总 token 构成","Total token composition"));
    const list=addText("dl","cq-local-composition-values","",chart);
    const legend={input:words("输入","Input"),cache:words("缓存","Cached"),output:words("输出","Output")};
    for(const [kind,label,value] of values) {
      const quantity=`${label} ${numberText(value)} token`;
      const segment=addText("i","","",track);
      segment.dataset.kind=kind;segment.style.flexGrow=String(value);segment.hidden=!value;segment.title=quantity;
      const row=addText("div","","",list);row.dataset.compositionKind=kind;
      const share=total ? value/total*100 : null;
      const compactShare=share===null ? "—" : share>0 && share<1 ? "<1%" : share>99 && share<100 ? ">99%" : `${Math.round(share)}%`;
      addText("dt","",legend[kind],row).title=quantity;
      addText("dd","",compactShare,row).title=quantity;
      row.setAttribute("aria-label",`${quantity}${share!==null ? ` · ${words("占总 token","of total tokens")} ${localPercent(share)}%` : ""}`);
    }
  };
  const renderLocalModelRows = (models, parent, addText) => {
    const total = models.reduce((sum,row)=>sum+row.totalTokens,0);
    for (const row of [...models].sort((a,b)=>b.totalTokens-a.totalTokens || a.model.localeCompare(b.model))) {
      const line = addText("div", "cq-local-model", "", parent);
      const name = row.model === "unknown" ? words("未知模型", "Unknown model") : row.model.replace(/^gpt-/, "GPT-");
      addText("span", "cq-local-model-name", name, line).title = name;
      const amount = addText("strong", "cq-local-model-value", compactLocalTokens(row.totalTokens).text, line);
      amount.title = `${numberText(row.totalTokens)} token`;
      amount.setAttribute("aria-label",amount.title);
      const share = total ? row.totalTokens/total*100 : null;
      if(share!==null) amount.append(` · ${localPercent(share)}%`);
      const meter = addText("div","cq-local-model-track","",line);
      meter.setAttribute("role",share === null ? "img" : "meter");
      meter.setAttribute("aria-label",`${name} · ${words("占本机区间 token", "Share of local range tokens")}`);
      if (share !== null) {
        meter.setAttribute("aria-valuemin","0");
        meter.setAttribute("aria-valuemax","100");
        meter.setAttribute("aria-valuenow",String(share));
      }
      const fill = addText("i","","",meter);
      fill.hidden = !share;
      fill.style.width = (share || 0)+"%";
      meter.title = share===null ? words("无已知占比", "Share unavailable") : words(`占本机 token ${localPercent(share)}%`, `${localPercent(share)}% of local tokens`);
      const cost = apiEquivalent(row);
      const cache = row.inputTokens ? `${localPercent(row.cachedInputTokens/row.inputTokens*100)}%` : "—";
      const price = cost ? moneyText(cost[0])+(cost[1]>cost[0] ? " – "+moneyText(cost[1]) : "") : words("未计价", "Not priced");
      line.title=words(`输入 ${numberText(row.inputTokens)} · 缓存 ${numberText(row.cachedInputTokens)} (${cache}) · 输出 ${numberText(row.outputTokens)} · API 等值 ${price}`,
        `In ${numberText(row.inputTokens)} · Cached ${numberText(row.cachedInputTokens)} (${cache}) · Out ${numberText(row.outputTokens)} · API equivalent ${price}`) +
        (cost && row.cacheWriteKnown===false ? words("（部分）"," (partial)") : "");
      line.setAttribute("aria-description",line.title);
    }
  };
  const renderLocalDaily = (data, group, addText, previousBars = []) => {
    const weekly=group.closest('#cq-local-usage').cqPeriod==="week";
    if(data.start===data.end && !weekly)return;
    const chart = addText("section", "cq-local-daily", "", group);
    chart.setAttribute("aria-label", words("每日 token 用量", "Daily token usage"));
    const dayDate=document.createElement("span");dayDate.className="cq-local-day-date";
    if (!data.daily) {addText("p", "cq-local-day-note", words("每日明细暂不可用，请更新 Helper。", "Daily details unavailable; update the helper."),chart);return;}
    const models = addText("details","cq-local-day-models","",chart);
    const modelSummary = addText("summary","","",models);
    const detail = addText("div", "cq-local-day-detail", "", modelSummary);
    detail.setAttribute("role","status");detail.setAttribute("aria-atomic","true");
    const modelBody=addText("div","cq-local-detail-body","",models);
    modelSummary.addEventListener("click", event => { if (models.hasAttribute("data-empty")) event.preventDefault(); });
    const heading = addText("div", "cq-local-chart-heading", "", chart);
    const peak = addText("span", "cq-local-chart-scale", "", heading);
    const navigation = addText("span", "cq-local-chart-nav", "", heading);
    const previous = addText("button", "", "", navigation);
    const next = addText("button", "", "", navigation);
    previous.type = next.type = "button";
    previous.append(toolIcon("back", ""));next.append(toolIcon("back", "cq-local-chart-next"));
    previous.setAttribute("aria-label", words("查看更早日期", "Earlier dates"));next.setAttribute("aria-label",words("查看更晚日期", "Later dates"));
    const plot = addText("div", "cq-local-chart-plot", "", chart);
    plot.setAttribute("role","group");plot.setAttribute("aria-label",words("按日期选择用量", "Select a usage date"));
    const first = localDayIndex(data.start), last = localDayIndex(data.end),today=localDayIndex(localDate(new Date()));
    const pageSize=7;
    const pageCount=Math.ceil((last-first+1)/pageSize);
    const weekday = new Intl.DateTimeFormat(navigator.language,{weekday:"short",timeZone:"UTC"});
    const narrowWeekday = new Intl.DateTimeFormat(navigator.language,{weekday:"narrow",timeZone:"UTC"});
    if(weekly)chart.dataset.week="";
    const days = new Map(data.daily.map(day=>[day.date,day]));
    let pageIndex=pageCount-1, selected=data.end, shown=false;
    const dailyTotal = day => day?.models.reduce((sum,row)=>sum+row.totalTokens,0) || 0;
    const showDay = date => {
      const changed = shown && selected !== date;
      selected = date;
      for (const button of plot.querySelectorAll("button")) button.setAttribute("aria-pressed",String(button.dataset.date === date));
      const day = days.get(date), tokens = dailyTotal(day);
      detail.replaceChildren();
      const dayDate=addText("span","cq-local-day-date","",detail);
      dayDate.textContent=`${weekday.format(new Date(localDayIndex(date)*86400000))} · ${date.slice(5).replace("-",".")}${day?.partial ? words(" · 不完整", " · Incomplete") : ""}`;
      const values = addText("div", "cq-local-day-values", "", detail);
      const token = addText("div", "", "", values), api = addText("div", "", "", values);
      const tokenValue = addText("strong", "", day?.eventCount ? compactLocalTokens(tokens).text : day?.partial ? words("暂不可用", "Unavailable") : words("无记录", "No records"), token);
      tokenValue.title = day?.eventCount ? `${numberText(tokens)} token` : tokenValue.textContent;
      addText("span", "", words("当日 token", "Daily tokens"), token);
      const priced = (day?.models || []).map(apiEquivalent).filter(Boolean);
      const cost = priced.reduce((sum,row)=>[sum[0]+row[0],sum[1]+row[1]],[0,0]);
      const costValue = addText("strong", "", priced.length ? `${moneyText(cost[0])}${cost[1] > cost[0] ? ` – ${moneyText(cost[1])}` : ""}`
        : day?.eventCount ? words("未计价", "Not priced") : "—", api);
      costValue.title = priced.length ? `${costValue.textContent} USD · ${words("估算", "Estimate")}` : costValue.textContent;
      const apiLabel = addText("span", "", words("API 等值", "API equivalent"), api);
      const unpriced = (day?.models || []).filter(row=>!localApiPrices.has(row.model)).reduce((sum,row)=>sum+row.totalTokens,0);
      if (unpriced || day?.models.some(row=>row.cacheWriteKnown === false)) {
        apiLabel.className="cq-local-partial";
        apiLabel.textContent = words("部分 API 等值", "Partial API eq.");
        costValue.title += words("；仅覆盖已有价格与计数", "; recorded counts with known prices only");
      }
      const emptyModels = !day?.models.length;
      models.toggleAttribute("data-empty", emptyModels);
      if (emptyModels) models.open = false;
      modelSummary.title = emptyModels ? "" : words("点击查看当日模型", "Click to view daily models");
      modelBody.replaceChildren();
      if (!emptyModels) renderLocalModelRows(day.models,modelBody,addText);
      if (changed) {
        const css = getComputedStyle(detail), transform = css.transform, opacity = css.opacity;
        move(detail,{opacity:[Number(opacity)<1?Number(opacity):.6,1],transform:[transform!=="none"?transform:"translateY(3px)","translateY(0px)"]},
          {duration:.14,ease:[.2,.8,.2,1]},()=>{detail.style.removeProperty("opacity");detail.style.removeProperty("transform");});
      }
      shown = true;
    };
    const renderPage = () => {
      const pageStart=weekly ? first : first+pageIndex*pageSize;
      const displayEnd=weekly ? first+pageSize-1 : Math.min(last,pageStart+pageSize-1);
      previous.disabled=pageIndex===0;next.disabled=pageIndex===pageCount-1;
      navigation.hidden=weekly || pageCount===1;
      const oldBars = plot.querySelector(".cq-local-day") ? localBarSnapshots(plot) : previousBars;
      stopLocalMotions(plot);
      plot.replaceChildren();
      const visible = [];
      for (let index=pageStart;index<=displayEnd;index++) visible.push(localDayKey(index));
      const maximum = Math.max(0,...visible.map(date=>dailyTotal(days.get(date))));
      peak.hidden = !visible.some(date=>days.get(date)?.eventCount);
      peak.textContent = words(`峰值 ${compactLocalTokens(maximum).text}`,`Peak ${compactLocalTokens(maximum).text}`);
      peak.title = `${numberText(maximum)} token`;
      plot.style.gridTemplateColumns = `repeat(${visible.length},minmax(0,1fr))`;
      const bars=[];
      for (const [slot,date] of visible.entries()) {
        const day = days.get(date), total = dailyTotal(day),future=weekly && localDayIndex(date)>today;
        const button = addText(future ? "div" : "button", "cq-local-day", "", plot);button.dataset.date = date;
        if(future){button.dataset.future="";button.setAttribute("aria-hidden","true");}
        else button.type = "button";
        button.toggleAttribute("data-no-record",!future && !day?.eventCount && !day?.partial);
        button.setAttribute("aria-label",`${date} · ${day?.eventCount ? `${numberText(total)} token` : day?.partial ? words("暂不可用", "Unavailable") : words("无记录", "No records")}${day?.partial ? words(" · 统计不完整", " · Incomplete") : ""}`);
        button.title = button.getAttribute("aria-label");
        if (day?.eventCount) button.title += "\n" + [[words("非缓存输入", "Uncached input"),day.models.reduce((sum,row)=>sum+row.inputTokens-row.cachedInputTokens,0)],
          [words("缓存输入", "Cached input"),day.models.reduce((sum,row)=>sum+row.cachedInputTokens,0)],[words("输出", "Output"),day.models.reduce((sum,row)=>sum+row.outputTokens,0)]]
          .map(([label,value])=>`${label}: ${numberText(value)}`).join(" · ");
        button.setAttribute("aria-label",button.title.replaceAll("\n"," · "));
        const rail = addText("span", "cq-local-day-rail", "", button);
        const bar = addText("span", "cq-local-day-bar", "", rail);
        bar.style.height = total ? Math.max(8, total/maximum*100) + "%" : "2px";
        bars.push({bar,slot});
        if (day?.partial) {button.dataset.partial="";addText("span","cq-local-day-incomplete","?",rail);}
        addText("span", "cq-local-day-label", weekly ? narrowWeekday.format(new Date(localDayIndex(date)*86400000)) : date.slice(8), button);
        if(future)continue;
        button.onclick = () => showDay(date);
        button.onkeydown = event => {
          const buttons=[...plot.querySelectorAll("button")];let index=buttons.indexOf(button);
          if (event.key === "ArrowLeft") index--;else if(event.key === "ArrowRight") index++;
          else if(event.key === "Home") index=0;else if(event.key === "End") index=buttons.length-1;else return;
          event.preventDefault();index=Math.max(0,Math.min(buttons.length-1,index));showDay(buttons[index].dataset.date);buttons[index].focus({preventScroll:true});
        };
      }
      for (const {bar,slot} of bars) {
        const target=bar.style.height;
        if (target==="2px" && oldBars[slot]==null) continue;
        move(bar,{height:[(oldBars[slot] || 0)+"px",target]},
          {duration:.22,ease:[.22,1,.36,1]},()=>{bar.style.height=target;});
      }
      showDay(selected >= visible[0] && selected <= localDayKey(Math.min(displayEnd,last)) ? selected : localDayKey(Math.min(displayEnd,last)));
    };
    previous.onclick=()=>{pageIndex--;renderPage();};
    next.onclick=()=>{pageIndex++;renderPage();};
    renderPage();
  };
  const closeLocalUsage = () => {
    const popup = document.getElementById("codex-quota-popover");
    if (popup?.matches(":popover-open")) popup.hidePopover();
    quotaShell?.trigger.focus({preventScroll:true});
  };
  const syncLocalRefresh = panel => {
    const button=panel.querySelector(".cq-local-refresh"), glyphs=[button.firstElementChild,...panel.querySelectorAll('.cq-range-spinner')];
    const busy=panel.querySelector(".cq-local-result").getAttribute("aria-busy")==="true";
    button.disabled=busy || !panel.querySelector(".cq-interval-controls").hidden;
    button.setAttribute("aria-busy",String(busy));
    for(const glyph of glyphs) {
      if(busy && quotaShell?.trigger.getAttribute("aria-expanded")==="true" && !reducedMotion.matches && document.visibilityState==="visible" && glyph.getClientRects().length) {
        if(!motions.has(glyph))move(glyph,{transform:["rotate(0deg)","rotate(360deg)"]},{duration:.9,ease:"linear",repeat:Infinity},()=>glyph.style.removeProperty("transform"));
      } else if (glyph!==button.firstElementChild || motions.get(glyph)?.looping ||
          !quotaShell?.trigger.matches('[aria-expanded="true"]') || reducedMotion.matches) stopMotion(glyph);
    }
  };
  globalThis.__codexQuotaLocalUsageCleanup = () => {
    clearTimeout(localUsageTimer);
    document.getElementById("cq-settings")?.cqCloseSync?.();
    finishLocalLayout();
    const panel = document.getElementById("cq-local-usage");
    if (panel) {stopLocalMotions(panel);panel.remove();}
    delete globalThis.__codexQuotaLocalUsageRange;
    delete globalThis.__codexQuotaUpdateLocalUsage;
  };
  const requestLocalUsage = (panel, change = () => {}, saveReferencePlan = false, refreshReference = false) => {
    if(panel.cqPeriod!=="custom") {
      const end=new Date(), today=localDayIndex(localDate(end));
      const weekday=new Date(today*86400000).getUTCDay();
      const start=panel.cqPeriod==="hour" ? new Date(end.getTime()-600000) :
        localDayStart(panel.cqPeriod==="week" ? today-(weekday+6)%7 : today);
      panel.cqAppliedInterval={intervalStart:start.toISOString(),intervalEnd:end.toISOString()};
    }
    const interval=panel.cqAppliedInterval;
    const start=localDate(new Date(interval.intervalStart)),end=localDate(new Date(interval.intervalEnd));
    panel.cqCloseCalendar?.(false);
    clearTimeout(localUsageTimer);
    sparkbarRequestId = null;
    localUsageRequestScope = globalThis.__codexQuotaSessionScope;
    localUsageRequestPlan = sparkbarPlanKey();
    localUsageRequestId = `local-${uiRevision}-${++localUsageSequence}-${Date.now()}`;
    globalThis.__codexQuotaLocalUsageRange = {start, end, ...interval,
      ...(preferences.timeZone ? {timeZone:preferences.timeZone} : {}),
      referencePlan:turnPlan(), ...(saveReferencePlan ? {saveReferencePlan:true} : {}),
      ...(refreshReference ? {refreshReference:true} : {})};
    const result = panel.querySelector(".cq-local-result");
    animateLocalLayout(panel,()=>{
      change();
      if (!result.dataset.loaded) showLocalPlaceholder(panel,true);
      const replacingRange = Boolean(result.dataset.loaded) && panel.cqPeriod === "custom" &&
        panel.querySelector(".cq-local-result-stamp").dataset.appliedInterval !== `${interval.intervalStart} — ${interval.intervalEnd} · ${usageZoneId()}`;
      panel.toggleAttribute("data-cq-range-pending",replacingRange);
      result.setAttribute("aria-busy", "true");
      const query=panel.querySelector('.cq-interval-actions [type=submit]');query.textContent=words("读取中…", "Reading…");query.setAttribute("aria-busy","true");
      panel.querySelector(".cq-local-estimate-tag").textContent=words("读取中", "Reading");
      syncLocalRefresh(panel);
      panel.querySelector(".cq-local-status").toggleAttribute("data-cq-quiet",!replacingRange);
      panel.querySelector(".cq-local-status").removeAttribute("data-cq-warning");
      panel.querySelector(".cq-local-status").textContent = words("正在读取本机日志…", "Reading local logs…");
    });
    const id = localUsageRequestId;
    localUsageTimer = setTimeout(() => globalThis.__codexQuotaUpdateLocalUsage?.({errorCode: "TIMEOUT"}, id), 60000);
    console.info("__codexQuotaLocalUsageRequest__", id, JSON.stringify(globalThis.__codexQuotaLocalUsageRange));
  };
  globalThis.__codexQuotaUpdateLocalUsage = (reply, requestId) => {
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
    if (!panel || requestId !== localUsageRequestId || localUsageRequestScope !== globalThis.__codexQuotaSessionScope) return;
    clearTimeout(localUsageTimer);
    localUsageTimer = null;
    const result = panel.querySelector(".cq-local-result"), status = panel.querySelector(".cq-local-status");
    const query=panel.querySelector('.cq-interval-actions [type=submit]');query.textContent=words("应用", "Apply");query.setAttribute("aria-busy","false");
    const range = globalThis.__codexQuotaLocalUsageRange;
    if (reply?.referencePlanSaveError || range?.saveReferencePlan && reply?.errorCode && reply?.referencePlanSaved !== true) {
      const note=document.querySelector('.cq-local-reference-status');
      if(note) {note.textContent=reply?.referencePlanSaveError ? words('套餐保存失败，请重新选择。','Could not save tier; choose it again.') : words('套餐保存状态未知，请重新选择。','Tier save status unknown; choose it again.');note.setAttribute('data-cq-warning','');}
    }
    const data=reply?.interval?.local && {...reply.interval.local,reference:reply.reference,interval:reply.interval};
    const valid = reply && !reply.errorCode && reply.start===range?.start && reply.end===range?.end && data && data.start===range.start && data.end===range.end &&
      reply.interval.start===range.intervalStart && reply.interval.end===range.intervalEnd &&
      releaseDate(reply.interval.start) && releaseDate(reply.interval.end) && Date.parse(reply.interval.start)<Date.parse(reply.interval.end) &&
      validLocalModels(data.models) &&
      Number.isSafeInteger(data.eventCount) && data.eventCount >= 0 && typeof data.partial === "boolean" &&
      validLocalIssues(data.issues) && validLocalDaily(data);
    if (!valid) {
      animateLocalLayout(panel,()=>{
      panel.removeAttribute("data-cq-range-pending");
      result.setAttribute("aria-busy", "false");
      syncLocalRefresh(panel);
      if (!result.dataset.loaded) showLocalPlaceholder(panel,false,reply?.errorCode);
      panel.querySelector(".cq-local-estimate-tag").textContent="";
      status.toggleAttribute("data-cq-quiet",!result.dataset.loaded);
      status.toggleAttribute("data-cq-warning",Boolean(result.dataset.loaded));
      status.removeAttribute("title");
      status.textContent = result.dataset.loaded ? words("读取失败，显示上次结果", "Read failed. Showing previous results.")
        : "";
      });
      return;
    }
    if (validCalendarDays(reply, range)) mergeSparkbarDays(reply, localUsageRequestPlan);
    else if (Array.isArray(data.daily)) mergeSparkbarDays(data, localUsageRequestPlan, reply.interval, ["today", "week"].includes(panel.cqPeriod));
    if (localUsageRequestPlan !== sparkbarPlanKey()) warmSparkbar();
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
    panel.removeAttribute("data-cq-range-pending");
    result.setAttribute("aria-busy", "false");
    syncLocalRefresh(panel);
    panel.querySelector(".cq-local-estimate-tag").textContent="";
    const reference=document.querySelector("#codex-quota-popover .cq-reference-pane");
    reference.querySelector(".cq-local-estimate-methods")?.remove();
    reference.querySelectorAll(".cq-local-excluded").forEach(node=>node.remove());
    {
      const source=data.reference || {models:null,status:"unavailable",selectedPlan:null,planName:""};
      const validReference=["ok","stale","snapshot","needs_plan","unavailable"].includes(source.status) && referenceMaps(source);
      [localUsageBaselines,localApiBaselines]=validReference || [new Map(),new Map()];
      const modelNames=new Set([...localUsageBaselines.keys(),...localApiBaselines.keys()]);
      const weekly=reference.querySelector(".cq-local-weekly-reference"), table=weekly.querySelector("dl");
      table.replaceChildren();
      table.hidden=!modelNames.size;
      weekly.querySelector("strong").textContent=words("周额度参考", "Weekly reference");
      const unit=weekly.querySelector('.cq-local-reference-heading > span');unit.textContent=localApiBaselines.size ? 'Token / USD' : 'token';unit.hidden=!modelNames.size;
      for(const model of modelNames) {
        const tokens=localUsageBaselines.get(model);
        const row=document.createElement("div"),name=document.createElement("dt"),value=document.createElement("dd");
        name.textContent=model.replace(/^gpt-/,"GPT-");value.textContent=tokens ? compactLocalTokens(tokens).text : "—";if(tokens)value.title=`${numberText(tokens)} token`;row.append(name,value);
        if(localApiBaselines.has(model)){row.dataset.dual="";const api=document.createElement('dd');api.textContent=moneyText(localApiBaselines.get(model));api.title=words('每周 API 等值参考','Weekly API-equivalent reference');row.append(api);}
        table.append(row);
      }
      const planRow=panel.cqReferenceRow;
      planRow.hidden=(source.planName || globalThis.__codexQuotaOfficialPayload?.planName)?.toLowerCase()!=="pro";
      planRow.querySelector("select").value=localReferencePlan;
      const note=reference.querySelector(".cq-local-reference-status");
      const retry=reference.querySelector(".cq-reference-retry");
      const referenceFailed=source.status==='stale' || Boolean(source.referenceCheckFailed);
      const unsupportedPlan=source.status === "unavailable" && ["team","business","enterprise","go"].includes(source.planName?.toLowerCase());
      note.textContent=reply.referencePlanSaveError ? words("套餐保存失败，请重新选择", "Could not save tier. Choose it again.")
        :unsupportedPlan
          ? words("该套餐暂无可核验的周额度参考。", "No verified weekly reference for this plan.")
        :!validReference || source.status==="unavailable" ? words("参考数据暂不可用", "References unavailable") : "";
      note.toggleAttribute('data-cq-warning',Boolean(note.textContent));
      if(retry) {
        retry.hidden=Boolean(unsupportedPlan) || !(!validReference || source.status==="unavailable" || referenceFailed);
        retry.disabled=false;
        retry.textContent=words("重试","Retry");
      }
      const link=reference.querySelector(".cq-modeldial-status");
      link.toggleAttribute("data-cq-warning",referenceFailed);
      const checked=releaseDate(source.lastSuccessAt) ? localWallStamp(new Date(source.lastSuccessAt)).slice(5,10).replace("-",".") : "";
      const snapshot=source.status==="snapshot" && /^\d{4}-\d\d-\d\d$/.test(source.referenceSnapshotAt || "") ? source.referenceSnapshotAt : "";
      link.textContent=[referenceFailed ? words("更新失败","Update failed") : "",
        checked ? words(`${referenceFailed ? "上次核对" : "已核对"} ${checked}`,`${referenceFailed ? "Last checked" : "Checked"} ${checked}`)
          : snapshot ? words(`参考快照 ${snapshot}`,`Snapshot ${snapshot}`) : ""].filter(Boolean).join(" · ");
      link.title=[releaseDate(source.lastSuccessAt) ? words(`上次成功 ${new Date(source.lastSuccessAt).toLocaleString()}`, `Last success ${new Date(source.lastSuccessAt).toLocaleString()}`) : "",referenceFailed && releaseDate(source.lastAttemptAt) ? words(`上次尝试 ${new Date(source.lastAttemptAt).toLocaleString()}`, `Last attempt ${new Date(source.lastAttemptAt).toLocaleString()}`) : "",releaseDate(source.nextCheckAt) ? words(`下次检查 ${new Date(source.nextCheckAt).toLocaleString()}`, `Next check ${new Date(source.nextCheckAt).toLocaleString()}`) : ""].filter(Boolean).join(" · ");
    }
    result.replaceChildren();
    const totals = data.models.reduce((sum,row) => ({input:sum.input+row.inputTokens, cache:sum.cache+row.cachedInputTokens,
      output:sum.output+row.outputTokens, tokens:sum.tokens+row.totalTokens}), {input:0,cache:0,output:0,tokens:0});
    const hasBaselines=localUsageBaselines.size || localApiBaselines.size;
    const estimate=localQuotaEstimate(data.models);
    const excluded=estimate.excluded;
    const priced = data.models.map(row => ({row,cost:apiEquivalent(row)})).filter(item => item.cost);
    const cost = priced.reduce((sum,item)=>[sum[0]+item.cost[0],sum[1]+item.cost[1]],[0,0]);
    const unpriced = data.models.filter(row => !localApiPrices.has(row.model)).reduce((sum,row)=>sum+row.totalTokens,0);
    const issues = data.issues || [];
    const addText = (tag, className, text, parent = result) => {const node = document.createElement(tag); node.className = className; node.textContent = text; parent.append(node); return node;};
    const recent = addText("section", "cq-local-recent", "");

    recent.setAttribute("aria-label",words("区间额度摘要", "Interval quota summary"));
    const row = data.interval;
    const {budgetPeriod,budgetUnit,budgetLimit,timeZone} = preferences;
    const budgetAmount = budgetUnit === "api" ? cost[0] : totals.tokens;
    if (["today","week"].includes(budgetPeriod) && panel.cqPeriod === budgetPeriod &&
        localDate(new Date(row.end)) === localDate(new Date()) && budgetLimit > 0 && budgetAmount >= budgetLimit) {
      const label = budgetUnit === "api" ? moneyText(budgetLimit) : `${numberText(budgetLimit)} token`;
      const message = budgetPeriod === "today" ? words(`已达到今日预算 ${label}`,`Daily budget reached: ${label}`) :
        words(`已达到本周预算 ${label}`,`Weekly budget reached: ${label}`);
      const banner=addText("p","cq-local-budget-status",message,result);
      recent.before(banner);
      banner.prepend(toolIcon("warning",""));
      banner.setAttribute("role","status");
      const periodKey = `${budgetPeriod}/${localDate(new Date(row.start))}/${budgetUnit}/${budgetLimit}`;
      if (preferences.system && navigator.locks) void navigator.locks.request("codex-usage-card.local-budget", () => {
        if (disposed || timeZone !== preferences.timeZone || budgetPeriod !== preferences.budgetPeriod ||
            budgetUnit !== preferences.budgetUnit || budgetLimit !== preferences.budgetLimit) return;
        const key = "codex-usage-card.local-budget.v1" + (timeZone ? "/" + timeZone : "");
        try {
          if (localStorage.getItem(key) !== periodKey && notifySystem(message, "codex-usage-card-budget")) localStorage.setItem(key,periodKey);
        } catch { /* The result still displays the budget when cross-window storage is unavailable. */ }
      });
    }
    let partialShown=false;
    const timeOptions={hour:"2-digit",minute:"2-digit",second:"2-digit",hour12:preferences.hour12,timeZone:preferences.timeZone || undefined};
    const stamp=value=>new Date(value).toLocaleString(navigator.language,{year:"numeric",month:"2-digit",day:"2-digit",...timeOptions});
    const intervalStamp=(start,end)=>localDate(new Date(start))===localDate(new Date(end))
      ? `${stamp(start)} — ${new Date(end).toLocaleTimeString(navigator.language,timeOptions)}`
      : `${stamp(start)} — ${stamp(end)}`;
    const intervalLabel=addText("div","cq-local-interval-range","",recent);
    const startText=localShortStamp(row.start), endText=localShortStamp(row.end);
    const startTime=startText.slice(startText.indexOf(" ")+1),endTime=endText.slice(endText.indexOf(" ")+1);
    const dateText=data.start===data.end ? `${startText}–${endTime}` : `${startText} – ${endText}`;
    const editRange=addText("button","cq-range-dates","",intervalLabel);
    editRange.type="button";
    editRange.setAttribute("aria-label",words(`编辑查询时间：${dateText}`, `Edit time range: ${dateText}`));
    editRange.setAttribute("aria-controls","cq-interval-controls");
    editRange.setAttribute("aria-expanded",panel.querySelector('[data-period="custom"]').getAttribute("aria-expanded"));
    const rangeText={
      hour:`${words("近 10 分钟","Last 10 min")} · ${data.start===data.end ? `${startTime}–${endTime}` : dateText}`,
      today:`${words("今日","Today")} · ${startTime}–${endTime}`,
      week:`${words("本周","This week")} · ${data.start.slice(5).replace("-",".")}–${data.end.slice(5).replace("-",".")}`,
      custom:dateText,
    }[panel.cqPeriod];
    addText("span","",rangeText,editRange);
    editRange.append(toolIcon("calendar",""));
    editRange.onclick=()=>panel.cqEditInterval({intervalStart:row.start,intervalEnd:row.end});
    addText("i","cq-range-spinner","",intervalLabel).setAttribute("aria-hidden","true");
    addText("span","cq-range-loading",words("正在读取","Reading"),intervalLabel);
    intervalLabel.title=`${row.start} — ${row.end} · ${usageZoneId()}`;
    const foot=panel.querySelector(".cq-local-result-stamp");
    foot.dataset.updatedAt = new Date().toISOString();
    foot.dataset.appliedInterval = intervalLabel.title;
    syncLocalClock();
    const needsProTier = !localOnly && !localReferencePlan && (data.reference?.status === "needs_plan" ||
      globalThis.__codexQuotaOfficialPayload?.planName?.toLowerCase() === "pro");
    const intervalValue=addText("strong","cq-local-primary-estimate","",recent);
    intervalValue.hidden=localOnly && Boolean(data.eventCount);
    if(needsProTier) {
      intervalValue.textContent="—";
      intervalValue.dataset.unavailable="";
      const choose=addText("button","cq-choose-reference",words("选择 Pro 参考档位以开启估算","Choose Pro reference tier"),recent);
      choose.type="button";
      choose.append(toolIcon("chevron","cq-local-detail-arrow"));
      choose.onclick=()=>openSettings(choose,".cq-local-reference-plan");
    } else if(estimate.range) {
      const [low,high]=estimate.range.map(localPercent);
      addText("span","cq-local-approx","≈ ",intervalValue);
      addText("span","",low,intervalValue);
      if(low!==high) {
        addText("span","cq-local-estimate-dash","–",intervalValue);
        addText("span","",high,intervalValue);
        intervalValue.dataset.range="";
      }
      addText("span","cq-local-estimate-unit","%",intervalValue);
    } else {
      intervalValue.textContent=data.eventCount ? "—" : data.partial ? words("暂不可用","Unavailable") : words("暂无记录","No records");
      intervalValue.dataset.unavailable="";
      partialShown=!data.eventCount && data.partial;
      if (data.eventCount && !localOnly) intervalValue.title=words("无可比基准","No comparable reference");
    }
    if(estimate.exemptOnly) intervalValue.title=words("自动审核不占周额度","Automatic review uses no weekly quota");
    const partialEstimate=!localOnly && !needsProTier && data.eventCount && hasBaselines && estimate.partial;
    if (partialEstimate || estimate.range && (data.partial || estimate.partial)) {
      const count=data.models.length;
      const note=estimate.covered<count
        ? words(`${estimate.covered} / ${count} 个模型可估算`,`${estimate.covered} / ${count} models estimated`) +
          (data.partial ? words(" · 日志不完整"," · Incomplete logs") : "")
        : words("统计不完整","Incomplete");
      intervalValue.title=note;
      if(partialEstimate) addText("small","cq-mini-tag",words("部分","Partial"),intervalValue).title=note;
    }
    if(intervalValue.title)intervalValue.setAttribute("aria-description",intervalValue.title);
    const account = row.account, used = account?.usedPercent;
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
    if (accountAvailable) {
      const coverage=addText("details","cq-account-sampling","",recent);
      coverage.open=foldStates.get("cq-account-sampling") ?? false;
      const accountRow=addText("summary","cq-local-recent-account","",coverage);
      const measured=addText("strong","",words("实测 ","Measured ")+`${used>0 ? "+" : ""}${localPercent(used)}%`,accountRow);
      measured.dataset.cqMeasured="";
      accountRow.title=words("官方周进度实测变化","Measured change in official weekly usage");
      const sampling=addText("div","cq-account-coverage","",coverage);
      addText("span","",words("采样首末时间","Sample bounds"),sampling);
      addText("span","",intervalStamp(account.sampledStartAt,account.sampledEndAt),sampling);
      const notes=[words("官方周进度差值 · 含其他设备","Change in official weekly usage · Includes other devices")];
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
      if (account.status==="partial" || account.hasGaps) notes.push(words("部分","Partial"));
      if (account.mergedFromSync === true) notes.push(words("含成员合并采样", "Includes merged member samples"));
      if (account.clockChanged === true) notes.push(words("跨时钟回拨，仅计回拨后采样","Clock moved backward; includes newer samples only"));
      else if (account.hasGaps) notes.push(words("采样有间断","Sampling gaps"));
      addText("span","",notes.join(" · "),sampling);
    }
    let logQuota;
    const observed = row.logQuota;
    if (observed && releaseDate(observed.firstAt) && releaseDate(observed.lastAt) &&
        Date.parse(row.start) <= Date.parse(observed.firstAt) && Date.parse(observed.firstAt) <= Date.parse(observed.lastAt) &&
        Date.parse(observed.lastAt) <= Date.parse(row.end) &&
        (observed.latestUsedPercent === null || Number.isFinite(observed.latestUsedPercent) && observed.latestUsedPercent >= 0 && observed.latestUsedPercent <= 100)) {
      logQuota = addText("div", "cq-local-log-quota", "", recent);
      addText("span", "cq-local-metric-label", words("日志末次记录", "Last log reading"), logQuota);
      const used = observed.latestUsedPercent;
      addText("strong", "", used === null ? "—" : words(`周已用 ${localPercent(used)}%`,`${localPercent(used)}% weekly used`), logQuota);
      const context=addText("div","cq-interval-coverage cq-log-context","",logQuota);
      addText("span", "", used === null ? words("读数不一致 · 账号未核验", "Conflicting readings · account unverified") : words("账号未核验", "Account unverified"), context);
      const first = localShortStamp(observed.firstAt), last = localShortStamp(observed.lastAt);
      const exactTime = intervalStamp(observed.firstAt, observed.lastAt);
      const span = Date.parse(observed.firstAt) === Date.parse(observed.lastAt) ? last : first === last ? exactTime : `${first} — ${last}`;
      addText("span", "", span, context).title = exactTime;
    }
    const methods=addText('details','cq-local-estimate-methods','');methods.hidden=localOnly || !estimate.range;
    const methodsSummary=addText('summary','',words('估算明细','Estimate details'),methods);methodsSummary.append(toolIcon("chevron","cq-local-detail-arrow"));
    const methodValues=addText('dl','cq-local-method-values','',methods);
    for(const [label,value] of [['Token',estimate.token===null ? '—' : `≈ ${localPercent(estimate.token)}%`],[words('API 等值','API equivalent'),estimate.api ? localEstimateText({range:estimate.api}) : '—']]) {
      const pair=addText('div','','',methodValues);addText('dt','',label,pair);addText('dd','',value,pair);
    }
    if(partialEstimate && estimate.covered<data.models.length) addText("p","cq-local-method-note",
      words("部分模型暂无周额度参考，未计入估算","Models without a weekly reference are excluded"),methods);
    if(estimate.proxy)addText("p","cq-local-method-note",words("部分模型按官方额度比例与 API 等值间接换算","Some models use indirect estimates from official allowance ratios and API equivalents"),methods);
    if(estimate.exemptOnly)addText("p","cq-local-method-note",words("自动审核不占周额度","Automatic review uses no weekly quota"),methods);
    const cacheRate = totals.input ? totals.cache / totals.input * 100 : null;
    const cacheShare = totals.tokens ? Math.round(totals.cache / totals.tokens * 100) + "%" : "—";
    const cacheLabel = cacheRate === null ? "—" : `${localPercent(cacheRate)}%`;
    if (data.eventCount && !needsProTier) {
      const support=addText("div","cq-local-highlight-metrics","",recent);
      const tokenRow=addText("span","cq-local-total","",support);
      const totalValue=addText("strong","",compactLocalTokens(totals.tokens).text,tokenRow);
      totalValue.title=`${numberText(totals.tokens)} token`;
      addText("span",""," tokens",tokenRow);
      addText("span","cq-local-separator","·",support);
      const costRow=addText("span","cq-local-cost","",support);
      const costValue=addText("span","",priced.length
        ? `≈ ${moneyText(cost[0])}${cost[1] > cost[0] ? ` – ${moneyText(cost[1])}` : ""}`
        : words("未计价","Not priced"),costRow);
      const partialCost=unpriced || priced.some(item=>item.row.cacheWriteKnown===false);
      if (priced.length) costValue.title=costValue.textContent.slice(2)+" USD";
      if (partialCost && priced.length || data.partial) {
        addText("span","cq-local-partial",words("（部分）"," (partial)"),costRow);
        partialShown=data.partial;
      }
    }
    if ((panel.cqPeriod==="week" || panel.cqPeriod==="custom" && data.start!==data.end) && !needsProTier) {
      renderLocalDaily(data,result,addText,previousBars);
    }
    const rows=addText("div","rows","");
    const inset=addText("div","inset-group","",rows);
    let usageDetails;
    if (data.eventCount) {
      usageDetails=addText("details","cq-local-usage-details","",inset);
      usageDetails.open=foldStates.get("cq-local-usage-details") ?? false;
      const highlights=addText("summary","cq-local-highlights","",usageDetails);
      addText("span","",words("用量明细","Details"),highlights);
      const detailSummary=addText("span","cq-local-details-action",words(`缓存 ${cacheShare} · ${data.models.length} 模型`,
        `${cacheShare} cached · ${data.models.length} ${data.models.length===1 ? "model" : "models"}`),highlights);
      detailSummary.append(toolIcon("chevron","cq-local-detail-arrow"));
      const usageGroup=addText("div","cq-local-usage-group","",usageDetails);
      renderLocalComposition(totals,usageGroup,addText);
      const cacheDetail=words(`缓存命中 ${cacheLabel} · 缓存输入 ${numberText(totals.cache)} token`,
        `Cache hit rate ${cacheLabel} · ${numberText(totals.cache)} cached input tokens`);
      detailSummary.title=cacheDetail;
      usageGroup.querySelector(".cq-local-composition-track").setAttribute("aria-description",cacheDetail);
      const breakdown=addText("div","cq-local-models","",usageDetails);
      renderLocalModelRows(data.models,breakdown,addText);
      const detailFoot=addText("div","cq-local-detail-foot","",usageDetails);
      if (!localOnly) {
        let creditTotal=0, creditModels=0;
        for (const model of data.models) {
          const rates=localCreditRates.get(model.model);
          if (!rates) continue;
          creditModels++;
          creditTotal+=((model.inputTokens-model.cachedInputTokens)*rates[0]+model.cachedInputTokens*rates[1]+model.outputTokens*rates[2])/1e6;
        }
        const credits=addText("div","cq-local-credits","",detailFoot);
        const creditRow=addText("div","cq-local-credit-row","",credits);
        const creditAmount=creditModels ? creditTotal>0 && creditTotal<.01 ? "<0.01" : `≈ ${new Intl.NumberFormat(navigator.language,{maximumFractionDigits:2}).format(creditTotal)}`
          : words("未计价","Not priced");
        const creditPartial=creditModels && (row.local.partial || creditModels<data.models.length);
        const creditText=creditAmount+(creditPartial ? words("（部分）"," (partial)") : "");
        const officialUsage=addText("a","cq-official-usage-link",words(`折算 ${creditText} Credits`,`${creditText} Credits`),creditRow);
        officialUsage.title=words("本机用量的 Standard 等值 · 查看账号实扣明细","Local usage at Standard rates · View official account charges");
        officialUsage.href="https://chatgpt.com/codex/settings/usage";
        officialUsage.target="_blank";
        officialUsage.rel="noopener noreferrer";
      }
      const reports = addText("div","cq-local-reports","",detailFoot);
      reports.setAttribute("role","group");
      reports.setAttribute("aria-label",words("导出用量","Export usage"));
      const actions = addText("div","cq-local-report-actions","",reports);
      const feedback = addText("span","","",reports);
      feedback.setAttribute("role","status");
      const modelRecord = row => ({
        model:row.model, inputTokens:row.inputTokens, cachedInputTokens:row.cachedInputTokens,
        cacheWriteInputTokens:row.cacheWriteKnown === true ? row.cacheWriteInputTokens ?? 0 : null,
        outputTokens:row.outputTokens, totalTokens:row.totalTokens, apiEquivalentUsd:apiEquivalent(row),
        apiEquivalentPartial:row.cacheWriteKnown===false
      });
      const apiPartial = Boolean(unpriced || priced.some(item=>item.row.cacheWriteKnown===false));
      const createReport = () => ({
        intervalStart:range.intervalStart, intervalEnd:range.intervalEnd, timeZone:usageZoneId(), partial:data.partial,
        apiEquivalentPartial:apiPartial,
        models:data.models.map(modelRecord),
        daily:data.daily?.map(day=>({date:day.date,eventCount:day.eventCount,partial:day.partial,models:day.models.map(modelRecord)})) ?? null
      });
      const copy = addText("button","",words("复制","Copy"),actions);
      copy.setAttribute("aria-label",words("复制摘要","Copy summary"));
      copy.type = "button";
      copy.onclick = async () => {
        const api = priced.length ? moneyText(cost[0])+(cost[1]>cost[0] ? " – "+moneyText(cost[1]) : "") : words("未计价", "Not priced");
        const text = ["# Codex Usage Card", `${range.intervalStart} – ${range.intervalEnd} · ${usageZoneId()}`,
          `- Token: ${numberText(totals.tokens)}${data.partial ? words("（部分）"," (partial)") : ""}`,
          `- ${words("API 等值估算","Estimated API equivalent")}: ${api}${apiPartial && priced.length ? words("（部分）"," (partial)") : ""}`].join("\n");
        try { await navigator.clipboard.writeText(text); feedback.textContent=words("已复制","Copied"); }
        catch { feedback.textContent=words("无法写入剪贴板","Clipboard unavailable"); }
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
    if(excluded && hasBaselines) addText("p","cq-local-excluded",words(`${compactLocalTokens(excluded).text} token 无周参考`,`${compactLocalTokens(excluded).text} tokens without weekly references`),reference.querySelector(".cq-local-weekly-reference"));
    if(unpriced) addText("p","cq-local-excluded",words(`${compactLocalTokens(unpriced).text} token 未计价`,`${compactLocalTokens(unpriced).text} tokens not priced`),reference.querySelector(".cq-local-api-reference"));
    if(priced.some(item=>item.row.cacheWriteKnown===false)) addText("p","cq-local-excluded",words("写缓存计数不完整，等值可能偏低。","Cache-write counts are incomplete; equivalent may be understated."),reference.querySelector(".cq-local-api-reference"));
    const missing = issues.filter(issue => issue.affectsTotals);
    status.textContent = data.partial ? words("统计不完整", "Incomplete") : !data.eventCount ? words("无记录", "No records") : "";
    status.title = data.partial ? missing.map(issue=>`${localIssueLabels[issue.code]} ${numberText(issue.count)}`).join(" · ") : "";
    status.toggleAttribute("data-cq-quiet", partialShown || !data.partial);
    status.removeAttribute("data-cq-warning");
    if(logQuota) (usageDetails || result).append(logQuota);
    if (issues.length) {
      const details = addText("details", "cq-local-issues", "", usageDetails || result);
      const summary = addText("summary", "", words("统计说明", "Coverage details"), details);
      summary.append(toolIcon("chevron","cq-local-detail-arrow"));
      for (const issue of issues) addText("p", "", `${localIssueLabels[issue.code]}: ${numberText(issue.count)}${issue.missingTokens ? ` · ${numberText(issue.missingTokens)} token` : ""}${issue.dateUnknown ? words("（日期未知）", " (date unknown)") : ""}`, details);
    }
    const group = row.group;
    if (!localOnly && group?.enabled === true && Array.isArray(group.members) && group.members.length &&
        validLocalModels(group.combined?.models) && group.members.every(member => validLocalModels(member?.models))) {
      const {members, combined} = group;
      const tokens = models => models.reduce((sum, model) => sum + model.totalTokens, 0);
      const total = tokens(combined.models);
      const combinedQuota = localQuotaEstimate(combined.models);
      const combinedEstimate = localEstimateText(combinedQuota);
      const fold = addText("details", "cq-group-usage", "", inset);
      fold.open = foldStates.get("cq-group-usage") ?? false;
      const summary = addText("summary", "", "", fold);
      const label = addText("span", "", words(`成员 · ${members.length}`, `Members · ${members.length}`), summary);
      if (combined.partial || combined.staleMembers > 0 || hasBaselines && combinedQuota.partial) addText("small", "cq-mini-tag", words("部分", "Partial"), label);
      const activeCount = members.filter(m => syncPresence(m.presence) === "active").length;
      const onlineCount = members.filter(m => { const s = syncPresence(m.presence); return s === "active" || s === "online"; }).length;
      appendPresenceDot(label, activeCount ? "active" : onlineCount ? "online" : "offline");
      if (members.some(m => syncPresence(m.presence)))
        summary.title = activeCount
          ? words(`${activeCount} 台运行中 · ${onlineCount}/${members.length} 在线`, `${activeCount} running · ${onlineCount}/${members.length} online`)
          : words(`${onlineCount}/${members.length} 在线`, `${onlineCount}/${members.length} online`);
      const totalLabel=addText("span","cq-group-total",words("合计 ","Total ")+combinedEstimate,summary);
      totalLabel.append(toolIcon("chevron","cq-local-detail-arrow"));
      const drawer = addText("div", "cq-group-drawer", "", fold);
      const volumes = new Map();
      for (const {models} of members) for (const {model, totalTokens} of models) {
        if (totalTokens > 0) volumes.set(model, (volumes.get(model) || 0) + totalTokens);
      }
      const modelOrder = [...volumes.keys()].sort((a, b) => volumes.get(b) - volumes.get(a) || (a < b ? -1 : 1));
      const shortName = model => model === "unknown" ? words("未知", "Unknown") :
        model === quotaExemptModel ? "auto-review" : model.replace(/^gpt-/, "");
      const palette = new Map([
        ["gpt-6.3-astra", ["light-dark(#d97736, #f0a15e)", "#f0a15e"]],
        ["gpt-6.2-sol", ["light-dark(#4a74d6, #82a8ff)", "#82a8ff"]],
        ["gpt-6.2-astra", ["light-dark(#c9557a, #f28ba9)", "#f28ba9"]],
        ["gpt-6.1-sol", ["light-dark(#248f87, #5cc7be)", "#5cc7be"]],
        ["gpt-6.1-terra", ["light-dark(#6c9247, #a5c978)", "#a5c978"]],
        ["gpt-6-luna", ["light-dark(#8462c9, #b99af0)", "#b99af0"]],
        [quotaExemptModel, ["light-dark(#6d819c, #8fa6c4)", "#8fa6c4"]],
      ]);
      const otherColor = ["light-dark(#b0b3b8, #7b7f86)", "#9da3ad"];
      // Reserve the known models' colors first. Volume changes must not recolor other models.
      const spare = [...palette].filter(([model]) => !volumes.has(model)).map(([, entry]) => entry);
      for (const model of [...modelOrder].sort()) {
        if (palette.has(model)) continue;
        const hue = palette.size * 137.508 % 360;
        palette.set(model, spare.shift() || [`light-dark(hsl(${hue} 52% 43%), hsl(${hue} 64% 72%))`, `hsl(${hue} 64% 72%)`]);
      }
      const featuredModels = modelOrder.length > 5 ? modelOrder.slice(0, 4) : modelOrder;
      const otherModels = modelOrder.length > 5 ? modelOrder.slice(4) : [];
      const otherSet = new Set(otherModels);
      const groupTotalTokens = [...volumes.values()].reduce((sum, n) => sum + n, 0);
      const tipColor = model => otherSet.has(model) ? otherColor[1] : palette.get(model)[1];
      const capTipRows = (list, totalBase, mapItem) => {
        if (list.length <= 8) return list.map(mapItem);
        const head = list.slice(0, 7).map(mapItem);
        const rest = list.slice(7);
        const restTokens = rest.reduce((sum, item) => sum + item.totalTokens, 0);
        head.push({
          color: otherColor[1],
          label: words(`其余 ${rest.length} 个模型`, `${rest.length} more`),
          value: `${totalBase ? localPercent(restTokens / totalBase * 100) + "%" : "0%"} · ${compactLocalTokens(restTokens).text}`,
        });
        return head;
      };
      if (modelOrder.length <= 1) delete result.dataset.cqLegendExpanded;
      if (modelOrder.length) {
        const legend = addText("div", "cq-group-legend", "", drawer);
        const highlight = active => {
          const activeSet = active instanceof Set ? active : active == null ? null : new Set([active]);
          if (!activeSet) delete drawer.dataset.highlightModel;
          else drawer.dataset.highlightModel = [...activeSet].join(",");
          for (const key of legend.querySelectorAll("button")) {
            const match = activeSet && (key.dataset.model ? activeSet.has(key.dataset.model) : key === overflowBtn && active instanceof Set);
            key.toggleAttribute("data-dimmed", activeSet != null && !match);
          }
          for (const segment of drawer.querySelectorAll(".cq-group-seg"))
            segment.toggleAttribute("data-dimmed", activeSet != null && !activeSet.has(segment.dataset.model));
        };
        const legendKeys = [];
        for (const model of featuredModels) {
          const key = addText("button", "", shortName(model), legend);
          key.type = "button";
          key.dataset.model = model;
          key.style.setProperty("--cq-model-color", palette.get(model)[0]);
          key.onpointerenter = key.onfocus = () => highlight(model);
          key.onpointerleave = key.onblur = () => highlight(null);
          legendKeys.push(key);
        }
        const groupTipItems = models => capTipRows(
          models.map(model => ({model, totalTokens: volumes.get(model) || 0})),
          groupTotalTokens,
          item => ({
            color: tipColor(item.model),
            label: shortName(item.model),
            value: `${groupTotalTokens ? localPercent(item.totalTokens / groupTotalTokens * 100) + "%" : "0%"} · ${compactLocalTokens(item.totalTokens).text}`,
          })
        );
        let otherKey = null;
        if (otherModels.length) {
          otherKey = addText("button", "cq-group-legend-other", words(`其他 +${otherModels.length}`, `Other +${otherModels.length}`), legend);
          otherKey.type = "button";
          otherKey.dataset.model = "__other__";
          otherKey.style.setProperty("--cq-model-color", otherColor[0]);
          otherKey.hidden = true;
          otherKey.onpointerenter = otherKey.onfocus = () => {
            highlight("__other__");
            showBreakdownHint(otherKey, otherKey, groupTipItems(otherModels));
          };
          otherKey.onpointerleave = otherKey.onblur = () => {
            highlight(null);
            hideRefreshMessage(otherKey);
          };
        }
        const overflowBtn = addText("button", "cq-group-legend-more", "", legend);
        overflowBtn.type = "button";
        overflowBtn.hidden = true;
        overflowBtn.style.setProperty("--cq-model-color", otherColor[0]);
        const hiddenLegendKeys = [];
        const fitGroupBars = () => {
          for (const fill of drawer.querySelectorAll(".cq-group-track > i")) {
            const countSegs = fill.children.length;
            if (countSegs <= 1) { delete fill.dataset.density; continue; }
            const track = fill.parentElement;
            const trackRectWidth = track.getBoundingClientRect().width;
            const scale = track.clientWidth ? trackRectWidth / track.clientWidth : (track.currentCSSZoom || 1);
            const trackCssWidth = track.clientWidth || (trackRectWidth / (scale || 1));
            if (!trackCssWidth) continue;
            const fillCssWidth = trackCssWidth * (parseFloat(fill.style.width) || 0) / 100;
            if (fillCssWidth >= countSegs * 2 + (countSegs - 1)) delete fill.dataset.density;
            else if (fillCssWidth >= countSegs * 2) fill.dataset.density = "tight";
            else fill.dataset.density = "compact";
          }
        };
        const fitLegend = () => {
          if (!legend.isConnected || !fold.open || !legend.clientWidth) return;
          const focused = legend.contains(document.activeElement) ? document.activeElement : null;
          const restoreFocus = () => {
            if (!focused || !focused.isConnected) return;
            if (!focused.hidden) {
              if (document.activeElement !== focused) focused.focus({preventScroll: true});
            } else if (!overflowBtn.hidden && document.activeElement !== overflowBtn) {
              overflowBtn.focus({preventScroll: true});
            }
          };
          const expandedLegend = result.dataset.cqLegendExpanded === "true";
          for (const key of legendKeys) key.hidden = false;
          if (otherKey) otherKey.hidden = true;
          legend.removeAttribute("data-collapsed");
          legend.setAttribute("data-measuring", "");
          const rectWidth = node => node.getBoundingClientRect().width;
          const limit = rectWidth(legend);
          const scale = legend.clientWidth ? limit / legend.clientWidth : (legend.currentCSSZoom || 1);
          const gap = (parseFloat(getComputedStyle(legend).columnGap) || 7) * scale;
          const widths = legendKeys.map(rectWidth);
          let totalWidth = 0;
          for (let i = 0; i < widths.length; i++) totalWidth += widths[i] + (i ? gap : 0);
          if ((legendKeys.length === 1 || totalWidth <= limit + 0.5) && !otherModels.length) {
            overflowBtn.hidden = true;
            overflowBtn.removeAttribute("data-has-dot");
            legend.removeAttribute("data-measuring");
            if (legendKeys.length === 1 && totalWidth > limit + 0.5) legend.setAttribute("data-collapsed", "");
            hiddenLegendKeys.length = 0;
            delete result.dataset.cqLegendExpanded;
            restoreFocus();
            return;
          }
          if (expandedLegend) {
            legend.removeAttribute("data-measuring");
            hiddenLegendKeys.length = 0;
            if (otherKey) otherKey.hidden = false;
            overflowBtn.hidden = false;
            overflowBtn.removeAttribute("data-has-dot");
            overflowBtn.dataset.mode = "collapse";
            overflowBtn.textContent = words("收起", "Less");
            overflowBtn.setAttribute("aria-expanded", "true");
            restoreFocus();
            return;
          }
          overflowBtn.hidden = false;
          overflowBtn.dataset.mode = "more";
          overflowBtn.setAttribute("aria-expanded", "false");
          let keep = otherModels.length ? legendKeys.length : Math.max(1, legendKeys.length - 1);
          while (keep > 1) {
            const hiddenCount = (legendKeys.length - keep) + otherModels.length;
            const hasDot = keep === legendKeys.length && otherModels.length > 0;
            overflowBtn.toggleAttribute("data-has-dot", hasDot);
            overflowBtn.textContent = `+${hiddenCount}`;
            const btnWidth = rectWidth(overflowBtn);
            let used = 0;
            for (let i = 0; i < keep; i++) used += widths[i] + gap;
            if (used + btnWidth <= limit + 0.5) break;
            keep--;
          }
          for (let i = 0; i < legendKeys.length; i++) legendKeys[i].hidden = i >= keep;
          hiddenLegendKeys.length = 0;
          for (let i = keep; i < legendKeys.length; i++) hiddenLegendKeys.push(legendKeys[i].dataset.model);
          const hiddenCount = hiddenLegendKeys.length + otherModels.length;
          overflowBtn.toggleAttribute("data-has-dot", hiddenLegendKeys.length === 0 && otherModels.length > 0);
          overflowBtn.textContent = `+${hiddenCount}`;
          legend.removeAttribute("data-measuring");
          legend.setAttribute("data-collapsed", "");
          restoreFocus();
        };
        const fitGroupLayout = () => { fitLegend(); fitGroupBars(); };
        overflowBtn.onpointerenter = overflowBtn.onfocus = () => {
          if (overflowBtn.dataset.mode !== "more") return;
          const models = [...hiddenLegendKeys, ...otherModels];
          if (!models.length) return;
          const segTargets = new Set(hiddenLegendKeys);
          if (otherModels.length) segTargets.add("__other__");
          highlight(segTargets);
          showBreakdownHint(overflowBtn, overflowBtn, groupTipItems(models));
        };
        overflowBtn.onpointerleave = overflowBtn.onblur = () => {
          highlight(null);
          hideRefreshMessage(overflowBtn);
        };
        overflowBtn.onclick = () => {
          highlight(null);
          hideRefreshMessage(overflowBtn);
          animateLocalLayout(panel, () => {
            if (result.dataset.cqLegendExpanded === "true") delete result.dataset.cqLegendExpanded;
            else result.dataset.cqLegendExpanded = "true";
            fitGroupLayout();
          });
        };
        fold.cqFitLegend = fitGroupLayout;
        fold.ontoggle = () => {
          if (fold.open) {
            fitGroupLayout();
          } else {
            delete result.dataset.cqLegendExpanded;
            highlight(null);
            hideRefreshMessage(drawer);
          }
        };
      }
      const sorted = members.map(member => ({member, count:tokens(member.models)}))
        .sort((a, b) => b.count - a.count || Number(b.member.isLocal === true) - Number(a.member.isLocal === true));
      const limit = 4;
      if (sorted.length <= limit) delete result.dataset.cqGroupAll;
      const expanded = result.dataset.cqGroupAll === "true";
      const visibleSet = new Set();
      if (sorted.length > limit) {
        const top = sorted.slice(0, limit);
        const selfItem = sorted.find(item => item.member.isLocal === true);
        if (selfItem && !top.includes(selfItem)) top[limit - 1] = selfItem;
        for (const item of top) visibleSet.add(item);
      }
      const extraEntries = [];
      for (const item of sorted) {
        const {member, count} = item;
        const entry = addText("div", "cq-group-member", "", drawer);
        entry.toggleAttribute("data-self", member.isLocal === true);
        entry.toggleAttribute("data-empty", member.eventCount === 0);
        if (sorted.length > limit && !visibleSet.has(item)) {
          entry.hidden = !expanded;
          extraEntries.push(entry);
        }
        const header = addText("div", "cq-group-heading", "", entry);
        const presence = syncPresence(member.presence);
        const name = addText("span", "", member.nickname, header);
        appendPresenceDot(name, presence);
        if (member.isLocal) addText("span", "cq-mini-tag", words("本机", "You"), name);
        addText("strong", "", member.eventCount === 0 ? words("无记录", "No records") :
          localEstimateText(localQuotaEstimate(member.models)), header);
        const share = total ? count / total * 100 : 0;
        const track = addText("div", "cq-group-track", "", entry);
        const fill = addText("i", "", "", track);
        fill.dataset.member = member.memberId;
        const width = Math.min(share, 100);
        fill.style.width = width + "%";
        if (count > 0) {
          const rows = member.models.filter(row => row.totalTokens > 0)
            .sort((a, b) => modelOrder.indexOf(a.model) - modelOrder.indexOf(b.model));
          const percent = row => localPercent(row.totalTokens / count * 100) + "%";
          const breakdown = rows.map(row => `${shortName(row.model)} ${percent(row)}`).join(" · ");
          const heading = member.nickname + " · " + words(`${rows.length} 模型`, `${rows.length} model${rows.length === 1 ? "" : "s"}`);
          track.tabIndex = 0;
          track.setAttribute("role", "img");
          track.setAttribute("aria-label", heading + " · " + breakdown);
          const featuredRows = otherModels.length ? rows.filter(row => !otherSet.has(row.model)) : rows;
          const tailRows = otherModels.length ? rows.filter(row => otherSet.has(row.model)) : [];
          for (const row of featuredRows) {
            const segment = addText("span", "cq-group-seg", "", fill);
            segment.dataset.model = row.model;
            segment.style.setProperty("--cq-model-color", palette.get(row.model)[0]);
            segment.style.flexGrow = String(row.totalTokens);
          }
          if (tailRows.length) {
            const tailSegment = addText("span", "cq-group-seg", "", fill);
            tailSegment.dataset.model = "__other__";
            tailSegment.style.setProperty("--cq-model-color", otherColor[0]);
            tailSegment.style.flexGrow = String(tailRows.reduce((sum, row) => sum + row.totalTokens, 0));
          }
          const tipItem = (row, includeEstimate) => {
            const estimate = includeEstimate ? localQuotaEstimate([row]) : null;
            return {
              color: tipColor(row.model),
              label: shortName(row.model),
              value: `${percent(row)} · ${compactLocalTokens(row.totalTokens).text}` +
                (estimate?.range ? ` · ${localEstimateText(estimate)}` : ""),
            };
          };
          const memberTipList = list => capTipRows(list, count, row => tipItem(row, list.length === 1));
          track.onpointerover = event => {
            const segModel = event.target.dataset.model;
            if (segModel === "__other__") return showBreakdownHint(track, event.target, memberTipList(tailRows));
            const row = featuredRows.find(row => row.model === segModel);
            if (row) return showBreakdownHint(track, event.target, [tipItem(row, true)]);
            showBreakdownHint(track, track, memberTipList(rows));
          };
          track.onfocus = () => showBreakdownHint(track, track, memberTipList(rows));
          track.onpointerleave = track.onblur = () => hideRefreshMessage(track);
        } else track.setAttribute("aria-hidden", "true");
        const prior = shares.get(member.memberId);
        if (fold.open && prior != null && Math.abs(prior - width) > .1)
          move(fill, {width:[prior + "%", fill.style.width]}, {duration:.24,ease:[.22,1,.36,1]});
        const meta = addText("div", "cq-group-meta", "", entry);
        const volume = addText("span", "", total ? `${localPercent(share)}% · ` : "— · ", meta);
        addText("span", "", compactLocalTokens(count).text, volume).title = `${numberText(count)} token`;
        const ageText = syncAge(member.updatedAt);
        const age = addText("span", "", presence === "active" || presence === "online" ? syncPresenceLabel(presence) : ageText, meta);
        if (presence === "active" || presence === "online") age.dataset.presence = presence;
        if (releaseDate(member.updatedAt)) age.title = presence ? `${syncPresenceLabel(presence)} · ${ageText}` : member.updatedAt;
        age.toggleAttribute("data-cq-warning", member.stale === true && presence !== "active" && presence !== "online");
      }
      if (extraEntries.length) {
        const moreBtn = addText("button", "cq-group-more",
          expanded ? words("收起成员", "Show fewer") : words(`展开其余 ${extraEntries.length} 人`, `Show ${extraEntries.length} more`), drawer);
        moreBtn.type = "button";
        moreBtn.setAttribute("aria-expanded", String(expanded));
        moreBtn.onclick = () => animateLocalLayout(panel, () => {
          const open = result.dataset.cqGroupAll !== "true";
          if (open) result.dataset.cqGroupAll = "true"; else delete result.dataset.cqGroupAll;
          for (const node of extraEntries) node.hidden = !open;
          moreBtn.setAttribute("aria-expanded", String(open));
          moreBtn.textContent = open ? words("收起成员", "Show fewer") : words(`展开其余 ${extraEntries.length} 人`, `Show ${extraEntries.length} more`);
        });
      }
      const notes = [];
      if (accountAvailable) notes.push(words("账号实测", "Account measured") + ` +${localPercent(used)} pp`);
      if (combined.staleMembers > 0) notes.push(words(`${combined.staleMembers} 人滞后`,
        `${combined.staleMembers} stale member${combined.staleMembers === 1 ? "" : "s"}`));
      if (notes.length) addText("p", "cq-group-reconciliation", notes.join(" · "), drawer).title =
        words("成员数据按 5 分钟汇总", "Member usage aggregated in 5-min buckets");
    }
    if (!inset.childElementCount) rows.remove();
    localDetailBodies(result);
    reference.querySelector(".cq-local-weekly-reference").after(methods);
    });
  };
  const installLocalCalendar = panel => {
    let form=panel.querySelector("form");
    const calendar=document.createElement("div");calendar.className="cq-local-calendar";calendar.hidden=true;
    calendar.setAttribute("role","dialog");calendar.setAttribute("aria-labelledby","cq-calendar-title");
    calendar.innerHTML='<div class="cq-calendar-heading"><button type="button" data-month="-1"></button><strong id="cq-calendar-title" aria-live="polite"></strong><button type="button" data-month="1"></button></div><div class="cq-calendar-grid" role="grid" aria-labelledby="cq-calendar-title"></div><div class="cq-calendar-footer"><button type="button" data-today></button><button type="button" data-close></button></div>';
    form.append(calendar);
    let active=null, month=0, focusDay=0;
    const bounds=()=>[localDayIndex(active.min),localDayIndex(localDate(new Date()))];
    const monthStart=index=>{const date=new Date(index*86400000);return Date.UTC(date.getUTCFullYear(),date.getUTCMonth(),1)/86400000;};
    const monthShift=(index,delta)=>{const date=new Date(index*86400000);return Date.UTC(date.getUTCFullYear(),date.getUTCMonth()+delta,1)/86400000;};
    const close = (focus=true) => {
      if(calendar.hidden)return;
      animateLocalLayout(panel,()=>{calendar.hidden=true;});
      for(const button of form.querySelectorAll("[data-date-field]"))button.setAttribute("aria-expanded","false");
      if(focus)active?.focus({preventScroll:true});
    };
    panel.cqCloseCalendar=close;
    const select=index=>{
      active.value=localDayKey(index);active.dispatchEvent(new Event("input",{bubbles:true}));active.dispatchEvent(new Event("change",{bubbles:true}));close();
    };
    const grid=calendar.querySelector('[role="grid"]');
    const draw=(focus=false)=>{
      const [min,max]=bounds(), today=localDate(new Date());
      calendar.querySelector("strong").textContent=new Intl.DateTimeFormat(navigator.language,{year:"numeric",month:"long",timeZone:"UTC"}).format(new Date(month*86400000));
      for(const button of calendar.querySelectorAll("[data-month]"))button.disabled=Number(button.dataset.month)<0 ? month<=monthStart(min) : month>=monthStart(max);
      grid.replaceChildren();
      const weekdays=document.createElement("div");weekdays.setAttribute("role","row");grid.append(weekdays);
      for(let i=0;i<7;i++){
        const label=document.createElement("span");label.setAttribute("role","columnheader");
        label.textContent=new Intl.DateTimeFormat(navigator.language,{weekday:"narrow",timeZone:"UTC"}).format(new Date(Date.UTC(2026,9,26+i)));weekdays.append(label);
      }
      const start=month-(new Date(month*86400000).getUTCDay()+6)%7;
      for(let row=0;row<6;row++){
        const line=document.createElement("div");line.setAttribute("role","row");grid.append(line);
        for(let column=0;column<7;column++){
          const index=start+row*7+column,date=localDayKey(index),button=document.createElement("button");
          button.type="button";button.setAttribute("role","gridcell");button.dataset.date=date;button.textContent=String(Number(date.slice(8)));
          button.setAttribute("aria-label",new Intl.DateTimeFormat(navigator.language,{dateStyle:"full",timeZone:"UTC"}).format(new Date(index*86400000)));
          button.setAttribute("aria-selected",String(date===active.value));button.tabIndex=index===focusDay?0:-1;
          button.disabled=index<min || index>max;button.toggleAttribute("data-other-month",monthStart(index)!==month);
          if(date===today)button.setAttribute("aria-current","date");
          button.onclick=()=>select(index);
          button.onkeydown=event=>{
            let next=index;
            if(event.key==='ArrowLeft')next--;else if(event.key==='ArrowRight')next++;
            else if(event.key==='ArrowUp')next-=7;else if(event.key==='ArrowDown')next+=7;
            else if(event.key==='Home')next-=column;else if(event.key==='End')next+=6-column;
            else if(event.key==='PageUp'||event.key==='PageDown'){
              const nextMonth=monthShift(index,event.key==='PageUp'?-1:1);
              next=nextMonth+Math.min(Number(date.slice(8)),monthShift(nextMonth,1)-nextMonth)-1;
            }else return;
            event.preventDefault();focusDay=Math.max(min,Math.min(max,next));month=monthStart(focusDay);draw(true);
          };
          line.append(button);
        }
      }
      if(focus)grid.querySelector(`button[data-date="${localDayKey(focusDay)}"]`)?.focus({preventScroll:true});
    };
    for(const button of calendar.querySelectorAll("[data-month]")){
      const delta=Number(button.dataset.month);button.setAttribute("aria-label",delta<0?words("上个月","Previous month"):words("下个月","Next month"));
      button.append(toolIcon("back",delta>0?"cq-local-chart-next":""));
      button.onclick=()=>{month=monthShift(month,delta);const [min,max]=bounds();focusDay=Math.max(min,Math.min(max,month));draw();};
    }
    const today=calendar.querySelector("[data-today]"),dismiss=calendar.querySelector("[data-close]");
    today.textContent=words("今天","Today");today.onclick=()=>select(localDayIndex(localDate(new Date())));
    dismiss.textContent=words("关闭","Close");dismiss.onclick=()=>close();
    for(const button of panel.querySelectorAll("[data-date-field]")){
      button.setAttribute("aria-haspopup","dialog");button.setAttribute("aria-expanded","false");
      button.setAttribute("aria-label",["start","intervalStart"].includes(button.dataset.dateField)?words("选择开始日期","Choose start date"):words("选择结束日期","Choose end date"));
      button.append(toolIcon("calendar",""));
      const open=()=>{
        const input=button.closest('form').elements[button.dataset.dateField];
        if(!calendar.hidden && active===input){close();return;}
        form=input.form;active=input;const [min,max]=bounds(), value=localDayIndex(input.value);
        focusDay=Math.max(min,Math.min(max,Number.isFinite(value)?value:max));month=monthStart(focusDay);
        animateLocalLayout(panel,()=>{
          for(const other of form.querySelectorAll("[data-date-field]"))other.setAttribute("aria-expanded","false");
          input.closest(".cq-interval-endpoint").after(calendar);calendar.hidden=false;button.setAttribute("aria-expanded","true");draw(true);
        });
        calendar.scrollIntoView({block:"nearest",behavior:"instant"});
      };
      button.onclick=open;
      button.closest('form').elements[button.dataset.dateField].onkeydown=event=>{if(event.key==='ArrowDown'){event.preventDefault();open();}};
    }
    panel.addEventListener("keydown",event=>{if(event.key==='Escape'&&!calendar.hidden){event.preventDefault();event.stopPropagation();close();}});
    panel.addEventListener("pointerdown",event=>{if(!calendar.hidden&&!calendar.contains(event.target)&&!event.target.closest('[data-date-field]'))close(false);});
    panel.addEventListener("focusout",event=>{if(event.relatedTarget&&!form.contains(event.relatedTarget))close(false);});
  };
  const installIntervalControls = panel => {
    const form=panel.querySelector(".cq-interval-controls"), inputs=[form.elements.intervalStart,form.elements.intervalEnd], times=[form.elements.intervalStartTime,form.elements.intervalEndTime];
    const selectedDates=[];
    const parse=(text, previous)=>{
      const match=/^(\d{4})-(\d\d)-(\d\d)[ T](\d{1,2}):(\d{1,2})(?::(\d{1,2}))?$/.exec(text.trim());
      if(!match)return null;
      const [,year,month,day,hour,minute,second="00"]=match;
      const time=[hour,minute,second].map(value=>value.padStart(2,"0")).join(":");
      const stamp=`${year}-${month}-${day}T${time}`;
      const date=previous && localWallStamp(previous)===stamp ? previous : localWallTime(stamp);
      return date && Number.isFinite(date.getTime()) && localWallStamp(date)===stamp && +year>=2022 ? date : null;
    };
    const now=new Date(Math.floor(Date.now()/1000)*1000);
    const set=(index,date)=>{
      const stamp=localWallStamp(date);
      selectedDates[index]=new Date(Math.floor(date.getTime()/1000)*1000);
      inputs[index].value=stamp.slice(0,10);times[index].value=stamp.slice(11);
    };
    set(0,new Date(now.getTime()-3600000));set(1,now);
    inputs.forEach((input,index)=>{
      input.min="2022-01-01";input.max=localDate(now);input.title=words("统计日期", "Statistics date");
      form.querySelector(`label[for="${input.id}"]`).textContent=index ? words("结束", "End") : words("开始", "Start");
      times[index].setAttribute("aria-label",index ? words("结束时间", "End time") : words("开始时间", "Start time"));
    });
    form.querySelector('[type="submit"]').textContent=words("应用", "Apply");
    form.setAttribute("aria-label",words("统计时间区间", "Statistics time range"));
    const presetDates = value => {
      const end=new Date(Math.floor(Date.now()/1000)*1000);
      if (value !== "yesterday") return [new Date(end.getTime()-Number(value)*60000),end];
      const today=localDayIndex(localDate(end));
      return [localDayStart(today-1),new Date(localDayStart(today).getTime()-1000)];
    };
    const presets = [
      [words("快捷时长","Quick durations"), [["30",words("30分","30 min")],["60",words("1小时","1 hr")],
        ["180",words("3小时","3 hr")],["300",words("5小时","5 hr")]]],
      [words("常用日期区间","Date range presets"), [["yesterday",words("昨日","Yesterday")],["1440",words("近24h","24h"),words("近 24 小时","Last 24 hours")],
        ["10080",words("近7天","7d"),words("近 7 天","Last 7 days")],["43200",words("近30天","30d"),words("近 30 天","Last 30 days")]]],
    ];
    const groups=[...form.querySelectorAll(".cq-interval-presets")].map((group,row)=>{
      const [label,choices]=presets[row];
      group.setAttribute("aria-label",label);
      const marker=document.createElement("span");
      marker.className="cq-interval-preset-marker";
      marker.hidden=true;
      marker.setAttribute("aria-hidden","true");
      group.append(marker);
      const buttons=choices.map(([value,label,name],index)=>{
        const button=document.createElement("button");
        button.type="button";button.value=value;button.textContent=label;
        if (name) button.setAttribute("aria-label",name);
        if (value==="yesterday") button.dataset.intervalPreset=value;
        else button.dataset.intervalMinutes=value;
        button.setAttribute("aria-pressed","false");
        button.onclick=()=>{
          panel.cqCloseCalendar?.(false);
          presetDates(value).forEach((date,index)=>set(index,date));
          form.setAttribute("data-cq-dirty","");
          sync();
        };
        button.onkeydown=event=>{
          const next={ArrowLeft:Math.max(0,index-1),ArrowRight:Math.min(choices.length-1,index+1),Home:0,End:choices.length-1}[event.key];
          if (next === undefined) return;
          event.preventDefault();
          buttons[next].focus({preventScroll:true});
          buttons[next].click();
        };
        group.append(button);
        return button;
      });
      return {marker,buttons};
    });
    const read=(report=false)=>{
      const dates=inputs.map((input,index)=>parse(`${input.value.trim()} ${times[index].value.trim()}`,selectedDates[index]));
      inputs.forEach((input,index)=>{
        input.setCustomValidity(parse(`${input.value.trim()} 00:00:00`) ? "" : words("请输入有效日期", "Enter a valid date"));
        times[index].setCustomValidity(dates[index] && dates[index].getTime()<=Date.now() ? "" :
          words("请输入所选时区内有效的时间，不得晚于现在", "Enter a valid time in the selected time zone, no later than now"));
      });
      if(dates.every(Boolean) && dates[0]>=dates[1])times[1].setCustomValidity(words("结束时间必须晚于开始时间", "End must be later than start"));
      if(![...inputs,...times].every(input=>input.validity.valid)){if(report)form.reportValidity();return null;}
      return dates;
    };
    const sync=(dates=read())=>{
      const seconds=dates ? (dates[1]-dates[0])/1000 : 0;
      form.querySelector("output").textContent=dates
        ? new Intl.NumberFormat(navigator.language,{maximumFractionDigits:2}).format(seconds>=3600 ? seconds/3600 : seconds/60) +
          (seconds>=3600 ? words(" 小时"," h") : words(" 分钟"," min"))
        : "";
      const selected = !dates ? "" : Date.now()-dates[1].getTime()<2000 ? String(seconds/60) :
        presetDates("yesterday").every((date,index)=>date.getTime()===dates[index].getTime()) ? "yesterday" : "";
      for (const {marker,buttons} of groups) {
        const next=buttons.findIndex(button=>button.value===selected);
        if ((next<0 && marker.hidden) || buttons[next]?.getAttribute("aria-pressed")==="true") continue;
        const animate=!marker.hidden && !form.hidden;
        buttons.forEach((button,index)=>button.setAttribute("aria-pressed",String(index===next)));
        marker.hidden=next<0;
        if (marker.hidden) stopMotion(marker);
        else slideSelection(marker,next,animate);
      }
    };
    const setNow = document.createElement("button");
    setNow.type = "button";
    setNow.textContent = words("现在", "Now");
    setNow.setAttribute("aria-label",words("结束时间设为现在", "Set end time to now"));
    setNow.onclick = () => {
      set(1,new Date(Math.floor(Date.now()/1000)*1000));
      form.setAttribute("data-cq-dirty","");
      sync();
    };
    form.querySelector('[type=submit]').before(setNow);
    for(const input of [...inputs,...times]){
      input.oninput=()=>{
        form.setAttribute("data-cq-dirty","");
        selectedDates[Math.max(inputs.indexOf(input),times.indexOf(input))]=null;
        [...inputs,...times].forEach(field=>field.setCustomValidity(""));
      };
      input.onchange=()=>{
        const dates=read();
        if(dates)dates.forEach((date,index)=>set(index,date));
        sync(dates);
      };
    }
    panel.cqSetInterval=range=>{
      form.removeAttribute("data-cq-dirty");
      for (const input of inputs) input.max=localDate(new Date());
      set(0,new Date(range.intervalStart));set(1,new Date(range.intervalEnd));sync();
    };
    panel.cqGetInterval=report=>{const dates=read(report);return dates ? {intervalStart:dates[0].toISOString(),intervalEnd:dates[1].toISOString()} : null;};
    form.onsubmit=event=>{
      event.preventDefault();const dates=read(true);if(!dates)return;sync(dates);
      const range=globalThis.__codexQuotaLocalUsageRange;
      if(form.querySelector('[type="submit"]').getAttribute('aria-busy')==='true' && dates[0].toISOString()===range?.intervalStart && dates[1].toISOString()===range?.intervalEnd)return;
      panel.cqAppliedInterval={intervalStart:dates[0].toISOString(),intervalEnd:dates[1].toISOString()};
      panel.cqPeriod="custom";
      requestLocalUsage(panel,()=>panel.cqSetIntervalEditor(false));
    };
    sync();
  };
  const openLocalUsage = opener => {
    const popup = document.getElementById("codex-quota-popover");
    if (!popup) return;
    let panel = document.getElementById("cq-local-usage");
    if (panel) return panel;
    panel = document.createElement("section");
    panel.id = "cq-local-usage";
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
      <span class="cq-local-result-stamp" hidden></span>
      <section class="cq-reference-pane" hidden><div class="cq-reference-links"></div><div class="cq-reference-status-row"><p class="cq-local-reference-status" role="status"></p><button type="button" class="cq-reference-retry" hidden></button></div><details class="cq-local-reference"><summary></summary><p></p></details></section>`;
    const body=document.createElement("div");body.className="cq-local-body";
    body.append(panel.querySelector("form"),panel.querySelector(".cq-local-result"),panel.querySelector(".cq-local-status"));
    panel.querySelector(".cq-local-periods").after(body);
    panel.querySelector("h2").textContent = localOnly ? words("仅本机统计", "Local data only") : words("本机用量", "Local usage");
    const tag = document.createElement("span");tag.className = "cq-local-estimate-tag";tag.textContent = "";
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
      "按每周参考值估算。Token 和 API 等值共同决定估算范围。",
      "Estimates use weekly references. The range combines token and API-equivalent estimates.");
    const retryRef=panel.querySelector(".cq-reference-retry");
    retryRef.textContent=words("重试","Retry");
    retryRef.onclick=()=>{
      retryRef.disabled=true;
      retryRef.textContent=words("刷新中…","Refreshing…");
      if(!localOnly && !globalThis.__codexQuotaOfficialPayload?.planName) requestOfficialData();
      requestLocalUsage(panel,()=>{},false,true);
    };
    const reference=panel.querySelector(".cq-local-reference"), explanation=reference.querySelector("p");
    const referenceText=(tag,className,text,parent=reference)=>{const node=document.createElement(tag);node.className=className;node.textContent=text;parent.append(node);return node;};
    const weeklyReference=referenceText("section","cq-local-reference-section cq-local-weekly-reference","");
    const weeklyHeading=referenceText("div","cq-local-reference-heading","",weeklyReference);
    referenceText("strong","",words("周额度参考", "Weekly reference"),weeklyHeading);
    referenceText("span","","token",weeklyHeading);
    const baselineTable=referenceText("dl","cq-local-baselines","",weeklyReference);
    const links=panel.querySelector(".cq-reference-links");
    const referenceLabel=document.createElement("h3");
    referenceLabel.textContent=words("参考基准","Reference baselines");
    links.before(referenceLabel);
    const planRow=document.createElement("label");
    planRow.className="cq-setting-row";
    planRow.textContent=words("Pro 参考档位","Pro reference tier");
    panel.cqReferenceRow=planRow;
    planRow.hidden=globalThis.__codexQuotaOfficialPayload?.planName?.toLowerCase()!=="pro";
    const planChoice=referenceText("select","cq-local-reference-plan","",planRow);
    planChoice.setAttribute("aria-label",words("Pro 参考套餐", "Pro reference tier"));
    for(const [value,label] of [["",words("选择 Pro 套餐", "Choose Pro tier")],["pro100","Pro $100"],["pro200","Pro $200"],["pro500","Pro $500"]]) {
      const option=document.createElement("option");option.value=value;option.textContent=label;
      if(!value){option.disabled=true;option.hidden=true;}
      planChoice.append(option);
    }
    planChoice.value=localReferencePlan;
    planChoice.onchange=()=>{
      localReferencePlan=planChoice.value;
      resetTurnUsage();
      globalThis.__codexQuotaReferencePlan=localReferencePlan;
      requestLocalUsage(panel,()=>{},true);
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
    for(const text of [
      words("API 等值按公开价格估算。", "API equivalents use public prices."),
      localOnly
        ? words("本机日志可能含旧账号或导入记录。", "Local logs may include old accounts or imported records.")
        : words("本机统计仅纳入归属可确认的当前账号记录。", "Local totals include only records attributed to the signed-in account.")
    ]) referenceText("p","",text,caveats);
    const form=panel.querySelector(".cq-interval-controls");
    const periods=[...panel.querySelectorAll("[data-period]")];
    const custom=panel.querySelector('[data-period="custom"]');
    panel.cqSetIntervalEditor=open=>{
      const restoreFocus=!open && form.contains(document.activeElement);
      form.hidden=!open;
      panel.querySelector(".cq-local-result").hidden=open;
      panel.querySelector(".cq-local-status").hidden=open;
      panel.querySelector(".cq-local-estimate-tag").hidden=open;
      custom.setAttribute("aria-expanded",String(open));
      panel.querySelector(".cq-range-dates")?.setAttribute("aria-expanded",String(open));
      for (const button of periods) button.setAttribute("aria-pressed",String(button.dataset.period===(open ? "custom" : panel.cqPeriod)));
      syncLocalPeriod(panel);
      syncLocalRefresh(panel);
      if(restoreFocus)custom.focus({preventScroll:true});
    };
    const choose = (period, range = panel.cqAppliedInterval) => {
      panel.cqCloseCalendar?.(false);
      if(period==="custom") {
        const open=form.hidden;
        animateLocalLayout(panel,()=>{
          panel.cqSetIntervalEditor(open);
          if(open)panel.cqSetInterval(range);
        });
        if(open)form.elements.intervalStart.focus({preventScroll:true});
        return;
      }
      panel.cqPeriod=period;
      requestLocalUsage(panel,()=>panel.cqSetIntervalEditor(false));
    };
    panel.cqEditInterval=range=>choose("custom",range);
    for(const button of periods) {
      button.textContent={hour:words("10分","10 min"),today:words("今日","Today"),week:words("本周","Week"),custom:words("自选","Custom")}[button.dataset.period];
      if(button.dataset.period==="week")button.title=words("从本地周一开始","Starts Monday in local time");
      button.onclick=()=>choose(button.dataset.period);
    }
    installLocalDetails(panel);
    popup.append(panel);
    applyHostTheme(panel, getHostTheme());
    syncReleaseUI();
    installIntervalControls(panel);
    installLocalCalendar(panel);
    choose("today");
    return panel;
  };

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

  const styleCss = __codexQuotaTailwindCss + `
      #codex-quota-trigger, #codex-quota-popover, #cq-local-usage {
        color: var(--cq-ink);
        font: 13px/1.4 var(--cq-ui-font);
        font-variant-numeric: tabular-nums;
        box-sizing: border-box;
      }
      #codex-quota-footer { flex: none; box-sizing: border-box; padding: 0 8px; }
      #codex-quota-trigger { --cq-entry-border-width: 1px; display: flex; align-items: center; gap: 6px; width: 100%; height: 30px; margin: 0; padding: 0 8px; border: var(--cq-entry-border-width) solid var(--cq-border); border-radius: var(--radius-sm, 6px); background: var(--cq-solid); box-shadow: 0 1px 3px #00000006; text-align: left; cursor: pointer; transition: background 110ms, border-color 110ms; }
      #codex-quota-trigger:is(:hover,[aria-expanded="true"]) { background: color-mix(in srgb, var(--cq-solid) 94%, var(--cq-ink)); border-color: var(--color-border-strong, var(--cq-border)); }
      #codex-quota-trigger .cq-trigger-icon { display: none; }
      :is(#codex-quota-trigger,#codex-quota-popover) .cq-plan-badge { display: inline-block; flex: none; box-sizing: border-box; height: 16px; padding: 3px 7px; border: 0; border-radius: 99px; color: color-mix(in srgb, var(--cq-ink) 72%, transparent); background: color-mix(in srgb, var(--cq-ink) 7%, transparent); font-size: 9.5px; line-height: 10px; font-weight: 600; letter-spacing: .02em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
      :is(#codex-quota-trigger,#codex-quota-popover) .cq-plan-badge[hidden] { display: none; }
      :is(#codex-quota-trigger,#codex-quota-popover) .cq-plan-badge:where([data-cq-tier="pro"]) { color: var(--cq-fill); background: color-mix(in srgb, var(--cq-fill) 10%, transparent); }
      #codex-quota-trigger .cq-trigger-copy { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
      #codex-quota-trigger .cq-trigger-graphics { display: none; }
      #codex-quota-trigger[data-cq-graphical] { height: 32px; }
      #codex-quota-trigger[data-cq-graphical] .cq-trigger-copy { display: none; }
      #codex-quota-trigger[data-cq-graphical] .cq-trigger-graphics { display: flex; align-items: center; gap: 4px; width: 100%; min-width: 0; white-space: nowrap; }
      #codex-quota-trigger .cq-trigger-graphics > * { flex: none; }
      #codex-quota-trigger[data-cq-graphical="plus"] .cq-trigger-graphics { gap: 2px; }
      #codex-quota-trigger .cq-trigger-window-label { font-size: 12px; }
      #codex-quota-trigger .cq-trigger-separator { color: var(--cq-muted); }
      #codex-quota-trigger .cq-trigger-weekly-bar { width: 42px; height: 2px; border-radius: 2px; background: var(--cq-track); }
      #codex-quota-trigger[data-cq-graphical="plus"] .cq-trigger-weekly-bar { width: 24px; }
      #codex-quota-trigger .cq-trigger-time { display: inline-flex; }
      #codex-quota-trigger .cq-trigger-chevron { width: 12px; height: 12px; flex: none; margin-left: auto; color: var(--cq-muted); }
      #codex-quota-trigger .cq-trigger-graphics [data-cq-window] { display: inline-flex; align-items: baseline; }
      :is(#codex-quota-trigger,#codex-quota-popover) :is(.cq-trigger-digits,.cq-trigger-percent,.cq-value-digits,.cq-value-percent,.cq-label-name,.cq-trigger-window-label) { display: inline-block; line-height: 1; }
      #codex-quota-trigger .cq-trigger-plan, #codex-quota-trigger .cq-trigger-copy, #codex-quota-trigger .cq-trigger-graphics { opacity: 1; }
      #codex-quota-trigger[data-cq-replaced] > * { opacity: 0; }
      #codex-quota-trigger[data-cq-replaced] { background: transparent !important; border-color: transparent !important; box-shadow: none !important; backdrop-filter: none !important; pointer-events: none; outline: none; }
      #codex-quota-trigger[data-cq-replaced][aria-expanded="false"] { pointer-events: auto; }
      #codex-quota-trigger .cq-trigger-chevron { transition: transform 180ms cubic-bezier(.2,.8,.2,1); }
      #codex-quota-trigger[aria-expanded="true"] .cq-trigger-chevron { transform: rotate(180deg); transition-duration: 240ms; }
      #codex-quota-trigger .cq-warning, #codex-quota-popover [data-cq-low] .cq-value-group { color: var(--cq-warning); }
      #codex-quota-trigger .cq-trigger-weekly-bar.cq-warning { --cq-fill: var(--cq-warning); }
      #codex-quota-trigger[data-cq-collapsed] { width: 36px; height: 36px; flex: none; justify-content: center; padding: 8px; align-self: center; border: 0; border-radius: var(--cq-rail-radius, 12px); background: transparent; box-shadow: none; backdrop-filter: none; color: var(--color-text-tertiary, var(--cq-muted)); }
      #codex-quota-trigger[data-cq-collapsed][data-cq-placement="footer"] { border-radius: var(--radius-full, 9999px); color: var(--cq-footer-ink, var(--color-text-secondary-ghost, var(--color-text-tertiary, var(--cq-muted)))); }
      #codex-quota-trigger[data-cq-collapsed]:is(:hover,[aria-expanded="true"]) { background: var(--cq-hover); color: var(--cq-ink); }
      #codex-quota-trigger[data-cq-collapsed][data-cq-placement="footer"]:is(:hover,[aria-expanded="true"]) { background: var(--cq-footer-hover, var(--color-background-secondary-ghost-hover, var(--cq-hover))); color: var(--cq-footer-hover-ink, var(--color-text-secondary-ghost-hover, var(--cq-ink))); }
      #codex-quota-trigger[data-cq-collapsed] .cq-trigger-icon { display: block; width: 20px; height: 20px; }
      #codex-quota-trigger {
        --cq-spark-past: color-mix(in srgb, var(--cq-ink) 24%, transparent);
        --cq-spark-base: color-mix(in srgb, var(--cq-ink) 20%, transparent);
        --cq-spark-today: var(--cq-ink);
      }
      #codex-quota-trigger[data-cq-alert-visible] { --cq-spark-today: currentColor; }
      #codex-quota-trigger .cq-spark-base { stroke: var(--cq-spark-base); }
      #codex-quota-trigger .cq-spark-bar {
        fill: var(--cq-spark-past);
        stroke: none;
        transition: y .34s cubic-bezier(.22,1,.36,1), height .34s cubic-bezier(.22,1,.36,1), fill .22s ease, opacity .22s ease;
      }
      #codex-quota-trigger .cq-spark-bar:last-child { fill: var(--cq-spark-today); }
      #codex-quota-trigger[data-cq-instant] .cq-spark-bar { transition: none; }
      @media (prefers-reduced-motion: reduce) { #codex-quota-trigger .cq-spark-bar { transition: none; } }
      @media (forced-colors: active) {
        #codex-quota-trigger { --cq-spark-past: GrayText; --cq-spark-base: GrayText; }
        #codex-quota-trigger .cq-spark-base, #codex-quota-trigger .cq-spark-bar { forced-color-adjust: none; }
        #codex-quota-trigger .cq-spark-bar:last-child { fill: CanvasText; }
        #codex-quota-trigger:is(:hover,[aria-expanded="true"]) .cq-spark-bar:last-child { fill: Highlight; }
      }
      #codex-quota-trigger .cq-gauge-needle { transform-origin: 10px 11px; transition: transform 240ms cubic-bezier(.2,.8,.2,1); }
      #codex-quota-trigger .cq-gauge-needle[hidden] { display: none; }
      #codex-quota-trigger[data-cq-instant] .cq-gauge-needle { transition: none; }
      #codex-quota-trigger[data-cq-collapsed] :is(.cq-trigger-plan,.cq-trigger-copy,.cq-trigger-graphics,.cq-trigger-chevron) { display: none; }
      #codex-quota-trigger[data-cq-low]::after { content: ""; position: absolute; right: 3px; top: 3px; width: 4px; height: 4px; border-radius: 50%; background: currentColor; }
      #codex-quota-trigger[data-cq-collapsed][data-cq-low]::after { right: auto; top: auto; margin: 23px 0 0 22px; }
      #codex-quota-popover { position: fixed; inset: auto; margin: 0; padding: 8px 0 8px 8px; max-width: none; max-height: calc(100dvh - 24px); overflow: auto; overscroll-behavior: contain; scrollbar-width: none; border: 0; border-radius: var(--radius-2xl, 20px); background: color-mix(in srgb,var(--cq-solid) 90%,transparent); backdrop-filter: blur(8px); box-shadow: var(--shadow-dropdown-overlay, 0 8px 16px -4px #0000001f); opacity: 0; transition: display 700ms allow-discrete, overlay 700ms allow-discrete; }
      #codex-quota-popover:not([data-cq-inplace]) { transition-duration: 180ms; }
      #codex-quota-popover[data-cq-rail-motion] { transition-duration: 700ms; }
      #codex-quota-popover[data-cq-rail-motion] > * { opacity: 1; }
      #codex-quota-popover:popover-open { opacity: 1; }
      #codex-quota-popover[data-cq-opening] { opacity: 0; }
      #codex-quota-popover:not(:popover-open) { pointer-events: none; }
      #codex-quota-popover > * { opacity: 0; }
      #codex-quota-popover:popover-open > * { opacity: 1; }
      #codex-quota-popover::backdrop { background: transparent; pointer-events: none; }
      @media (prefers-reduced-transparency: reduce), (forced-colors: active) { #codex-quota-popover { background: var(--cq-solid); backdrop-filter: none; outline: 1px solid var(--cq-border); } }
      #codex-quota-popover [hidden], #codex-quota-footer[hidden], #codex-quota-trigger[hidden] { display: none !important; }
      #codex-quota-popover :is(button,input,select,a) { font: inherit; color: inherit; box-sizing: border-box; }
      #codex-quota-popover button { border: 0; background: transparent; cursor: pointer; }
      #codex-quota-popover button:disabled { opacity: .6; cursor: default; }
      #codex-quota-popover button:hover { background: var(--cq-hover); }
      #codex-quota-trigger:focus-visible, #codex-quota-popover :is(button,input,select,a):focus-visible { outline: 2px solid var(--cq-ink); outline-offset: 2px; }
      #codex-quota-popover .cq-settings-button { position: relative; }
      #codex-quota-popover .cq-settings-button[data-cq-update]::after { content: ""; position: absolute; right: 1px; top: 1px; width: 4px; height: 4px; border-radius: 50%; background: var(--cq-fill); outline: 1px solid var(--cq-solid); pointer-events: none; }
      #codex-quota-popover .cq-collapse-button { position: absolute; z-index: 3; display: grid; place-items: center; width: 24px; height: 24px; padding: 6px; border-radius: 5px; color: var(--cq-muted); }
      #codex-quota-popover .cq-collapse-icon { width: 12px; height: 12px; transform: rotate(180deg); }
      #codex-quota-popover[data-cq-inplace] :is(#cq-settings,#cq-local-usage) { padding-bottom: 24px; }
      #codex-quota-popover[data-cq-pane] { overflow: clip; opacity: 1; transition-duration: 700ms; }
      #codex-quota-popover[data-cq-pane] > .cq-collapse-button { opacity: 1; }
      #codex-quota-popover[data-cq-morph] { background: transparent; border-color: transparent; box-shadow: none; backdrop-filter: none; overflow: visible; opacity: 1; pointer-events: auto; }
      #codex-quota-popover[data-cq-morph] > * { opacity: 1; }
      #codex-quota-popover .cq-shared-layer { position: absolute; inset: 0; z-index: 2; pointer-events: none; }
      #codex-quota-popover[data-cq-morph] > :is(#cq-settings,#cq-local-usage) { position: relative; z-index: 1; }
      #codex-quota-popover .cq-shared-surface { position: absolute; z-index: 0; transform-origin: 0 0; pointer-events: none; }
      #codex-quota-popover .cq-shared-actor { position: absolute; left: 0; top: 0; transform-origin: 0 0; pointer-events: none; will-change: transform; }
      :is(#codex-quota-trigger,#codex-quota-popover) [data-cq-shared-hidden] { visibility: hidden !important; }
      #cq-local-usage { position: relative; width: 100%; margin: 0; padding: 0; border: 0; background: transparent; color: var(--cq-ink); box-shadow: none; user-select: text; font-variant-numeric: tabular-nums; }
      #cq-local-usage * { box-sizing: border-box; }
      #cq-local-usage [hidden] { display: none !important; }
      #cq-local-usage header { display: flex; align-items: center; justify-content: space-between; gap: 8px; min-height: 24px; margin-bottom: 16px; padding: 0 var(--cq-control-right, 6px) 0 8px; }
      #cq-local-usage h2 { margin: 0; font-size: 14px; line-height: 20px; font-weight: 600; letter-spacing: -.01em; }
      :is(#cq-local-usage,#cq-settings) .cq-local-estimate-tag { margin-right: auto; color: var(--cq-ink); font-size: 11px; line-height: 16px; font-weight: 500; }
      #cq-local-usage button { display: inline-flex; align-items: center; justify-content: center; border: 0; border-radius: 6px; padding: 4px 8px; min-height: 24px; font: inherit; font-size: 12px; color: var(--cq-ink); background: transparent; cursor: pointer; }
      #cq-local-usage button:hover { background: var(--cq-hover); }
      #cq-local-usage button:active { background: color-mix(in srgb,var(--cq-ink) 12%,transparent); }
      #cq-local-usage :is(button,input,summary):focus-visible { outline: 2px solid var(--cq-ink); outline-offset: 2px; }
      #cq-local-usage header :is(.cq-local-refresh,.cq-settings-button) { width:24px; height:24px; padding:4px; flex:none; color:var(--cq-muted); }
      #cq-local-usage .cq-local-close { flex: none; width: 24px; height: 24px; padding: 4px; color: var(--cq-muted); }
      #cq-local-usage .cq-local-periods { display: flex; gap: 0; padding: 3px; margin: 0 16px 0 8px; border-radius: 7px; background: color-mix(in srgb,var(--cq-ink) 4%,transparent); }
      #cq-local-usage .cq-local-periods button { flex: 1; white-space: nowrap; }
      #cq-local-usage .cq-local-periods button[aria-pressed=true] { background: var(--cq-solid); box-shadow: 0 1px 3px #0001; font-weight: 600; }
      #cq-local-usage .cq-local-dates { position: relative; display: grid; grid-template-columns: 1fr; gap: 8px; margin: 16px 16px 0 8px; }
      #cq-local-usage .cq-local-dates label { display: grid; grid-template-columns: 16px 1fr; align-items: center; gap: 8px; min-width: 0; font-size: 11px; color: var(--cq-muted); }
      #cq-local-usage .cq-local-dates label > span:first-child { display: block; }
      #cq-local-usage .cq-local-date-field { position: relative; display: block; min-width: 0; }
      #cq-local-usage input { display: block; min-width: 0; width: 100%; height: 28px; border: 1px solid var(--cq-border); border-radius: 6px; padding: 4px 8px; color: var(--cq-ink); background: var(--cq-solid); font: inherit; font-size: 11px; }
      #cq-local-usage .cq-local-date-field input { padding-right: 32px; font-variant-numeric: tabular-nums; }
      #cq-local-usage .cq-local-date-field button { position: absolute; right: 2px; top: 2px; width: 24px; height: 24px; padding: 4px; color: var(--cq-muted); }
      #cq-local-usage .cq-local-dates > button { background: var(--cq-hover); }
      #cq-local-usage .cq-local-calendar { position: absolute; z-index: 5; left: 0; right: 0; padding: 8px; background: var(--cq-solid); border: 1px solid var(--cq-border); border-radius: var(--radius-sm,6px); box-shadow: 0 4px 12px #302c2214; color: var(--cq-ink); }
      #cq-local-usage .cq-calendar-heading { display: flex; align-items: center; justify-content: space-between; gap: 4px; margin-bottom: 8px; }
      #cq-local-usage .cq-calendar-heading strong { font-size: 12px; line-height: 24px; font-weight: 600; }
      #cq-local-usage .cq-calendar-heading button { width: 24px; height: 24px; padding: 4px; }
      #cq-local-usage .cq-calendar-grid > div { display: grid; grid-template-columns: repeat(7,minmax(0,1fr)); gap: 2px; margin-bottom: 2px; }
      #cq-local-usage .cq-calendar-grid [role=columnheader] { text-align: center; color: var(--cq-muted); font-size: 11px; line-height: 20px; }
      #cq-local-usage .cq-calendar-grid button { min-width: 0; width: 100%; height: 24px; padding: 0; font-size: 11px; font-variant-numeric: tabular-nums; border-radius: 4px; }
      #cq-local-usage .cq-calendar-grid button[data-other-month] { color: var(--cq-muted); }
      #cq-local-usage .cq-calendar-grid button[aria-current=date] { text-decoration: underline; text-underline-offset: 3px; }
      #cq-local-usage .cq-calendar-grid button[aria-selected=true] { background: var(--p-accent-solid); color: var(--p-accent-solid-ink); font-weight: 600; }
      #cq-local-usage .cq-local-calendar button:disabled { opacity: .28; cursor: default; }
      #cq-local-usage .cq-calendar-footer { display: flex; justify-content: space-between; gap: 8px; margin-top: 8px; padding-top: 4px; border-top: 1px solid var(--cq-border); }
      #cq-local-usage .cq-calendar-footer button { color: var(--cq-muted); padding: 2px 4px; }
      @media (forced-colors: active) { #cq-local-usage .cq-local-calendar { background: Canvas; color: CanvasText; border-color: CanvasText; } #cq-local-usage .cq-calendar-grid button[aria-selected=true] { forced-color-adjust: none; background: Highlight; color: HighlightText; } }
      #cq-local-usage .cq-local-recent { padding-top: 16px; }
      #cq-local-usage .cq-local-recent-row { display: grid; grid-template-columns: minmax(0,1fr) minmax(0,1fr); column-gap: 16px; align-items: baseline; padding: 8px 0; font-variant-numeric: tabular-nums; }
      #cq-local-usage .cq-local-recent-row > div { min-width: 0; }
      #cq-local-usage .cq-local-recent-row > :last-child { text-align: right; }
      #cq-local-usage .cq-local-interval-range { font-size: 11px; color: var(--cq-muted); line-height: 16px; margin: 0 0 8px; font-variant-numeric: tabular-nums; }
      #cq-local-usage .cq-interval-coverage { display: grid; gap: 4px; margin: 12px 0 0; color: var(--cq-muted); font-size: 10px; line-height: 16px; }
      #cq-local-usage .cq-local-recent-row strong { display: block; font-size: 16px; font-weight: 600; line-height: 24px; }
      #cq-local-usage .cq-local-recent-row strong { overflow-wrap: anywhere; }
      #cq-local-usage .cq-local-recent-row small { display: block; margin-top: 4px; font-size: 10px; line-height: 16px; color: var(--cq-muted); overflow-wrap: anywhere; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference-plan { display: block; width: 100%; margin: 8px 0; min-height: 28px; border: 1px solid var(--cq-border); border-radius: 6px; padding: 4px 8px; background: var(--cq-solid); color: var(--cq-ink); font: inherit; font-size: 12px; }
      #cq-local-usage select:focus-visible { outline: 2px solid var(--cq-ink); outline-offset: 2px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference-status:empty { display: none; }
      #cq-local-usage .cq-local-result { container-type:inline-size; position:relative; overflow:visible; padding:0 16px 0 8px; }
      #cq-local-usage .cq-local-placeholder { padding-top: 24px; color: var(--cq-muted); font-size: 11px; line-height: 20px; }
      #cq-local-usage .cq-local-placeholder p { margin: 16px 0 8px; }
      #cq-local-usage .cq-local-placeholder button { background: var(--cq-hover); }
      #cq-local-usage .cq-local-range-label { margin: 16px 0; color: var(--cq-muted); font-size: 12px; line-height: 16px; }
      #cq-local-usage .cq-local-highlights { display: grid; grid-template-columns: minmax(0,1fr) minmax(0,1fr); gap: 16px; margin: 0 0 20px; }
      #cq-local-usage .cq-local-metric-label { display: block; color: var(--cq-muted); font-size: 12px; line-height: 16px; margin-bottom: 6px; }
      #cq-local-usage .cq-local-highlights strong { display: flex; flex-wrap: wrap; align-items: baseline; column-gap: 1px; font-weight: 650; line-height: 30px; letter-spacing: -.025em; }
      #cq-local-usage .cq-local-value-unit { font-size: 11px; font-weight: 500; letter-spacing: 0; }
      #cq-settings .cq-local-method-note { margin:4px 0 8px; color:var(--cq-muted); }
      :is(#cq-local-usage,#cq-settings) .cq-local-method-values { margin: 0 0 8px; font-variant-numeric:tabular-nums; }
      :is(#cq-local-usage,#cq-settings) .cq-local-method-values > div { display: grid; grid-template-columns: auto minmax(0,1fr); gap: 8px; align-items: baseline; padding: 4px 0; }
      :is(#cq-local-usage,#cq-settings) .cq-local-method-values dt { color: var(--cq-muted); font-size: 11px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-method-values dd { margin: 0; text-align: right; font-size: 12px; font-weight: 600; overflow-wrap: anywhere; }
      #cq-local-usage strong[data-unavailable] { font-size: 13px; font-weight: 500; letter-spacing: 0; }
      #cq-local-usage .cq-local-usage-group { padding: 12px; margin-bottom: 16px; border-radius: var(--radius-sm,6px); background: color-mix(in srgb,var(--cq-ink) 3%,transparent); }
      #cq-local-usage .cq-local-usage-details { border-top: 1px solid var(--cq-border); }
      #cq-local-usage .cq-local-daily.cq-local-composition { background:transparent; padding:8px 0; }
      #cq-local-usage .cq-local-composition-track { display:flex; gap:2px; height:6px; margin:16px 0; overflow:hidden; border-radius:3px; background:var(--cq-track); }
      #cq-local-usage .cq-local-composition-track i { min-width:2px; border-radius:1px; }
      #cq-local-usage [data-kind="input"] { --cq-kind-color:var(--cq-chart-input); }
      #cq-local-usage [data-kind="cache"] { --cq-kind-color:var(--cq-chart-cache); }
      #cq-local-usage [data-kind="output"] { --cq-kind-color:var(--cq-chart-output); }
      #cq-local-usage [data-composition-kind="input"] { --cq-kind-color:var(--cq-chart-input); }
      #cq-local-usage [data-composition-kind="cache"] { --cq-kind-color:var(--cq-chart-cache); }
      #cq-local-usage [data-composition-kind="output"] { --cq-kind-color:var(--cq-chart-output); }
      #cq-local-usage .cq-local-composition-track i { background:var(--cq-kind-color); }
      #cq-local-usage .cq-local-composition-values { margin:0; }
      #cq-local-usage .cq-local-composition-values > div { display:flex; align-items:baseline; justify-content:space-between; gap:8px; padding:8px 0; }
      #cq-local-usage .cq-local-composition-values dt { display:flex; align-items:center; gap:6px; font-size:12px; color:var(--cq-muted); }
      #cq-local-usage .cq-local-composition-values dt::before { content:""; width:6px; height:6px; flex:none; background:var(--cq-kind-color); border-radius:50%; }
      #cq-local-usage .cq-local-composition-values dd { margin:0; font-size:14px; font-weight:600; }
      #cq-local-usage .cq-local-metrics { display: grid; grid-template-columns: minmax(0,1fr) minmax(0,1fr); gap: 16px 12px; margin: 0; }
      #cq-local-usage .cq-local-metrics > div { display: flex; flex-direction: column-reverse; gap: 3px; }
      #cq-local-usage .cq-local-metrics dt { color: var(--cq-muted); font-size: 11px; line-height: 16px; }
      #cq-local-usage .cq-local-metrics dd { margin: 0; font-size: clamp(13px,8.8cqi,16px); line-height: 22px; font-weight: 600; letter-spacing: -.015em; overflow-wrap: anywhere; }
      #cq-local-usage .cq-local-token-unit { font-size: 10px; font-weight: 500; margin-left: 2px; }
      #cq-local-usage .cq-local-daily { margin: 0 0 16px; padding: 8px; border-radius: var(--radius-sm,6px); background: color-mix(in srgb,var(--cq-ink) 3%,transparent); }
      #cq-local-usage .cq-local-chart-heading { display: flex; align-items: center; justify-content: space-between; gap: 8px; font-size: 12px; font-weight: 500; }
      #cq-local-usage .cq-local-chart-nav { display: flex; gap: 4px; }
      #cq-local-usage .cq-local-chart-nav button { width: 24px; height: 24px; padding: 5px; }
      #cq-local-usage .cq-local-chart-nav svg { width: 14px; height: 14px; }
      #cq-local-usage .cq-local-chart-next { transform: rotate(180deg); }
      #cq-local-usage .cq-local-day-detail { min-height: 56px; margin: 8px 0 12px; }
      #cq-local-usage .cq-local-day-date { font-size: 11px; line-height: 16px; font-weight: 500; color: var(--cq-muted); }
      #cq-local-usage .cq-local-day-values { display: grid; grid-template-columns: minmax(0,1fr) minmax(0,1fr); gap: 12px; }
      #cq-local-usage .cq-local-day-values strong { display: block; font-size: clamp(12px,8cqi,16px); line-height: 20px; font-weight: 600; overflow-wrap: anywhere; }
      #cq-local-usage .cq-local-day-values > div > span { display: block; font-size: 10px; line-height: 16px; color: var(--cq-muted); margin-top: 2px; }
      #cq-local-usage .cq-local-day-note { margin: 6px 0 0; color: var(--cq-muted); font-size: 10px; line-height: 16px; }
      #cq-local-usage .cq-local-chart-plot { position: relative; isolation: isolate; display: grid; gap: 0; height: 110px; margin-top: 4px; background: repeating-linear-gradient(to top,transparent 0,transparent 29px,var(--cq-border) 29px,var(--cq-border) 30px); background-size: 100% 90px; background-repeat: no-repeat; }
      #cq-local-usage .cq-local-day { position: relative; display: flex; flex-direction: column; justify-content: flex-end; min-width: 0; width: 100%; height: 110px; padding: 0 2px; border-radius: 4px; }
      #cq-local-usage .cq-local-day:hover, #cq-local-usage .cq-local-day[aria-pressed=true] { background: transparent; }
      #cq-local-usage .cq-local-day-rail { position: relative; display: flex; justify-content: center; align-items: flex-end; width: 100%; height: 90px; }
      #cq-local-usage .cq-local-day-bar { position: relative; display: flex; flex-direction: column; flex: none; width: min(14px,65%); border-radius: 2px 2px 0 0; overflow: hidden; transform-origin: center bottom; }
      #cq-local-usage .cq-local-day[aria-pressed=true] .cq-local-day-label { color: var(--cq-ink); font-weight: 600; }
      #cq-local-usage .cq-local-day[aria-pressed=true] .cq-local-day-bar { outline: 1px solid var(--cq-ink); outline-offset: 1px; }
      #cq-local-usage .cq-local-day-bar i { display: block; flex-basis: 0; min-height: 0; }
      #cq-local-usage [data-kind=input] { background: var(--cq-chart-input); }
      #cq-local-usage [data-kind=cache] { background: var(--cq-chart-cache); }
      #cq-local-usage [data-kind=output] { background: var(--cq-chart-output); }
      #cq-local-usage .cq-local-day-label { display: block; height: 20px; line-height: 20px; color: var(--cq-muted); font-size: 9px; }
      #cq-local-usage .cq-local-day-incomplete { position: absolute; bottom: 2px; left: 50%; transform: translateX(-50%); color: var(--cq-ink); background: var(--cq-solid); border: 1px dashed currentColor; font-size: 9px; line-height: 12px; min-width: 12px; border-radius: 2px; }
      #cq-local-usage .cq-local-models { border-top: 1px solid var(--cq-border); font-size: 11px; }
      #cq-local-usage .cq-local-model { display: grid; grid-template-columns: minmax(0,1fr) 64px; align-items: center; gap: 4px 8px; padding: 4px 0; font-size: 11px; line-height: 16px; }
      #cq-local-usage .cq-local-model-name { min-width: 0; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
      #cq-local-usage .cq-local-model-value { font-size: 12px; font-weight: 600; text-align: right; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; font-variant-numeric: tabular-nums; }
      #cq-local-usage .cq-local-model-track { grid-column: 1 / -1; height: 3px; border-radius: 2px; background: var(--cq-track); overflow: hidden; }
      #cq-local-usage .cq-local-model-track i { display: block; height: 100%; min-width: 2px; max-width: 100%; border-radius: inherit; background: var(--cq-muted); }
      #cq-local-usage .cq-local-report-actions { display:flex; flex-wrap:wrap; gap:4px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-models .cq-local-excluded { margin: 8px 0 12px; font-size: 10px; line-height: 16px; }
      #cq-local-usage .cq-local-api-note { color: var(--cq-muted); font-size: 10px; line-height: 16px; margin: 4px 0 0; }
      :is(#cq-local-usage,#cq-settings) .cq-local-excluded, :is(#cq-local-usage,#cq-settings) .cq-local-status, :is(#cq-local-usage,#cq-settings) .cq-local-reference, :is(#cq-local-usage,#cq-settings) .cq-local-issues { margin: 16px 0 0; color: var(--cq-muted); font-size: 11px; line-height: 16px; overflow-wrap: anywhere; }
      #cq-local-usage .cq-local-status { max-height: 48px; margin-top: 8px; overflow-y: auto; scrollbar-width: none; font-size: 10px; }
      #cq-local-usage .cq-local-status[data-cq-quiet] { position: absolute; width: 1px; height: 1px; margin: 0; overflow: hidden; clip-path: inset(50%); }
      #cq-local-usage .cq-local-status:empty { display: none; }
      #cq-local-usage .cq-local-status { margin-right: 16px; margin-left: 8px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference { border-top: 1px solid var(--cq-border); padding-top: 0; margin: 0; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference a { display: inline-block; margin: 8px 0 0; font-size: 10px; text-decoration: underline; text-underline-offset: 2px; color: var(--cq-muted); }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference-section { margin: 8px 0 16px; font-size: 11px; line-height: 16px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference-heading { display: flex; align-items: baseline; justify-content: space-between; gap: 8px; margin-bottom: 8px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference-heading strong { color: var(--cq-ink); font-weight: 500; }
      :is(#cq-local-usage,#cq-settings) .cq-local-reference-heading > span { font-size: 10px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines { display: grid; gap: 8px; margin: 0; padding: 8px; border-radius: var(--radius-sm,6px); background: color-mix(in srgb,var(--cq-ink) 3%,transparent); }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines > div { display: grid; grid-template-columns: minmax(0,1fr) auto; align-items: baseline; gap: 8px; }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines > [data-dual] { grid-template-columns: minmax(0,1fr) minmax(0,1fr); }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines > [data-dual] dt { grid-column: 1/-1; }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines > [data-dual] dd:nth-child(2) { text-align: left; }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines dt { color: var(--cq-muted); overflow-wrap: anywhere; }
      :is(#cq-local-usage,#cq-settings) .cq-local-baselines dd { margin: 0; color: var(--cq-ink); font-size: 12px; font-weight: 600; white-space: nowrap; text-align: right; font-variant-numeric: tabular-nums; }
      :is(#cq-local-usage,#cq-settings) .cq-local-caveats { border-top: 1px solid var(--cq-border); }
      :is(#cq-local-usage,#cq-settings) .cq-local-caveats > summary { font-size: 11px; color: var(--cq-muted); }
      :is(#cq-local-usage,#cq-settings) .cq-local-caveats p { font-size: 10px; line-height: 16px; }
      :is(#cq-local-usage,#cq-settings) :is(.cq-local-status[data-cq-warning],.cq-local-reference-status[data-cq-warning],.cq-local-weekly-reference a[data-cq-warning]) { color: var(--cq-warning); }
      @media (forced-colors: active) { #cq-local-usage .cq-local-model-track { forced-color-adjust: none; background: GrayText; } #cq-local-usage .cq-local-model-track i { background: Highlight; } #cq-local-usage .cq-local-baselines { outline: 1px solid CanvasText; } }
      #cq-local-usage summary { display: flex; align-items: center; gap: 8px; min-height: 36px; list-style: none; cursor: pointer; font-size: 12px; font-weight: 500; color: var(--cq-ink); }
      #cq-local-usage summary::-webkit-details-marker { display: none; }
      #cq-local-usage .cq-local-detail-meta { margin-left: auto; color: var(--cq-muted); font-size: 11px; font-weight: 400; }
      #cq-local-usage .cq-local-detail-arrow { flex: none; width: 12px; height: 12px; margin-left: auto; color: var(--cq-muted); transform: rotate(180deg); }
      #cq-local-usage .cq-local-detail-meta + .cq-local-detail-arrow { margin-left: 0; }
      @media (forced-colors:active) { #cq-local-usage .cq-local-daily { outline:1px solid CanvasText; } }
      #cq-local-usage .cq-local-detail-body p { margin: 8px 0 0; }
      #cq-settings { padding: 0; }
      #cq-settings header { display: flex; align-items: center; justify-content: space-between; gap: 8px; min-height: 24px; margin: 0 0 16px; padding: 0 var(--cq-control-right, 6px) 0 8px; }
      #cq-settings h2 { font-size: 14px; line-height: 20px; font-weight: 600; letter-spacing: -.01em; margin: 0; }
      #cq-settings header button { display: grid; place-items: center; flex: none; width: 24px; height: 24px; padding: 4px; border-radius: 6px; color: var(--cq-muted); }
      #cq-settings header svg { width: 16px; height: 16px; }
      #cq-settings :is(button,a):active { background: var(--cq-hover); color: var(--cq-ink); }
      #cq-settings .cq-settings-feedback { margin: 8px 16px 0 8px; color: var(--cq-muted); font-size: 11px; line-height: 16px; overflow-wrap: anywhere; }
      #cq-settings .cq-settings-feedback:empty { display: none; }
      #cq-settings h3 { margin: 0 0 8px; font-size: 11px; line-height: 16px; font-weight: 500; color: var(--cq-muted); }
      #cq-settings .cq-setting-row { display: flex; align-items: center; justify-content: space-between; box-sizing: border-box; min-height: 32px; padding: 8px 0; gap: 8px; font-size: 12px; line-height: 16px; cursor: pointer; }
      #cq-settings :is(input,select) { min-width: 0; accent-color: var(--cq-ink); }
      #cq-settings .cq-threshold-field { position: relative; display: flex; align-items: center; flex: none; width: 72px; }
      #cq-settings .cq-threshold-field > span { position: absolute; right: 8px; pointer-events: none; font-size: 11px; }
      #cq-settings input:not([type=checkbox]) { width: 100%; height: 24px; padding: 0 20px 0 8px; border: 1px solid var(--cq-border); border-radius: 4px; background: color-mix(in srgb, var(--cq-ink) 3%, transparent); color: var(--cq-ink); font-size: 11px; font-variant-numeric: tabular-nums; }
      #cq-settings .cq-switch { position: relative; display: inline-flex; flex: none; width: 32px; height: 18px; }
      #cq-settings .cq-switch input { position: absolute; inset: 0; width: 100%; height: 100%; margin: 0; opacity: 0; cursor: pointer; }
      #cq-settings .cq-switch-track { width:100%; height:100%; border-radius:99px; background:var(--cq-s7); pointer-events:none; transition:background 130ms ease; }
      #cq-settings .cq-switch-track::after { content:""; position:absolute; top:2px; left:2px; width:14px; height:14px; border-radius:99px; background:var(--cq-solid); box-shadow:0 1px 2px #0003; transition:transform 130ms ease; }
      #cq-settings .cq-switch input:checked + .cq-switch-track { background:var(--p-accent-solid); }
      #cq-settings .cq-switch input:checked + .cq-switch-track::after { transform:translateX(14px); background:var(--p-switch-thumb); }
      #cq-settings .cq-switch input:focus-visible + .cq-switch-track { outline: 2px solid var(--cq-ink); outline-offset: 2px; }
      #cq-local-usage .cq-local-recent { padding-top:0; }
      #cq-local-usage .cq-local-recent-row { column-gap:12px; padding:4px 0 12px; }
      #cq-local-usage .cq-local-recent-row strong { font-size:24px; line-height:32px; font-weight:650; letter-spacing:-.025em; white-space:nowrap; }
      #cq-local-usage .cq-local-highlights { padding:12px 0; border-top:1px solid var(--cq-border); margin:0; gap:12px; }
      #cq-local-usage .cq-local-highlights strong { line-height:24px; }
      #cq-local-usage .cq-local-metric-label { font-size:11px; }
      #cq-local-usage .cq-choose-reference { padding:0; min-height:20px; font-size:10px; color:var(--cq-muted); text-decoration:underline; text-underline-offset:3px; }
      #cq-local-usage .cq-local-usage-group { padding:0 0 12px; margin:0; background:transparent; }
      #cq-local-usage .cq-local-daily { margin:0 0 12px; }
      #cq-local-usage .cq-local-usage-details, #cq-local-usage .cq-local-models { border-top:1px solid var(--cq-border); }
      #cq-settings .cq-local-reference { margin:12px 16px 0 8px; }
      #cq-settings .cq-local-reference summary { display:flex; align-items:center; gap:8px; min-height:36px; list-style:none; cursor:pointer; font-size:12px; color:var(--cq-ink); }
      #cq-settings .cq-local-reference summary::-webkit-details-marker { display:none; }
      #cq-settings .cq-local-detail-arrow { margin-left:auto; width:12px; height:12px; color:var(--cq-muted); transform:rotate(270deg); }
      #cq-settings .cq-tools { display: flex; flex-wrap: wrap; align-items: center; column-gap: 16px; row-gap: 0; margin: 8px 16px 0 8px; padding-top: 8px; border-top: 1px solid var(--cq-border); font-size: 11px; line-height: 16px; color: var(--cq-muted); }
      #cq-settings .cq-tools :is(button,a) { display: inline-flex; align-items: center; min-height: 24px; padding: 0; border-radius: 4px; text-decoration: none; }
      #cq-settings .cq-release-link span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
      #cq-settings .cq-release-link span:last-child { flex: none; }
      @media (forced-colors: active) { #codex-quota-popover .cq-settings-button[data-cq-update]::after { forced-color-adjust: none; background: Highlight; outline-color: Canvas; } #codex-quota-trigger .cq-trigger-update { forced-color-adjust: none; background: Highlight; color: HighlightText; outline-color: Canvas; } }
      #cq-settings pre { white-space: pre-wrap; overflow-wrap: anywhere; font: 11px/1.5 var(--cq-code-font); margin: 8px 16px 0 8px; user-select: text; }
      #cq-settings pre:empty { display: none; }
      #codex-quota-popover {
        --cq-pane-height:calc(var(--cq-available-height,calc(100dvh - 24px)) - 2px);
        padding:0; overflow:hidden;
      }
      :is(#cq-local-usage,#cq-settings) { --cq-grid-margin:12px; }
      #cq-local-usage { --cq-grid-gutter:8px; --cq-space-tight:8px; --cq-space-item:12px; --cq-chart-input:var(--p-mix-in); --cq-chart-cache:var(--p-mix-cache); --cq-chart-output:var(--p-mix-out); font-size:11px; line-height:1.5; }
      :is(#cq-local-usage,#cq-settings) { caret-color:var(--cq-ink); }
      :is(#cq-local-usage,#cq-settings) ::selection { color:var(--cq-solid); background:var(--cq-ink); }
      :is(#cq-local-usage,#cq-settings) header { flex:none; min-height:28px; gap:4px; margin:0; padding:0 var(--cq-grid-margin); justify-content:flex-start; }
      :is(#cq-local-usage,#cq-settings) h2 { font-size:12px; font-weight:600; letter-spacing:-.01em; line-height:16px; }
      #cq-local-usage header :is(.cq-settings-button,.cq-local-refresh), #cq-settings header button { width:28px; height:28px; min-height:28px; padding:4px; border-radius:8px; color:var(--cq-muted); }
      #cq-local-usage header .cq-settings-button { margin-left:auto; }
      #cq-local-usage header .cq-local-refresh svg { width:16px; height:16px; }
      #cq-local-usage .cq-local-estimate-tag { position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%); }
      #cq-local-usage button { min-height:23px; font-size:10.5px; }
      #cq-local-usage button:active { background:var(--cq-s5); }
      #cq-local-usage :is(.cq-local-periods,.cq-interval-presets), #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) { --cq-period-count:4; --cq-segment-inset:2px; position:relative; display:grid; grid-template-columns:repeat(var(--cq-period-count),minmax(0,1fr)); flex:none; margin:8px var(--cq-grid-margin) 0; padding:var(--cq-segment-inset); border-radius:9px; background:var(--cq-track); }
      #cq-local-usage :is(.cq-local-periods,.cq-interval-presets) button, #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) button { position:relative; z-index:1; height:24px; min-height:24px; min-width:0; padding:0 2px; border-radius:7px; color:var(--cq-ink); font-size:11px; font-weight:500; line-height:1; background:transparent; }
      #cq-local-usage :is(.cq-local-periods,.cq-interval-presets) button[aria-pressed=true], #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) button[aria-pressed=true] { font-weight:600; background:transparent; box-shadow:none; }
      #cq-local-usage [data-period=custom] { gap:2px; padding-inline:2px; }
      #cq-local-usage :is(.cq-local-period-marker,.cq-interval-preset-marker), #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) i { position:absolute; top:var(--cq-segment-inset); bottom:var(--cq-segment-inset); left:var(--cq-segment-inset); width:calc((100% - 2 * var(--cq-segment-inset))/var(--cq-period-count)); border-radius:7px; background:var(--cq-selection); box-shadow:0 1px 2px #0000001f; pointer-events:none; }
      :is(#cq-local-usage,#cq-settings) { display:flex; flex-direction:column; max-height:var(--cq-pane-height); min-height:0; padding:12px 0; }
      #cq-local-usage .cq-local-body, #cq-settings .cq-settings-body { position:relative; min-height:0; overflow-y:auto; overflow-x:hidden; overscroll-behavior:contain; scrollbar-width:thin; scrollbar-color:var(--cq-border) transparent; }
      #cq-local-usage .cq-local-body { container:cq-usage-body / inline-size; }
      #cq-local-usage .cq-local-result { display:grid; grid-template-columns:repeat(4,minmax(0,1fr)); column-gap:var(--cq-grid-gutter); padding:0 var(--cq-grid-margin); }
      #cq-local-usage .cq-local-result > * { grid-column:1/-1; min-width:0; }
      #cq-local-usage[data-cq-range-pending] :is(.cq-local-result,.cq-local-result-stamp) { display:none; }
      #cq-local-usage .cq-local-refresh:disabled { opacity:.45; background:transparent; cursor:default; }
      #cq-local-usage .cq-local-recent { margin-inline:-5px; padding:16px 0 0; }
      #cq-local-usage .cq-local-recent > .cq-local-budget-status { margin-inline:5px; }
      #cq-local-usage .cq-local-interval-range { display:flex; align-items:center; gap:8px; margin:0; font-size:11px; line-height:15px; }
      #cq-local-usage .cq-range-dates { display:inline-flex; align-items:center; gap:4px; min-width:0; min-height:20px; padding:0 2px; margin-left:-2px; color:var(--cq-muted); font:inherit; text-align:left; overflow-wrap:anywhere; }
      #cq-local-usage .cq-range-dates svg { flex:none; width:11px; height:11px; }
      #cq-local-usage .cq-range-loading { white-space:nowrap; }
      #cq-local-usage :is(.cq-range-spinner,.cq-range-loading) { display:none; }
      #cq-local-usage .cq-range-spinner { width:9px; height:9px; flex:none; margin-left:auto; border:1.4px solid var(--cq-muted); border-top-color:transparent; border-radius:50%; }
      #cq-local-usage .cq-local-result[aria-busy=true] :is(.cq-range-spinner,.cq-range-loading) { display:block; }
      #cq-local-usage .cq-local-recent-row, #cq-local-usage .cq-local-recent-row > div { display:block; padding:0; text-align:left; }
      #cq-local-usage .cq-local-recent-row > :is(div,.cq-account-sampling) { padding-inline:5px; }
      #cq-local-usage .cq-local-approx { color:var(--cq-muted); font-size:.75em; font-weight:500; }
      #cq-local-usage .cq-local-recent-local small, #cq-local-usage .cq-choose-reference { margin:3px 0 0; padding:0; font-size:10.5px; line-height:15px; }
      #cq-local-usage .cq-choose-reference { display:inline-flex; align-items:center; gap:3px; text-decoration:underline; text-underline-offset:2px; }
      #cq-local-usage .cq-local-recent-account .cq-local-metric-label { display:inline; margin:0; font:inherit; }
      #cq-local-usage .cq-local-recent-account strong[data-cq-measured] { color:color-mix(in srgb,var(--cq-chart-cache) 62%,var(--cq-ink)); font-weight:600; }
      #cq-local-usage .cq-account-sampling > summary::-webkit-details-marker { display:none; }
      #cq-local-usage .cq-account-sampling .cq-local-detail-arrow { display:inline-block; width:10px; height:10px; margin-left:3px; vertical-align:-1px; }
      #cq-local-usage .cq-account-sampling strong[data-cq-measured] { white-space:nowrap; text-align:right; }
      #cq-local-usage .cq-account-coverage { display:grid; gap:2px; padding:6px 0 4px; color:var(--cq-muted); text-align:left; font-size:11px; line-height:16px; font-variant-numeric:tabular-nums; }
      #cq-local-usage .cq-official-usage-link { color:var(--cq-ink); text-decoration:underline; text-underline-offset:2px; }
      #cq-local-usage .cq-local-credits { display:grid; gap:4px; margin:8px 0; padding:6px 8px; border-radius:8px; background:var(--cq-track); }
      #cq-local-usage .cq-local-credit-row { display:grid; grid-template-columns:minmax(0,1fr) auto; align-items:baseline; gap:8px; color:var(--cq-muted); font-variant-numeric:tabular-nums; }
      #cq-local-usage .cq-local-credit-row > :last-child { text-align:right; }
      #cq-local-usage .cq-local-credit-row strong { color:var(--cq-ink); font-weight:600; }
      #cq-local-usage .cq-local-log-quota { display:flex; flex-wrap:wrap; gap:0 4px; margin-top:8px; color:var(--cq-muted); font-size:11px; line-height:16px; }
      #cq-local-usage .cq-local-log-quota :is(strong,.cq-local-metric-label) { margin:0; font:inherit; }
      #cq-local-usage .cq-local-log-quota .cq-log-context { display:contents; }
      #cq-local-usage .cq-log-context > span::before { content:" · "; }
      #cq-local-usage .cq-local-result > .cq-local-usage-details { margin:0 -5px; padding-inline:5px; border:0; }
      #cq-local-usage .cq-local-highlights { display:grid; grid-template-columns:minmax(0,1fr) auto; align-items:baseline; gap:6px; margin:2px -4px 0; padding:3px 4px; border:0; border-radius:6px; color:var(--cq-muted); font-size:11px; line-height:15px; }
      #cq-local-usage .cq-local-highlight-metrics { display:flex; flex-wrap:wrap; gap:0 4px; min-width:0; }
      #cq-local-usage .cq-local-cost::before { content:"·"; margin-right:4px; }
      #cq-local-usage .cq-local-details-action { display:inline-flex; align-items:center; gap:2px; font-size:10.5px; }
      #cq-local-usage .cq-local-details-action svg { width:10px; height:10px; }
      #cq-local-usage .cq-local-highlights .cq-local-metric-label { position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%); }
      #cq-local-usage .cq-local-highlights:hover { background:var(--cq-hover); }
      #cq-local-usage .cq-local-highlights:focus-visible { outline-offset:0; border-radius:4px; }
      #cq-local-usage .cq-local-usage-details > .cq-local-detail-body { padding-top:8px; }
      #cq-conversation-trigger { anchor-name:--cq-conversation; -webkit-app-region:no-drag; display:inline-flex; align-items:center; gap:4px; flex:0 1 auto; min-width:0; max-width:30vw; min-height:24px; margin-inline-start:4px; border:0; border-radius:var(--radius-full,9999px); padding:0 6px; background:transparent; color:var(--color-text-secondary, CanvasText); font:inherit; font-family:var(--cq-ui-font); font-size:11px; line-height:16px; font-variant-numeric:tabular-nums; cursor:pointer; }
      #cq-conversation-trigger svg { flex:none; width:11px; height:11px; }
      #cq-conversation-trigger span { white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
      #cq-conversation-trigger:hover, #cq-conversation-trigger[aria-expanded="true"] { background:var(--color-background-primary-ghost-hover, ButtonFace); }
      #cq-conversation-trigger:focus-visible { outline:2px solid currentColor; outline-offset:1px; }
      #cq-conversation-total { --cq-conversation-width:240px; position:fixed; position-anchor:--cq-conversation; inset:auto; top:anchor(bottom); left:clamp(12px,anchor(left),calc(100% - var(--cq-conversation-width) - 12px)); box-sizing:border-box; width:min(var(--cq-conversation-width),calc(100vw - 24px)); margin:6px 0 0; padding:12px; border:1px solid var(--cq-border); border-radius:16px; background:var(--cq-solid); color:var(--cq-ink); box-shadow:0 1px 1px #0000000a,0 12px 32px -18px #00000040; font:11px/16px var(--cq-ui-font); font-variant-numeric:tabular-nums; overflow-wrap:anywhere; }
      #cq-conversation-total dl, #cq-conversation-total dd { margin:0; }
      #cq-conversation-total dl > div { display:grid; grid-template-columns:minmax(0,1fr) auto; gap:8px; align-items:baseline; }
      #cq-conversation-total dl > div + div { margin-top:4px; }
      #cq-conversation-total dt, #cq-conversation-total p { color:var(--cq-muted); }
      #cq-conversation-total dd { text-align:right; }
      #cq-conversation-total .cq-conversation-estimate dd { font-size:14px; font-weight:700; }
      #cq-conversation-total p { margin:6px 0 0; font-size:10.5px; }
      #cq-conversation-total dl + p { padding-top:6px; border-top:1px solid var(--cq-s6); }
      #cq-local-usage .cq-local-daily { margin:12px 0 0; padding:0; border:0; border-radius:0; background:transparent; }
      #cq-local-usage .cq-local-chart-heading { justify-content:flex-start; flex-wrap:wrap; gap:4px 8px; margin-bottom:7px; min-height:15px; font-size:10.5px; line-height:15px; color:var(--cq-muted); }
      #cq-local-usage .cq-local-chart-nav { flex:1 0 100%; align-items:center; justify-content:flex-end; gap:4px; }
      #cq-local-usage .cq-local-chart-nav button { width:22px; min-height:22px; height:22px; padding:4px; }
      #cq-local-usage .cq-local-chart-scale { margin-inline-start:auto; font-size:10px; font-variant-numeric:tabular-nums; white-space:nowrap; }
      #cq-local-usage .cq-local-chart-plot { height:64px; margin:0; background:none; }
      #cq-local-usage .cq-local-day { height:64px; min-height:64px; padding:0 4px; border-radius:4px; }
      #cq-local-usage .cq-local-day-rail { height:46px; }
      #cq-local-usage .cq-local-day-rail::after { content:none; }
      #cq-local-usage .cq-local-day-bar { width:min(14px,100%); border-radius:4px; z-index:1; }
      #cq-local-usage .cq-local-day[aria-pressed=true] .cq-local-day-bar { outline-color:color-mix(in srgb,var(--cq-ink) 58%,transparent); outline-offset:1px; }
      #cq-local-usage .cq-local-day-label { height:18px; line-height:18px; font-size:9px; }
      #cq-local-usage .cq-local-day[data-no-record] .cq-local-day-rail::before { content:""; position:absolute; bottom:0; left:0; right:0; height:2px; background:repeating-linear-gradient(90deg,var(--cq-muted) 0 2px,transparent 2px 4px); opacity:.6; }
      #cq-local-usage .cq-local-day[data-future] { pointer-events:none; cursor:default; }
      #cq-local-usage .cq-local-day[data-future] .cq-local-day-rail::after { opacity:.45; }
      #cq-local-usage .cq-local-day[data-future] .cq-local-day-label { color:var(--cq-s10); }
      #cq-local-usage .cq-local-day-detail { display:flex; align-items:baseline; flex-wrap:wrap; gap:4px; min-height:16px; margin:8px 0 0; padding:0; font-size:11px; line-height:16px; color:var(--cq-muted); }
      #cq-local-usage .cq-local-day-models { flex:1 0 100%; min-width:0; }
      #cq-local-usage .cq-local-day-date { flex:none; font:inherit; }
      #cq-local-usage .cq-local-day-values { display:flex; flex-wrap:wrap; min-width:0; gap:0 4px; }
      #cq-local-usage .cq-local-day-values > div + div::before { content:"·"; order:-2; }
      #cq-local-usage .cq-local-day-values > div { display:flex; flex-wrap:wrap; align-items:baseline; gap:0 4px; }
      #cq-local-usage .cq-local-day-values strong { font:inherit; color:var(--cq-ink); font-weight:600; }
      #cq-local-usage .cq-local-day-values > div:last-child { justify-content:flex-end; text-align:right; }
      #cq-local-usage .cq-local-day-values > div > span:not(.cq-local-partial) { position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%); }
      #cq-local-usage .cq-local-day-values > div > span.cq-local-partial { order:-1; margin:0; font-size:10px; }
      #cq-local-usage details { border-color:var(--cq-s6); }
      #cq-local-usage summary { min-height:0; padding:var(--cq-space-tight) 0; font-size:11.5px; line-height:17.25px; font-weight:400; }
      #cq-local-usage summary:hover { background:var(--cq-hover); }
      :is(#cq-settings,#cq-local-usage) summary .cq-local-detail-arrow { transform:rotate(270deg); }
      :is(#cq-settings,#cq-local-usage) details[open] > summary .cq-local-detail-arrow { transform:rotate(90deg); }
      #cq-local-usage .cq-local-detail-body { padding:0 0 var(--cq-space-tight); }
      #cq-local-usage :is(.cq-local-result,.cq-local-skeleton) > details { margin:var(--cq-space-tight) 0 0; border-top:1px solid var(--cq-s6); }
      #cq-local-usage :is(.cq-local-result,.cq-local-skeleton) > details + details { margin-top:0; }
      #cq-local-usage .cq-local-usage-group { padding:0; }
      #cq-local-usage .cq-local-composition-track { height:7px; gap:0; border-radius:4px; margin:4px 0 8px; }
      #cq-local-usage .cq-local-composition-track i { border-radius:0; }
      #cq-local-usage .cq-local-composition-values > div { padding:var(--cq-space-tight) 0; }
      #cq-local-usage .cq-local-composition-values :is(dt,dd) { font-size:10.5px; line-height:15px; }
      #cq-local-usage .cq-local-composition-values dd { color:var(--cq-ink); font-weight:600; }
      #cq-local-usage .cq-local-composition-values dt::before { border-radius:1px; box-shadow:0 0 0 1px color-mix(in srgb,var(--cq-ink) 14%,transparent); transform:translateY(.5px); }
      #cq-local-usage .cq-local-model { padding:3px 0 4px; font-size:10.5px; line-height:15px; }
      #cq-local-usage .cq-local-model-value { font-size:10.5px; }
      #cq-local-usage .cq-local-model-track i { opacity:1; }
      #cq-local-usage .cq-local-status:not([data-cq-quiet]):not(:empty) { max-height:none; margin:0; padding:var(--cq-space-tight) var(--cq-grid-margin); border-top:1px solid var(--cq-s6); font-size:10.5px; }
      #cq-local-usage .cq-local-status[data-cq-warning]:not([data-cq-quiet]) { border-color:var(--cq-warning-border); background:var(--cq-warning-bg); }
      #cq-local-usage .cq-local-placeholder { padding:var(--cq-space-item) 0; font-size:10.5px; line-height:15px; }
      #cq-local-usage .cq-local-placeholder:has(.cq-local-skeleton) { padding:0; line-height:18px; }
      #cq-local-usage .cq-local-failure-reason { color:var(--cq-warning); }
      #cq-local-usage .cq-local-skeleton { display:block; }
      #cq-local-usage .cq-local-skeleton :is(.cq-local-metric-label,strong,i) { display:block; width:52%; height:12px; margin:0; background:var(--cq-s4); border-radius:4px; color:transparent; }
      #cq-local-usage .cq-local-skeleton .cq-local-recent-local strong { width:72%; height:29px; margin:4px 0; }
      #cq-local-usage .cq-local-skeleton .cq-local-recent-account strong { width:48px; }
      #cq-local-usage .cq-local-skeleton .cq-local-skeleton-meta { width:68%; margin-top:6px; }
      #cq-local-usage .cq-local-skeleton .cq-local-skeleton-mix { width:100%; margin-top:12px; }
      #cq-local-usage .cq-local-skeleton .cq-local-skeleton-chart { width:100%; height:96px; margin-top:12px; }
      #cq-local-usage .cq-interval-controls { margin:12px var(--cq-grid-margin) 0; padding:0; background:transparent; border:0; }
      #cq-local-usage .cq-interval-endpoints { display:grid; grid-template-columns:auto minmax(0,1.5fr) minmax(0,1fr) 28px; gap:0 4px; margin-top:8px; border-radius:10px; background:var(--cq-track); }
      #cq-local-usage .cq-interval-endpoints > * { grid-column:1/-1; }
      #cq-local-usage .cq-interval-endpoint { display:grid; grid-template-columns:subgrid; align-items:center; min-width:0; min-height:34px; padding:0 10px; }
      #cq-local-usage .cq-interval-endpoint ~ .cq-interval-endpoint { border-top:1px solid var(--cq-s6); }
      #cq-local-usage .cq-interval-heading { display:contents; }
      #cq-local-usage .cq-interval-heading label { grid-column:1; grid-row:1; font-size:11px; }
      #cq-local-usage .cq-interval-heading button { grid-column:4; grid-row:1; width:28px; height:28px; padding:4px; color:var(--cq-muted); }
      #cq-local-usage .cq-interval-endpoint > input:not([name$=Time]) { grid-column:2; grid-row:1; }
      #cq-local-usage .cq-interval-endpoint > input[name$=Time] { grid-column:3; grid-row:1; }
      #cq-local-usage .cq-interval-controls input[type=text] { height:28px; border:0; padding:0 2px; background:transparent; color:var(--cq-ink); font-size:11.5px; text-align:right; font-variant-numeric:tabular-nums; }
      @container cq-usage-body (width < 230px) {
        #cq-local-usage .cq-interval-presets button { padding-inline:0; font-size:10.5px; overflow-wrap:anywhere; }
        #cq-local-usage .cq-interval-endpoints { grid-template-columns:minmax(0,1fr) minmax(0,1fr) 28px; }
        #cq-local-usage .cq-interval-heading label { grid-column:1/3; }
        #cq-local-usage .cq-interval-heading button { grid-column:3; }
        #cq-local-usage .cq-interval-endpoint > input:not([name$=Time]) { grid-column:1; grid-row:2; text-align:left; }
        #cq-local-usage .cq-interval-endpoint > input[name$=Time] { grid-column:2/4; grid-row:2; }
      }
      #cq-local-usage .cq-interval-presets { margin:0; }
      #cq-local-usage .cq-interval-presets + .cq-interval-presets { margin-top:4px; }
      #cq-local-usage .cq-interval-actions { display:flex; align-items:center; gap:4px; min-height:36px; padding:4px 8px; border-top:1px solid var(--cq-s6); color:var(--cq-muted); font-size:11px; }
      #cq-local-usage .cq-interval-actions output { margin-inline-end:auto; font-variant-numeric:tabular-nums; }
      #cq-local-usage .cq-interval-actions button { flex:none; min-width:0; padding:2px 8px; border-radius:6px; font-size:11px; font-weight:600; }
      #cq-local-usage .cq-interval-actions [type=submit] { background:var(--p-accent-solid); color:var(--p-accent-solid-ink); }
      #cq-local-usage .cq-interval-actions [type=submit]:is(:hover,:active) { box-shadow:inset 0 0 0 1px currentColor; }
      #cq-local-usage .cq-interval-controls[data-cq-dirty] [type=submit]::before { content:""; display:inline-block; width:4px; height:4px; margin-inline-end:4px; border-radius:50%; background:currentColor; vertical-align:middle; }
      #cq-local-usage .cq-local-calendar { position:static; inset:auto; grid-column:1/-1; width:100%; margin-top:var(--cq-space-tight); max-height:none; padding:8px; border-radius:8px; box-shadow:none; }
      #cq-local-usage .cq-calendar-heading button { width:28px; height:28px; }
      #cq-local-usage .cq-calendar-grid button { height:28px; font-size:11.5px; border-radius:4px; }
      #cq-local-usage .cq-calendar-footer button { min-height:28px; }
      #cq-settings { font-size:11px; line-height:16px; }
      #cq-settings form { display:flex; flex-direction:column; min-height:0; }
      #cq-settings .cq-settings-body { padding:12px var(--cq-grid-margin) 0; }
      #cq-quota-retry { margin:0 0 8px; color:var(--cq-muted); font-size:11px; line-height:16px; }
      #cq-settings .cq-network p { margin:0 auto 0 0; color:var(--cq-muted); font-size:10px; line-height:14px; overflow-wrap:anywhere; }
      #cq-settings .cq-network-actions { display:flex; align-items:center; justify-content:flex-end; gap:8px; padding:7px 10px; }
      #cq-settings header button { margin-inline-start:-6px; }
      #cq-settings h3 { display:flex; align-items:center; justify-content:space-between; margin:12px 0 5px; padding:0 2px; color:var(--cq-muted); font-size:10.5px; font-weight:600; }
      #cq-settings .cq-general-pane > h3:first-child { margin-top:0; }
      #cq-settings .cq-sync fieldset { min-inline-size:0; margin:0; padding:0; border:0; }
      #cq-settings .cq-sync-field { display:grid; gap:4px; min-width:0; color:var(--cq-muted); }
      #cq-settings .cq-sync-form-card { display:grid; gap:9px; padding:10px; }
      #cq-settings .cq-sync :is(.cq-sync-field,.cq-sync-composer,.cq-sync-invite-bar) input { flex:1; min-width:0; height:26px; padding:0 7px; border:1px solid var(--cq-border); border-radius:6px; background:var(--cq-solid); font:inherit; }
      #cq-settings .cq-sync .cq-sync-form-card input, #cq-settings .cq-sync-form-card button { height:30px; }
      #cq-settings .cq-sync input:is([name=sync-invite],[readonly]) { font-family:var(--cq-code-font); }
      #cq-settings .cq-sync button { display:inline-flex; align-items:center; justify-content:center; gap:4px; flex:none; white-space:nowrap; border-radius:6px; transition:background-color 140ms,color 140ms; }
      #cq-settings .cq-sync .cq-sync-primary { padding:0 9px; color:var(--p-accent-solid-ink); background:var(--p-accent-solid); font-weight:600; }
      #cq-settings .cq-sync .cq-sync-primary:hover { box-shadow:inset 0 0 0 1px currentColor; }
      #cq-settings .cq-sync :is(button,input,select,summary):focus-visible { outline:2px solid var(--cq-ink); outline-offset:1px; }
      #cq-settings .cq-sync p { margin:5px 0 0; color:var(--cq-muted); overflow-wrap:anywhere; }
      #cq-settings .cq-sync p:empty { display:none; }
      #cq-settings .cq-sync p.cq-sync-privacy { margin-top:8px; text-align:center; font-size:10px; }
      #cq-settings .cq-settings-body .cq-sync-modes { --cq-period-count:2; margin:0 0 10px; }
      #cq-settings .cq-sync-card label:first-child > span:first-child { display:flex; align-items:center; flex-wrap:wrap; gap:4px; }
      #cq-settings .cq-sync small { color:var(--cq-muted); font-size:10px; }
      #cq-settings .cq-sync .cq-setting-row:has([name=sync-nickname]) { color:var(--cq-muted); }
      #cq-settings .cq-sync-dot { flex:none; width:6px; height:6px; border-radius:50%; background:var(--cq-s7); }
      #cq-settings .cq-sync-dot[data-state=on] { background:var(--cq-ink); }
      #cq-settings .cq-sync-dot[data-state=error] { background:var(--cq-warning); }
      #cq-settings .cq-sync [data-cq-warning] { color:var(--cq-warning); }
      #cq-settings .cq-sync .cq-switch { width:30px; }
      #cq-settings .cq-sync .cq-switch input:checked + .cq-switch-track::after { transform:translateX(12px); }
      #cq-settings .cq-sync-refresh { flex:none; width:12px; height:12px; }
      #cq-settings [data-action=list_members] { width:22px; height:22px; padding:0; color:var(--cq-muted); }
      #cq-settings .cq-sync-member, #cq-settings .cq-sync-composer, #cq-settings .cq-sync-invite-bar > div { display:flex; align-items:center; justify-content:space-between; gap:6px; }
      #cq-settings .cq-sync-member { min-height:40px; padding:6px 10px; overflow-wrap:anywhere; }
      #cq-settings .cq-sync-member small { display:block; line-height:13px; }
      #cq-settings .cq-sync-member button { height:24px; padding:0 6px; color:var(--cq-muted); }
      #cq-settings .cq-sync-composer { padding:7px 8px; }
      #cq-settings .cq-sync-composer button { height:26px; }
      #cq-settings .cq-sync-invite-bar { display:grid; gap:4px; padding:8px; background:var(--cq-solid); }
      #cq-settings .cq-sync-members-toggle { width:100%; min-height:30px; padding:0 10px; border-radius:0; color:var(--cq-muted); font-size:10.5px; font-weight:500; }
      #cq-settings .cq-sync-members-toggle:hover { background:var(--cq-hover); color:var(--cq-ink); }
      #cq-settings .cq-sync .cq-sync-leave { display:flex; align-items:center; justify-content:flex-start; width:100%; min-height:34px; padding:0 10px; border-top:1px solid var(--cq-s6); border-radius:0; color:var(--cq-warning); text-align:start; }
      #cq-settings .cq-sync .cq-sync-leave:hover, #cq-settings .cq-sync-confirm { background:var(--cq-danger-bg); color:var(--cq-danger); }
      #cq-settings .cq-sync .cq-sync-confirm { padding:8px 10px; font-size:10.5px; line-height:1.4; }
      #cq-settings .cq-sync-confirm > div { display:flex; justify-content:flex-end; gap:4px; }
      #cq-settings .cq-sync-confirm > span + div { margin-top:6px; }
      #cq-settings .cq-sync .cq-sync-confirm button { padding:0 6px; min-height:24px; color:var(--p-ink); background:var(--p-surface); }
      #cq-settings .cq-sync .cq-sync-confirm button[data-confirm] { color:var(--cq-danger); font-weight:600; box-shadow:inset 0 0 0 1px currentColor; }
      #cq-settings .cq-sync .cq-sync-member .cq-sync-confirm { flex:none; padding:0; border-radius:6px; }
      #cq-settings .cq-sync-member:has(.cq-sync-confirm) > small, #cq-settings .cq-sync button[hidden] { display:none; }
      #cq-settings .cq-sync-member:has(.cq-sync-confirm) > span { min-width:0; overflow:hidden; white-space:nowrap; text-overflow:ellipsis; }
      #cq-settings .cq-sync-skeleton { padding:8px 10px; }
      #cq-settings .cq-sync-skeleton i { display:block; width:72%; height:10px; margin:6px 0; border-radius:4px; background:var(--cq-s4); }
      #cq-settings .cq-sync-skeleton i + i { width:45%; }
      :is(#cq-local-usage,#cq-settings) .cq-mini-tag { display:inline-block; margin-inline-start:4px; padding:0 4px; border-radius:4px; background:var(--cq-s4); color:var(--cq-muted); font-size:9.5px; font-weight:500; line-height:14px; }
      :is(#cq-local-usage,#cq-settings) .cq-presence-dot { display:inline-block; flex:none; width:6px; height:6px; margin-inline-end:5px; border-radius:50%; vertical-align:1px; background:var(--cq-s7); --cq-presence-glow:rgb(22 163 74 / .36); }
      :is(#cq-local-usage,#cq-settings) .cq-presence-dot[data-presence=active] { background:#16a34a; }
      :is(#cq-local-usage,#cq-settings) .cq-presence-dot[data-presence=online] { background:color-mix(in srgb,#16a34a 50%,var(--cq-solid)); }
      #codex-quota-popover[data-cq-dark] .cq-presence-dot { --cq-presence-glow:rgb(74 222 128 / .42); }
      #codex-quota-popover[data-cq-dark] .cq-presence-dot[data-presence=active] { background:#4ade80; }
      #codex-quota-popover[data-cq-dark] .cq-presence-dot[data-presence=online] { background:color-mix(in srgb,#4ade80 52%,var(--cq-solid)); }
      #cq-local-usage .cq-group-meta [data-presence=active] { color:#15803d; }
      #codex-quota-popover[data-cq-dark] #cq-local-usage .cq-group-meta [data-presence=active] { color:#4ade80; }
      @keyframes cq-presence-pulse { 0%,100% { box-shadow:0 0 0 0 var(--cq-presence-glow); } 50% { box-shadow:0 0 0 3px transparent; } }
      @media (prefers-reduced-motion:no-preference) { :is(#cq-local-usage,#cq-settings) .cq-presence-dot[data-presence=active] { animation:cq-presence-pulse 2.2s ease-in-out infinite; } }
      #cq-local-usage .cq-group-usage > summary, #cq-local-usage .cq-group-heading { display:grid; grid-template-columns:minmax(0,1fr) minmax(0,auto); gap:4px; align-items:baseline; }
      #cq-local-usage .cq-group-usage > summary { grid-template-columns:minmax(0,1fr) minmax(0,auto) 12px; align-items:center; min-height:28px; color:var(--cq-ink); font-size:11px; }
      #cq-local-usage .cq-group-total { color:var(--cq-muted); font-size:10.5px; text-align:right; }
      #cq-local-usage .cq-group-member { padding:7px 10px; color:var(--cq-muted); }
      #cq-local-usage .cq-group-member[data-self] { color:var(--cq-ink); }
      #cq-local-usage .cq-group-heading strong { text-align:right; font-size:11px; font-weight:600; }
      #cq-local-usage .cq-group-track > i { transition:width 240ms cubic-bezier(.22,1,.36,1); }
      #cq-local-usage .cq-group-meta { display:flex; justify-content:space-between; flex-wrap:wrap; gap:0 6px; font-size:10px; line-height:14px; color:var(--cq-muted); }
      #cq-local-usage .cq-group-drawer > :not([hidden]) ~ :not([hidden]) { border-top:1px solid var(--cq-s6); }
      #cq-local-usage .cq-group-more { display:flex; align-items:center; justify-content:center; width:100%; min-height:30px; padding:0 10px; border-radius:0; color:var(--cq-muted); font-size:10.5px; font-weight:500; }
      #cq-local-usage .cq-group-more:hover { background:var(--cq-hover); color:var(--cq-ink); }
      #cq-local-usage .cq-group-drawer .cq-group-reconciliation { margin:0; padding:6px 10px; color:var(--cq-muted); font-size:10px; }
      @keyframes cq-sync-spin { to { transform:rotate(360deg); } }
      @media (prefers-reduced-motion:no-preference) {
        #cq-settings [data-pending=sync_now] [data-action=sync_now] svg,
        #cq-settings [data-pending=list_members] [data-action=list_members] svg { animation:cq-sync-spin 850ms linear infinite; }
      }
      @media (prefers-reduced-motion:reduce) {
        #cq-settings .cq-sync button, #cq-local-usage :is(.cq-group-track i,.cq-group-legend button,.cq-group-seg) { transition:none; }
      }
      #cq-local-usage .cq-group-meta [data-cq-warning] { color:var(--cq-warning); }
      @supports (appearance:base-select) and selector(::picker(select)) {
        #codex-quota-popover select,
        #codex-quota-popover select::picker(select) { appearance:base-select; }
        #codex-quota-popover :is(#cq-settings,#cq-local-usage) select { display:inline-flex; align-items:center; gap:8px; min-height:28px; padding:4px 8px; border-radius:8px; font:inherit; cursor:pointer; }
        #codex-quota-popover select::picker-icon { color:var(--cq-muted); }
        #codex-quota-popover select:open::picker-icon { rotate:180deg; }
        #codex-quota-popover select::picker(select) {
          position-area:block-end span-inline-start;
          inline-size:max(144px,anchor-size(width)); max-inline-size:calc(100vw - 16px);
          max-block-size:min(228px,50dvh); box-sizing:border-box;
          margin-block:4px; padding:4px; overflow:auto; overscroll-behavior:contain;
          border:1px solid var(--cq-border); border-radius:12px;
          color:var(--cq-ink); background:var(--p-material); box-shadow:var(--p-shadow);
          font:inherit; scrollbar-width:thin; scrollbar-color:var(--cq-border) transparent;
        }
        #codex-quota-popover select option { min-height:26px; padding:3px 8px; gap:10px; border-radius:6px; cursor:pointer; }
      #codex-quota-popover select option[hidden] { display:none; }
        #codex-quota-popover select option:checked { background:var(--cq-track); font-weight:600; }
        #codex-quota-popover select option:is(:hover,:focus-visible) { background:var(--cq-hover); }
        #codex-quota-popover select option::checkmark { order:1; margin-inline-start:auto; }
      }
      #cq-settings .cq-budget > summary::-webkit-details-marker { display:none; }
      #cq-settings .cq-budget > summary span:nth-child(2) { margin-inline-start:auto; color:var(--cq-muted); }
      #cq-settings .cq-budget > summary span:nth-child(2):empty { display:none; }
      #cq-settings .cq-budget > summary span:not(:empty) + .cq-local-detail-arrow { margin-inline-start:0; }
      #cq-local-usage .cq-local-budget-status { display:flex; align-items:center; gap:5px; margin:0 0 8px; padding:5px 8px; border:1px solid var(--cq-warning-border); border-radius:8px; color:var(--cq-warning); background:var(--cq-warning-bg); font-size:11px; }
      #cq-local-usage .cq-local-budget-status svg { flex:none; width:13px; height:13px; }
      #cq-settings .cq-local-reference summary { min-height:28px; padding:4px 0; font-size:11px; line-height:16px; }
      #cq-settings .cq-local-reference-section { margin:6px 0 12px; font-size:11px; }
      #cq-settings .cq-local-reference-plan { width:auto; min-width:0; max-width:63%; margin:0; padding:0; border:0; background:transparent; color:var(--cq-muted); font-size:11px; }
      #cq-settings .cq-reference-links > a { display:flex; align-items:center; justify-content:space-between; gap:4px; color:var(--cq-ink); text-decoration:none; }
      #cq-settings :is(.cq-modeldial-status,.cq-local-price-date) { margin-inline-start:auto; color:var(--p-ink-2); font-size:11px; text-align:right; }
      #cq-settings .cq-local-reference > summary { gap:4px; }
      #cq-settings :is(.cq-local-price-link,.cq-local-reference > summary) .cq-local-detail-arrow { margin-inline-start:0; }
      #cq-settings .cq-local-price-link .cq-local-detail-arrow { transform:none; }
      #cq-settings :is(.cq-modeldial-status,.cq-local-reference-status)[data-cq-warning] { color:var(--cq-warning); }
      #cq-settings .cq-reference-status-row { display:flex; align-items:center; justify-content:space-between; gap:8px; margin:6px 2px 0; }
      #cq-settings .cq-reference-status-row:has(.cq-local-reference-status:empty):has(.cq-reference-retry[hidden]) { display:none; }
      #cq-settings .cq-reference-status-row .cq-local-reference-status { margin:0; font-size:11px; line-height:16px; }
      #cq-settings .cq-reference-retry { flex:none; min-height:22px; padding:0 7px; border:1px solid var(--cq-border); border-radius:6px; background:var(--cq-solid); color:var(--cq-ink); font-size:10.5px; white-space:nowrap; }
      #cq-settings .cq-reference-retry:hover:not(:disabled) { background:var(--cq-hover); }
      #cq-settings .cq-reference-retry:disabled { opacity:.6; }
      #cq-settings .cq-reference-retry[hidden] { display:none; }
      #cq-settings :is(.cq-display-options,.cq-time-options,.cq-alert-options,.cq-tools,.cq-reference-links,.cq-network-card,.cq-budget,.cq-local-reference,.cq-sync-more,.cq-sync-card,.cq-sync-admin-card,.cq-sync-form-card,.cq-sync-skeleton),
      #cq-conversation-total dl { border:0; border-radius:10px; background:var(--cq-track); overflow:hidden; }
      #cq-settings :is(.cq-display-options,.cq-alert-options,.cq-tools,.cq-reference-links) { margin:0; padding:0; }
      #cq-settings .cq-tools { display:block; }
      #cq-settings :is(.cq-setting-row,.cq-tools button,.cq-tools a,.cq-reference-links > *),
      #cq-settings :is(.cq-budget,.cq-local-reference,.cq-sync-more) > summary { box-sizing:border-box; min-height:34px; width:100%; padding:0 10px; font-size:11px; line-height:16px; }
      #cq-settings .cq-tools :is(button,a) { text-align:start; color:var(--cq-ink); }
      #cq-settings .cq-tools a > span:last-child, #cq-settings .cq-tools button:disabled { color:var(--cq-muted); }
      #cq-settings .cq-release-row:has(.cq-self-update:not([hidden])) .cq-release-link { padding-inline-end:6px; }
      #cq-settings .cq-self-update-status { margin:0; padding:0 10px 8px; color:var(--cq-muted); overflow-wrap:anywhere; }
      #cq-settings .cq-self-update-status:empty { display:none; }
      #cq-settings .cq-self-update-progress:not([hidden]) + .cq-self-update-status {
        position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%); padding:0;
      }
      #cq-settings .cq-self-update-progress { padding:8px 10px; font-size:10px; line-height:1.4; color:var(--p-ink-2); font-variant-numeric:tabular-nums; }
      #cq-settings .cq-self-update-progress-head, #cq-settings .cq-self-update-steps { display:flex; justify-content:space-between; gap:6px; }
      #cq-settings .cq-self-update-progress-head { align-items:baseline; }
      #cq-settings .cq-self-update-progress-head > span:first-child { min-width:0; }
      #cq-settings .cq-self-update-bytes { white-space:nowrap; }
      #cq-settings .cq-self-update-percent { flex:none; font-weight:600; color:var(--p-ink); }
      #cq-settings .cq-self-update-track { height:5px; margin:6px 0; border-radius:999px; background:var(--p-bar); overflow:hidden; }
      #cq-settings .cq-self-update-fill {
        position:relative; height:100%; border-radius:inherit; overflow:hidden; background:var(--p-accent-solid);
        background-image:linear-gradient(90deg,transparent,color-mix(in srgb,white 14%,transparent));
      }
      #cq-settings .cq-self-update-progress[data-stage=succeeded] .cq-self-update-fill { background:var(--p-green); }
      #cq-settings .cq-self-update-steps { white-space:nowrap; font-size:9.5px; color:var(--p-ink-3); }
      #cq-settings .cq-self-update-steps [data-state=done] { color:var(--p-accent-ink); }
      #cq-settings .cq-self-update-steps [data-state=active] { color:var(--p-ink); font-weight:650; }
      @media (prefers-reduced-motion:no-preference) {
        #cq-settings :is(.cq-sync-confirm,.cq-copy,.cq-network-actions,.cq-setting-row:has([name=proxy-endpoint])) { animation:cq-settings-reveal 180ms ease-out; }
        @keyframes cq-settings-reveal { from { opacity:.3; transform:translateY(-2px); } }
        @keyframes cq-release-fade { from { opacity:.25; } to { opacity:1; } }
        #cq-settings .cq-release-row:not([hidden]), #cq-settings .cq-self-update-progress:not([hidden]),
        #cq-settings .cq-release[data-mode=succeeded] .cq-self-update-progress-head,
        #cq-settings .cq-self-update-status:not(:empty) { animation:cq-release-fade 180ms ease-out; }
        #cq-settings .cq-self-update-fill { transition:width 240ms cubic-bezier(.22,1,.36,1); }
        #cq-settings .cq-self-update-progress:not([data-stage=succeeded]) .cq-self-update-fill::after {
          content:""; position:absolute; inset:0; background:linear-gradient(105deg,transparent 20%,rgb(255 255 255 / .25),transparent 80%);
          animation:cq-update-sheen 1.8s ease-in-out infinite;
        }
        @keyframes cq-update-sheen { from { transform:translateX(-100%); } to { transform:translateX(100%); } }
      }
      @media (forced-colors:active) {
        #cq-settings .cq-self-update-track { forced-color-adjust:none; background:Canvas; outline:1px solid CanvasText; }
        #cq-settings .cq-self-update-progress[data-stage] .cq-self-update-fill { background:Highlight; }
        #cq-settings .cq-self-update-fill::after { display:none; }
        #cq-settings .cq-self-update-steps [data-state=pending] { color:GrayText; }
        #cq-settings .cq-self-update-steps [data-state=active] { text-decoration:underline; }
      }
      #cq-settings :is(.cq-display-options,.cq-alert-options,.cq-reference-links,.cq-network-card,.cq-sync-card,.cq-sync-admin-card,.cq-budget > .cq-local-detail-body) > :not([hidden]) ~ :not([hidden]) { border-top:1px solid var(--cq-s6); }
      #cq-settings :is(.cq-budget,.cq-reference-pane > .cq-local-reference,.cq-sync-more) { margin:10px 0 0; }
      #cq-settings :is(.cq-budget,.cq-local-reference,.cq-sync-more) > summary { display:flex; align-items:center; gap:6px; list-style:none; cursor:pointer; }
      #cq-settings summary:hover, #cq-settings .cq-reference-links a:hover, #cq-settings .cq-tools a:hover { background:var(--cq-hover); }
      #cq-settings :is(.cq-budget,.cq-local-reference,.cq-sync-more,.cq-tools,.cq-reference-links,.cq-alert-options) :is(summary,button,a):focus-visible { outline:2px solid var(--cq-ink); outline-offset:-2px; }
      #cq-settings :is(.cq-budget,.cq-local-reference,.cq-sync-more) > .cq-local-detail-body { border-top:1px solid var(--cq-s6); }
      #cq-settings .cq-local-reference > .cq-local-detail-body { padding:0 10px; }
      #cq-settings .cq-setting-row.cq-setting-subrow { padding-inline-start:20px; color:var(--cq-muted); }
      #cq-settings .cq-setting-row:is(button) { text-align:start; }
      #cq-settings :is(.cq-settings-feedback,pre) { margin:8px 2px 0; font-size:11px; }
      #cq-settings pre { margin-inline:0; padding:8px 10px; border-radius:10px; background:var(--cq-track); font-family:var(--cq-code-font); }
      #codex-quota-popover #cq-settings :is(.cq-setting-row,.cq-reference-links) :is(select,input:not([type=checkbox])) { min-width:0; max-width:60%; margin-inline-end:-6px; padding:0 5px; height:26px; min-height:26px; border:1px solid transparent; border-radius:6px; background:transparent; color:var(--cq-muted); text-align:end; font:inherit; }
      #codex-quota-popover #cq-settings .cq-setting-row .cq-threshold-field input { max-width:100%; margin:0; padding-inline-end:20px; }
      #cq-settings .cq-threshold-field { margin-inline-end:-6px; }
      #codex-quota-popover #cq-settings :is(.cq-setting-row,.cq-reference-links) :is(select,input:not([type=checkbox])):hover { background:var(--cq-hover); }
      #codex-quota-popover #cq-settings :is(.cq-setting-row,.cq-reference-links) :is(select,input:not([type=checkbox])):focus { background:var(--cq-solid); border-color:var(--cq-border); }
      #cq-settings .cq-network-actions button, #cq-settings .cq-sync :is([data-action=sync_now],.cq-sync-invite-bar button), #cq-local-usage .cq-local-report-actions button { display:inline-flex; align-items:center; justify-content:center; gap:4px; flex:none; white-space:nowrap; min-height:24px; height:24px; padding:0 8px; border:1px solid var(--cq-s6); border-radius:6px; color:var(--cq-ink); background:var(--cq-solid); }
      #cq-settings .cq-network-actions button:hover, #cq-settings .cq-sync :is([data-action=sync_now],.cq-sync-invite-bar button):hover, #cq-local-usage .cq-local-report-actions button:hover { background:var(--cq-hover); }
      #cq-local-usage .cq-group-usage > summary { padding:2px 0; border-radius:6px; }
      #cq-conversation-total dl > div { min-height:34px; padding:4px 10px; align-items:center; }
      #cq-conversation-total dl > div + div { margin:0; border-top:1px solid var(--cq-s6); }
      @media (forced-colors:active) {
        :is(#codex-quota-popover,#cq-conversation-total), :is(#codex-quota-popover,#cq-conversation-total)[data-cq-dark] { --cq-solid:Canvas; --cq-ink:CanvasText; --cq-muted:CanvasText; --cq-border:ButtonBorder; --cq-hover:ButtonFace; --cq-track:Canvas; --cq-warning:CanvasText; --cq-warning-bg:Canvas; --cq-warning-border:ButtonBorder; --cq-fill:Highlight; }
        #codex-quota-popover { --cq-s3:Canvas; --cq-s4:ButtonFace; --cq-s5:ButtonFace; --cq-s6:ButtonBorder; --cq-s7:ButtonBorder; --cq-s8:ButtonBorder; --cq-s10:GrayText; --cq-s11:CanvasText; --cq-s12:CanvasText; }
        #codex-quota-popover { border-color:ButtonBorder; }
        #cq-local-usage .cq-local-recent-account strong[data-cq-measured] { color:CanvasText; }
        #cq-settings .cq-sync .cq-sync-primary { color:ButtonText; background:ButtonFace; border:1px solid ButtonText; }
        #cq-settings .cq-sync-dot { forced-color-adjust:none; background:GrayText; }
        #cq-settings .cq-sync-dot[data-state=on] { background:CanvasText; }
        #cq-settings .cq-sync-dot[data-state=error] { background:LinkText; }
        :is(#cq-local-usage,#cq-settings) .cq-presence-dot { forced-color-adjust:none; background:GrayText; }
        :is(#cq-local-usage,#cq-settings) .cq-presence-dot[data-presence=active] { background:Highlight; }
        :is(#cq-local-usage,#cq-settings) .cq-presence-dot[data-presence=online] { background:Canvas; outline:1.5px solid Highlight; outline-offset:-1.5px; }
        #cq-local-usage :is(.cq-local-period-marker,.cq-interval-preset-marker), #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) i { background:Highlight; }
        #cq-local-usage :is(.cq-local-periods,.cq-interval-presets) button[aria-pressed=true], #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) button[aria-pressed=true] { color:HighlightText; forced-color-adjust:none; }
        #cq-local-usage .cq-interval-actions [type=submit], #cq-local-usage .cq-interval-actions [type=submit]:is(:hover,:active) { background:Highlight; color:HighlightText; forced-color-adjust:none; }
      }
      #codex-quota-trigger {
        position: relative; gap: 8px; font-variant-numeric: tabular-nums;
        --cq-alert-ink: var(--color-text-danger-surface, light-dark(#b42318, #ff958c));
        --cq-alert-label: var(--color-text-danger-surface, light-dark(#8f453e, #e0aaa4));
        --cq-alert-surface: var(--color-background-danger-surface, light-dark(#fbe4e1, #4a2929));
        --cq-alert-border: var(--color-border-strong, light-dark(#dca29b, #965654));
      }
      #codex-quota-trigger[data-cq-alert="recovery"] { --cq-alert-ink: var(--cq-ink); --cq-alert-label: var(--cq-muted); --cq-alert-surface: var(--cq-solid); --cq-alert-border: var(--cq-border); }
      #codex-quota-trigger > :is(.cq-trigger-plan,.cq-trigger-chevron,.cq-trigger-icon) { position: relative; z-index: 1; }
      :is(#codex-quota-trigger,#codex-quota-popover) .cq-plan-badge:is([data-cq-tier="pro"],[data-cq-tier="plus"]) { width: 30px; padding-inline: 0; text-align: center; }
      #codex-quota-trigger .cq-inline-surface { position: absolute; inset: -1px; border: 1px solid var(--cq-alert-border); border-radius: inherit; background: var(--cq-alert-surface); pointer-events: none; }
      #codex-quota-trigger .cq-inline-alert { position: absolute; height: 24px; display: flex; align-items: baseline; justify-content: space-between; overflow: hidden; pointer-events: none; z-index: 1; font-family: var(--cq-ui-font); line-height: 24px; white-space: nowrap; }
      #codex-quota-trigger .cq-inline-alert > :is(.cq-inline-label,.cq-inline-value) { position: relative; transform-origin: left center; }
      #codex-quota-trigger .cq-inline-label { font-size: 12px; font-weight: 400; color: var(--cq-alert-label); }
      #codex-quota-trigger .cq-inline-value { font-size: 14px; font-weight: 600; color: var(--cq-alert-ink); }
      #codex-quota-trigger .cq-inline-percent { margin-left: 1px; font-size: 11px; font-weight: 500; }
      #codex-quota-trigger .cq-inline-source { position: absolute; inset: 0; display: flex; align-items: center; width: 100%; height: 24px; }
      #codex-quota-trigger .cq-inline-source > * { transform-origin: left center; }
      #codex-quota-trigger[data-cq-alert-visible] > :is(.cq-trigger-copy,.cq-trigger-graphics) { visibility: hidden; }
      #codex-quota-trigger[data-cq-alert-visible]:not([data-cq-collapsed])::after { visibility: hidden; }
      #codex-quota-trigger[data-cq-collapsed][data-cq-alert-visible],
      #codex-quota-trigger[data-cq-collapsed][data-cq-placement="footer"][data-cq-alert-visible] { color: var(--cq-alert-ink); }
      #codex-quota-trigger[data-cq-collapsed][data-cq-alert="low"][data-cq-alert-visible]::after { content:"!"; display:grid; place-items:center; box-sizing:border-box; position:absolute; inset:3px 3px auto auto; width:12px; height:12px; margin:0; border:1px solid var(--cq-alert-border); border-radius:50%; background:var(--cq-alert-surface); color:var(--cq-alert-ink); font:700 9px/1 var(--cq-ui-font); text-align:center; pointer-events:none; z-index:2; }
      #codex-quota-trigger .cq-trigger-update { position:absolute; inset:3px 3px auto auto; display:grid; place-items:center; width:13px; height:13px; border-radius:50%; background:var(--p-accent-solid); color:var(--p-accent-solid-ink); outline:1.5px solid var(--cq-solid); pointer-events:none; z-index:2; }
      #codex-quota-trigger[data-cq-placement="footer"] .cq-trigger-update, #codex-quota-trigger[data-cq-collapsed][data-cq-placement="footer"][data-cq-alert="low"][data-cq-alert-visible]::after { inset:5px 5px auto auto; }
      #codex-quota-trigger .cq-trigger-update svg { display:block; width:9px; height:9px; }
      #codex-quota-trigger .cq-trigger-update[hidden], #codex-quota-trigger[data-cq-alert="low"][data-cq-alert-visible] .cq-trigger-update { display:none; }
      #codex-quota-trigger :is(.cq-inline-alert,.cq-inline-surface)[hidden] { display: none; }
      #cq-inline-announcement { position: fixed; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap; pointer-events: none; }
      @media (forced-colors: active) { #codex-quota-trigger[data-cq-alert] { --cq-alert-ink: CanvasText; --cq-alert-label: CanvasText; --cq-alert-surface: Canvas; --cq-alert-border: Highlight; } }
      #cq-refresh-message { position: fixed; inset: auto; margin: 0; width: max-content; max-width: min(280px, calc(100vw - 24px)); box-sizing: border-box; padding: 8px 10px; border: 1px solid var(--cq-border, ButtonBorder); border-radius: 8px; background: var(--cq-solid, Canvas); color: var(--cq-ink, CanvasText); font: 12px/1.5 var(--cq-ui-font); pointer-events: none; overflow-wrap: anywhere; overflow: hidden; }
      #cq-refresh-message[data-cq-summary] {
        padding: 6px 9px; border-radius: 9px; border-color: var(--p-rim);
        box-shadow: var(--p-shadow);
        font: 550 11px/1.45 var(--cq-ui-font);
        font-variant-numeric: tabular-nums; text-align: center;
      }
      #cq-refresh-message[data-cq-summary]:not([data-cq-breakdown]) > div { white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
      #cq-refresh-message[data-cq-summary]:not([data-cq-breakdown]) > :last-child { color: var(--p-ink-2); font-size: 10.5px; font-weight: 400; }
      #cq-refresh-message[data-cq-breakdown] {
        display: grid; gap: 2.5px; padding: 2.5px 7px; border-radius: 6px;
        border: 1px solid rgb(255 255 255 / .09);
        background: #202220; color: #f6f6f3;
        box-shadow: 0 4px 12px rgb(0 0 0 / .18);
        font: 450 9.5px/1.35 var(--cq-ui-font); text-align: start;
      }
      #cq-refresh-message[data-cq-dark][data-cq-breakdown] {
        background: #2b2e33; border-color: rgb(255 255 255 / .12);
        box-shadow: 0 4px 14px rgb(0 0 0 / .42);
      }
      #cq-refresh-message[data-cq-breakdown="list"] { padding: 4.5px 8px; }
      #cq-refresh-message[data-cq-breakdown] .cq-tip-row {
        display: flex; align-items: center; gap: 5px; min-width: 0; white-space: nowrap;
      }
      #cq-refresh-message[data-cq-breakdown="list"] .cq-tip-row { justify-content: space-between; gap: 10px; }
      #cq-refresh-message[data-cq-breakdown] .cq-tip-row::before {
        content: ""; flex: none; width: 5px; height: 5px; border-radius: 99px; background: var(--cq-model-color);
      }
      #cq-refresh-message[data-cq-breakdown] .cq-tip-name {
        font-weight: 550; color: inherit; overflow: hidden; text-overflow: ellipsis;
      }
      #cq-refresh-message[data-cq-breakdown="list"] .cq-tip-name { margin-inline-end: auto; }
      #cq-refresh-message[data-cq-breakdown] .cq-tip-val {
        flex: none; color: rgb(246 246 243 / .74); font-variant-numeric: tabular-nums;
      }
      @media (forced-colors: active) {
        #cq-refresh-message[data-cq-summary] { background: Canvas; color: CanvasText; border-color: CanvasText; box-shadow: none; }
        #cq-refresh-message[data-cq-summary]:not([data-cq-breakdown]) > :last-child { color: GrayText; }
        #cq-refresh-message[data-cq-breakdown] .cq-tip-row::before { forced-color-adjust: none; background: Highlight; }
        #cq-refresh-message[data-cq-breakdown] .cq-tip-val { color: GrayText; }
      }
      @media (prefers-reduced-motion: reduce) { #codex-quota-popover, #codex-quota-popover:popover-open, #codex-quota-trigger { transition: none; transform: none; } }
      @media (prefers-reduced-motion: reduce) { #codex-quota-trigger .cq-trigger-plan, #codex-quota-trigger .cq-trigger-copy, #codex-quota-trigger .cq-trigger-graphics, #codex-quota-trigger .cq-trigger-graphics > *, #codex-quota-trigger .cq-trigger-chevron { transition: none !important; } }
      @media (prefers-reduced-motion: reduce) { #codex-quota-trigger .cq-gauge-needle { transition: none; } }
      #codex-quota-popover[data-cq-instant], #codex-quota-trigger[data-cq-instant], #codex-quota-trigger[data-cq-instant] .cq-trigger-plan, #codex-quota-trigger[data-cq-instant] .cq-trigger-copy, #codex-quota-trigger[data-cq-instant] .cq-trigger-graphics, #codex-quota-trigger[data-cq-instant] .cq-trigger-graphics > *, #codex-quota-trigger[data-cq-instant] .cq-trigger-chevron { transition: none !important; }
      @media (prefers-reduced-motion: reduce) { #cq-settings .cq-switch-track, #cq-settings .cq-switch-track::after { transition: none; } }
      @media (prefers-contrast: more), (forced-colors: active) { #codex-quota-trigger, #codex-quota-trigger:is(:hover,[aria-expanded="true"]) { background: var(--cq-solid); border-color: var(--cq-border); backdrop-filter: none; box-shadow: none; } }
      @media (forced-colors: active) {
        :is(#codex-quota-trigger,#codex-quota-popover) .cq-plan-badge { background: Canvas; color: CanvasText; }
        #codex-quota-trigger, #codex-quota-popover { --cq-solid: Canvas; --cq-ink: CanvasText; --cq-muted: CanvasText; --cq-border: ButtonBorder; --cq-track: GrayText; --cq-fill: Highlight; --cq-warning: CanvasText; box-shadow: none; }
        #cq-settings .cq-switch-track { forced-color-adjust: none; background: Canvas; outline: 1px solid ButtonText; }
        #cq-settings .cq-switch-track::after { background: ButtonText; }
        #cq-settings .cq-switch input:checked + .cq-switch-track { background: Highlight; }
        #cq-settings .cq-switch input:checked + .cq-switch-track::after { background: HighlightText; }
      }

      /* Host tokens are copied to detached popovers as well as the sidebar trigger. */
      :is(#codex-quota-popover,#cq-conversation-total,#cq-refresh-message,#codex-quota-trigger,#cq-conversation-trigger) {
        --cq-ui-font:var(--font-ui-family,var(--default-font-family,-apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI Variable","PingFang SC","Microsoft YaHei UI",sans-serif));
        --cq-code-font:var(--font-code-family,ui-monospace,Consolas,monospace);
        --p-bg:var(--app-color-background-elevated-primary-opaque,var(--color-surface-elevated-secondary,var(--color-surface-card,var(--color-token-main-surface-primary,var(--p-bg-default,#ffffff)))));
        --p-ink:var(--color-text,var(--color-token-text-primary,var(--p-ink-default,#111113)));
        --p-ink-2:var(--color-text-secondary,var(--color-token-text-secondary,color-mix(in srgb,var(--p-ink) 56%,transparent)));
        --p-ink-3:var(--color-text-tertiary,color-mix(in srgb,var(--p-ink) 38%,transparent));
        --p-surface:color-mix(in srgb,var(--p-ink) var(--p-surface-strength,3.4%),transparent);
        --p-surface-hover:var(--color-background-primary-ghost-hover,color-mix(in srgb,var(--p-ink) 5.5%,transparent));
        --p-track:color-mix(in srgb,var(--p-ink) var(--p-track-strength,5.2%),transparent);
        --p-thumb:var(--color-background-segmented-form-selected,var(--p-thumb-default,var(--color-surface-card,var(--p-bg))));
        --p-line:var(--color-border,color-mix(in srgb,var(--p-ink) 7.5%,transparent));
        --p-rim:var(--color-border-overlay,var(--color-border,color-mix(in srgb,var(--p-ink) 8%,transparent)));
        --p-specular:transparent;
        --p-thumb-shadow:0 1px 2.5px rgb(0 0 0 / 0.08), 0 0.5px 1px rgb(0 0 0 / 0.04);
        --p-elevation:0 1px 2px rgb(0 0 0 / 0.04),0 10px 26px -8px rgb(0 0 0 / 0.09),0 24px 48px -18px rgb(0 0 0 / 0.08);
        --p-shadow:var(--shadow-dropdown-overlay,var(--p-elevation));
        --p-bar:color-mix(in srgb,var(--p-ink) 13%,transparent);
        --p-bar-hover:color-mix(in srgb,var(--p-ink) 25%,transparent);
        --p-bar-active:var(--p-ink);
        --p-mix-in:color-mix(in srgb,var(--p-ink) 22%,var(--p-bg));
        --p-mix-cache:color-mix(in srgb,var(--p-ink) 86%,var(--p-bg));
        --p-mix-out:color-mix(in srgb,var(--p-ink) 48%,var(--p-bg));
        --p-green:var(--color-text-success-surface,light-dark(#16a34a,#4ade80));
        --p-green-text:var(--color-text-success-surface,light-dark(#15803d,#4ade80));
        --p-green-bg:var(--color-background-success-surface,color-mix(in srgb,var(--p-green) 9%,transparent));
        --p-green-rim:var(--color-border-success-outline,color-mix(in srgb,var(--p-green) 15%,transparent));
        --p-green-glow:color-mix(in srgb,var(--p-green) 36%,transparent);
        --p-accent:var(--p-ink);
        --p-accent-ink:var(--p-green-text);
        --p-accent-bg:var(--p-green-bg);
        --p-accent-rim:var(--p-green-rim);
        --p-accent-solid:var(--p-ink);
        --p-accent-solid-ink:var(--p-bg);
        --p-switch-thumb:var(--p-bg);
        --cq-solid:var(--p-bg); --cq-ink:var(--p-ink); --cq-muted:var(--p-ink-2); --cq-track:var(--p-track);
        --cq-border:var(--p-line); --cq-hover:var(--p-surface-hover); --cq-fill:var(--p-ink);
        --cq-s4:var(--p-track); --cq-s5:var(--p-surface-hover); --cq-s6:var(--p-line);
        --cq-s7:var(--p-bar); --cq-s8:var(--p-bar); --cq-s10:var(--p-ink-3); --cq-selection:var(--p-thumb);
        --cq-warning:var(--color-text-warning-surface,light-dark(#ce2c31,#ff9592));
        --cq-warning-bg:var(--color-background-warning-surface,light-dark(#feebec,#3b1219));
        --cq-warning-border:var(--color-border-strong,light-dark(#f4a9aa,#8c333a));
        --cq-danger:var(--color-text-danger-surface,var(--cq-warning));
        --cq-danger-bg:var(--color-background-danger-surface,var(--cq-warning-bg));
      }
      :is(#codex-quota-popover,#cq-conversation-total,#cq-refresh-message,#codex-quota-trigger)[data-cq-dark] {
        --p-bg-default:#131315; --p-ink-default:#f5f5f7;
        --p-surface-strength:4.5%; --p-track-strength:6.8%;
        --p-thumb-default:color-mix(in srgb,var(--p-ink) 11%,var(--p-bg));
        --p-thumb-shadow:inset 0 1px 0 rgb(255 255 255 / 0.085), 0 1px 3px rgb(0 0 0 / 0.45);
        --p-specular:color-mix(in srgb,var(--p-ink) 7.5%,transparent);
        --p-elevation:0 2px 4px rgb(0 0 0 / 0.38),0 14px 34px -8px rgb(0 0 0 / 0.68),0 28px 56px -18px rgb(0 0 0 / 0.74);
      }
      :is(#codex-quota-popover,#codex-quota-trigger)[data-cq-custom-accent] {
        --p-accent-tint:var(--color-accent,var(--color-text-accent));
        --p-accent:var(--p-accent-tint,var(--p-ink));
        --p-accent-ink:var(--color-text-accent,var(--p-green-text));
        --p-accent-tint-bg:color-mix(in srgb,var(--p-accent-tint) 12%,transparent);
        --p-accent-tint-rim:color-mix(in srgb,var(--p-accent-tint) 25%,transparent);
        --p-accent-bg:var(--color-background-accent-soft-alpha,var(--p-accent-tint-bg,var(--p-green-bg)));
        --p-accent-rim:var(--p-accent-tint-rim,var(--p-green-rim));
      }
      @supports (color:contrast-color(white)) {
        :is(#codex-quota-popover,#codex-quota-trigger)[data-cq-custom-accent] {
          --p-accent-fill:var(--color-background-accent-solid,var(--p-accent-tint));
          --p-accent-fill-ink:contrast-color(var(--p-accent-fill));
          --p-accent-solid:var(--p-accent-fill,var(--p-ink));
          --p-accent-solid-ink:var(--p-accent-fill-ink,var(--p-bg));
          --p-switch-thumb:#fff;
        }
      }
      :is(#codex-quota-popover,#codex-quota-trigger)[data-cq-accent-solid] {
        --p-accent-solid:var(--color-background-accent-solid);
        --p-accent-solid-ink:var(--color-text-accent-solid);
        --p-switch-thumb:#fff;
      }
      #codex-quota-popover {
        --p-ease:cubic-bezier(0.22, 1, 0.36, 1);
        --p-material:var(--p-bg);
        border:1px solid var(--p-rim); border-radius:17px; background:var(--p-material); color:var(--p-ink);
        box-shadow:inset 0 1px 0 var(--p-specular), var(--p-elevation);
        backdrop-filter:none;
        font-size:11.5px; line-height:1.4; -webkit-font-smoothing:antialiased;
      }
      @media (prefers-reduced-transparency:no-preference) and (prefers-contrast:no-preference) and (forced-colors:none) {
        @supports (backdrop-filter:blur(8px)) {
          #codex-quota-popover[data-cq-blur] {
            --p-material:color-mix(in srgb,var(--p-bg) 97%,transparent);
            backdrop-filter:blur(8px);
          }
          #codex-quota-popover[data-cq-blur] select::picker(select) { backdrop-filter:blur(8px); }
        }
      }
      #cq-conversation-total { border-color:var(--p-rim); box-shadow:var(--p-shadow); }
      :is(#cq-local-usage,#cq-settings) { padding:0; font-family:var(--cq-ui-font); font-size:11.5px; line-height:1.4; }
      :is(#cq-local-usage,#cq-settings) header {
        box-sizing:border-box; min-height:34px; height:34px; align-items:center; gap:2px; padding:10px 10px 0 14px;
      }
      :is(#cq-local-usage,#cq-settings) h2 { margin:0; font-size:12px; font-weight:600; letter-spacing:-0.015em; line-height:1.4; }
      #cq-settings header { gap:4px; }
      #cq-local-usage header :is(.cq-local-refresh,.cq-settings-button), #cq-settings header button {
        display:grid; place-items:center; width:24px; height:24px; min-height:24px; padding:0;
        border-radius:7px; color:var(--p-ink-2); transition:background 140ms ease,color 140ms ease;
      }
      #cq-local-usage header .cq-local-refresh { margin-inline-start:auto; }
      #cq-local-usage header .cq-settings-button { margin-inline-start:0; }
      #cq-local-usage header :is(.cq-local-refresh,.cq-settings-button) svg, #cq-settings header button svg { width:13px; height:13px; }
      #codex-quota-popover .cq-settings-button[data-cq-update]::after {
        top:4px; right:4px; width:4.5px; height:4.5px; background:var(--p-accent);
        outline:0; box-shadow:0 0 0 1.5px var(--p-bg);
      }
      #cq-local-usage :is(.cq-local-periods,.cq-interval-presets), #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) {
        --cq-segment-inset:2px; margin:8px 12px 0; border-radius:9px; background:var(--p-track);
      }
      #cq-local-usage :is(.cq-local-periods,.cq-interval-presets) button, #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) button {
        height:22px; min-height:22px; font-size:10.5px; color:var(--p-ink-2); transition:color 180ms ease;
      }
      #cq-local-usage :is(.cq-local-periods,.cq-interval-presets) button[aria-pressed=true],
      #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) button[aria-pressed=true] { color:var(--p-ink); }
      #cq-local-usage :is(.cq-local-period-marker,.cq-interval-preset-marker), #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) i {
        border-radius:7px; background:var(--p-thumb); box-shadow:var(--p-thumb-shadow);
      }

      /* Main interval, estimate, and official measurement. */
      #cq-local-usage .cq-local-result { display:block; padding:0; }
      #cq-local-usage .cq-local-recent { position:relative; margin:0; padding:13px 14px 11px; }
      #cq-local-usage .cq-local-result > .cq-local-budget-status { margin:8px 14px 0; }
      #cq-local-usage .cq-local-interval-range { min-height:16px; margin:0 0 3px; gap:4px; }
      #cq-local-usage .cq-local-recent:has(.cq-account-sampling) .cq-local-interval-range { min-height:17px; padding-inline-end:80px; }
      #cq-local-usage .cq-range-dates {
        min-height:15px; margin:0; padding:0; font-size:10.5px; font-weight:450; line-height:15px;
        color:var(--p-ink-2); background:transparent; transition:color 140ms ease;
      }
      #cq-local-usage .cq-range-dates:hover { color:var(--p-ink); }
      #cq-local-usage .cq-range-dates svg { width:10px; height:10px; opacity:0.45; transition:opacity 140ms ease; }
      #cq-local-usage .cq-range-dates:hover svg { opacity:0.85; }
      #cq-local-usage .cq-local-recent:has(.cq-account-sampling) .cq-range-loading { display:none; }
      #cq-local-usage .cq-local-primary-estimate {
        display:flex; flex-wrap:wrap; align-items:baseline; margin:2px 0 0; max-width:100%;
        color:var(--p-ink); font-size:27px; font-weight:600; line-height:1.06; letter-spacing:-0.035em; overflow-wrap:anywhere;
      }
      #cq-local-usage .cq-local-primary-estimate > span { min-width:0; max-width:100%; }
      #cq-local-usage .cq-local-approx { font-size:16px; font-weight:400; color:var(--p-ink-3); margin-right:2px; }
      #cq-local-usage .cq-local-estimate-dash { font-weight:350; color:var(--p-ink-3); margin:0 2px; }
      #cq-local-usage .cq-local-estimate-unit { font-size:15px; font-weight:500; letter-spacing:0; color:var(--p-ink-2); margin-left:2px; }
      #cq-local-usage .cq-local-primary-estimate .cq-mini-tag { align-self:center; margin-inline-start:5px; letter-spacing:normal; white-space:nowrap; color:var(--p-ink-2); background:var(--p-bar); }
      #cq-local-usage .cq-local-primary-estimate[data-unavailable] { font-size:24px; color:var(--p-ink-3); }
      #cq-local-usage .cq-choose-reference {
        width:100%; display:flex; align-items:center; justify-content:space-between; gap:8px; margin:9px 0 0; padding:7px 10px;
        border-radius:10px; border:1px solid var(--p-line); background:var(--p-surface); color:var(--p-ink);
        text-align:start; text-decoration:none; font-size:11px; font-weight:500; line-height:1.4; transition:background 150ms ease;
      }
      #cq-local-usage .cq-choose-reference:hover { background:var(--p-surface-hover); }
      #cq-local-usage .cq-choose-reference svg { opacity:0.7; }
      #cq-local-usage .cq-local-highlight-metrics { align-items:center; gap:0 5px; margin-top:7px; font-size:11px; line-height:15px; color:var(--p-ink-2); }
      #cq-local-usage .cq-local-highlight-metrics strong { color:var(--p-ink); font-weight:600; }
      #cq-local-usage .cq-local-separator { color:var(--p-ink-3); }
      #cq-local-usage .cq-local-cost::before { content:none; }
      #cq-local-usage .cq-account-sampling > summary {
        position:absolute; inset:13px 14px auto auto; display:inline-flex; align-items:center; min-height:0;
        padding:1px 6px; border:1px solid var(--p-accent-rim); border-radius:999px; background:var(--p-accent-bg);
        color:var(--p-accent-ink); font-size:9.5px; font-weight:550; line-height:14px; white-space:nowrap;
      }
      #cq-local-usage .cq-local-recent-account strong[data-cq-measured] { color:inherit; font:inherit; }
      #cq-local-usage .cq-account-sampling > .cq-local-detail-body { padding:6px 0 0; }
      #cq-local-usage .cq-account-coverage { padding:6px 9px; border-radius:10px; background:var(--p-surface); }
      #cq-local-usage .cq-local-placeholder { padding:13px 14px 11px; }

      /* Daily totals. Each rail uses the same scale within the visible page. */
      #cq-local-usage .cq-local-daily { position:relative; margin:0; padding:0 14px 11px; }
      #cq-local-usage .cq-local-chart-heading {
        position:absolute; top:0; right:14px; display:inline-flex; align-items:center; gap:4px;
        margin:0; min-height:15px; pointer-events:auto;
      }
      #cq-local-usage .cq-local-day-models { margin:0 0 8px; border:0; }
      #cq-local-usage .cq-local-day-models > summary {
        display:block; min-height:15px; padding:0 70px 0 0; border-radius:4px;
        font-size:10px; line-height:15px; color:var(--p-ink-2);
      }
      #cq-local-usage .cq-local-daily:has(.cq-local-chart-nav:not([hidden])) .cq-local-day-models > summary { padding-inline-end:102px; }
      #cq-local-usage .cq-local-day-models[data-empty] > summary { cursor:default; }
      #cq-local-usage .cq-local-day-models[data-empty] > summary:hover { background:transparent; }
      #cq-local-usage .cq-local-day-models:not([data-empty]) > summary:hover { background:transparent; color:var(--p-ink); }
      #cq-local-usage .cq-local-day-models > .cq-local-detail-body {
        display:grid; gap:6px; margin-top:6px; padding:7px 9px; border-radius:9px; background:var(--p-surface);
      }
      #cq-local-usage .cq-local-day-models:not([open]) > .cq-local-detail-body { display:none; }
      #cq-local-usage .cq-local-day-detail {
        display:flex; flex-wrap:wrap; align-items:baseline; gap:0 4px; margin:0; padding:0;
        min-width:0; min-height:0; font-size:10px; line-height:15px; background:none; overflow:visible;
      }
      #cq-local-usage .cq-local-day-values::before { content:"·"; }
      #cq-local-usage .cq-local-chart-scale { color:var(--p-ink-3); font-size:9.5px; line-height:15px; }
      #cq-local-usage .cq-local-chart-nav { flex:none; gap:0; }
      #cq-local-usage .cq-local-chart-nav button { min-height:16px; height:16px; width:16px; padding:2px; }
      #cq-local-usage .cq-local-chart-plot { gap:4px; align-items:end; height:64px; }
      #cq-local-usage .cq-local-day { align-items:center; min-height:64px; height:64px; gap:4px; padding:0; }
      #cq-local-usage .cq-local-day-rail { height:44px; border-bottom:1px solid var(--p-line); padding-bottom:3px; }
      #cq-local-usage .cq-local-day-bar { width:12px; border-radius:3.5px; background:var(--p-bar); transition:background 160ms ease; }
      #cq-local-usage .cq-local-day:not([data-future],[aria-pressed=true]):hover .cq-local-day-bar { background:var(--p-bar-hover); }
      #cq-local-usage .cq-local-day[aria-pressed=true] .cq-local-day-bar { outline:0; background:var(--p-bar-active); }
      #cq-local-usage .cq-local-day:is([data-future],[data-no-record]) .cq-local-day-bar { width:7px; border-radius:99px; }
      #cq-local-usage .cq-local-day[data-future] .cq-local-day-bar { height:2px !important; background:var(--p-line); }
      #cq-local-usage .cq-local-day[data-no-record] .cq-local-day-rail::before { content:none; }
      #cq-local-usage .cq-local-day-label, #cq-local-usage .cq-local-day[data-future] .cq-local-day-label {
        height:13px; font-size:9.5px; line-height:13px; color:var(--p-ink-3); transition:color 160ms ease;
      }
      #cq-local-usage .cq-local-day[aria-pressed=true] .cq-local-day-label { color:var(--p-ink); }

      /* Inset usage and membership rows. */
      #cq-local-usage .rows { padding:0 10px 10px; }
      #cq-local-usage .inset-group { overflow:hidden; border-radius:11px; background:var(--p-surface); }
      #cq-local-usage .inset-group > details { position:relative; margin:0; border:0; }
      #cq-local-usage .inset-group > details + details::before {
        content:""; position:absolute; top:0; left:10px; right:0; height:1px; background:var(--p-line); pointer-events:none;
      }
      #cq-local-usage .inset-group > details > summary {
        display:flex; align-items:center; justify-content:space-between; gap:8px; min-height:31px; margin:0;
        padding:0 10px; border-radius:0; font-size:11px; font-weight:500; color:var(--p-ink); transition:background 140ms ease;
      }
      #cq-local-usage .inset-group > details > summary:focus-visible { outline-offset:-2px; }
      #cq-local-usage :is(.cq-local-details-action,.cq-group-total) { gap:4px; color:var(--p-ink-2); font-size:10px; font-weight:450; }
      #cq-local-usage .cq-group-total { display:inline-flex; align-items:center; }
      :is(#cq-local-usage,#cq-settings) .cq-local-detail-arrow { color:var(--p-ink-3); width:10.5px; height:10.5px; flex:none; }
      #cq-local-usage summary .cq-local-detail-arrow, #cq-settings summary .cq-local-detail-arrow,
      #cq-local-usage .cq-choose-reference .cq-local-detail-arrow { transform:none; }
      #cq-local-usage details[open] > summary .cq-local-detail-arrow, #cq-settings details[open] > summary .cq-local-detail-arrow { transform:rotate(90deg); }
      #cq-local-usage .inset-group > details > .cq-local-detail-body {
        display:flex; flex-direction:column; gap:8px; padding:2px 10px 10px;
        border:0; border-top:1px solid var(--p-line); border-radius:0; background:none; overflow:visible;
      }
      #cq-local-usage .inset-group > details:not([open]) > .cq-local-detail-body { display:none; }
      #cq-local-usage .cq-local-usage-group { margin:0; background:none; }
      #cq-local-usage .cq-local-composition-track { height:4px; gap:2px; margin:6px 0 8px; border-radius:99px; background:none; }
      #cq-local-usage .cq-local-composition-track i { border-radius:2px; box-shadow:none; }
      #cq-local-usage .cq-local-composition-track [data-kind=input], #cq-local-usage [data-composition-kind=input] dt::before { background:var(--p-mix-in); }
      #cq-local-usage .cq-local-composition-track [data-kind=cache], #cq-local-usage [data-composition-kind=cache] dt::before { background:var(--p-mix-cache); }
      #cq-local-usage .cq-local-composition-track [data-kind=output], #cq-local-usage [data-composition-kind=output] dt::before { background:var(--p-mix-out); }
      #cq-local-usage .cq-local-composition-values { display:flex; justify-content:space-between; gap:6px; margin:0; }
      #cq-local-usage .cq-local-composition-values > div { display:flex; flex-wrap:wrap; align-items:center; gap:0 4px; margin:0; padding:0; border:0; }
      #cq-local-usage .cq-local-composition-values :is(dt,dd) { font-size:9.5px; line-height:13px; }
      #cq-local-usage .cq-local-composition-values dt::before { width:4.5px; height:4.5px; border-radius:50%; box-shadow:none; }
      #cq-local-usage .cq-local-models { display:grid; gap:6px; padding-top:6px; border-top:1px solid var(--p-line); }
      #cq-local-usage .cq-local-model { grid-template-columns:minmax(0,1fr) auto; gap:3px 6px; padding:0; font-size:10.5px; line-height:1.4; }
      #cq-local-usage .cq-local-model-name { color:var(--p-ink); font-weight:500; }
      #cq-local-usage .cq-local-model-value { color:var(--p-ink-2); font-size:10px; font-weight:400; }
      #cq-local-usage .cq-local-model-track { height:2.5px; border-radius:99px; background:var(--p-line); }
      #cq-local-usage .cq-local-model-track i { background:var(--p-ink); opacity:0.72; }
      #cq-local-usage .cq-local-detail-foot {
        display:flex; flex-wrap:wrap; align-items:flex-start; justify-content:space-between; gap:4px;
        padding-top:6px; border-top:1px solid var(--p-line); color:var(--p-ink-2); font-size:9.5px;
      }
      #cq-local-usage .cq-local-credits { margin:0; padding:2px 0; background:none; }
      #cq-local-usage .cq-official-usage-link { color:var(--p-ink-2); text-decoration:none; }
      #cq-local-usage .cq-official-usage-link:hover { text-decoration:underline; }
      #cq-local-usage .cq-local-report-actions button {
        min-height:0; height:auto; padding:2.5px 6px; border:0; border-radius:5px;
        background:var(--p-track); color:var(--p-ink-2); font-size:9.5px; font-weight:500; transition:background 140ms ease,color 140ms ease;
      }
      #cq-local-usage .cq-local-report-actions button:hover { color:var(--p-ink); background:var(--p-surface-hover); }
      #cq-local-usage .cq-local-log-quota, :is(#cq-local-usage,#cq-settings) .cq-local-issues { margin:0; }
      #cq-local-usage .cq-local-result > :is(.cq-local-log-quota,.cq-local-issues) { margin-inline:14px; }

      #cq-local-usage .cq-group-drawer { display:flex; flex-direction:column; gap:8px; padding-top:6px; border:0; border-radius:0; background:none; }
      #cq-local-usage .cq-group-drawer > :not([hidden]) ~ :not([hidden]) { border-top:0; }
      #cq-local-usage .cq-group-drawer > :is(.cq-group-more,.cq-group-reconciliation) { border-top:1px solid var(--p-line); }
      #cq-local-usage .cq-group-legend { display:flex; flex-wrap:wrap; align-items:center; gap:2px 7px; padding-bottom:6px; border-bottom:1px solid var(--p-line); }
      #cq-local-usage .cq-group-legend:is([data-measuring],[data-collapsed]) { flex-wrap:nowrap; overflow:hidden; }
      #cq-local-usage .cq-group-legend[data-measuring] button { flex:none; max-width:none; }
      #cq-local-usage .cq-group-legend[data-collapsed] button { flex:0 1 auto; }
      #cq-local-usage .cq-group-legend[data-collapsed] .cq-group-legend-more { flex:none; }
      #cq-local-usage .cq-group-legend button { min-width:0; max-width:100%; min-height:15px; padding:0; gap:3.5px; border-radius:3px; color:var(--p-ink-2); font-size:9.5px; line-height:1.35; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; transition:color 140ms ease,opacity 140ms ease,background 140ms ease; }
      #cq-local-usage .cq-group-legend button:is(:hover,:focus-visible) { color:var(--p-ink); }
      #cq-local-usage .cq-group-legend button[data-dimmed] { opacity:0.42; }
      #cq-local-usage .cq-group-legend button::before { content:""; flex:none; width:5px; height:5px; border-radius:99px; background:var(--cq-model-color); }
      #cq-local-usage .cq-group-legend .cq-group-legend-more { flex:none; padding:0 5px; border-radius:99px; background:var(--p-track); color:var(--p-ink-2); font-size:9px; font-weight:500; font-variant-numeric:tabular-nums; }
      #cq-local-usage .cq-group-legend .cq-group-legend-more::before { display:none; }
      #cq-local-usage .cq-group-legend .cq-group-legend-more[data-has-dot]::before { display:block; background:var(--cq-model-color); }
      #cq-local-usage .cq-group-legend .cq-group-legend-more:is(:hover,:focus-visible) { background:var(--p-surface-hover); color:var(--p-ink); }
      #cq-local-usage .cq-group-member { display:grid; gap:3px; padding:0; color:var(--p-ink); }
      #cq-local-usage .cq-group-heading { align-items:center; font-size:10.5px; line-height:1.35; }
      #cq-local-usage .cq-group-heading > span { min-width:0; font-weight:500; overflow-wrap:anywhere; }
      #cq-local-usage .cq-group-heading strong { font-size:10.5px; font-weight:600; }
      #cq-local-usage .cq-group-member[data-empty] .cq-group-heading strong { color:var(--p-ink-3); font-size:10px; font-weight:450; }
      #cq-local-usage .cq-group-meta { font-size:9.5px; line-height:1.3; color:var(--p-ink-2); }
      #cq-local-usage .cq-group-member[data-empty] .cq-group-meta { color:var(--p-ink-3); }
      #cq-local-usage .cq-group-track { height:4px; background:var(--p-line); border-radius:99px; overflow:hidden; }
      #cq-local-usage .cq-group-track:focus-visible { outline:2px solid var(--p-ink); outline-offset:1px; }
      #cq-local-usage .cq-group-track > i { display:flex; align-items:stretch; gap:1px; height:100%; border-radius:inherit; overflow:hidden; background:transparent; }
      #cq-local-usage .cq-group-track > i:is([data-density=tight],[data-density=compact]) { gap:0; }
      #cq-local-usage .cq-group-track > i:empty { background:var(--p-ink); }
      #cq-local-usage .cq-group-member:has(.cq-presence-dot[data-presence=offline]) .cq-group-track > i { opacity:0.72; }
      #cq-local-usage .cq-group-seg { flex-basis:0; background:var(--cq-model-color); transition:opacity 140ms ease; }
      #cq-local-usage .cq-group-seg:not(:only-child) { min-width:2px; }
      #cq-local-usage .cq-group-track > i[data-density=compact] > .cq-group-seg { min-width:0; }
      #cq-local-usage .cq-group-seg[data-dimmed] { opacity:0.26; }
      #cq-local-usage .cq-group-track:has(.cq-group-seg:hover) .cq-group-seg:not(:hover) { opacity:0.42; }
      #cq-local-usage .cq-group-usage .cq-mini-tag { padding:0.5px 4px; font-size:8.5px; font-weight:500; border-radius:4px; }
      #cq-local-usage .cq-group-drawer .cq-group-reconciliation { padding:6px 0 0; font-size:9.5px; color:var(--p-ink-3); }
      :is(#cq-local-usage,#cq-settings) .cq-presence-dot {
        width:5px; height:5px; margin-inline-end:5px; background:var(--p-ink-3); --cq-presence-glow:var(--p-green-glow);
      }
      :is(#cq-local-usage,#cq-settings,#codex-quota-popover[data-cq-dark]) .cq-presence-dot[data-presence=active] { background:var(--p-green); }
      :is(#cq-local-usage,#cq-settings,#codex-quota-popover[data-cq-dark]) .cq-presence-dot[data-presence=online] {
        background:color-mix(in srgb,var(--p-green) 52%,var(--p-bg));
      }
      #codex-quota-popover .cq-group-meta [data-presence=active] { color:var(--p-green-text); font-weight:500; }

      /* Settings and interval editor use the same inset groups. */
      #cq-settings .cq-settings-body { padding:10px 12px 12px; }
      #cq-settings .cq-sync-card { margin-top:8px; }
      #cq-settings .cq-sync-admin-fold > summary { display:flex; align-items:center; gap:5px; min-height:24px; margin:5px 0 2px; padding:0 4px; list-style:none; cursor:pointer; font-size:10px; font-weight:550; color:var(--p-ink-3); }
      #cq-settings .cq-sync-admin-fold > summary span { margin-inline-end:auto; }
      #cq-settings .cq-sync-admin-fold > summary .cq-local-detail-arrow { margin-inline-start:0; }
      #cq-settings .cq-sync-member { min-height:31px; padding:0 10px; }
      #cq-settings .cq-sync-member > small { margin-inline-start:auto; text-align:end; }
      #cq-settings .cq-sync-member > small[data-presence=active] { color:var(--p-green-text); }
      #cq-settings :is(.cq-general-pane,.cq-alert-pane,.cq-more-pane,.cq-reference-pane) { display:flex; flex-direction:column; gap:8px; }
      #cq-settings h3 {
        min-height:0; margin:2px 0 -3px; padding:0 4px; color:var(--p-ink-3); font-size:9.5px; font-weight:550; line-height:1.4;
      }
      #cq-settings :is(.cq-display-options,.cq-time-options,.cq-alert-options,.cq-tools,.cq-reference-links,.cq-network-card,.cq-budget,.cq-local-reference,.cq-sync-more,.cq-sync-card,.cq-sync-admin-card,.cq-sync-form-card,.cq-sync-skeleton) {
        background:var(--p-surface); border-radius:11px;
      }
      #cq-settings :is(.cq-setting-row,.cq-tools button,.cq-tools a,.cq-reference-links > *,.cq-budget > summary,.cq-local-reference > summary,.cq-sync-more > summary) {
        min-height:31px; padding:0 10px; color:var(--p-ink); font-size:11px; line-height:1.4;
      }
      #cq-settings .cq-setting-row.cq-setting-subrow { padding-inline-start:10px; color:var(--p-ink); }
      #cq-settings :is(.cq-display-options,.cq-alert-options,.cq-reference-links,.cq-network-card,.cq-sync-card,.cq-sync-admin-card,.cq-budget > .cq-local-detail-body) > :not([hidden]) ~ :not([hidden]) {
        position:relative; border-top:0;
      }
      #cq-settings :is(.cq-display-options,.cq-alert-options,.cq-reference-links,.cq-network-card,.cq-sync-card,.cq-sync-admin-card,.cq-budget > .cq-local-detail-body) > :not([hidden]) ~ :not([hidden])::before {
        content:""; position:absolute; top:0; left:10px; right:0; height:1px; background:var(--p-line); pointer-events:none;
      }
      #cq-settings :is(.cq-budget,.cq-reference-links > .cq-local-reference) { margin:0; }
      #cq-settings .cq-reference-links > .cq-local-reference { padding:0; border-radius:0; background:none; }
      #cq-settings .cq-reference-links > .cq-local-reference > summary { color:var(--p-ink); }
      #cq-settings :is(.cq-network,.cq-reference-pane) h3 { margin-top:2px; }
      #cq-settings .cq-network-card { margin-top:5px; }
      #cq-settings .cq-network-card .cq-network-hint { padding:0 10px 7px; font-size:10px; color:var(--p-ink-3); text-wrap:pretty; }
      #cq-settings .cq-network .cq-network-card > .cq-network-hint::before { display:none; }
      #cq-settings .cq-switch, #cq-settings .cq-sync .cq-switch { width:28px; height:16px; }
      #cq-settings .cq-switch-track { background:var(--p-bar); transition:background 160ms ease; }
      #cq-settings .cq-switch-track::after { width:12px; height:12px; box-shadow:0 0 0 .5px rgb(0 0 0 / 0.18),0 1px 2px rgb(0 0 0 / 0.22); transition:transform 160ms var(--p-ease); }
      #cq-settings :is(.cq-switch,.cq-sync .cq-switch) input:checked + .cq-switch-track::after { transform:translateX(12px); }
      #cq-settings .cq-release { border-radius:11px; background:var(--p-surface); }
      #cq-settings .cq-release-row { position:relative; display:flex; align-items:center; justify-content:space-between; gap:6px; padding:8px 10px; }
      #cq-settings .cq-release-link { display:grid; min-width:0; gap:1px; color:var(--p-ink); text-decoration:none; }
      #cq-settings .cq-release-link > span:first-child { font-size:11px; font-weight:600; }
      #cq-settings .cq-release-link > span:last-child { font-size:9.5px; color:var(--p-ink-2); overflow-wrap:anywhere; }
      #cq-settings .cq-release-row :is(.cq-check-release,.cq-self-update) {
        display:flex; align-items:center; gap:4px; flex:none; min-height:22px; padding:3.5px 9px; border-radius:999px;
        background:var(--p-accent-solid); color:var(--p-accent-solid-ink); font-size:10px; font-weight:550; white-space:nowrap;
      }
      #cq-settings .cq-release-row button[hidden] { display:none; }
      #cq-settings .cq-release-row .cq-check-release[data-cq-secondary] {
        position:absolute; right:9px; bottom:0; min-height:12px; padding:0 2px;
        background:var(--p-surface); color:var(--p-ink-2); font-size:8.5px; opacity:0;
      }
      #cq-settings .cq-release:is(:hover,:focus-within) .cq-check-release[data-cq-secondary] { opacity:1; }
      #cq-settings .cq-release > [hidden] { display:none; }
      #cq-settings .cq-network-actions:has(p:empty):has(button[hidden]) { display:none; }
      #cq-settings .cq-release-row button:disabled { opacity:.8; }
      #cq-settings .cq-connection-card { overflow:hidden; border-radius:11px; background:var(--p-surface); }
      #cq-settings .cq-connection-card :is(.cq-network-card,.cq-tools) { border-radius:0; background:transparent; margin:0; }
      #cq-settings .cq-connection-card .cq-tools { position:relative; border:0; }
      #cq-settings .cq-doctor { display:flex; align-items:center; justify-content:space-between; gap:8px; }
      #cq-settings .cq-doctor svg { transform:none; }
      @supports (appearance:base-select) and selector(::picker(select)) {
        #cq-settings select::picker-icon {
          content:""; width:5px; height:5px; border:solid var(--p-ink-3); border-width:1px 1px 0 0; rotate:45deg;
        }
        #cq-settings select:open::picker-icon { rotate:135deg; }
      }
      #cq-settings .cq-sync .cq-setting-row:has([name=sync-nickname]) { color:var(--p-ink); }
      #cq-settings .cq-sync input[name=sync-nickname] { color:var(--p-ink-2); text-align:end; }
      #cq-settings .cq-sync input[name=sync-nickname]:focus { color:var(--p-ink); }
      #cq-settings .cq-connection-card .cq-tools::before { content:""; position:absolute; top:0; left:10px; right:0; height:1px; background:var(--p-line); }
      #cq-local-usage .cq-interval-controls { margin:8px 12px 10px; padding:0; border:0; border-radius:0; background:transparent; }
      #cq-local-usage .cq-interval-endpoints { border-radius:11px; background:var(--p-surface); }
      #cq-local-usage .cq-interval-controls input[type=text]:focus-visible {
        outline:0; border-radius:6px; background:var(--p-bg);
        box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--p-ink) 30%,transparent);
      }
      #cq-local-usage .cq-interval-presets { margin-inline:0; }
      #cq-local-usage .cq-local-calendar { border-radius:12px; background:var(--p-bg); border-color:var(--p-line); }
      @media (prefers-reduced-motion:reduce) {
        #codex-quota-popover *, #codex-quota-popover *::before, #codex-quota-popover *::after {
          transition:none !important; animation:none !important;
        }
      }
      @media (prefers-contrast:more) {
        :is(#codex-quota-popover,#cq-conversation-total,#cq-refresh-message,#codex-quota-trigger) {
          --p-ink-2:var(--p-ink); --p-ink-3:var(--p-ink); --p-line:var(--p-ink); --p-rim:var(--p-ink);
        }
      }
      @media (forced-colors:active) {
        :is(#codex-quota-popover,#cq-conversation-total,#cq-refresh-message,#codex-quota-trigger),
        :is(#codex-quota-popover,#cq-conversation-total,#cq-refresh-message,#codex-quota-trigger):is([data-cq-dark],[data-cq-custom-accent],[data-cq-accent-solid]) {
          --p-bg:Canvas; --p-ink:CanvasText; --p-ink-2:CanvasText; --p-ink-3:GrayText; --p-rim:ButtonBorder;
          --p-line:ButtonBorder; --p-surface:Canvas; --p-surface-hover:ButtonFace; --p-track:Canvas;
          --p-thumb:Highlight; --p-thumb-shadow:none; --p-bar:GrayText; --p-bar-hover:CanvasText; --p-bar-active:Highlight;
          --p-green-text:CanvasText; --p-green-bg:Canvas; --p-green-rim:ButtonBorder;
          --p-accent:Highlight; --p-accent-ink:CanvasText; --p-accent-bg:Canvas; --p-accent-rim:ButtonBorder;
          --p-accent-solid:Highlight; --p-accent-solid-ink:HighlightText;
          --cq-warning:CanvasText; --cq-warning-bg:Canvas; --cq-warning-border:ButtonBorder;
          --cq-danger:CanvasText; --cq-danger-bg:Canvas;
          --p-mix-in:CanvasText; --p-mix-cache:Highlight; --p-mix-out:GrayText;
          box-shadow:none;
        }
        #cq-local-usage :is(.cq-local-period-marker,.cq-interval-preset-marker,.cq-local-day-bar,.cq-local-composition-track i),
        #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) i { forced-color-adjust:none; }
        #cq-local-usage :is(.cq-local-period-marker,.cq-interval-preset-marker),
        #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) i { background:Highlight; }
        #cq-local-usage :is(.cq-local-periods,.cq-interval-presets) button[aria-pressed=true],
        #cq-settings :is(.cq-settings-tabs,.cq-sync-modes) button[aria-pressed=true] { color:HighlightText; }
        #cq-local-usage .inset-group, #cq-settings .cq-release { outline:1px solid ButtonBorder; outline-offset:-1px; }
        #cq-local-usage .cq-group-track { forced-color-adjust:none; background:Canvas; outline:1px solid ButtonBorder; }
        #cq-local-usage .cq-group-member:has(.cq-presence-dot[data-presence=offline]) .cq-group-track > i { opacity:1; }
        #cq-local-usage .cq-group-legend button::before { forced-color-adjust:none; background:Highlight; }
        #cq-local-usage .cq-group-legend .cq-group-legend-more { outline:1px solid ButtonBorder; }
        #cq-local-usage .cq-local-model-track i, #cq-local-usage .cq-group-track > i:empty, #cq-local-usage .cq-group-seg { background:Highlight; opacity:1; }
        #cq-settings .cq-release-row :is(.cq-check-release,.cq-self-update) { forced-color-adjust:none; background:Highlight; color:HighlightText; }
        #cq-settings .cq-sync .cq-sync-primary { forced-color-adjust:none; }
        #cq-settings .cq-release-row button:disabled { background:ButtonFace; color:GrayText; opacity:1; outline:1px solid GrayText; }
        #cq-settings .cq-switch-track { background:Canvas; }
        #cq-settings .cq-switch-track::after { background:ButtonText; }
        #cq-settings .cq-switch input:checked + .cq-switch-track { background:Highlight; }
        #cq-settings .cq-switch input:checked + .cq-switch-track::after { background:HighlightText; box-shadow:none; }
        #codex-quota-trigger .cq-trigger-update { forced-color-adjust:none; }
        #codex-quota-popover .cq-settings-button[data-cq-update]::after { background:Highlight; outline:1px solid Canvas; }
        #cq-local-usage .cq-interval-controls input[type=text]:focus-visible { outline:2px solid Highlight; outline-offset:-2px; box-shadow:none; }
      }
    `;
  const ensureStyle = () => {
    const style = document.getElementById(styleId) || document.createElement("style");
    if (style.isConnected && style.dataset.cqBuild === __codexQuotaBuild.hash) return;
    style.textContent = styleCss;
    style.dataset.cqBuild = __codexQuotaBuild.hash;
    if (!style.isConnected) { style.id = styleId; document.head.append(style); }
  };


  const formatPercent = (value) => String(Number(value.toFixed(2)));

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
    const label = reason === "server" ? words("官方要求等待", "Server cooldown") : reason === "network" ? words("网络故障", "Network error") : words("官方额度暂不可用", "Official quota unavailable");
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
    if (!requestId || disposed) return;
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
    const requestId = `${requestEpoch}-${++requestSequence}`;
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
    if (disposed || !Number.isSafeInteger(generation) || generation <= (globalThis.__codexQuotaNetworkGeneration || 0)) return;
    globalThis.__codexQuotaNetworkGeneration = generation;
    if (localOnly || globalThis.__codexQuotaOfficialRetryReason !== "network") return;
    globalThis.__codexQuotaOfficialCooldownUntil = 0;
    globalThis.__codexQuotaOfficialNextAutoAttemptAt = Date.now();
    syncQuotaRetry();
    scheduleAutoRefresh();
  };

  globalThis.__codexQuotaUpdateOfficial = (data, requestId) => {
    if (!acceptQuotaResponse("official", requestId)) return;
    const previousTurnPlan = globalThis.__codexQuotaOfficialPayload?.planName;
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
      if (previousTurnPlan !== data.planName) {
        resetTurnUsage();
        const local = document.getElementById("cq-local-usage");
        if (data.planName && local?.querySelector(".cq-local-result")?.dataset.loaded === "true" &&
            !localUsageBaselines.size && !localApiBaselines.size && local.querySelector(".cq-local-result").getAttribute("aria-busy") !== "true")
          requestLocalUsage(local);
      }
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
      sparkbarResetScope = null;
      installLayout();
    }
    if (!localOnly && previousTurnPlan !== globalThis.__codexQuotaOfficialPayload?.planName) warmSparkbar();
    scheduleAutoRefresh();
  };

  // These anchors are from the installed host shell, not the offline prototype.
  const railSelector = 'nav[data-app-navigation-rail="true"]';
  const sidebarRootSelector = '[data-sidebar-navigation-root="true"]';
  const footerSelector = '.relative.z-20.shrink-0';
  const footerControlsSelector = '.h-toolbar > .flex.items-center[class~="empty:hidden"]';
  let anchors = null;
  const localPopoverMinWidth = 252;
  let profileMenuWidth = localPopoverMinWidth;
  let quotaShell = null;
  const clipsOverflow = value => /^(hidden|clip|scroll|auto)$/.test(value);
  const clipsPaint = style => /\b(?:paint|content|strict)\b/.test(style.contain);
  const visibleRect = (node) => {
    if (!(node instanceof Element) || !node.isConnected || !node.getClientRects().length) return null;
    const rect = node.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || rect.right <= 0 || rect.bottom <= 0 || rect.left >= innerWidth || rect.top >= innerHeight) return null;
    let left = Math.max(0, rect.left), right = Math.min(innerWidth, rect.right);
    let top = Math.max(0, rect.top), bottom = Math.min(innerHeight, rect.bottom);
    for (let parent = node; parent; parent = parent.parentElement) {
      const style = getComputedStyle(parent);
      if (parent.hidden || parent.inert || style.display === "none" || style.visibility !== "visible" || Number(style.opacity) === 0) return null;
      // The host can collapse by clipping a still full-width sidebar.
      const paintClipped = clipsPaint(style);
      if (parent !== node && style.display !== "contents" && (paintClipped || clipsOverflow(style.overflowX) || clipsOverflow(style.overflowY))) {
        const box = parent.getBoundingClientRect();
        const scaleX = parent.offsetWidth ? box.width / parent.offsetWidth : 1;
        const scaleY = parent.offsetHeight ? box.height / parent.offsetHeight : 1;
        if (paintClipped || clipsOverflow(style.overflowX)) {
          const edge = box.left + parent.clientLeft * scaleX;
          left = Math.max(left, edge); right = Math.min(right, edge + parent.clientWidth * scaleX);
        }
        if (paintClipped || clipsOverflow(style.overflowY)) {
          const edge = box.top + parent.clientTop * scaleY;
          top = Math.max(top, edge); bottom = Math.min(bottom, edge + parent.clientHeight * scaleY);
        }
        if (right - left < 1 || bottom - top < 1) return null;
      }
    }
    return right - left >= 1 && bottom - top >= 1 ? {left, right, top, bottom, width: right - left, height: bottom - top} : null;
  };
  const visible = node => Boolean(visibleRect(node));
  const findUnifiedSidebarAnchors = () => {
    for (const host of document.querySelectorAll(sidebarRootSelector)) {
      if (host.closest('[data-app-shell-sidebar-open="false"]') || !visible(host)) continue;
      for (const footer of host.querySelectorAll(footerSelector)) {
        const stack = footer.querySelector(footerControlsSelector);
        if (!stack || !visible(stack.parentElement)) continue;
        const profile = stack.previousElementSibling?.querySelector('.sidebar-item button');
        const official = [...stack.querySelectorAll('button[aria-haspopup="menu"]')].find(button => visible(button) &&
          (button.matches('[data-color="secondary"][data-variant="ghost"][data-pill][data-size="xl"][data-uniform]') ||
            button.querySelector('svg path[pathLength="100"]')));
        if (!official && !visible(profile)) continue;
        return {placement: "footer", host, footer, stack, profile, official};
      }
    }
    return null;
  };
  const findAnchors = () => {
    const footer = findUnifiedSidebarAnchors();
    if (footer) return footer;
    const rail = [...document.querySelectorAll(railSelector)].find(visible);
    if (!rail) return null;
    const stack = rail.querySelector(':scope > div.relative.shrink-0.w-9 > div.flex.items-center.flex-col');
    const profiles = [...(stack?.querySelectorAll('.sidebar-item button') || [])].filter(visible);
    if (profiles.length !== 1) return null;
    const [profile] = profiles;
    const avatar = [...profile.querySelectorAll('img.rounded-full, span.rounded-full, svg')].find(visible);
    if (!avatar) return null;
    // The native meter's SVG contract is independent of language and generated classes.
    const official = [...stack.querySelectorAll('button[aria-haspopup="menu"]')].find(button =>
      button !== profile && button.id !== "codex-quota-trigger" && visible(button) &&
      Boolean(button.querySelector('svg path[pathLength="100"]')));
    if (profile.getAttribute("aria-expanded") === "true") {
      const menu = document.getElementById(profile.getAttribute("aria-controls"));
      if (menu?.matches('[role="menu"]') && menu.getAttribute("aria-labelledby") === profile.id && menu.offsetWidth > 0) {
        // Layout width excludes scaling from the host menu's entrance animation.
        profileMenuWidth = menu.offsetWidth;
      }
    }
    return {placement: "rail", host: rail, avatar, stack, profile, official};
  };
  const positionPopover = () => {
    const popup = quotaShell?.popup, trigger = quotaShell?.trigger;
    if (paneMotion || localLayout || !popup?.matches(":popover-open") || !visible(trigger)) { syncInlineAlert(); return; }
    const rect = trigger.getBoundingClientRect();
    const footer = anchors?.placement === "footer";
    popup.style.width = (footer ? localPopoverMinWidth : Math.max(localPopoverMinWidth, profileMenuWidth)) + "px";
    popup.style.maxWidth = "none";
    const cssWidth = parseFloat(getComputedStyle(popup).width);
    // Client rectangles include CSS zoom; fixed-position styles use unscaled CSS units.
    const scale = cssWidth && popup.getBoundingClientRect().width/cssWidth || 1;
    const anchorScale = trigger.offsetWidth && rect.width/trigger.offsetWidth || scale;
    popup.style.maxWidth = Math.max(0,(innerWidth - 24)/scale) + "px";
    popup.querySelector(".cq-group-usage[open]")?.cqFitLegend?.();
    const width = popup.getBoundingClientRect().width;
    const bottom = footer ? rect.top - 8 * Math.max(anchorScale, scale) : Math.min(innerHeight - 12,rect.bottom);
    const availableHeight = Math.max(0, (footer ? bottom - 12 : innerHeight - 24) / scale);
    popup.style.maxHeight = availableHeight + "px";
    popup.style.setProperty("--cq-available-height", availableHeight + "px");
    const preferredLeft = footer
      ? Math.max(anchors.host.getBoundingClientRect().left + 10 * anchorScale, rect.right + 8 * anchorScale - width)
      : rect.right + 4 * anchorScale;
    popup.style.left = Math.max(12, Math.min(innerWidth - width - 12, preferredLeft)) / scale + "px";
    popup.style.top = Math.max(12, bottom - popup.getBoundingClientRect().height) / scale + "px";
    popup.style.setProperty("--cq-control-right","8px");
    syncReleaseUI(); syncInlineAlert();
  };
  const finishSharedPopover = () => {
    const state=sharedPopover;
    if(!state)return;
    sharedPopover=null;
    for(const animation of state.animations || []) {animation.onfinish=null;animation.cancel();}
    const popup=quotaShell.popup;
    for(const name of ["transform","opacity"]) popup.style.removeProperty(name);
    popup.removeAttribute("data-cq-rail-motion");
    positionPopover();
  };

  // Both navigation paths share one sampled spring and the browser's animation clock.
  const playSpring = (state, target, complete) => {
    const elapsed = Number(state.animations?.[0]?.currentTime || 0);
    const current = state.generator ? state.generator.next(elapsed).value : state.initial;
    const velocity = state.generator ? state.generator.velocity(elapsed) : state.velocity || 0;
    for (const animation of state.animations || []) { animation.onfinish = null; animation.cancel(); }
    const generator = spring({keyframes: [current, target], velocity,
      stiffness: 420, damping: 42, mass: 1, restDelta: .001, restSpeed: .01});
    const samples = [];
    for (let time = 0; ; time += 1000 / 120) {
      const sample = generator.next(time);
      samples.push({time, value: sample.value});
      if (sample.done && time > 0) break;
    }
    const duration = samples.at(-1).time, tracks = new Map();
    for (const sample of samples) {
      for (const [element, frame] of state.framesAt(sample.value)) {
        if (!tracks.has(element)) tracks.set(element, []);
        tracks.get(element).push({...frame, offset: sample.time / duration});
      }
    }
    const startTime = document.timeline.currentTime;
    state.generator = generator;
    state.animations = [...tracks].flatMap(([element, keyframes]) =>
      Object.keys(keyframes[0]).filter(property => property !== "offset").map(property => {
        // Isolate transform/opacity from paint-only properties so they can be composited.
        const animation = element.animate(keyframes.map(frame => ({[property]: frame[property], offset: frame.offset})),
          {duration, fill: "both", easing: "linear"});
        animation.startTime = startTime;
        if(state.panel?.id==="cq-settings")animation.playbackRate=duration/260;
        return animation;
      }));
    const clock = state.animations[0];
    clock.onfinish = () => { if (state.animations[0] === clock) complete(); };
  };

  const settlePopoverMotion = () => {
    if (!quotaShell) return null;
    const {popup} = quotaShell;
    finishLocalLayout();
    const local = document.getElementById("cq-local-usage");
    if (local) stopLocalMotions(local);
    finishPaneMotion();
    finishSharedPopover();
    stopMotion(popup);
    for (const child of popup.children) stopMotion(child);
    positionPopover();
    return popup.getBoundingClientRect();
  };
  const animatePopover = (open) => {
    const {popup,trigger}=quotaShell;
    if(paneMotion) {animatePane(paneMotion.host,paneMotion.panel,!open && paneMotion.settings,open);return;}
    finishLocalLayout();
    if(reducedMotion.matches || document.visibilityState!=="visible" || !visible(trigger)) {finishSharedPopover();return;}
    if(!sharedPopover) {
      positionPopover();
      const isFooter = anchors?.placement === "footer";
      sharedPopover={initial:open?0:1,framesAt:value=>[[popup,{opacity:Math.max(0,Math.min(1,value)),transform:isFooter?`translateY(${6*(1-value)}px)`:`translateX(${-4*(1-value)}px)`}]]};
    }
    popup.setAttribute("data-cq-rail-motion","");
    const state=sharedPopover;
    playSpring(state,Number(open),()=>{if(sharedPopover===state)finishSharedPopover();});
  };
  const finishPaneMotion = () => {
    const state = paneMotion;
    if (!state) return;
    paneMotion = null;
    for (const animation of state.animations || []) { animation.onfinish = null; animation.cancel(); }
    const {popup, trigger, collapse} = quotaShell;
    popup.removeAttribute("data-cq-pane");
    popup.style.removeProperty("height");
    for (const node of [state.host, state.panel]) {
      for (const name of ["position", "left", "top", "width"]) node.style.removeProperty(name);
      node.inert = false;
      node.removeAttribute("aria-hidden");
    }
    state.host.hidden = state.open && state.settings;
    if (!state.host.hidden) {
      const reference=state.panel.querySelector(".cq-reference-pane");if(reference){reference.hidden=true;state.host.append(reference);}
      state.panel.remove();
    }
    trigger.toggleAttribute("data-cq-replaced", state.open && !trigger.hasAttribute("data-cq-collapsed"));
    trigger.tabIndex = state.open && trigger.hasAttribute("data-cq-replaced") ? -1 : 0;
    collapse.firstElementChild.style.removeProperty("transform");
    positionPopover();
    syncReleaseUI();
  };
  const animatePane = (host, panel, settings, open = quotaShell.popup.matches(":popover-open"), change) => {
    const {popup, trigger, collapse} = quotaShell;
    let presentation = {}, presentationTop, heightVelocity = 0;
    if (change && paneMotion) {
      const previous=paneMotion, elapsed=Number(previous.animations?.[0]?.currentTime || 0);
      presentation=previous.frameAt(previous.generator.next(elapsed).value);
      presentationTop=previous.box.top+presentation.top*previous.scale;
      heightVelocity=previous.generator.velocity(elapsed)*previous.heightDelta;
      finishPaneMotion();
      change();
    } else if (localLayout) {
      const box=popup.getBoundingClientRect(), clip=verticalClip(popup), cssWidth=parseFloat(getComputedStyle(popup).width);
      const scale=cssWidth && box.width/cssWidth || 1;
      const sharedY = sharedPopover ? new DOMMatrixReadOnly(getComputedStyle(popup).transform).m42 : 0;
      presentationTop=box.top+(clip.top-sharedY)*scale;
      presentation.height=box.height/scale-clip.top-clip.bottom;
    }
    finishLocalLayout();
    if (!paneMotion) {
      const material = sharedPopover ? getComputedStyle(popup) : null;
      const matrix = material && new DOMMatrixReadOnly(material.transform);
      if (material) Object.assign(presentation,{opacity: Number(material.opacity), x: matrix.m41, y: matrix.m42});
      settlePopoverMotion();
      const initial = Number(host.hidden);
      const rects = [false, true].map(value => {
        host.hidden = value; panel.hidden = !value;
        positionPopover();
        return {box: popup.getBoundingClientRect(), content: (value ? panel : host).getBoundingClientRect()};
      });
      const cssWidth=parseFloat(getComputedStyle(popup).width);
      const scale=cssWidth && rects[0].box.width/cssWidth || 1;
      const canvasTop=Math.min(...rects.map(rect=>rect.box.top),presentationTop ?? Infinity);
      const canvasBottom=Math.max(...rects.map(rect=>rect.box.bottom),presentationTop===undefined ? -Infinity : presentationTop+presentation.height*scale);
      popup.style.height = (canvasBottom-canvasTop)/scale + "px";
      popup.style.top = canvasTop/scale + "px";
      const box = popup.getBoundingClientRect(), css = getComputedStyle(popup);
      for (const [index, node] of [host, panel].entries()) {
        node.hidden = false;
        Object.assign(node.style, {position: "absolute", left: css.paddingLeft, top: css.paddingTop, width: rects[index].content.width/scale + "px"});
      }
      const endpoint = value => {
        const rect=rects[Number(value)].box;
        return {top:(rect.top-box.top)/scale,height:rect.height/scale,quota:Number(!value),settings:Number(value),shift:Number(value),arrow:180,opacity:1,x:0,y:0};
      };
      if(presentationTop!==undefined)presentation.top=(presentationTop-box.top)/scale;
      paneMotion = {host, panel, box, scale, radius: css.borderTopLeftRadius, endpoint, current: {...endpoint(Boolean(initial)), ...presentation}, initial: 0,
        settings, open};
      popup.setAttribute("data-cq-pane", "");
    }
    const state = paneMotion;
    const elapsed = Number(state.animations?.[0]?.currentTime || 0);
    const from = state.frameAt ? state.frameAt(state.generator.next(elapsed).value) : state.current;
    const rail = trigger.hasAttribute("data-cq-collapsed");
    const isFooter = anchors?.placement === "footer";
    const to = open ? state.endpoint(settings) : rail
      ? isFooter ? {...from, opacity: 0, y: 6} : {...from, opacity: 0, x: Math.max((12-state.box.left)/state.scale,-6)}
      : {...from, height: trigger.getBoundingClientRect().height/state.scale, quota: 0, settings: 0, arrow: 0};
    // Carry the visible edge's velocity when retargeting, including mid-pane close/reopen.
    const distance = to.height - from.height;
    state.velocity = state.generator ? state.generator.velocity(elapsed) * (distance ? state.heightDelta / distance
      : to.opacity !== from.opacity ? (state.opacityDelta || 0) / (to.opacity - from.opacity) : 0) : distance ? heightVelocity/distance : 0;
    state.generator = null;
    state.initial = 0;
    state.heightDelta = distance;
    state.opacityDelta = to.opacity - from.opacity;
    state.settings = settings;
    state.open = open;
    state.frameAt = progress => Object.fromEntries(Object.keys(from).map(key => [key, from[key] + (to[key] - from[key]) * progress]));
    state.framesAt = progress => {
      const frame = state.frameAt(progress), y = frame.top, bottom = state.box.height/state.scale-y-frame.height;
      return [[popup, {clipPath: `inset(${Math.max(0,y)}px 0 ${Math.max(0,bottom)}px 0 round ${state.radius})`, opacity: Math.max(0, Math.min(1, frame.opacity)), transform: `translate(${frame.x}px, ${frame.y}px)`}],
        [host, {transform: `translate(${-8 * frame.shift}px, ${y}px)`, opacity: Math.max(0, frame.quota)}],
        [panel, {transform: `translate(${8 * (1 - frame.shift)}px, ${y}px)`, opacity: Math.max(0, frame.settings)}],
        [collapse.firstElementChild, {transform: `rotate(${frame.arrow}deg)`}]];
    };
    for (const [node, active] of [[host, !settings && open], [panel, settings && open]]) {
      node.inert = !active;
      if (active) node.removeAttribute("aria-hidden"); else node.setAttribute("aria-hidden", "true");
    }
    trigger.toggleAttribute("data-cq-replaced", !trigger.hasAttribute("data-cq-collapsed"));
    trigger.tabIndex = open && !rail ? -1 : 0;
    if (reducedMotion.matches || document.visibilityState !== "visible" || !visible(trigger)) { finishPaneMotion(); return; }
    playSpring(state, 1, () => { if (paneMotion === state) finishPaneMotion(); });
  };
  const themeAttributes = ["class", "style", "data-theme", "data-color-theme", "data-appearance-preset", "data-accent-source"];
  const themeTokens = [
    "--font-ui-family", "--font-code-family", "--default-font-family",
    "--app-color-background-elevated-primary-opaque", "--color-surface-elevated-secondary",
    "--color-surface-card", "--color-token-main-surface-primary",
    "--color-background-segmented-form-selected",
    "--color-background-primary-ghost-hover", "--color-background-secondary-ghost-hover",
    "--color-text", "--color-token-text-primary", "--color-text-secondary", "--color-token-text-secondary",
    "--color-text-tertiary", "--color-border", "--color-border-strong", "--color-border-overlay", "--shadow-dropdown-overlay",
    "--color-accent", "--color-text-accent", "--color-background-accent-solid", "--color-text-accent-solid", "--color-background-accent-soft-alpha",
    "--color-text-success-surface", "--color-background-success-surface", "--color-border-success-outline",
    "--color-text-warning-surface", "--color-background-warning-surface", "--color-text-danger-surface", "--color-background-danger-surface",
    "--spacing", "--radius-sm", "--radius-2xl", "--radius-full",
  ];
  const readHostTheme = host => {
    const root = document.documentElement;
    const rootStyle = getComputedStyle(root);
    const hostStyle = host ? getComputedStyle(host) : rootStyle;
    const dark = hostStyle.colorScheme === "dark" || root.classList.contains("dark") ||
      root.dataset.theme === "dark" || root.dataset.colorTheme === "dark" ||
      (hostStyle.colorScheme !== "light" && matchMedia("(prefers-color-scheme: dark)").matches);
    const tokens = Object.fromEntries(themeTokens.map(name => [
      name, hostStyle.getPropertyValue(name).trim() || rootStyle.getPropertyValue(name).trim(),
    ]));
    const solidAccent = Boolean(tokens["--color-background-accent-solid"] && tokens["--color-text-accent-solid"]);
    const accent = solidAccent || root.dataset.accentSource === "custom" || Boolean(tokens["--color-text-accent"] || tokens["--color-accent"]);
    return {dark, accent, solidAccent, tokens};
  };
  let hostThemeCache, anchorTheme;
  const invalidateHostTheme = () => { hostThemeCache = null; };
  const getHostTheme = () => {
    const host = anchors?.host;
    if (!hostThemeCache || hostThemeCache.host !== host) hostThemeCache = {host, theme: readHostTheme(host)};
    return hostThemeCache.theme;
  };
  const applyHostTheme = (node, theme) => {
    const previous = node.cqHostTheme;
    if (previous === theme) return;
    node.cqHostTheme = theme;
    const {dark, accent, solidAccent, tokens} = theme;
    node.toggleAttribute("data-cq-dark", dark);
    node.toggleAttribute("data-cq-custom-accent", accent);
    node.toggleAttribute("data-cq-accent-solid", solidAccent);
    const scheme = dark ? "dark" : "light";
    if (node.style.colorScheme !== scheme) node.style.colorScheme = scheme;
    // Clear scoped tokens when the shell or active preset stops providing them.
    for (const [name, value] of Object.entries(tokens)) {
      if ((previous?.tokens[name] || "") === value) continue;
      if (value) node.style.setProperty(name, value);
      else node.style.removeProperty(name);
    }
  };
  const syncSurface = () => {
    const theme = getHostTheme();
    for (const id of ["codex-quota-trigger", "codex-quota-popover", "cq-local-usage", "cq-conversation-trigger", "cq-conversation-total", "cq-refresh-message"]) {
      const node = document.getElementById(id);
      if (node) applyHostTheme(node, theme);
    }
    quotaShell.popup.toggleAttribute("data-cq-blur", preferences.transparency === "blur");
    if (!anchors) return;
    const trigger = quotaShell.trigger;
    const footer = anchors.placement === "footer";
    const button = footer ? anchors.official : anchors.host.querySelector('button[aria-current], button:not(#codex-quota-trigger)');
    if (anchorTheme?.theme === theme && anchorTheme.button === button) return;
    anchorTheme = {theme, button};
    if (footer) {
      const officialStyle = button && getComputedStyle(button);
      for (const [name, token] of [
        ["--cq-footer-ink", "--button-text-color"],
        ["--cq-footer-hover-ink", "--button-text-color-hover"],
        ["--cq-footer-hover", "--button-background-color"],
      ]) {
        const value = officialStyle?.getPropertyValue(token);
        if (value) trigger.style.setProperty(name, value);
        else trigger.style.removeProperty(name);
      }
    } else if (button) trigger.style.setProperty("--cq-rail-radius", getComputedStyle(button).borderRadius);
  };
  const ensureShell = () => {
    if (quotaShell) {
      if (!quotaShell.popup.isConnected) document.body.append(quotaShell.popup);
      return quotaShell.trigger;
    }
    let trigger;
    trigger = document.createElement("button");
    trigger.id = "codex-quota-trigger";trigger.classList.add("cq-local-close");
    trigger.type = "button";
    trigger.dataset.cqKind = "local";
    trigger.setAttribute("data-cq-collapsed", "");
    trigger.cqBaseLabel = words("本机用量", "Local usage");
    trigger.cqBaseTitle = typeof HTMLElement.prototype.showPopover === "function" ? "" : trigger.cqBaseLabel;
    trigger.title = trigger.cqBaseTitle; trigger.setAttribute("aria-label",trigger.cqBaseLabel);
    trigger.setAttribute("aria-controls", "codex-quota-popover");
    trigger.setAttribute("aria-expanded", "false");
    trigger.setAttribute("aria-haspopup", "dialog");
    const badge = document.createElement("span");
    badge.className = "cq-trigger-plan cq-plan-badge";
    badge.hidden = true;
    badge.setAttribute("aria-hidden", "true");
    const gauge = createElement([
      ["path", {d: "M3.25 16h13.5M5.5 12.5V7.5M10 12.5V3.5M14.5 12.5v-3.5"}],
    ], {class: "cq-trigger-icon", viewBox: "0 0 20 20", width: "20", height: "20", "stroke-width": "1.33", "aria-hidden": "true", focusable: "false"});
    const fallback = gauge.firstChild;
    const bars = createElement([["g", {}, [
      ["path", {class: "cq-spark-base", d: "M2.6 16.4h14.8", "stroke-width": "1.25", "stroke-linecap": "round"}],
      ...[2.9, 6, 9.1, 12.2, 15.3].map(x => ["rect", {class: "cq-spark-bar", x, y: 12.55, height: 1.85, width: 1.85, rx: .925}]),
    ]]], {}).firstChild;
    trigger.append(gauge, badge, Object.assign(document.createElement("span"), {className: "cq-trigger-copy"}));
    const graphics = document.createElement("span");
    graphics.className = "cq-trigger-graphics";
    graphics.setAttribute("aria-hidden", "true");
    trigger.append(graphics, icon(ChevronUp, "cq-trigger-chevron"));
    const alertLayer = document.createElement("span");
    alertLayer.className = "cq-inline-alert";
    alertLayer.hidden = true;
    alertLayer.setAttribute("aria-hidden", "true");
    alertLayer.innerHTML = '<span class="cq-inline-label"></span><span class="cq-inline-value"><span class="cq-inline-digits"></span><span class="cq-inline-percent">%</span></span>';
    const alertSurface = document.createElement("span");
    alertSurface.className = "cq-inline-surface";
    alertSurface.hidden = true;
    alertSurface.setAttribute("aria-hidden", "true");
    const updateBadge = document.createElement("span");
    updateBadge.className = "cq-trigger-update";
    updateBadge.hidden = true;
    updateBadge.setAttribute("aria-hidden", "true");
    updateBadge.append(createElement([
      ["path", {d: "M6 9V3M3.5 5.5L6 3l2.5 2.5"}],
    ], {viewBox: "0 0 12 12", width: "9", height: "9", "stroke-width": "1.6", "aria-hidden": "true", focusable: "false"}));
    trigger.append(alertSurface, alertLayer, updateBadge);
    const announcement = document.createElement("span");
    announcement.id = "cq-inline-announcement";
    announcement.setAttribute("role", "status");
    announcement.setAttribute("aria-atomic", "true");
    document.body.append(announcement);
    const updateAlertInteraction = () => { syncRailAlertHint(trigger); updateInlineTimer(); };
    const refreshSparkbarOnHint = () => {
      const today = sparkbarDays().at(-1);
      if (sparkbar.requestedAt !== null && sparkbar.requestedDay !== today && !sparkbar.days.has(today)) warmSparkbar();
      else renderSparkbar();
      showSparkbarSummary(trigger);
    };
    trigger.addEventListener("pointerenter", event => {
      updateAlertInteraction();
      if (event.pointerType !== "touch") refreshSparkbarOnHint();
    });
    trigger.addEventListener("focusin", () => {
      updateAlertInteraction();
      if (!trigger.matches(":focus-visible")) return;
      // Closing a native popover can restore focus before its toggle has completed.
      summaryFocusFrame = requestAnimationFrame(() => {
        if (!disposed && trigger.matches(":focus-visible")) refreshSparkbarOnHint();
      });
    });
    for (const event of ["pointerleave", "focusout"]) trigger.addEventListener(event, () => {
      hideRefreshMessage(trigger);
      queueMicrotask(updateAlertInteraction);
    });
    trigger.addEventListener("keydown", event => { if (event.key === "Escape") hideRefreshMessage(trigger); });
    const popup = document.createElement("div");
    popup.id = "codex-quota-popover";
    popup.popover = "auto";
    trigger.popoverTargetElement = popup;
    const collapse = document.createElement("button");
    collapse.type = "button";
    collapse.className = "cq-collapse-button";
    collapse.setAttribute("aria-label", words("收起额度", "Collapse quota"));
    collapse.title = collapse.getAttribute("aria-label");
    collapse.append(icon(ChevronUp, "cq-collapse-icon"));
    collapse.onclick = () => {
      if (popup.matches(":popover-open")) { popup.hidePopover(); trigger.focus({preventScroll: true}); }
      else popup.showPopover();
    };
    collapse.hidden = true;
    popup.append(collapse);
    popup.addEventListener("scroll", positionPopover);
    popup.setAttribute("role", "dialog");
    popup.setAttribute("aria-label", words("本机用量", "Local usage"));
    let escapeClose = false;
    let openingPending = false;
    let focusFromTrigger = false;
    const startOpen = () => {
      if (!openingPending || !popup.matches(":popover-open")) return;
      openingPending = false;
      popup.removeAttribute("data-cq-opening");
      animatePopover(true);
      const panel=document.getElementById("cq-local-usage"); if(panel)syncLocalRefresh(panel);
      if (focusFromTrigger) panel?.querySelector('[data-period][aria-pressed="true"]')?.focus({preventScroll: true});
      focusFromTrigger = false;
    };
    const onPopupKey = (event) => {
      if (CSS.supports("selector(select:open)") && event.target.closest("select:open")) return;
      if (event.key === "Escape" && popup.matches(":popover-open")) {
        event.preventDefault();
        event.stopPropagation();
        const settings = popup.querySelector("#cq-settings");
        if (settings && !settings.hidden && !settings.inert) settings.cqReturn();
        else if (popup.querySelector('.cq-interval-controls:not([hidden])')) popup.querySelector('[data-period="custom"]').click();
        else { escapeClose = true; popup.hidePopover(); }
      } else if (event.key === "Tab" && popup.matches(":popover-open")) {
        const targets = [...popup.querySelectorAll("button,input,select,textarea,a[href],summary,[tabindex]")]
          .filter(node=>node.tabIndex>=0 && !node.disabled && !node.closest("[inert]") && node.getClientRects().length);
        const endpoint = event.shiftKey ? targets[0] : targets.at(-1);
        if (event.target === endpoint) {
          event.preventDefault();
          (event.shiftKey ? targets.at(-1) : targets[0]).focus();
        }
      }
    };
    // No global keyboard tracking: only the active popover/trigger handles Escape.
    popup.addEventListener("keydown", onPopupKey);
    trigger.addEventListener("keydown", onPopupKey);
    popup.addEventListener("beforetoggle", event => {
      const open = event.newState === "open";
      if (open) {
        sparkbarRequestId = null;
        if (inlineAlert && !sharedPopover && !paneMotion) inlineAlert.opening = captureInlineAlert();
        suspendInlineAlert();
      }
      focusFromTrigger = open && document.activeElement === trigger;
      for (const node of [trigger, popup]) node.toggleAttribute("data-cq-instant", document.visibilityState !== "visible");
      trigger.setAttribute("aria-expanded", String(open));
      collapse.setAttribute("aria-label", open ? words("收起额度", "Collapse quota") : words("展开额度", "Expand quota"));
      collapse.title = collapse.getAttribute("aria-label");
      trigger.toggleAttribute("data-cq-replaced", (open || Boolean(sharedPopover || paneMotion)) && !trigger.hasAttribute("data-cq-collapsed"));
      trigger.tabIndex = trigger.getAttribute("aria-expanded") === "true" && trigger.hasAttribute("data-cq-replaced") ? -1 : 0;
      if (open) {
        if (!sharedPopover && !paneMotion) settlePopoverMotion();
        openingPending = true;
        popup.toggleAttribute("data-cq-opening", !sharedPopover && !paneMotion && !reducedMotion.matches && document.visibilityState === "visible");
        const existing = popup.querySelector("#cq-local-usage");
        if (!paneMotion) {
          const settings=document.getElementById("cq-settings"), reference=settings?.querySelector(".cq-reference-pane");
          if(reference){reference.hidden=true;document.getElementById("cq-local-usage").append(reference);}
          settings?.remove();
          const panel=openLocalUsage(trigger); if(panel)panel.hidden=false;
        }
        if (existing) {
          existing.cqCloseCalendar(false);
          existing.cqSetIntervalEditor(false);
          const result = existing.querySelector(".cq-local-result");
          const stale = Date.now()-(existing.cqLastReadAt || 0) >= 30000 ||
            localDate(new Date(existing.cqAppliedInterval.intervalEnd)) !== localDate(new Date());
          if (!existing.hidden && existing.cqPeriod !== "custom" && stale && result.getAttribute("aria-busy") !== "true") requestLocalUsage(existing);
          existing.querySelector(".cq-local-body").scrollTop = 0;
        }
        positionPopover();
        queueMicrotask(startOpen);
      } else {
        openingPending = false;
        dismissSeenUpdate();
        popup.querySelector("#cq-settings")?.cqCloseSync?.();
        clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
        diagnosisRequest = null;
        popup.removeAttribute("data-cq-opening");
        animatePopover(false);
        hideRefreshMessage();
        if (sparkbar.requestedPlan !== undefined && sparkbar.requestedPlan !== sparkbarPlanKey()) warmSparkbar();
        popup.querySelectorAll(".cq-local-refresh > svg,.cq-range-spinner").forEach(stopMotion);
        if (escapeClose) trigger.focus({preventScroll: true});
        escapeClose = false;
      }
    });
    popup.addEventListener("toggle", () => {
      // Native keyboard/pointer activation can finish opening after the microtask checkpoint.
      startOpen();
      trigger.setAttribute("aria-expanded", String(popup.matches(":popover-open")));
      positionPopover();
    });
    document.body.append(trigger,popup);
    quotaShell = {trigger,popup,collapse,gauge,fallback,bars};
    syncReleaseUI();
    return trigger;
  };
  const mountShell = () => {
    if (!globalThis.__codexQuotaAwaitingFreshSession) sparkbarResetScope = null;
    const trigger=ensureShell(); anchors=findAnchors();
    const {popup}=quotaShell; trigger.hidden=!anchors;
    if (!anchors) {
      syncSurface();
      hideRefreshMessage(trigger);
      trigger.removeAttribute("data-cq-placement");
      if (popup.matches(":popover-open")) popup.hidePopover();
      syncInlineAlert();
      return false;
    }
    const {placement, official, stack, profile} = anchors;
    const parent = official?.parentElement || stack;
    if (trigger.parentElement !== parent || (official && trigger.nextElementSibling !== official)) {
      parent.insertBefore(trigger, official || parent.firstElementChild);
    }
    trigger.dataset.cqPlacement = placement;
    const button = official || (placement === "rail" ? profile : null);
    trigger.style.width = (button?.offsetWidth || 36) + "px";
    trigger.style.height = (button?.offsetHeight || 36) + "px";
    trigger.style.marginBottom="0";
    syncSurface();positionPopover();
    renderSparkbar();
    if (sparkbar.requestedAt === null) warmSparkbar();
    return true;
  };
  const renderLayout = () => {
    ensureStyle();mountShell();
    if (!globalThis.__codexQuotaOfficialLoaded) requestOfficialData();
  };
  const installLayout = () => {
    for (const element of [...motions.keys()]) if (!element.isConnected) stopMotion(element);
    renderLayout();
  };


  globalThis.__codexQuotaResetSession = () => {
    resetTurnUsage();
    alertGeneration++;
    clearTimeout(localUsageTimer); localUsageTimer = localUsageRequestId = null;
    sparkbarResetScope = globalThis.__codexQuotaSessionScope;
    sparkbar = null;
    sparkbarRequestId = null;
    renderSparkbar();
    document.getElementById("cq-local-usage")?.remove();
    delete globalThis.__codexQuotaLocalUsageRange;
    delete globalThis.__codexQuotaNetworkDiagnosis;
    finishMotion();
    clearQuotaRequest("official");
    clearTimeout(globalThis.__codexQuotaAutoRefreshTimer);
    for (const kind of ["Official"]) {
      for (const suffix of ["Payload", "ErrorCode", "Error", "UsageFingerprint", "LastSuccessAt", "NextAutoAttemptAt", "CooldownUntil", "RetryReason", "NeedsData", "Loaded"]) {
        delete globalThis[`__codexQuota${kind}${suffix}`];
      }
    }
    removeNotice();
    const popup = document.getElementById("codex-quota-popover");
    if (popup?.matches(":popover-open")) popup.hidePopover();
    document.getElementById("cq-settings")?.remove();
    const trigger = document.getElementById("codex-quota-trigger");
    if (trigger) {
      trigger.setAttribute("aria-label",trigger.cqBaseLabel);
      trigger.title=trigger.cqBaseTitle;
      trigger.removeAttribute("data-cq-low");
    }
    globalThis.__codexQuotaAwaitingFreshSession = true;

  };
  globalThis.__codexQuotaSettingsCleanup?.();
  const refreshUsageTimeZone = () => {
    renderSparkbar();
    const panel = document.getElementById("cq-local-usage");
    if (!panel) { warmSparkbar(); return; }
    const result = panel.querySelector(".cq-local-result");
    stopLocalMotions(result);
    delete result.dataset.loaded;
    const foot = panel.querySelector(".cq-local-result-stamp");
    delete foot.dataset.updatedAt;
    foot.textContent = "";
    foot.removeAttribute("title");
    panel.querySelector(".cq-local-refresh").title=words("刷新本机日志", "Refresh local logs");
    panel.cqSetInterval(panel.cqAppliedInterval);
    requestLocalUsage(panel);
  };
  const settingsChanged = (event) => {
    if (event.key === settingsKey || event.key === null) {
      invalidateHostTheme();
      const priorZone = preferences.timeZone;
      preferences = readSettings();
      if (priorZone !== preferences.timeZone) refreshUsageTimeZone();
      installLayout();
      renderTurns();
      scheduleTurnScan(0);
      syncLocalClock();
      document.querySelectorAll('#cq-settings input[type="checkbox"]').forEach(input => {
        if (Object.hasOwn(preferences, input.name)) input.checked = preferences[input.name];
      });
      const panel=document.getElementById("cq-settings");
      if (panel) {
        const thresholds=panel.querySelector('input[name="thresholds"]');
        thresholds.value=preferences.thresholds;
        thresholds.setCustomValidity("");
        animateLocalLayout(panel,()=>panel.cqSyncOptions());
      }
    }
  };
  window.addEventListener("storage", settingsChanged);
  globalThis.__codexQuotaSettingsCleanup = () => window.removeEventListener("storage", settingsChanged);

  const observeOfficialCards = () => {
    globalThis.__codexQuotaOfficialCardObserver?.disconnect();
    globalThis.__codexQuotaGeometryCleanup?.();
    globalThis.__codexQuotaThemeCleanup?.();
    let scheduled = false;
    const observed = new Map();
    const owned = '#codex-quota-footer, #codex-quota-trigger, #codex-quota-popover, #cq-refresh-message, #cq-inline-announcement, #cq-conversation-trigger, #cq-conversation-total, .cq-turn-usage';
    const hostSelector = `${railSelector}, ${sidebarRootSelector}`;
    const schedule = () => {
      if (scheduled || disposed) return;
      scheduled = true;
      requestAnimationFrame(() => {
        scheduled = false;
        if (disposed || globalThis.__codexQuotaOfficialCardObserver !== observer) return;
        installLayout();
        observeAnchors();
      });
    };
    const observeAnchors = () => {
      const current = new Set([anchors?.host, anchors?.footer, anchors?.stack, anchors?.profile, anchors?.avatar, anchors?.official].filter(Boolean));
      for (let node = anchors?.host.parentElement; node; node = node.parentElement) {
        const style = getComputedStyle(node);
        if (style.display !== "contents" && (clipsPaint(style) || clipsOverflow(style.overflowX) || clipsOverflow(style.overflowY))) current.add(node);
      }
      for (const node of observed.keys()) if (!current.has(node)) { resize.unobserve(node); observed.delete(node); }
      for (const node of current) {
        const added = !observed.has(node);
        observed.set(node, node.getBoundingClientRect());
        if (added) resize.observe(node);
      }
    };
    const observer = new MutationObserver(records => {
      for (const record of records) {
        const target = record.target instanceof Element ? record.target : record.target.parentElement;
        if (!target || target.id === styleId || target.closest(owned)) continue;
        // Host extensions can rewrite the same class or stylesheet repeatedly.
        // React only to actual changes; otherwise our render wakes their observers again.
        if (record.type === "attributes" && record.oldValue === target.getAttribute(record.attributeName)) continue;
        if (record.type === "characterData" && record.oldValue === record.target.nodeValue) continue;
        if (record.type === "childList" && record.addedNodes.length === 1 && record.removedNodes.length === 1 &&
            record.addedNodes[0].nodeType === Node.TEXT_NODE && record.removedNodes[0].nodeType === Node.TEXT_NODE &&
            record.addedNodes[0].nodeValue === record.removedNodes[0].nodeValue) continue;
        if (target.closest("head")) {
          if (target.matches("style, link") || [...record.addedNodes, ...record.removedNodes].some(node =>
            node instanceof Element && node.id !== styleId && node.matches("style, link"))) {
            invalidateHostTheme();
            schedule();
          }
          continue;
        }
        if (record.type === "attributes") {
          if (record.attributeName === "value") {
            if (target.matches("progress[max='100']")) schedule();
            continue;
          }
          const root = target === document.documentElement || target === document.body;
          if (themeAttributes.includes(record.attributeName)) {
            if (root || target === anchors?.host) invalidateHostTheme();
            if (target === anchorTheme?.button) anchorTheme = null;
          }
          if (root || record.attributeName === "data-app-shell-sidebar-open" ||
              (anchors ? target.contains(anchors.host) || observed.has(target) || anchors.placement === "rail" && anchors.stack.contains(target)
                : target.matches(hostSelector) || target.querySelector(hostSelector))) schedule();
          continue;
        }
        const changed = [...record.addedNodes, ...record.removedNodes].filter(node => node instanceof Element && !node.matches(owned));
        if (!changed.length) continue;
        if (target.closest(railSelector) || target.closest("[role='status'].rounded-2xl") ||
            anchors?.footer?.contains(target) && !anchors.official?.contains(target)) { schedule(); continue; }
        const selector = target.closest(sidebarRootSelector) ? footerSelector : hostSelector;
        if (changed.some(node => node.matches(selector) || node.querySelector(selector))) schedule();
      }
    });
    observer.observe(document.documentElement, {childList: true, subtree: true, attributes: true, attributeOldValue: true,
      attributeFilter: [...themeAttributes, "value", "hidden", "inert", "data-state", "data-app-shell-sidebar-open", "aria-haspopup", "aria-expanded", "aria-description"]});
    observer.observe(document.head, {childList: true, subtree: true, characterData: true, characterDataOldValue: true,
      attributes: true, attributeOldValue: true, attributeFilter: ["href", "media", "rel", "disabled"]});
    const onGeometryChange = () => { settlePopoverMotion(); schedule(); };
    const resize = new ResizeObserver(entries => {
      // Initial ResizeObserver delivery is not a resize; don't repaint or end a
      // just-started morph unless an anchor actually differs from our last layout.
      if (entries.some(({target}) => {
        const previous = observed.get(target), current = target.getBoundingClientRect();
        return previous && ["x", "y", "width", "height"].some(key => previous[key] !== current[key]);
      })) onGeometryChange();
    });
    const popupResize = new ResizeObserver(positionPopover);
    const media = matchMedia("(prefers-color-scheme: dark)");
    const onThemeChange = () => { invalidateHostTheme(); schedule(); };
    const onStylesheetLoad = event => { if (event.target instanceof HTMLLinkElement && event.target.relList.contains("stylesheet")) onThemeChange(); };
    window.addEventListener("resize", onGeometryChange);
    document.fonts?.ready.then(() => { if (!disposed) schedule(); });
    media.addEventListener("change", onThemeChange);
    document.addEventListener("load", onStylesheetLoad, true);
    globalThis.__codexQuotaGeometryCleanup = () => {
      resize.disconnect(); popupResize.disconnect(); window.removeEventListener("resize", onGeometryChange);
    };
    globalThis.__codexQuotaThemeCleanup = () => {
      media.removeEventListener("change", onThemeChange);
      document.removeEventListener("load", onStylesheetLoad, true);
    };
    globalThis.__codexQuotaOfficialCardObserver = observer;
    observeAnchors();
    requestAnimationFrame(() => { const popup = document.getElementById("codex-quota-popover"); if (!disposed && popup) popupResize.observe(popup); });
  };


  // Native duration and previous-message summaries share the same turn key.
  const turnRows = new Map();
  let turnObserver, turnTextObserver, turnThemeObserver, turnScanTimer, turnRequestTimer, turnRefreshTimer;
  let turnTextTargets = [];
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
    words("按本机用量估算周额度","Weekly quota estimate based on local usage");
  const turnButtons = () => {
    const candidates = [...document.querySelectorAll(turnSelector)];
    if (turnTextObserver && (candidates.length !== turnTextTargets?.length || candidates.some((button,index) => button !== turnTextTargets[index]))) {
      turnTextObserver.disconnect();
      for (const button of candidates) turnTextObserver.observe(button,{characterData:true,subtree:true});
      if (conversationTitle) turnTextObserver.observe(conversationTitle,{childList:true,characterData:true,subtree:true});
      turnTextTargets = candidates;
    }
    const seen = new Set();
    return candidates.filter(button => {
      const id = button.closest('[data-content-search-turn-key]')?.getAttribute('data-content-search-turn-key');
      if (seen.has(id) || !/^[a-zA-Z0-9-]{1,80}$/.test(id || '') || !/^(?:(?:用时|worked\s+for|worked)\s*\d|上\s*\d[\d,，]*\s*条消息(?:\s|$)|\d[\d,]*\s+previous\s+messages?(?:\s|$))/i.test(button.textContent.trim())) return false;
      const rect = button.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0 || rect.bottom < -300 || rect.top > innerHeight + 300) return false;
      seen.add(id);
      return true;
    }).slice(0, 50);
  };
  const turnPlan = () => {
    if (localReferenceScope !== globalThis.__codexQuotaSessionScope) {
      localReferenceScope = globalThis.__codexQuotaSessionScope;
      localReferencePlan = savedReferencePlan();
    }
    return localReferencePlan;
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
  const resetConversationUsage = () => {
    conversationRead=null;
    if (conversationOutput.matches(':popover-open')) conversationOutput.hidePopover();
    conversationOutput.textContent="";
    setConversationSummary();
    conversationTrigger.setAttribute("aria-expanded","false");
  };
  const mountConversationUsage = () => {
    const title=[...document.querySelectorAll(conversationTitleSelector)].find(node=>node.getClientRects().length);
    if(title!==conversationTitle || title?.textContent!==conversationTitleText) {
      resetConversationUsage();
      if(conversationTitle!==title) {
        conversationTitle=title;
        turnTextTargets=null;
      }
      conversationTitleText=title?.textContent;
    }
    if (!title) {
      conversationTrigger.remove();conversationOutput.remove();
    } else {
      if (title.nextElementSibling!==conversationTrigger) {
        applyHostTheme(conversationTrigger, getHostTheme());
        title.after(conversationTrigger);
      }
      if (!conversationOutput.isConnected) {
        applyHostTheme(conversationOutput, getHostTheme());
        document.body.append(conversationOutput);
      }
      if (conversationOutput.matches(":popover-open") && !CSS.supports("top: anchor(bottom)")) {
        const rect=conversationTrigger.getBoundingClientRect();
        conversationOutput.style.top=`${rect.bottom}px`;
        conversationOutput.style.left=`${Math.max(12,Math.min(rect.left,innerWidth-conversationOutput.offsetWidth-12))}px`;
      }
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
    const chooseReference = item?.chooseReference && !item?.display?.[preferences.turnUnit];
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
    const text = item?.display?.[preferences.turnUnit] || item?.text || words('估算中', 'Estimating');
    if (label.textContent !== text) label.textContent = text;
    const title = item?.title || turnDescription, accessible = turnDescription + words('，', ', ') + text;
    if (label.title !== title) label.title = title;
    if (label.getAttribute('aria-label') !== accessible) label.setAttribute('aria-label', accessible);
  };
  const renderTurns = () => {
    const buttons = preferences.turnBadges ? turnButtons() : [];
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
    buttons.forEach((button,index) => {
      const id = button.closest('[data-content-search-turn-key]').getAttribute('data-content-search-turn-key');
      const row = turnRows.get(id);
      if (row) {
        turnRows.delete(id);
        turnRows.set(id, row);
      }
      turnLabel(button, row, styles[index]);
    });
    while (turnRows.size > 100) turnRows.delete(turnRows.keys().next().value);
    return buttons.map(button => button.closest('[data-content-search-turn-key]').getAttribute('data-content-search-turn-key'));
  };
  const turnUnavailable = () => ({text:words('估算暂不可用','Estimate unavailable'),title:turnDescription});
  const storeUnavailableTurn = id => {
    // A missing record may still be flushing. Retry once while the turn remains visible.
    const retryAt = turnRows.get(id)?.unavailable ? Infinity : Date.now() + 30000;
    turnRows.set(id,{...turnUnavailable(),unavailable:true,retryAt});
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
  const showConversationUsage = (read,data,baselines,apiBaselines) => {
    if (conversationRead!==read || !conversationOutput.matches(":popover-open") || !conversationCurrent(read)) return;
    if (!data || !validLocalModels(data.models) || !data.models.length || !Number.isSafeInteger(data.eventCount) || data.eventCount<1 ||
        typeof data.partial!=="boolean" || !validLocalIssues(data.issues)) {showConversationUnavailable();return;}
    const tokens=data.models.reduce((sum,row)=>sum+row.totalTokens,0);
    if (!Number.isSafeInteger(tokens)) {showConversationUnavailable();return;}
    const estimate=localQuotaEstimate(data.models,baselines,apiBaselines);
    const costs=data.models.map(apiEquivalent).filter(Boolean);
    const cost=costs.reduce((sum,row)=>[sum[0]+row[0],sum[1]+row[1]],[0,0]);
    const tokenText=compactLocalTokens(tokens,isChinese).text;
    const range=estimate.range ? localEstimateText(estimate) : "";
    const fields=[];
    if(range) fields.push([estimate.proxy ? words("周额度间接估算","Weekly proxy estimate") : words("周额度估算","Weekly estimate"),range,"cq-conversation-estimate"]);
    fields.push(["Token",tokenText,""]);
    if(costs.length) {
      const equivalent=moneyText(cost[0])+(cost[1]>cost[0] ? `–${moneyText(cost[1])}` : "");
      const partialPrice=costs.length!==data.models.length || data.models.some(row=>row.cacheWriteKnown===false);
      const priceLabel=partialPrice ? words("部分 API 等值","Partial API equivalent") : words("API 等值","API equivalent");
      fields.push([priceLabel,`≈ ${equivalent}`,""]);
    }
    const readings=document.createElement("dl");
    for (const [label,value,className] of fields) {
      const row=document.createElement("div"), name=document.createElement("dt"), number=document.createElement("dd");
      row.className=className;
      name.textContent=label;
      number.textContent=value;
      row.append(name,number);
      readings.append(row);
    }
    conversationOutput.replaceChildren(readings);
    if (data.partial || estimate.partial) {
      const note=document.createElement("p");
      note.textContent=data.partial ? words("统计不完整","Incomplete usage data") : words("估算不完整","Partial estimate");
      conversationOutput.append(note);
    }
    setConversationSummary(range && !estimate.partial ? range : `${tokenText} token`);
  };
  const scanTurns = () => {
    if (!turnInstalled || document.visibilityState === 'hidden') return;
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
      renderTurns();
      scheduleTurnScan();
    }, 60000);
  };
  globalThis.__codexQuotaUpdateTurnUsage = (payload, requestId) => {
    const pending = turnPending;
    if (!pending || pending.requestId !== requestId || pending.generation !== turnGeneration) return;
    if (pending.scope !== globalThis.__codexQuotaSessionScope || pending.plan !== turnPlan()) { resetTurnUsage(); return; }
    clearTimeout(turnRequestTimer);
    turnPending = null;
    delete globalThis.__codexQuotaTurnUsageQuery;
    const [baselines, apiBaselines] = usageReferenceBaselines(payload?.reference, pending.plan) || [new Map(), new Map()];
    if (pending.conversation) {
      showConversationUsage(pending.conversation,payload?.conversation,baselines,apiBaselines);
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
      const prices = row.models.map(apiEquivalent).filter(Boolean);
      const [low,high] = prices.reduce(([low,high],price)=>[low+price[0],high+price[1]],[0,0]);
      const api = prices.length ? moneyText(low)+(high>low ? " – "+moneyText(high) : "") : "";
      const tokenText = `${compactLocalTokens(tokens,isChinese).text} token`;
      const partialApi = row.partial || prices.length!==row.models.length || row.models.some(model=>model.cacheWriteKnown===false);
      const running = row.status === 'running';
      const localSuffix = running ? words(" · 进行中"," · In progress") : partialApi ? words(" · 部分"," · Partial") : "";
      const display = {tokens:tokenText+(running ? localSuffix : row.partial ? words(" · 部分"," · Partial") : ""),
        api:api ? api+localSuffix : words("API 等值不可用","API equivalent unavailable")};
      const input = row.models.reduce((sum,model)=>sum+model.inputTokens,0);
      const cached = row.models.reduce((sum,model)=>sum+model.cachedInputTokens,0);
      const cache = input ? words(`缓存命中 ${localPercent(cached/input*100)}%`,`Cache hit ${localPercent(cached/input*100)}%`) : "";
      const title = [display.tokens,cache,api ? words(`${partialApi ? "部分 " : ""}API 等值 ≈ ${api}`,`${partialApi ? "Partial " : ""}API equivalent ≈ ${api}`) : display.api]
        .filter(Boolean).join(" · ") + "\n" + turnDescription;
      if (localOnly) {
        turnRows.set(id,{text:[tokenText,api].filter(Boolean).join(" · ")+localSuffix,display,title,retryAt});
        continue;
      }
      const estimate = localQuotaEstimate(row.models, baselines, apiBaselines);
      if (!estimate.range) {
        turnRows.set(id, {text:words('周估算缺少基准','Weekly estimate needs reference'),display,title,retryAt,
          chooseReference: globalThis.__codexQuotaOfficialPayload?.planName === 'pro' && !pending.plan});
      } else {
        const partial = row.partial || estimate.partial;
        const state = row.status === 'running' ? words('进行中','In progress') : partial ? words('不完整','Partial') : '';
        const text = `${estimate.proxy ? words('周额度间接估算','Weekly proxy est.') : words('周估算','Weekly est.')} ${localEstimateText(estimate)}${state ? ` · ${state}` : ''}`;
        turnRows.set(id, {text,display,retryAt,title:`${title}${estimate.proxy ? words(' · 按官方额度比例与 API 等值间接换算',' · Estimated from official allowance ratios and API equivalents') : ''}${estimate.exempt ? words(' · 自动审核不占周额度',' · Automatic review uses no weekly quota') : ''}${partial ? words(' · 部分记录或参考缺失',' · Incomplete records or reference') : ''}`});
      }
    }
    renderTurns();
    scheduleTurnScan();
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
    conversationOutput.addEventListener("toggle",({newState})=>{
      if(!turnInstalled) return;
      const open=newState==="open";
      conversationTrigger.setAttribute("aria-expanded",String(open));
      if(open)requestConversationUsage();
      else if(conversationRead)conversationRead.queued=false;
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
    turnThemeObserver = new MutationObserver(() => scheduleTurnScan());
    turnThemeObserver.observe(document.documentElement,{attributes:true,attributeFilter:themeAttributes});
    turnThemeObserver.observe(document.body,{attributes:true,attributeFilter:themeAttributes});
    const onTurnEnvironmentChange = () => scheduleTurnScan();
    const turnColorScheme = matchMedia('(prefers-color-scheme: dark)');
    const onTurnScroll = event => {
      if (event.target === document || turnTextTargets.some(button=>event.target.contains?.(button))) scheduleTurnScan();
    };
    turnColorScheme.addEventListener('change', onTurnEnvironmentChange);
    document.addEventListener('scroll', onTurnScroll, true);
    window.addEventListener('resize', onTurnEnvironmentChange);
    document.addEventListener('visibilitychange', onTurnEnvironmentChange);
    globalThis.__codexQuotaTurnUsageCleanup = () => {
      turnInstalled = false;
      turnObserver.disconnect(); turnTextObserver.disconnect(); turnTextTargets = []; turnThemeObserver.disconnect();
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

  const install = () => {
    try {
      for (const node of document.querySelectorAll("[data-codex-quota-source]")) node.removeAttribute("data-codex-quota-source");
      installLayout();
      observeOfficialCards();
      installTurnUsage();
      installAutoRefresh();
      globalThis.__codexQuotaUiBuild = __codexQuotaBuild;
      return true;
    } catch (error) { console.error("Codex quota UI installation failed", error); return false; }
  };
  window.addEventListener("focus", warmSparkbar);
  document.addEventListener("visibilitychange", warmSparkbar);
  scheduleReleaseCheck();
  if (install()) {
    if (restoreOpen && visible(document.getElementById("codex-quota-trigger"))) document.getElementById("codex-quota-trigger").click();
    return true;
  }
  let attempts = 0;
  installRetryTimer = setInterval(() => {
    if (disposed || install() || ++attempts >= 120) clearInterval(installRetryTimer);
  }, 250);
  return false;
})()
