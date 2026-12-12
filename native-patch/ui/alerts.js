import { formatPercent } from "./config.js";

export function createAlerts(ui) {
  const {words} = ui.config;
  const {reducedMotion, hideRefreshMessage, showTriggerHint, finalStyle, playSpring} = ui.motion;

  let alertGeneration = 0;
  const thresholds = () => [...new Set(ui.config.preferences.thresholds.split(",").map(Number))]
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
    if (!state || state.leaving || !trigger || !ui.layout.visible(trigger) || document.visibilityState !== "visible" ||
        trigger.matches(":hover") || trigger.contains(document.activeElement) ||
        trigger.getAttribute("aria-expanded") === "true" || ui.layout.quotaShell?.popup.matches(":popover-open") || ui.motion.sharedPopover || ui.motion.paneMotion ||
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
    if (item.recovered) return latestRemaining < item.remaining - 10 || (ui.config.preferences.alerts && thresholds().some(limit => latestRemaining <= limit));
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
    if (!trigger || ui.disposed) return;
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
    if (!ui.layout.visible(trigger) || trigger.getAttribute("aria-expanded") === "true" || ui.layout.quotaShell?.popup.matches(":popover-open") || ui.motion.sharedPopover || ui.motion.paneMotion) {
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
    if (!ui.config.preferences.system || typeof Notification === "undefined" || Notification.permission !== "granted") return false;
    try { new Notification("Codex Usage Card", {body, tag, silent:true}); return true; }
    catch { return false; }
  };

  const checkAlerts = async (kind, data) => {
    const canNotify = () => ui.config.preferences.system && typeof Notification !== "undefined" && Notification.permission === "granted";
    if ((!ui.config.preferences.alerts && !ui.config.preferences.recovery) || (document.visibilityState !== "visible" && !canNotify())) return;
    const scope = globalThis.__codexQuotaSessionScope;
    const generation = alertGeneration;
    if (!scope) return;
    const windows = data.windows;
    const run = () => {
      if (ui.disposed || generation !== alertGeneration || scope !== globalThis.__codexQuotaSessionScope ||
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
        const crossed = ui.config.preferences.alerts ? thresholds().filter(limit => remaining <= limit && !sent.includes(limit)) : [];
        if (crossed.length) {
          messages.push(`${item.label}: ${words("额度偏低，剩余", "Low quota, remaining")} ${formatPercent(remaining)}%`);
          details.push(detail);
          sent.push(...crossed);
        } else if (ui.config.preferences.recovery && replenished) {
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

  return {
    suspendInlineAlert, syncInlineAlert, removeNotice, captureInlineAlert, syncRailAlertHint,
    updateInlineTimer, pruneInlineQueue, notifySystem, checkAlerts,
    get inlineAlert() { return inlineAlert; },
    resetGeneration() { alertGeneration++; },
  };
}
