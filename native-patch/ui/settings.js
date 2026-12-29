import { releaseVersion, builtinUpdateProxies, normalizeCustomUpdateProxy, sanitizeUpdateDiagnosis } from "./release.js";
import { moneyText } from "./pricing.js";
import { compactLocalTokens, releaseDate } from "./config.js";

export function createSettings(ui) {
  const {localOnly, uiRevision, requestEpoch} = ui;
  const {notifySystem} = ui.alerts;
  const {settingsKey, usageTimeZones, words} = ui.config;
  const {slideSelection, toolIcon, settingsLayout, animateLocalLayout, animatePane, installLocalDetails} = ui.motion;
  const {selfUpdateStages, updateSteps, dismissSeenUpdate, syncReleaseUI, requestReleaseCheck,
    requestSelfUpdate, saveUpdateSettings} = ui.release;
  const {createSyncSection} = ui.sync;

  let diagnosisRequest = null;
  const requestErrorReasons = {
    AUTH_REQUIRED: words("请重新登录", "Sign in again"),
    RATE_LIMITED: words("服务端限流", "Rate limited"),
    REQUEST_TIMEOUT: words("刷新超时，可重试", "Refresh timed out; retry"),
    NETWORK_CONFIG_INVALID: words("网络代理配置无效或不兼容（不支持 IPv6 字面地址），请运行 configure_network.ps1 更换或切回系统网络", "Invalid or unsupported network proxy (IPv6 literals disallowed); run configure_network.ps1 to update or switch to system network"),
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
        if (url.protocol !== "http:" || !url.hostname || url.hostname.startsWith("[")) return null;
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
    const formatUpdateReport = raw => {
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "";
      const {diagStageLabels, diagRouteLabels, diagSourceLabels, diagCategoryLabels, formatDiagDetail} = ui.release;
      const routeNames = {auto: words("自动", "Auto"), direct: words("仅 GitHub", "GitHub only"), proxy: words("加速代理", "Mirror proxy")};
      const curVer = releaseVersion(raw.CurrentVersion) ? `v${raw.CurrentVersion}` : null;
      const latVer = releaseVersion(raw.LatestVersion) ? `v${raw.LatestVersion}` : null;
      const minVer = releaseVersion(raw.MinimumRequiredVersion) ? `v${raw.MinimumRequiredVersion}` : null;
      const srcLabel = typeof raw.Source === "string" && Object.hasOwn(diagSourceLabels, raw.Source) ? diagSourceLabels[raw.Source] : null;
      const routeLabel = typeof raw.Route === "string" && Object.hasOwn(routeNames, raw.Route) ? routeNames[raw.Route] : null;
      const cat = typeof raw.Category === "string" && Object.hasOwn(diagCategoryLabels, raw.Category) ? raw.Category : null;
      const stage = typeof raw.Stage === "string" && Object.hasOwn(diagStageLabels, raw.Stage) ? raw.Stage : null;
      const detail = typeof raw.DetailCode === "string" ? formatDiagDetail(raw.DetailCode) : "";
      const writable = raw.StateWritable !== false;
      const healthy = !raw.ErrorCode && writable && (!cat || cat === "OK") && !raw.SelfUpdateErrorCode;
      if (healthy) {
        const parts = [
          words("正常", "OK"),
          latVer ? (curVer && latVer !== curVer ? `${curVer} → ${latVer}` : latVer) : curVer,
          srcLabel,
          routeLabel ? `${words("线路", "Route")} ${routeLabel}` : null,
          Number.isInteger(raw.DurationMs) && raw.DurationMs >= 0 && raw.DurationMs <= 600000 ? `${raw.DurationMs} ms` : null,
        ].filter(Boolean);
        return parts.length ? `${words("更新检查", "Update check")}: ${parts.join(" · ")}` : "";
      }
      const lines = [
        `${words("更新检查", "Update check")}: ${cat ? diagCategoryLabels[cat] : words("异常", "Attention")}${detail ? ` (${detail})` : ""}`,
      ];
      const meta = [
        stage ? `${words("阶段", "Stage")} ${diagStageLabels[stage]}` : null,
        routeLabel ? `${words("下载线路", "Download route")} ${routeLabel}` : null,
        Number.isInteger(raw.HttpStatus) && raw.HttpStatus >= 100 && raw.HttpStatus <= 599 ? `HTTP ${raw.HttpStatus}` : null,
        Number.isInteger(raw.DurationMs) && raw.DurationMs >= 0 && raw.DurationMs <= 600000 ? `${raw.DurationMs} ms` : null,
      ].filter(Boolean);
      if (meta.length) lines.push(`${words("更新详情", "Update detail")}: ${meta.join(" · ")}`);
      if (latVer || minVer) {
        const vers = [latVer ? `${words("最近确认", "Last verified")} ${latVer}` : null, minVer ? `${words("最低必更", "Min required")} ${minVer}` : null].filter(Boolean);
        lines.push(`${words("版本状态", "Version state")}: ${vers.join(" · ")}`);
      }
      if (!writable) lines.push(`${words("更新存储", "Update storage")}: ${words("不可写（仅只读查询，已禁止安装）", "Unwritable (read-only, install blocked)")}`);
      if (releaseDate(raw.NextCheckAt)) {
        lines.push(`${words("下次更新重试", "Next update retry")}: ${new Date(raw.NextCheckAt).toLocaleString(navigator.language, {hour12: ui.config.preferences.hour12})}`);
      }
      const cleanAttempts = sanitizeUpdateDiagnosis({attempts: raw.Attempts})?.attempts || [];
      if (cleanAttempts.length > 0) {
        lines.push(`${words("更新链路", "Update trace")}: ` + cleanAttempts.map(a =>
          `${diagStageLabels[a.stage] || a.stage} [${diagRouteLabels[a.route] || a.route}, ${diagCategoryLabels[a.category] || a.category}${a.httpStatus ? ` ${a.httpStatus}` : ""}, ${a.durationMs}ms]`
        ).join(" → "));
      }
      return lines.join("\n");
    };
    const updateLines = formatUpdateReport(data?.UpdateDiagnostics);
    const showDiagnosis = text => settingsLayout(output.parentElement, () => {
      output.closest("#cq-settings").querySelector(".cq-copy").hidden=Boolean(data.errorCode && !buildLines && !updateLines);
      output.textContent=text;
    });
    if (data?.errorCode) {
      const message = data.errorCode === "PWSH7_NOT_FOUND" ? words("请安装 PowerShell 7 或将 pwsh.exe 加入 PATH，再运行自检。", "Install PowerShell 7 or add pwsh.exe to PATH, then retry.") :
        words("自检未完成，请重试或运行 doctor.ps1。", "Diagnosis unavailable. Retry or run doctor.ps1.");
      showDiagnosis([message, updateLines, buildLines].filter(Boolean).join("\n"));
      return;
    }
    const labels = {TaskActionMatches: words("启动任务", "Startup task"), HelperWindowless: words("无窗口 Helper", "Windowless helper"),
      CdpEndpointFound: words("调试连接", "Debug connection"), MainPageFound: words("主页面", "Main page"), CardVisible: words("入口可见", "Entry visible")};
    const network = sanitizeNetworkDiagnosis(data);
    const syncLabels = {
      NotConfigured: words("未配置","Not configured"), Disabled: words("已停用","Disabled"),
      SYNC_PROVIDER_UNSUPPORTED: ui.sync.syncError("SYNC_PROVIDER_UNSUPPORTED"),
      RecentPresence: words("近期有心跳","Recent heartbeat"), NoRecentPresence: words("缓存无近期心跳","No recent cached heartbeat"),
      Manual: words("手动","Manual"), Attention: words("需检查","Attention"),
      PEER_COVERAGE_STALE: words("在线成员用量滞后","Online peer usage stale"),
      ACCOUNT_UNCONFIRMED: words("历史账号待确认","Unconfirmed account"),
      SOURCE_UNCONFIRMED: words("计费来源待确认","Unconfirmed source"),
      PEER_ERROR: words("成员同步异常","Peer sync error"), HISTORY_HELD: words("部分历史保留旧值","History held"),
      SCAN_INCOMPLETE: words("扫描不完整","Scan incomplete"), UPLOAD_PENDING: words("等待上传","Upload pending"),
      BILLING_PARTIAL: words("计费数据不完整","Partial billing"), HISTORY: words("历史不匹配","History mismatch"),
      CONFLICT: words("远端记录变化","Remote conflict"), READ: words("日志读取失败","Log read failed"),
    };
    const syncChecks = Array.isArray(data.SyncChecks) ? data.SyncChecks.filter(Array.isArray) : [];
    const calibration = [];
    if (ui.usage.estimateIssue) calibration.push([words("所选时段估算","Selected interval estimate"),ui.usage.estimateIssue]);
    for (const check of data.Calibration || []) {
      const label = words("后台校准 ", "Background calibration ") + check.Plan;
      if (check.Error) {
        calibration.push([label,words("记录读取失败","Ledger unavailable")]);
        continue;
      }
      const initial = [];
      for (const m of check.Models) {
        if (!m.ValidDays && !m.FitDays && m.ModelDial === 100) {
          initial.push(m.Model.slice(4));
          continue;
        }
        const weights = m.Recent || m.History || m.ModelDial
          ? words(`近期 ${m.Recent}% · 历史 ${m.History}% · ModelDial ${m.ModelDial}%`,
                  `Recent ${m.Recent}% · History ${m.History}% · ModelDial ${m.ModelDial}%`)
          : words("校准暂停","Calibration paused");
        const sample = m.CarriedDays
          ? words(`有效 ${m.ValidDays} 天 · 沿用 ${m.CarriedDays} 天前的校准值`,
              `${m.ValidDays} valid days · Using calibration from ${m.CarriedDays}d ago`)
          : words(`有效 ${m.ValidDays} 天 · 参与 ${m.FitDays} 天`, `${m.ValidDays} valid days · ${m.FitDays} fit days`);
        calibration.push([label+" "+m.Model.slice(4),sample + " · " + weights]);
      }
      if (Number.isInteger(check.PairedRuns)) calibration.push([words("新旧算法对照 ","Comparison ")+check.Plan,
        check.PairedRuns ? words(check.PairedRuns+" 组",check.PairedRuns+" pairs") : words("收集样本中","Collecting samples")]);
      if (initial.length) calibration.push([label+" · ModelDial 100%",initial.join(" · ")]);
      const reasons = {small:words("增量小","Small"),partial:words("缺记录","Gaps"),conflict:words("采样冲突","Conflicts"),
        invalid:words("计费不明","Unpriced"),empty:words("无用量","Empty"),mixed:words("混合模型","Mixed"),
        edge:words("边界误差","Edges"),paid:"Credits",unattributed:words("账号增量未匹配","Unmatched account usage")};
      const excluded=Object.entries(check.Rejections).map(([key,n])=>reasons[key]+" "+n);
      if (excluded.length) calibration.push([words("截断或跳过次数 ","Cuts or skips ")+check.Plan,excluded.join(" · ")]);
    }
    const networkLines = [
      ...calibration,
      ...syncChecks.map((codes,i) => [words("同步缓存","Sync cache") + (syncChecks.length>1 ? " " + (i+1) : ""),
        codes.map(code => syncLabels[code] || code).join(" · ")]),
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
      (updateLines ? "\n" + updateLines : "") +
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
      ui.usage.scheduleMembers();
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
      <section class="cq-general-pane"><div class="cq-display-options" role="group"></div><div class="cq-appearance-options" role="group"></div><div class="cq-time-options" role="group"></div></section>
      <section class="cq-alert-pane"><div class="cq-alert-options" role="group"></div></section>
      <div class="cq-tools"><button type="button" class="cq-doctor"></button><button type="button" class="cq-copy"></button>
        <div class="cq-release"><div class="cq-release-row"><a class="cq-release-link" target="_blank" rel="noopener noreferrer" href="https://github.com/DrFanghaiz/codex-usage-card/releases/latest"><span></span><span></span></a>
          <button type="button" class="cq-self-update" hidden></button></div>
          <div class="cq-self-update-progress" hidden>
            <div class="cq-self-update-progress-head" aria-hidden="true"><span><span class="cq-self-update-label"></span><span class="cq-self-update-bytes"></span></span><span class="cq-self-update-percent"></span></div>
            <div class="cq-self-update-track" role="progressbar" aria-valuemin="0" aria-valuemax="100"><div class="cq-self-update-fill"></div></div>
            <div class="cq-self-update-steps" aria-hidden="true">${updateSteps.map(key=>`<span>${selfUpdateStages[key].step}</span>`).join("")}</div>
          </div>
          <p class="cq-self-update-status" role="status"></p>
          <details class="cq-update-diag" hidden><summary><span class="cq-update-diag-summary"></span></summary><div class="cq-local-detail-body"><div class="cq-update-diag-body"></div><button type="button" class="cq-update-diag-copy"></button></div></details></div>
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
    let feedbackRevision = 0;
    const showFeedback = (row, text = "", warning = false) => {
      feedbackRevision++;
      if (text) row.after(feedback);
      feedback.toggleAttribute("data-cq-warning", warning);
      feedback.textContent = text;
      if (!text || !row.getClientRects().length) return;
      const viewport = body.getBoundingClientRect(), target = row.getBoundingClientRect();
      if (target.bottom >= viewport.top && target.top < viewport.bottom)
        feedback.scrollIntoView({block:"nearest", inline:"nearest", behavior:"instant"});
    };
    const save = (row, message = "") => {
      let error = "";
      try { localStorage.setItem(settingsKey, JSON.stringify(ui.config.preferences)); }
      catch { error = words("无法保存设置，本次窗口内有效。", "Storage unavailable; settings apply to this window only."); }
      animateLocalLayout(panel,()=>{
        panel.cqSyncOptions();
        showFeedback(row, error || message, Boolean(error));
      });
      ui.turns.renderTurns();
      ui.turns.scheduleTurnScan(0);
      ui.charts.syncLocalClock();
      ui.layout.installLayout();
    };
    const displayOptions = panel.querySelector(".cq-display-options");
    const appearanceOptions = panel.querySelector(".cq-appearance-options");
    const timeOptions = panel.querySelector(".cq-time-options");
    const alertOptions = panel.querySelector(".cq-alert-options");
    displayOptions.setAttribute("aria-label", words("用量显示", "Usage display"));
    appearanceOptions.setAttribute("aria-label", words("外观配色", "Appearance"));
    timeOptions.setAttribute("aria-label", words("时间", "Time"));
    alertOptions.setAttribute("aria-label", words("提醒", "Alerts"));
    const rowClass = "cq-setting-row";
    for (const [key, label] of [["alerts", words("额度不足时提醒", "Low quota alerts")],
      ["recovery", words("额度恢复时提醒", "Quota recovery alerts")], ["system", words("系统通知", "System notifications")],
      ["turnBadges", words("显示每条回复的用量", "Show usage per reply")], ["hour12", words("12 小时制", "12-hour clock")]]) {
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
        save(row, key === "system" && !input.checked ? words("仅在控件内提醒", "In-app alerts only") : "");
      };
      const toggle = document.createElement("span");
      toggle.className = "cq-switch";
      const track = document.createElement("span");
      track.className = "cq-switch-track";
      track.setAttribute("aria-hidden", "true");
      toggle.append(input, track);
      row.append(toggle);
      (key === "hour12" ? timeOptions : key === "turnBadges" ? displayOptions : alertOptions).append(row);
    }
    const addChoice = (area, key, title, options) => {
      const label = document.createElement("label"), select = document.createElement("select");
      label.className = rowClass;
      label.textContent = title;
      select.name = key;
      for (const [value, text] of options) select.add(new Option(text,value));
      select.onchange = () => { ui.config.preferences[key] = select.value; save(label); };
      label.append(select); area.append(label);
      return select;
    };
    const turnUnit = addChoice(displayOptions, "turnUnit", words("显示单位","Unit"),
      [["weekly", localOnly ? words("本机用量","Local usage") : words("周额度等值","Weekly equiv.")],
        ["tokens","Token"],["api",words("API 等值","API equivalent")]]);
    const turnUnitRow=turnUnit.closest("label");
    turnUnitRow.classList.add("cq-setting-subrow");
    displayOptions.firstElementChild.after(turnUnitRow);
    const accentMode = addChoice(appearanceOptions, "accentMode", words("强调色", "Accent"), [
      ["codex", words("跟随 Codex", "Codex")],
      ["system", words("跟随系统", "System")],
      ["neutral", words("中性单色", "Neutral")],
      ["custom", words("自定义", "Custom")],
    ]);
    const accentColorRow = document.createElement("div");
    accentColorRow.className = rowClass + " cq-setting-subrow cq-accent-color-row";
    const accentColorLabel = document.createElement("span");
    accentColorLabel.textContent = words("主色", "Color");
    const swatchGroup = document.createElement("div");
    swatchGroup.className = "cq-accent-swatches";
    swatchGroup.setAttribute("role", "group");
    swatchGroup.setAttribute("aria-label", words("自定义强调色", "Custom accent color"));
    const accentPresets = [
      ["#2563eb", words("蓝色", "Blue")],
      ["#0d9488", words("青色", "Teal")],
      ["#16a34a", words("绿色", "Green")],
      ["#d97706", words("琥珀", "Amber")],
      ["#7c3aed", words("紫色", "Violet")],
    ];
    const swatchButtons = accentPresets.map(([hex, label]) => {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "cq-accent-swatch";
      btn.dataset.color = hex;
      btn.style.setProperty("--cq-swatch", hex);
      btn.title = label;
      btn.setAttribute("aria-label", label);
      btn.setAttribute("aria-pressed", "false");
      btn.onclick = () => {
        ui.config.preferences.accentColor = hex;
        save(accentColorRow);
      };
      swatchGroup.append(btn);
      return btn;
    });
    const colorInput = document.createElement("input");
    colorInput.type = "color";
    colorInput.name = "accentColor";
    colorInput.className = "cq-accent-picker";
    colorInput.setAttribute("aria-label", words("自定义颜色", "Pick custom color"));
    colorInput.value = ui.config.preferences.accentColor;
    colorInput.oninput = () => {
      if (!/^#[0-9a-f]{6}$/i.test(colorInput.value)) return;
      ui.config.preferences.accentColor = colorInput.value.toLowerCase();
      for (const btn of swatchButtons) btn.setAttribute("aria-pressed", String(btn.dataset.color === ui.config.preferences.accentColor));
      try { localStorage.setItem(settingsKey, JSON.stringify(ui.config.preferences)); } catch { /* handled on commit */ }
      ui.layout.installLayout();
    };
    colorInput.onchange = () => {
      if (!/^#[0-9a-f]{6}$/i.test(colorInput.value)) return;
      ui.config.preferences.accentColor = colorInput.value.toLowerCase();
      save(accentColorRow);
    };
    swatchGroup.append(colorInput);
    accentColorRow.append(accentColorLabel, swatchGroup);
    appearanceOptions.append(accentColorRow);
    const dataPalette = addChoice(appearanceOptions, "dataPalette", words("图表配色", "Chart palette"), [
      ["semantic", words("柔和语义", "Semantic")],
      ["monochrome", words("中性单色", "Monochrome")],
      ["colorblind", words("色觉友好", "Colorblind-safe")],
    ]);
    const timeZone = addChoice(timeOptions, "timeZone", words("统计时区", "Time zone"),
      [...usageTimeZones].map(([id, label]) => [id, words(...label)]));
    timeZone.onchange = () => {
      ui.config.preferences.timeZone = timeZone.value;
      refreshUsageTimeZone();
      save(timeZone.closest("label"));
    };
    const budget = document.createElement("details"), budgetHeading = document.createElement("summary");
    budget.className = "cq-budget";
    const budgetLabel = document.createElement("span"), budgetSummary = document.createElement("span"), budgetAmount = document.createElement("span");
    budgetLabel.textContent = words("本机预算","Local budget");
    budgetHeading.append(budgetLabel,budgetSummary,budgetAmount,toolIcon("chevron","cq-local-detail-arrow"));
    budget.append(budgetHeading);
    const budgetPeriod = addChoice(budget, "budgetPeriod", words("周期","Period"),
      [["off",words("关闭","Off")],["today",words("每日","Daily")],["week",words("每周","Weekly")]]);
    const budgetUnit = addChoice(budget, "budgetUnit", words("单位","Unit"), [["tokens","Token"],["api",words("USD 等值","USD equivalent")]]);
    const budgetRow = document.createElement("label"), budgetLimit = document.createElement("input");
    budgetRow.className = rowClass;
    budgetRow.textContent = words("预算上限","Limit");
    budgetLimit.type = "number"; budgetLimit.min = "0"; budgetLimit.max = "1000000000000000"; budgetLimit.step = "any"; budgetLimit.name = "budgetLimit";
    budgetLimit.placeholder = words("输入上限", "Enter limit");
    budgetLimit.setAttribute("aria-label", budgetRow.textContent);
    budgetRow.append(budgetLimit); budget.append(budgetRow); alertOptions.after(budget);
    const testNotification = document.createElement("button");
    testNotification.type = "button";
    testNotification.className = rowClass + " cq-setting-subrow";
    testNotification.textContent = words("发送测试通知", "Send test notification");
    testNotification.onclick = () => {
      const sent = notifySystem(words("这是一条测试提醒。", "This is a test notification."), "codex-usage-card-test");
      showFeedback(testNotification, sent ? words("已发送", "Sent") : words("系统通知不可用", "System notification unavailable"), !sent);
    };
    const systemRow = alertOptions.querySelector('input[name="system"]').closest("label");
    systemRow.after(testNotification);
    const thresholdRow = document.createElement("label");
    thresholdRow.className = rowClass;
    thresholdRow.classList.add("cq-setting-subrow");
    thresholdRow.textContent = words("剩余额度", "Remaining");
    const input = document.createElement("input");
    input.name = "thresholds";
    input.setAttribute("aria-label", words("提醒阈值，百分比，逗号分隔", "Alert thresholds, percent, comma-separated"));
    input.placeholder = "20,10";
    const field = document.createElement("span");
    field.className = "cq-threshold-field";
    const unit = document.createElement("span");
    unit.textContent = "%";
    unit.setAttribute("aria-hidden", "true");
    field.append(input, unit);
    thresholdRow.append(field); alertOptions.querySelector("label").after(thresholdRow);
    const normalizeThresholds = value => value.split(/[,，]/).map(part=>part.trim()).join(",");
    for (const control of [input, budgetLimit]) {
      const row = control.closest("label");
      row.classList.add("cq-value-row");
      const error = document.createElement("span");
      error.className = "cq-field-error";
      error.id = "cq-error-" + control.name;
      error.setAttribute("role","status");
      control.setAttribute("aria-describedby",error.id);
      row.append(error);
      const setError = text => {
        control.setCustomValidity(text);
        if (text) control.setAttribute("aria-invalid","true");
        else control.removeAttribute("aria-invalid");
        error.textContent = text;
      };
      control.oninput = () => setError("");
      const commit = () => {
        if (control === input) {
          input.value = normalizeThresholds(input.value);
          if (!/^\d{1,2}(,\d{1,2}){0,3}$/.test(input.value) || input.value.split(",").some(value => !Number(value))) {
            setError(words("输入 1–99，逗号分隔，最多四档。", "Enter 1–99, comma-separated, up to four thresholds."));
            return;
          }
          ui.config.preferences.thresholds = input.value;
        } else if (!budgetLimit.validity.valid) {
          setError(words("请输入 0 至 1,000,000,000,000,000 的数字。", "Enter a number from 0 to 1,000,000,000,000,000."));
          return;
        } else ui.config.preferences.budgetLimit = Number(budgetLimit.value);
        setError("");
        save(row);
      };
      control.onchange = commit;
      control.onkeydown = event => {
        if (event.key === "Enter" && !event.isComposing) {
          event.preventDefault();
          commit();
        }
      };
    }
    panel.cqSyncOptions=(reload=false)=>{
      if (reload) {
        input.value=normalizeThresholds(ui.config.preferences.thresholds);
        input.oninput();
        budgetLimit.oninput();
      }
      const hasBudget = ["today","week"].includes(ui.config.preferences.budgetPeriod) && ui.config.preferences.budgetLimit > 0;
      thresholdRow.hidden=localOnly || !ui.config.preferences.alerts;
      systemRow.hidden=!((!localOnly && (ui.config.preferences.alerts || ui.config.preferences.recovery)) || hasBudget);
      alertOptions.hidden = localOnly && systemRow.hidden;
      testNotification.hidden = systemRow.hidden || !ui.config.preferences.system;
      turnUnit.value = ["weekly","tokens","api"].includes(ui.config.preferences.turnUnit) ? ui.config.preferences.turnUnit : "weekly";
      accentMode.value = ["codex","system","neutral","custom"].includes(ui.config.preferences.accentMode) ? ui.config.preferences.accentMode : "codex";
      accentColorRow.hidden = accentMode.value !== "custom";
      colorInput.value = ui.config.preferences.accentColor;
      for (const btn of swatchButtons) btn.setAttribute("aria-pressed", String(btn.dataset.color === ui.config.preferences.accentColor));
      dataPalette.value = ["semantic","monochrome","colorblind"].includes(ui.config.preferences.dataPalette) ? ui.config.preferences.dataPalette : "semantic";
      timeZone.value = ui.config.preferences.timeZone;
      turnUnit.parentElement.hidden = !ui.config.preferences.turnBadges;
      budgetPeriod.value = ["today","week"].includes(ui.config.preferences.budgetPeriod) ? ui.config.preferences.budgetPeriod : "off";
      budgetUnit.value = ui.config.preferences.budgetUnit === "api" ? "api" : "tokens";
      budgetUnit.parentElement.hidden = budgetRow.hidden = budgetPeriod.value === "off";
      if (reload || budgetLimit.validity.valid) budgetLimit.value = ui.config.preferences.budgetLimit > 0 ? String(ui.config.preferences.budgetLimit) : "";
      budgetSummary.textContent = budgetPeriod.value === "off" || hasBudget
        ? budgetPeriod.selectedOptions[0].textContent : words("未设上限","No limit set");
      budgetAmount.textContent = !hasBudget ? "" : budgetUnit.value === "api"
        ? moneyText(ui.config.preferences.budgetLimit) : compactLocalTokens(ui.config.preferences.budgetLimit).text + " tokens";
    };
    panel.cqSyncOptions(true);
    const doctor = panel.querySelector(".cq-doctor");
    doctor.textContent = words("运行自检", "Run diagnosis");
    doctor.append(toolIcon("chevron","cq-local-detail-arrow"));
    doctor.onclick = () => {
      settingsLayout(doctor, () => {
        showFeedback(doctor);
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
      const revision = ++feedbackRevision, scope = globalThis.__codexQuotaSessionScope;
      let copied = false;
      try { await navigator.clipboard.writeText(panel.querySelector("pre").textContent); copied = true; }
      catch { /* Clipboard permission may be unavailable. The report stays selectable. */ }
      if (revision !== feedbackRevision || scope !== globalThis.__codexQuotaSessionScope ||
          ui.disposed || !panel.isConnected || panel.inert || !popup.matches(":popover-open")) return;
      showFeedback(copyButton, copied ? words("已复制", "Copied") :
        words("复制失败，请选中文字手动复制。", "Copy failed. Select the diagnostic text to copy manually."), !copied);
    };
    panel.cqReturn = () => {
      dismissSeenUpdate();
      const refreshAfterSync = panel.cqSyncDirty?.();
      panel.cqCloseSync();
      clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
      diagnosisRequest = null;
      animatePane(host, panel, false);
      ui.usage.scheduleMembers();
      if (refreshAfterSync || (((host.cqBillingDirty && host.cqPeriod !== "custom") || ui.usage.localUsagePlanStale || host.cqReferenceDirty) && !ui.usage.readingUsage)) ui.usage.requestLocalUsage(host);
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
    const updateRouteCard = document.createElement("div");
    updateRouteCard.className = "cq-update-route";
    updateRouteCard.setAttribute("role", "group");
    updateRouteCard.setAttribute("aria-label", words("更新下载线路", "Update download route"));
    const updateRouteSelect = addChoice(updateRouteCard, "updateRoute", words("下载线路", "Download route"), [
      ["auto", words("自动", "Auto")],
      ["direct", words("仅 GitHub", "GitHub only")],
      ["proxy", words("加速代理", "Mirror proxy")],
    ]);
    const updateProxySelect = addChoice(updateRouteCard, "updateProxy", words("加速代理", "Mirror proxy"), [
      ...builtinUpdateProxies.map(host => [host, host]),
      ["custom", words("自定义…", "Custom…")],
    ]);
    const updateProxyRow = updateProxySelect.closest("label");
    updateProxyRow.classList.add("cq-setting-subrow");
    const updateCustomRow = document.createElement("div");
    updateCustomRow.className = rowClass + " cq-setting-subrow cq-update-custom-row";
    const updateCustomInput = document.createElement("input");
    updateCustomInput.type = "url";
    updateCustomInput.name = "updateCustomProxy";
    updateCustomInput.placeholder = "https://mirror.example.com";
    updateCustomInput.spellcheck = false;
    updateCustomInput.autocomplete = "off";
    updateCustomInput.setAttribute("aria-label", words("自定义加速代理地址", "Custom mirror proxy URL"));
    const updateCustomSave = document.createElement("button");
    updateCustomSave.type = "button";
    updateCustomSave.className = "cq-update-custom-save";
    updateCustomSave.textContent = words("保存", "Save");
    updateCustomRow.append(updateCustomInput, updateCustomSave);
    const updateRouteStatus = document.createElement("p");
    updateRouteStatus.className = "cq-update-route-status";
    updateRouteStatus.setAttribute("role", "status");
    updateRouteCard.append(updateCustomRow, updateRouteStatus);
    let customProxyDraft = false, draftRevision = 0, pendingRoute = null, pendingProxy = null;
    const warningMessageFor = settings => settings?.fallbackDirect
      ? words("更新配置异常，已临时仅使用 GitHub，请重新选择线路以恢复。", "Update settings unavailable; using GitHub only until you save a route.")
      : settings?.trustedFallback
      ? words("更新配置暂时无法读取，正沿用上次设置。", "Update settings unreadable; keeping the last trusted route.")
      : "";
    const renderUpdateRoute = (settings = ui.release.updateSettings, statusText = null) => {
      const route = pendingRoute ?? settings.route;
      updateRouteSelect.value = route;
      const showProxy = route !== "direct";
      updateProxyRow.hidden = !showProxy;
      const effectiveProxy = customProxyDraft ? "custom" : (pendingProxy ?? settings.proxy);
      updateProxySelect.value = effectiveProxy;
      updateCustomRow.hidden = !showProxy || effectiveProxy !== "custom";
      if (!customProxyDraft) {
        updateCustomInput.value = settings.customProxy || "";
      }
      if (statusText !== null) updateRouteStatus.textContent = statusText;
      else updateRouteStatus.textContent = warningMessageFor(settings);
    };
    panel.cqSyncUpdateSettings = (settings, statusText, source = "broadcast") => {
      if (source !== "background" && !ui.release.hasPendingUpdateSettings) {
        pendingRoute = null;
        pendingProxy = null;
      }
      const nextStatus = statusText || warningMessageFor(settings);
      animateLocalLayout(panel, () => renderUpdateRoute(settings, nextStatus));
    };
    const updateRouteErrorText = code => code === "UPDATE_PROXY_INVALID"
      ? words("请输入有效的 https:// 代理地址", "Enter a valid https:// mirror URL")
      : words("无法保存更新线路设置", "Could not save update route");
    const commitUpdateRoute = (patch, clearDraft = false) => {
      const submittedRevision = draftRevision;
      updateRouteStatus.textContent = "";
      saveUpdateSettings(patch, reply => {
        if (!ui.release.hasPendingUpdateSettings) {
          pendingRoute = null;
          pendingProxy = null;
        }
        if (reply?.errorCode) {
          animateLocalLayout(panel, () => renderUpdateRoute(ui.release.updateSettings, updateRouteErrorText(reply.errorCode)));
          return;
        }
        if (clearDraft && draftRevision === submittedRevision) customProxyDraft = false;
        animateLocalLayout(panel, () => renderUpdateRoute(ui.release.updateSettings, warningMessageFor(ui.release.updateSettings)));
      });
    };
    updateRouteSelect.onchange = () => {
      const route = updateRouteSelect.value;
      if (route === "direct") customProxyDraft = false;
      pendingRoute = route;
      animateLocalLayout(panel, () => renderUpdateRoute(ui.release.updateSettings, ""));
      commitUpdateRoute({route});
    };
    updateProxySelect.onchange = () => {
      const proxy = updateProxySelect.value;
      const current = ui.release.updateSettings;
      if (proxy === "custom") {
        customProxyDraft = !current.customProxy;
        if (current.customProxy) pendingProxy = "custom";
        animateLocalLayout(panel, () => renderUpdateRoute(current, ""));
        if (current.customProxy) {
          commitUpdateRoute({proxy: "custom", customProxy: current.customProxy}, false);
        } else {
          updateCustomInput.focus();
        }
        return;
      }
      customProxyDraft = false;
      pendingProxy = proxy;
      animateLocalLayout(panel, () => renderUpdateRoute(current, ""));
      commitUpdateRoute({proxy});
    };
    const submitCustomProxy = () => {
      const normalized = normalizeCustomUpdateProxy(updateCustomInput.value);
      if (!normalized) {
        animateLocalLayout(panel, () => { updateRouteStatus.textContent = updateRouteErrorText("UPDATE_PROXY_INVALID"); });
        updateCustomInput.focus();
        return;
      }
      updateCustomInput.value = normalized;
      pendingProxy = "custom";
      commitUpdateRoute({proxy: "custom", customProxy: normalized}, true);
    };
    updateCustomSave.onclick = submitCustomProxy;
    updateCustomInput.oninput = () => {
      customProxyDraft = true;
      draftRevision++;
    };
    updateCustomInput.onkeydown = event => {
      if (event.key === "Enter") { event.preventDefault(); submitCustomProxy(); }
      else if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        customProxyDraft = false;
        animateLocalLayout(panel, () => renderUpdateRoute(ui.release.updateSettings, warningMessageFor(ui.release.updateSettings)));
        updateProxySelect.focus();
      }
    };
    renderUpdateRoute(ui.release.updateSettings, null);
    tools.append(release, updateRouteCard, reference, panel.querySelector(".cq-tools"), panel.querySelector("#cq-diagnosis"));
    reference.hidden = false;
    displayOptions.prepend(host.cqReferenceRow, host.cqPlanStatus);
    const quotaRetry = document.createElement("p");
    quotaRetry.id = "cq-quota-retry";
    quotaRetry.hidden = true;
    if (!localOnly) tools.append(quotaRetry);
    const checkRelease = document.createElement("button");
    checkRelease.type = "button";
    checkRelease.className = "cq-check-release";
    checkRelease.onclick = () => requestReleaseCheck(true);
    release.querySelector(".cq-release-row").append(checkRelease);
    const updateDiagSummary = release.querySelector(".cq-update-diag > summary");
    if (updateDiagSummary) updateDiagSummary.append(toolIcon("chevron", "cq-local-detail-arrow"));
    const updateDiagCopy = release.querySelector(".cq-update-diag-copy");
    if (updateDiagCopy) {
      updateDiagCopy.textContent = words("复制更新诊断", "Copy update diagnostics");
      updateDiagCopy.onclick = async () => {
        const revision = ++feedbackRevision, scope = globalThis.__codexQuotaSessionScope;
        let copied = false;
        try { await navigator.clipboard.writeText(release.querySelector(".cq-update-diag-body").textContent); copied = true; }
        catch { /* Clipboard permission may be unavailable. */ }
        if (revision !== feedbackRevision || scope !== globalThis.__codexQuotaSessionScope ||
            ui.disposed || !panel.isConnected || panel.inert || !popup.matches(":popover-open")) return;
        showFeedback(release, copied ? words("已复制更新诊断", "Update diagnostics copied") :
          words("复制失败，请选中文字手动复制。", "Copy failed. Select the text to copy manually."), !copied);
      };
    }
    tools.querySelector(".cq-self-update").onclick = requestSelfUpdate;
    const connectionCard=document.createElement("div");
    connectionCard.className="cq-connection-card";
    tools.querySelector(".cq-tools").before(connectionCard);
    connectionCard.append(tools.querySelector(".cq-tools"));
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
      showFeedback(alertOptions, active==="alerts" && (!navigator.locks || !globalThis.__codexQuotaSessionScope)
        ? words("连接后台后可用", "Alerts require a compatible connection.") : "");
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
    const {period,range} = panel.cqPendingUsage || {period:panel.cqPeriod,range:panel.cqAppliedInterval};
    panel.cqSetInterval(range);
    ui.usage.requestLocalUsage(panel,{period,interval:range});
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
      if (panel) animateLocalLayout(panel,()=>panel.cqSyncOptions(true));
    }
  };
  window.addEventListener("storage", settingsChanged);
  globalThis.__codexQuotaSettingsCleanup = () => window.removeEventListener("storage", settingsChanged);

  return {
    sanitizeNetworkDiagnosis, openSettings,
    cancelDiagnosis() { diagnosisRequest = null; },
  };
}
