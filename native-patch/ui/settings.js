import { releaseVersion } from "./release.js";
import { moneyText } from "./pricing.js";
import { compactLocalTokens } from "./config.js";

export function createSettings(ui) {
  const {localOnly, uiRevision, requestEpoch} = ui;
  const {notifySystem} = ui.alerts;
  const {settingsKey, usageTimeZones, words} = ui.config;
  const {slideSelection, toolIcon, settingsLayout, animateLocalLayout, animatePane, installLocalDetails,
    stopLocalMotions} = ui.motion;
  const {selfUpdateStages, updateSteps, dismissSeenUpdate, syncReleaseUI, requestReleaseCheck,
    requestSelfUpdate} = ui.release;
  const {createSyncSection} = ui.sync;

  let diagnosisRequest = null;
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
      [words("网络记录时间", "Network checked at"), network ? new Date(network.NetworkCheckedAt).toLocaleString(navigator.language, {hour12: ui.config.preferences.hour12}) : unknown],
    ];
    showDiagnosis(Object.entries(labels).map(([key, label]) => `${label}: ${data[key] === true
      ? words("正常", "OK") : data[key] === false ? words("未就绪", "Not ready") : words("未检查", "Not checked")}`).join("\n") +
      (Number.isInteger(data.WindowCount) ? `\n${words("可见入口／主窗口", "Visible entries / main windows")}: ${data.VisibleCardCount} / ${data.WindowCount}${data.UninspectedWindowCount ? ` (${words("未检查", "not checked")}: ${data.UninspectedWindowCount})` : ""}` : "") +
      (Array.isArray(data.StageCodes) && data.StageCodes.length ? "\n" + data.StageCodes.join(", ") : "") +
      "\n" + networkLines.map(([label, value]) => `${label}: ${value}`).join("\n") +
      (buildLines ? "\n" + buildLines : ""));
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
      ui.official.syncQuotaRetry();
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
      try { localStorage.setItem(settingsKey, JSON.stringify(ui.config.preferences)); feedback.textContent = words("已保存", "Saved"); }
      catch { feedback.textContent = words("无法保存设置，本次窗口内有效。", "Storage unavailable; settings apply to this window only."); }
      animateLocalLayout(panel,()=>panel.cqSyncOptions());
      ui.turns.renderTurns();
      ui.turns.scheduleTurnScan(0);
      ui.charts.syncLocalClock();
      ui.layout.installLayout();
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
      input.checked = ui.config.preferences[key];
      input.name = key;
      let changeSequence = 0;
      input.onchange = async () => {
        const sequence = ++changeSequence;
        if (key === "system" && input.checked) {
          let granted = false;
          try { granted = typeof Notification !== "undefined" && await Notification.requestPermission() === "granted"; }
          catch { /* Keep the switch off when the host rejects permission. */ }
          if (ui.disposed || !panel.isConnected || sequence !== changeSequence || !input.checked) return;
          input.checked = granted;
        }
        ui.config.preferences[key] = input.checked;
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
      select.onchange = () => { ui.config.preferences[key] = select.value; save(); };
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
      ui.config.preferences.timeZone = timeZone.value;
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
      ui.config.preferences.budgetLimit = Number(budgetLimit.value);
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
    input.value = ui.config.preferences.thresholds;
    input.placeholder = "20,10";
    input.oninput = () => input.setCustomValidity("");
    input.onchange = () => {
      input.value = input.value.trim().replaceAll("，", ",");
      if (!/^\d{1,2}(\s*,\s*\d{1,2}){0,3}$/.test(input.value) || input.value.split(",").some(value => Number(value) <= 0)) {
        input.setCustomValidity(words("输入 1–99，逗号分隔，最多四档。", "Enter 1–99, comma-separated, up to four thresholds."));
        input.reportValidity(); return;
      }
      input.setCustomValidity(""); ui.config.preferences.thresholds = input.value; save();
    };
    const field = document.createElement("span");
    field.className = "cq-threshold-field";
    const unit = document.createElement("span");
    unit.textContent = "%";
    unit.setAttribute("aria-hidden", "true");
    field.append(input, unit);
    thresholdRow.append(field); alertOptions.querySelector("label").after(thresholdRow);
    panel.cqSyncOptions=()=>{
      thresholdRow.hidden=localOnly || !ui.config.preferences.alerts;
      systemRow.hidden=!((!localOnly && (ui.config.preferences.alerts || ui.config.preferences.recovery)) || ui.config.preferences.budgetPeriod !== "off");
      testNotification.hidden = systemRow.hidden || !ui.config.preferences.system;
      turnUnit.value = ["weekly","tokens","api"].includes(ui.config.preferences.turnUnit) ? ui.config.preferences.turnUnit : "weekly";
      timeZone.value = ui.config.preferences.timeZone;
      turnUnit.parentElement.hidden = !ui.config.preferences.turnBadges;
      budgetPeriod.value = ["today","week"].includes(ui.config.preferences.budgetPeriod) ? ui.config.preferences.budgetPeriod : "off";
      budgetUnit.value = ui.config.preferences.budgetUnit === "api" ? "api" : "tokens";
      budgetUnit.parentElement.hidden = budgetRow.hidden = budgetPeriod.value === "off";
      budgetLimit.value = ui.config.preferences.budgetLimit > 0 ? String(ui.config.preferences.budgetLimit) : "";
      budgetSummary.textContent = budgetPeriod.value === "off" ? "" : budgetPeriod.selectedOptions[0].textContent +
        (ui.config.preferences.budgetLimit > 0 ? " · " + (budgetUnit.value === "api" ? moneyText(ui.config.preferences.budgetLimit) : compactLocalTokens(ui.config.preferences.budgetLimit).text + " token") : "");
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
      const id = `${requestEpoch}-diagnosis-${++ui.requestSequence}`;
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
      if (refreshAfterSync) ui.usage.requestLocalUsage(host);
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
      if (ui.disposed || !panel.isConnected || !networkPending || networkPending !== id) return;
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
        animateLocalLayout(panel,()=>panel.cqShowSettings(key));ui.official.syncQuotaRetry();syncReleaseUI();
      };
      tabs.append(button);body.append(area);
    }
    body.append(feedback);form.append(tabs,body);
    installLocalDetails(panel);
    panel.hidden = true;
    popup.append(panel);
    reveal(panel);
  };

  globalThis.__codexQuotaSettingsCleanup?.();
  const refreshUsageTimeZone = () => {
    ui.usage.renderSparkbar();
    const panel = document.getElementById("cq-local-usage");
    if (!panel) { ui.usage.warmSparkbar(); return; }
    const result = panel.querySelector(".cq-local-result");
    stopLocalMotions(result);
    delete result.dataset.loaded;
    const foot = panel.querySelector(".cq-local-result-stamp");
    delete foot.dataset.updatedAt;
    foot.textContent = "";
    foot.removeAttribute("title");
    panel.querySelector(".cq-local-refresh").title=words("刷新本机日志", "Refresh local logs");
    panel.cqSetInterval(panel.cqAppliedInterval);
    ui.usage.requestLocalUsage(panel);
  };
  const settingsChanged = (event) => {
    if (event.key === settingsKey || event.key === null) {
      ui.layout.invalidateHostTheme();
      const priorZone = ui.config.preferences.timeZone;
      ui.config.reloadSettings();
      if (priorZone !== ui.config.preferences.timeZone) refreshUsageTimeZone();
      ui.layout.installLayout();
      ui.turns.renderTurns();
      ui.turns.scheduleTurnScan(0);
      ui.charts.syncLocalClock();
      document.querySelectorAll('#cq-settings input[type="checkbox"]').forEach(input => {
        if (Object.hasOwn(ui.config.preferences, input.name)) input.checked = ui.config.preferences[input.name];
      });
      const panel=document.getElementById("cq-settings");
      if (panel) {
        const thresholds=panel.querySelector('input[name="thresholds"]');
        thresholds.value=ui.config.preferences.thresholds;
        thresholds.setCustomValidity("");
        animateLocalLayout(panel,()=>panel.cqSyncOptions());
      }
    }
  };
  window.addEventListener("storage", settingsChanged);
  globalThis.__codexQuotaSettingsCleanup = () => window.removeEventListener("storage", settingsChanged);

  return {
    sanitizeNetworkDiagnosis, openSettings,
    cancelDiagnosis() { diagnosisRequest = null; },
  };
}
