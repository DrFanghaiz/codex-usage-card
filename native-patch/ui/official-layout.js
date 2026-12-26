export function createOfficialLayout(ui) {
  const {createElement, ChevronUp} = __codexQuotaLibraries;
  const {suspendInlineAlert, syncInlineAlert, captureInlineAlert, syncRailAlertHint, updateInlineTimer} = ui.alerts;
  const {styleId, words, localDate} = ui.config;
  const {reducedMotion, motions, hideRefreshMessage, stopMotion, icon, settlePopoverMotion, animatePopover} = ui.motion;
  const {requestOfficialData} = ui.official;
  const {dismissSeenUpdate, syncReleaseUI} = ui.release;
  const {syncLocalRefresh, warmSparkbar, showSparkbarSummary, requestLocalUsage, sparkbarPlanKey,
    renderSparkbar, openLocalUsage} = ui.usage;

  const styleCss = __codexQuotaTailwindCss + __codexQuotaCustomCss;
  const ensureStyle = () => {
    const style = document.getElementById(styleId) || document.createElement("style");
    if (style.isConnected && style.dataset.cqBuild === __codexQuotaBuild.hash) return;
    style.textContent = styleCss;
    style.dataset.cqBuild = __codexQuotaBuild.hash;
    if (!style.isConnected) { style.id = styleId; document.head.append(style); }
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
  const setStyleIfChanged = (node, prop, value) => { if (node.style[prop] !== value) node.style[prop] = value; };
  // DOMRects use viewport coordinates. Fixed popovers inherit the host's CSS zoom.
  const popoverBounds = popup => {
    const scale = popup.currentCSSZoom || popup.getBoundingClientRect().width / parseFloat(getComputedStyle(popup).width) || 1;
    const edge = 12 / scale;
    return {scale, edge, right:innerWidth / scale - edge, bottom:innerHeight / scale - edge};
  };
  const fitPane = (body, availableHeight) => {
    // Reserve space for a reading (80px) or a wrapped confirmation (120px). Keep the
    // existing scrollport, tab order and controls when an edge stops being pinned.
    const host = body.parentElement, header = host.querySelector("header"), tabs = header.nextElementSibling;
    const room = availableHeight - 46 - (tabs.offsetHeight || 28); // border, title and one or two rows of tabs
    const footer = host.querySelector(".cq-local-footer");
    const scrollFooter = footer && room < 80 + (footer.offsetHeight || 27);
    if (footer && body.contains(footer) !== scrollFooter) {
      if (scrollFooter) body.append(footer);
      else body.after(footer);
    }
    const scrollHeader = room < (footer ? 80 : 120);
    if (body.contains(header) === scrollHeader) return;
    const parent = scrollHeader ? body : host, before = scrollHeader ? body.firstChild : body;
    const focused = document.activeElement;
    for (const node of [header, tabs]) {
      if (parent.moveBefore) parent.moveBefore(node, before);
      else parent.insertBefore(node, before);
    }
    if (header.contains(focused) || tabs.contains(focused)) focused.focus({preventScroll:true});
  };
  const positionPopover = () => {
    const popup = quotaShell?.popup, trigger = quotaShell?.trigger;
    // Resizing can push the footer button offscreen while its open popup still has focus.
    if (ui.motion.paneMotion || ui.motion.localLayout || !popup?.matches(":popover-open") || !trigger.getClientRects().length) { syncInlineAlert(); return; }
    const rect = trigger.getBoundingClientRect();
    const footer = anchors?.placement === "footer";
    const targetWidth = (footer ? localPopoverMinWidth : Math.max(localPopoverMinWidth, profileMenuWidth)) + "px";
    setStyleIfChanged(popup, "width", targetWidth);
    const {scale, edge, right, bottom} = popoverBounds(popup);
    const anchorScale = trigger.currentCSSZoom || (trigger.offsetWidth && rect.width / trigger.offsetWidth) || scale;
    setStyleIfChanged(popup, "maxWidth", Math.max(0, right - edge) + "px");
    popup.querySelector(".cq-group-usage[open]")?.cqFitLegend?.();
    const anchorBottom = Math.min(bottom, (footer ? rect.top - 8 * Math.max(anchorScale, scale) : rect.bottom) / scale);
    const availableHeight = Math.max(0, (footer ? anchorBottom : bottom) - edge);
    setStyleIfChanged(popup, "maxHeight", availableHeight + "px");
    const availStr = availableHeight + "px";
    if (popup.style.getPropertyValue("--cq-available-height") !== availStr) popup.style.setProperty("--cq-available-height", availStr);
    for (const body of popup.querySelectorAll(".cq-local-body,.cq-settings-body")) fitPane(body, availableHeight);
    const popupRect = popup.getBoundingClientRect();
    const width = popupRect.width;
    const preferredLeft = footer
      ? Math.max(anchors.host.getBoundingClientRect().left + 10 * anchorScale, rect.right + 8 * anchorScale - width)
      : rect.right + 4 * anchorScale;
    setStyleIfChanged(popup, "left", Math.max(edge, Math.min(right - width / scale, preferredLeft / scale)) + "px");
    setStyleIfChanged(popup, "top", Math.max(edge, anchorBottom - popupRect.height / scale) + "px");
    if (popup.style.getPropertyValue("--cq-control-right") !== "8px") popup.style.setProperty("--cq-control-right", "8px");
    document.getElementById("cq-local-usage")?.cqSyncFooterScroll?.();
    syncReleaseUI(); syncInlineAlert();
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
  const contrastInkFor = hex => {
    const r = parseInt(hex.slice(1, 3), 16) / 255;
    const g = parseInt(hex.slice(3, 5), 16) / 255;
    const b = parseInt(hex.slice(5, 7), 16) / 255;
    const lin = c => c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
    const lum = 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
    return lum > 0.28 ? "#111113" : "#ffffff";
  };
  const applyAppearance = node => {
    const {accentMode, accentColor, dataPalette} = ui.config.preferences;
    const key = `${accentMode}|${accentColor}|${dataPalette}`;
    if (node.cqAppearanceKey === key) return;
    node.cqAppearanceKey = key;
    if (accentMode === "codex") node.removeAttribute("data-cq-accent-mode");
    else node.setAttribute("data-cq-accent-mode", accentMode);
    if (accentMode === "custom") {
      node.style.setProperty("--cq-user-accent", accentColor);
      node.style.setProperty("--cq-user-accent-contrast", contrastInkFor(accentColor));
    } else {
      node.style.removeProperty("--cq-user-accent");
      node.style.removeProperty("--cq-user-accent-contrast");
    }
    if (dataPalette === "semantic") node.removeAttribute("data-cq-data-palette");
    else node.setAttribute("data-cq-data-palette", dataPalette);
  };
  const applyHostTheme = (node, theme) => {
    applyAppearance(node);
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
    quotaShell.popup.toggleAttribute("data-cq-blur", ui.config.preferences.transparency === "blur");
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
    let hintRead;
    const refreshSparkbarOnHint = () => {
      clearTimeout(hintRead);
      // A click also enters the trigger. Let the panel own that read.
      if (ui.usage.sparkbarDays().at(-1) !== ui.usage.sparkbar.requestedDay) warmSparkbar();
      else hintRead = setTimeout(() => {
        if (!ui.disposed && trigger.isConnected && trigger.matches(":hover,:focus-visible")) warmSparkbar();
      }, 180);
      showSparkbarSummary(trigger);
    };
    trigger.addEventListener("pointerdown", () => clearTimeout(hintRead));
    trigger.addEventListener("pointerenter", event => {
      updateAlertInteraction();
      if (event.pointerType !== "touch") refreshSparkbarOnHint();
    });
    trigger.addEventListener("focusin", () => {
      updateAlertInteraction();
      if (!trigger.matches(":focus-visible")) return;
      // Closing a native popover can restore focus before its toggle has completed.
      ui.motion.scheduleSummaryFocus(() => {
        if (!ui.disposed && trigger.matches(":focus-visible")) refreshSparkbarOnHint();
      });
    });
    for (const event of ["pointerleave", "focusout"]) trigger.addEventListener(event, () => {
      clearTimeout(hintRead);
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
        ui.usage.cancelSparkbarRequest();
        if (ui.alerts.inlineAlert && !ui.motion.sharedPopover && !ui.motion.paneMotion) ui.alerts.inlineAlert.opening = captureInlineAlert();
        suspendInlineAlert();
      }
      focusFromTrigger = open && document.activeElement === trigger;
      for (const node of [trigger, popup]) node.toggleAttribute("data-cq-instant", document.visibilityState !== "visible");
      trigger.setAttribute("aria-expanded", String(open));
      collapse.setAttribute("aria-label", open ? words("收起额度", "Collapse quota") : words("展开额度", "Expand quota"));
      collapse.title = collapse.getAttribute("aria-label");
      trigger.toggleAttribute("data-cq-replaced", (open || Boolean(ui.motion.sharedPopover || ui.motion.paneMotion)) && !trigger.hasAttribute("data-cq-collapsed"));
      trigger.tabIndex = trigger.getAttribute("aria-expanded") === "true" && trigger.hasAttribute("data-cq-replaced") ? -1 : 0;
      if (open) {
        if (!ui.motion.sharedPopover && !ui.motion.paneMotion) settlePopoverMotion();
        openingPending = true;
        popup.toggleAttribute("data-cq-opening", !ui.motion.sharedPopover && !ui.motion.paneMotion && !reducedMotion.matches && document.visibilityState === "visible");
        const existing = popup.querySelector("#cq-local-usage");
        if (!ui.motion.paneMotion) {
          const settings=document.getElementById("cq-settings"), reference=settings?.querySelector(".cq-reference-pane");
          if(reference){reference.hidden=true;document.getElementById("cq-local-usage").append(reference);}
          settings?.remove();
          const panel=openLocalUsage(trigger); if(panel)panel.hidden=false;
        }
        if (existing) {
          existing.cqCloseCalendar(false);
          existing.cqSetIntervalEditor(false);
          const result = existing.querySelector(".cq-local-result");
          const stale = existing.cqBillingDirty || Date.now()-(existing.cqLastReadAt || 0) >= 30000 ||
            localDate(new Date(existing.cqAppliedInterval.intervalEnd)) !== localDate(new Date());
          const needsRefresh = ui.usage.localUsagePlanStale || existing.cqReferenceDirty || (existing.cqPeriod !== "custom" && stale);
          if (!existing.hidden && needsRefresh && !ui.usage.readingUsage && result.getAttribute("aria-busy") !== "true") requestLocalUsage(existing);
          existing.querySelector(".cq-local-body").scrollTop = 0;
        }
        positionPopover();
        queueMicrotask(startOpen);
      } else {
        openingPending = false;
        dismissSeenUpdate();
        popup.querySelector("#cq-settings")?.cqCloseSync?.();
        clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
        ui.settings.cancelDiagnosis();
        popup.removeAttribute("data-cq-opening");
        animatePopover(false);
        hideRefreshMessage();
        if (ui.usage.sparkbar.requestedPlan !== undefined && ui.usage.sparkbar.requestedPlan !== sparkbarPlanKey()) warmSparkbar();
        popup.querySelectorAll(".cq-local-refresh > svg").forEach(stopMotion);
        if (escapeClose) trigger.focus({preventScroll: true});
        escapeClose = false;
      }
    });
    popup.addEventListener("toggle", () => {
      ui.usage.scheduleMembers();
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
    if (!globalThis.__codexQuotaAwaitingFreshSession) ui.usage.resumeSparkbar();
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
    // Keep our entry at the start of the footer controls, outside any host-owned
    // usage or Skydive wrapper. The legacy vertical rail still follows the meter.
    const parent = placement === "footer" ? stack : official?.parentElement || stack;
    const before = placement === "rail" && official ? official : parent.firstElementChild;
    if (before !== trigger && (trigger.parentElement !== parent || trigger.nextElementSibling !== before)) {
      parent.insertBefore(trigger, before);
    }
    trigger.dataset.cqPlacement = placement;
    const button = official || (placement === "rail" ? profile : null);
    trigger.style.width = (button?.offsetWidth || 36) + "px";
    trigger.style.height = (button?.offsetHeight || 36) + "px";
    trigger.style.marginBottom="0";
    syncSurface();positionPopover();
    renderSparkbar();
    if (ui.usage.sparkbar.requestedAt === null) warmSparkbar();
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

  const observeOfficialCards = () => {
    globalThis.__codexQuotaOfficialCardObserver?.disconnect();
    globalThis.__codexQuotaGeometryCleanup?.();
    globalThis.__codexQuotaThemeCleanup?.();
    let scheduled = false;
    const observed = new Map();
    const owned = '#codex-quota-footer, #codex-quota-trigger, #codex-quota-popover, #cq-refresh-message, #cq-inline-announcement, #cq-conversation-trigger, #cq-conversation-total, .cq-turn-usage';
    const hostSelector = `${railSelector}, ${sidebarRootSelector}`;
    const schedule = () => {
      if (scheduled || ui.disposed) return;
      scheduled = true;
      requestAnimationFrame(() => {
        scheduled = false;
        if (ui.disposed || globalThis.__codexQuotaOfficialCardObserver !== observer) return;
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
    // An empty footer has no anchors for ResizeObserver until the host mounts its controls.
    const inPendingFooter = target => (!anchors?.footer || !anchors.official) && target.closest(footerSelector)?.closest(sidebarRootSelector);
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
          if (root || record.attributeName === "data-app-shell-sidebar-open" || inPendingFooter(target) ||
              (anchors ? target.contains(anchors.host) || observed.has(target) || anchors.placement === "rail" && anchors.stack.contains(target)
                : target.matches(hostSelector) || target.querySelector(hostSelector))) schedule();
          continue;
        }
        // A native footer redraw can remove only the injected button.
        if (anchors && !quotaShell.trigger.isConnected && [...record.removedNodes].includes(quotaShell.trigger)) {
          schedule(); continue;
        }
        const changed = [...record.addedNodes, ...record.removedNodes].filter(node => node instanceof Element && !node.matches(owned));
        if (!changed.length) continue;
        if (target.closest(railSelector) || target.closest("[role='status'].rounded-2xl") || inPendingFooter(target) ||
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
    document.fonts?.ready.then(() => { if (!ui.disposed) schedule(); });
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
    requestAnimationFrame(() => { const popup = document.getElementById("codex-quota-popover"); if (!ui.disposed && popup) popupResize.observe(popup); });
  };

  return {
    applyHostTheme, getHostTheme, visible, installLayout, positionPopover, popoverBounds, themeAttributes,
    invalidateHostTheme, observeOfficialCards,
    get quotaShell() { return quotaShell; },
    get anchors() { return anchors; },
  };
}
