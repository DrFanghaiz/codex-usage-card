import { createConfig } from "./config.js";
import { createPricing } from "./pricing.js";
import { createMotion } from "./motion.js";
import { createRelease } from "./release.js";
import { createAlerts } from "./alerts.js";
import { createSyncSettings } from "./sync-settings.js";
import { createSettings } from "./settings.js";
import { createUsageCharts } from "./usage-charts.js";
import { createCalendar } from "./calendar.js";
import { createLocalUsage } from "./local-usage.js";
import { createOfficialQuota } from "./official-quota.js";
import { createOfficialLayout } from "./official-layout.js";
import { createTurns } from "./turns.js";

export function installQuotaUI() {
  if (globalThis.__codexQuotaDomReadyHandler) document.removeEventListener("DOMContentLoaded", globalThis.__codexQuotaDomReadyHandler);
  delete globalThis.__codexQuotaDomReadyHandler;
  if (!document.head || !document.body) {
    globalThis.__codexQuotaDomReadyHandler = installQuotaUI;
    document.addEventListener("DOMContentLoaded", installQuotaUI, {once: true});
    return false;
  }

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
  const requestEpoch = crypto.getRandomValues(new Uint32Array(2)).join("-");

  // One context per injection. Event handlers resolve later features only after setup.
  const ui = {localOnly, uiRevision, requestEpoch, requestSequence: 0, disposed: false, installRetryTimer: null};
  ui.config = createConfig();
  ui.pricing = createPricing();
  ui.motion = createMotion(ui);
  ui.release = createRelease(ui);
  ui.alerts = createAlerts(ui);
  ui.sync = createSyncSettings(ui);
  ui.settings = createSettings(ui);
  ui.charts = createUsageCharts(ui);
  ui.calendar = createCalendar(ui);
  ui.usage = createLocalUsage(ui);
  ui.official = createOfficialQuota(ui);
  ui.layout = createOfficialLayout(ui);
  ui.turns = createTurns(ui);

  globalThis.__codexQuotaResetSession = () => {
    ui.turns.resetTurnUsage();
    ui.alerts.resetGeneration();
    ui.usage.resetLocalUsage();
    delete globalThis.__codexQuotaNetworkDiagnosis;
    ui.motion.finishMotion();
    ui.official.clearQuotaRequest("official");
    clearTimeout(globalThis.__codexQuotaAutoRefreshTimer);
    for (const kind of ["Official"]) {
      for (const suffix of ["Payload", "ErrorCode", "Error", "UsageFingerprint", "LastSuccessAt", "NextAutoAttemptAt", "CooldownUntil", "RetryReason", "NeedsData", "Loaded"]) {
        delete globalThis[`__codexQuota${kind}${suffix}`];
      }
    }
    ui.alerts.removeNotice();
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

  const install = () => {
    try {
      for (const node of document.querySelectorAll("[data-codex-quota-source]")) node.removeAttribute("data-codex-quota-source");
      ui.layout.installLayout();
      ui.layout.observeOfficialCards();
      ui.turns.installTurnUsage();
      ui.official.installAutoRefresh();
      globalThis.__codexQuotaUiBuild = __codexQuotaBuild;
      return true;
    } catch (error) { console.error("Codex quota UI installation failed", error); return false; }
  };
  window.addEventListener("focus", ui.usage.warmSparkbar);
  document.addEventListener("visibilitychange", ui.usage.warmSparkbar);
  ui.release.scheduleReleaseCheck();
  if (install()) {
    if (restoreOpen && ui.layout.visible(document.getElementById("codex-quota-trigger"))) document.getElementById("codex-quota-trigger").click();
    return true;
  }
  let attempts = 0;
  ui.installRetryTimer = setInterval(() => {
    if (ui.disposed || install() || ++attempts >= 120) clearInterval(ui.installRetryTimer);
  }, 250);
  return false;
}
