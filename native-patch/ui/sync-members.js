import { compactLocalTokens, numberText, validLocalModels } from "./config.js";
import { billingEstimate, localPercent, unpricedHint } from "./pricing.js";

export function renderSyncMembers(ui, {
  panel, result, foldStates, shares, hasBaselines, addText, row, inset, memberTotal, planMaps,
}) {
  const {localOnly} = ui;
  const {words} = ui.config;
  const {hideRefreshMessage, showBreakdownHint, move, toolIcon, animateLocalLayout} = ui.motion;
  const {quotaExemptModel, localQuotaEstimate, localEstimateText} = ui.pricing;
  const {memberStatus, syncPresence, appendPresenceDot} = ui.sync;

  if (memberTotal) {
    memberTotal.replaceChildren();
    memberTotal.removeAttribute("title");
    memberTotal.removeAttribute("aria-label");
    memberTotal.removeAttribute("aria-description");
    memberTotal.removeAttribute("data-unavailable");
    memberTotal.removeAttribute("data-partial");
  }
  const group = row.group;
  if (!localOnly && group?.enabled === true && group.lastError !== "SYNC_AUTH_FAILED" && Array.isArray(group.members) && group.members.length &&
      validLocalModels(group.combined?.models) && group.members.every(member => validLocalModels(member?.models))) {
    const {members, combined} = group;
    const tokens = models => models.reduce((sum, model) => sum + model.totalTokens, 0);
    const total = tokens(combined.models);
    const splitBilling = row.billing != null || members.some(member => member.billing != null);
    const volumes = new Map();
    const sorted = members.map(member => {
      const count = tokens(member.models);
      const byModel = new Map();
      const split = splitBilling && count ? billingEstimate(ui, member.billing, count,
        member.billing?.currentPlan === true ? planMaps : undefined, byModel) : null;
      const estimate = member.eventCount === 0 ? null : split ? split.estimate : localQuotaEstimate(member.models, undefined, byModel);
      // A rejected set of daily slices must contribute neither a bar nor a legend entry.
      const rows = estimate?.range ? Array.from(byModel, ([model, weight]) => ({model, weight})) : [];
      let quota = 0;
      for (const {model, weight} of rows) {
        quota += weight;
        volumes.set(model, (volumes.get(model) || 0) + weight);
      }
      return {member, count, split, estimate, rows, quota};
    }).sort((a, b) => b.quota - a.quota || b.count - a.count || Number(b.member.isLocal === true) - Number(a.member.isLocal === true));
    const groupQuota = sorted.reduce((sum, item) => sum + item.quota, 0);
    // Only share a unit when every non-empty row uses it.
    const combinedQuota = splitBilling ? null : localQuotaEstimate(combined.models);
    const combinedEstimate = splitBilling ? compactLocalTokens(total).text + " tokens" : localEstimateText(combinedQuota);
    if (memberTotal) {
      let range = combinedQuota?.range;
      let partial = Boolean(combined.partial || combined.staleMembers > 0 || combinedQuota?.partial);
      let pending = false, excluded = 0, boundary = 0;
      const reasons = new Set();
      if (splitBilling) {
        // Sum unrounded weekly equivalents, preserving each member's daily rates.
        for (const {member, count, split} of sorted) {
          // Coverage is interval-specific. A current sync error can postdate this range.
          partial ||= Boolean(member.stale || member.partial);
          if (!count) continue;
          pending ||= Boolean(split.pending);
          if (split.estimate?.excluded) {
            excluded += split.estimate.excluded;
            boundary += split.estimate.boundary || 0;
            for (const reason of split.estimate.reasons) reasons.add(reason);
          }
          if (split.pending || split.plan === undefined || split.estimate?.partial)
            partial = true;
          if (!split.estimate?.range) {
            if (split.plan) partial = true;
            continue;
          }
          range ??= [0, 0];
          range[0] += split.estimate.range[0];
          range[1] += split.estimate.range[1];
        }
        if (!partial && total && combined.models.every(model => model.model === quotaExemptModel))
          range = [0, 0];
      }
      memberTotal.append(toolIcon("users", "cq-member-total-icon"));
      const value = addText("strong", "cq-member-total-value", "", memberTotal);
      if (range) {
        const [low, high] = range.map(localPercent);
        addText("span", "cq-member-total-approx", "≈ ", value);
        addText("span", "", low, value);
        if (low !== high) {
          addText("span", "cq-member-total-dash", "–", value);
          addText("span", "", high, value);
        }
        addText("span", "cq-member-total-unit", "%", value);
      } else {
        value.textContent = "—";
        memberTotal.dataset.unavailable = "";
      }
      if (partial && (range || excluded)) memberTotal.dataset.partial = "";
      const label = words("成员合计 ", "Members ") + localEstimateText({range}) +
        (range && partial ? words("（部分）", " (partial)") : "");
      const desc = words("成员合计 · 所选时段内所有成员（含本机）的周额度估算，不含 Credits",
        "Members total · Estimated weekly quota used by all members in this interval, including this device and excluding Credits") +
        (excluded ? " · " + unpricedHint(words, {excluded, boundary, reasons}) : "") +
        (range && pending ? words("（有待确认用量）", " (some usage pending)") :
          range && partial && !excluded ? words("（部分数据未完整）", " (partial coverage)") : "");
      memberTotal.setAttribute("aria-label", label);
      memberTotal.title = desc;
      memberTotal.setAttribute("aria-description", desc);
    }
    const fold = addText("details", "cq-group-usage", "", inset);
    fold.open = foldStates.get("cq-group-usage") ?? false;
    const summary = addText("summary", "", "", fold);
    const label = addText("span", "", words(`成员 · ${members.length}`, `${members.length} member${members.length===1 ? "" : "s"}`), summary);
    if (combined.partial || combined.staleMembers > 0 || memberTotal?.hasAttribute("data-partial") || hasBaselines && combinedQuota?.partial) addText("small", "cq-mini-tag", words("部分", "Partial"), label);
    const activeCount = members.filter(m => syncPresence(m.presence) === "active").length;
    const onlineCount = members.filter(m => { const s = syncPresence(m.presence); return s === "active" || s === "online"; }).length;
    const unknownCount = members.filter(m => syncPresence(m.presence) === "unknown").length;
    appendPresenceDot(label, activeCount ? "active" : onlineCount ? "online" : unknownCount ? "unknown" : "offline");
    if (members.some(m => syncPresence(m.presence)))
      summary.title = activeCount
        ? words(`${activeCount} 台运行中 · ${onlineCount}/${members.length} 在线`, `${activeCount} running · ${onlineCount}/${members.length} online`)
        : words(`${onlineCount}/${members.length} 在线`, `${onlineCount}/${members.length} online`);
    if (unknownCount) summary.title += words(` · ${unknownCount} 台状态未知`, ` · ${unknownCount} unknown`);
    const totalLabel=addText("span","cq-group-total",splitBilling ? combinedEstimate : words("合计 ","Total ")+combinedEstimate,summary);
    totalLabel.append(toolIcon("chevron","cq-local-detail-arrow"));
    const drawer = addText("div", "cq-group-drawer", "", fold);
    const modelOrder = [...volumes.keys()].sort((a, b) => volumes.get(b) - volumes.get(a) || (a < b ? -1 : 1));
    const shortName = model => model === "unknown" ? words("未知", "Unknown") :
      model === quotaExemptModel ? "auto-review" : model.replace(/^gpt-/, "");
    const palette = new Map([
      ["gpt-6.3-astra", ["var(--p-model-0)", "var(--p-model-tip-0)"]],
      ["gpt-6.2-sol", ["var(--p-model-1)", "var(--p-model-tip-1)"]],
      ["gpt-6.2-astra", ["var(--p-model-2)", "var(--p-model-tip-2)"]],
      ["gpt-6.1-sol", ["var(--p-model-3)", "var(--p-model-tip-3)"]],
      ["gpt-6.1-terra", ["var(--p-model-4)", "var(--p-model-tip-4)"]],
      ["gpt-6-luna", ["var(--p-model-5)", "var(--p-model-tip-5)"]],
      [quotaExemptModel, ["var(--p-model-6)", "var(--p-model-tip-6)"]],
    ]);
    const otherColor = ["var(--p-model-other)", "var(--p-model-tip-other)"];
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
    const tipColor = model => otherSet.has(model) ? otherColor[1] : palette.get(model)[1];
    const quotaTips = (list, base, group = false) => {
      const value = weight => {
        const percent = localPercent(weight / base * 100) + "%";
        return group ? words(`占全组估算 ${percent}`, `${percent} of group estimate`) :
          words(`占个人估算 ${percent}`, `${percent} of member estimate`);
      };
      const mapItem = ({model, weight}) => ({color:tipColor(model), label:shortName(model), value:value(weight)});
      if (list.length <= 8) return list.map(mapItem);
      const head = list.slice(0, 7).map(mapItem);
      const rest = list.slice(7);
      head.push({
        color: otherColor[1],
        label: words(`其余 ${rest.length} 个模型`, `${rest.length} more`),
        value: value(rest.reduce((sum, item) => sum + item.weight, 0)),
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
      const groupTipItems = models => quotaTips(models.map(model => ({model, weight:volumes.get(model)})), groupQuota, true);
      let otherKey = null;
      if (otherModels.length) {
        otherKey = addText("button", "cq-group-legend-other", words(`其他 +${otherModels.length}`, `Other +${otherModels.length}`), legend);
        otherKey.type = "button";
        otherKey.dataset.model = "__other__";
        otherKey.style.setProperty("--cq-model-color", otherColor[0]);
        otherKey.hidden = true;
        otherKey.onpointerenter = () => {
          highlight("__other__");
          showBreakdownHint(otherKey, otherKey, groupTipItems(otherModels));
        };
        otherKey.onfocus = () => {
          highlight("__other__");
          showBreakdownHint(otherKey, otherKey, groupTipItems(otherModels), true);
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
      const showOverflowTip = immediate => {
        if (overflowBtn.dataset.mode !== "more") return;
        const models = [...hiddenLegendKeys, ...otherModels];
        if (!models.length) return;
        const segTargets = new Set(hiddenLegendKeys);
        if (otherModels.length) segTargets.add("__other__");
        highlight(segTargets);
        showBreakdownHint(overflowBtn, overflowBtn, groupTipItems(models), immediate);
      };
      overflowBtn.onpointerenter = () => showOverflowTip(false);
      overflowBtn.onfocus = () => showOverflowTip(true);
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
      const {member, count, split, estimate, rows, quota} = item;
      const entry = addText("div", "cq-group-member", "", drawer);
      const hasEvents = member.eventCount !== 0;
      entry.toggleAttribute("data-self", member.isLocal === true);
      entry.toggleAttribute("data-empty", !hasEvents);
      if (sorted.length > limit && !visibleSet.has(item)) {
        entry.hidden = !expanded;
        extraEntries.push(entry);
      }
      const header = addText("div", "cq-group-heading", "", entry);
      const presence = syncPresence(member.presence);
      const nickname = member.nickname || words("成员", "Member");
      const name = addText("span", "cq-member-name", "", header);
      addText("span", "cq-member-nickname", nickname, name);
      appendPresenceDot(name, presence);
      if (member.isLocal && !count) addText("span", "cq-mini-tag", words("本机", "You"), name);
      const {text, title} = memberStatus(member);
      const fault = member.syncError && (presence === "active" || presence === "online");
      if (member.stale || fault) {
        const clock=toolIcon("clock","cq-usage-stale");
        const status=fault ? text : words("用量未更新","Usage out of date");
        name.title=[status,title].filter(Boolean).join(" · ");
        clock.removeAttribute("aria-hidden");
        clock.setAttribute("role","img");
        clock.setAttribute("aria-label",status);
        name.append(clock);
      }
      const boundary = [];
      if (member.boundaryExcludedTokens > 0)
        boundary.push(words("起点跨界，未计入 ", "Start bucket excluded · ") + numberText(member.boundaryExcludedTokens) + " tokens");
      if (member.boundaryIncludedTokens > 0)
        boundary.push(words("终点跨界，已计入 ", "End bucket included · ") + numberText(member.boundaryIncludedTokens) + " tokens");
      if (!hasEvents && !count) {
        if (boundary.length) {
          addText("strong","",words("区间不完整", "Partial interval"),header).title = [...boundary, title].filter(Boolean).join(" · ");
          continue;
        }
        const empty = words("无记录", "No records");
        const status = addText("strong","",presence || (!member.isLocal && !member.updatedAt) ? text : empty,header);
        status.title = title ? empty + " · " + title : empty;
        if (fault || (!presence && member.stale && !member.updatedAt)) status.setAttribute("data-cq-warning", "");
        else if (presence) status.dataset.presence = presence;
        continue;
      }
      const amounts = addText("strong", split && hasEvents ? "cq-member-billing" : "", "", header);
      const partial = estimate?.range && estimate.partial;
      if (partial || boundary.length) {
        const tag = addText("small", partial ? "cq-member-partial" : "cq-mini-tag",
          words("部分", "Partial"), partial ? amounts : name);
        if (boundary.length) tag.title = boundary.join(" · ");
      }
      if (!hasEvents) amounts.textContent = words("无记录", "No records");
      else if (estimate?.range || split?.plan) {
        addText("span", "cq-billing-plan", estimate?.range ? localEstimateText(estimate, "") : split.plan, amounts);
      } else if (!split || split.status) amounts.textContent = split?.status || "—";
      else {
        if (split.hasPaid) addText("span","cq-billing-credits","Credits",amounts);
        if (split.hasPaid && split.pending) addText("span","cq-member-billing-sep"," · ",amounts).setAttribute("aria-hidden","true");
        if (split.pending) addText("span","cq-billing-phase-pending",words("待确认", "Pending"),amounts);
      }
      const width = groupQuota ? quota / groupQuota * 100 : 0;
      const quotaShare = words(`占全组估算额度 ${localPercent(width)}%`, `${localPercent(width)}% of estimated group quota used`);
      if (hasEvents && (estimate?.range || split?.breakdown?.length)) {
        const description = (split?.breakdown || []).map(part => `${part.label} ${part.text}`);
        if (split?.estimate?.excluded) description.push(unpricedHint(words, split.estimate));
        if (quota) description.unshift(quotaShare);
        if (estimate?.range) description.unshift(words("周额度估算", "Estimated weekly quota"));
        amounts.title = description.join(" · ");
        amounts.setAttribute("aria-description", amounts.title);
      }
      const share = total ? count / total * 100 : 0;
      const track = addText("div", "cq-group-track", "", entry);
      const fill = addText("i", "", "", track);
      fill.dataset.member = member.memberId;
      fill.style.width = width + "%";
      if (quota > 0) {
        rows.sort((a, b) => modelOrder.indexOf(a.model) - modelOrder.indexOf(b.model));
        const percent = weight => weight / quota * 100;
        const breakdown = rows.map(row => `${shortName(row.model)} ${localPercent(percent(row.weight))}%`).join(" · ");
        const heading = nickname + " · " + words(`${rows.length} 模型`, `${rows.length} model${rows.length === 1 ? "" : "s"}`);
        track.tabIndex = 0;
        track.setAttribute("role", "img");
        track.setAttribute("aria-label", quotaShare + " · " + heading + " · " + breakdown);
        const featuredRows = otherModels.length ? rows.filter(row => !otherSet.has(row.model)) : rows;
        const tailRows = otherModels.length ? rows.filter(row => otherSet.has(row.model)) : [];
        for (const row of featuredRows) {
          const segment = addText("span", "cq-group-seg", "", fill);
          segment.dataset.model = row.model;
          segment.style.setProperty("--cq-model-color", palette.get(row.model)[0]);
          segment.style.flexGrow = String(percent(row.weight));
        }
        if (tailRows.length) {
          const tailSegment = addText("span", "cq-group-seg", "", fill);
          tailSegment.dataset.model = "__other__";
          tailSegment.style.setProperty("--cq-model-color", otherColor[0]);
          tailSegment.style.flexGrow = String(percent(tailRows.reduce((sum, row) => sum + row.weight, 0)));
        }
        const memberTipList = list => quotaTips(list, quota);
        track.onpointerover = event => {
          const segModel = event.target.dataset.model;
          if (segModel === "__other__") return showBreakdownHint(track, event.target, memberTipList(tailRows));
          const row = featuredRows.find(row => row.model === segModel);
          if (row) return showBreakdownHint(track, event.target, memberTipList([row]));
          showBreakdownHint(track, track, memberTipList(rows));
        };
        track.onfocus = () => showBreakdownHint(track, track, memberTipList(rows), true);
        track.onpointerleave = track.onblur = () => hideRefreshMessage(track);
      } else track.setAttribute("aria-hidden", "true");
      const prior = shares.get(member.memberId);
      if (fold.open && prior != null && width > 0 && Math.abs(prior - width) > .1) {
        const ratio = Math.max(0, prior / width);
        move(fill, {transform:[`scaleX(${ratio})`, "scaleX(1)"]}, {duration:.22,ease:[.22,1,.36,1]}, () => fill.style.removeProperty("transform"));
      }
      const meta = addText("div", "cq-group-meta", "", entry);
      const tokenShare = total ? localPercent(share) + "%" : "—";
      const volume = addText("span", "", `${tokenShare} · ${compactLocalTokens(count).text}`, meta);
      volume.title = words("Token 占比 ", "Token share ") + tokenShare + " · " + numberText(count) + " tokens";
      if (member.models.length > 1) {
        for (const model of member.models) if (model.totalTokens)
          volume.title += `\n${shortName(model.model)} · ${numberText(model.totalTokens)}`;
      }
      if (member.isLocal) addText("small", "cq-mini-tag", words("本机", "You"), meta);
      const age = addText("span", "", text, meta);
      // A stale usage interval says nothing about the current heartbeat.
      if (fault || (!presence && member.stale)) age.setAttribute("data-cq-warning", "");
      else if (presence === "active" || presence === "online") age.dataset.presence = presence;
      if (title) age.title = title;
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
    const history = ui.sync.historyWarning(group.historyError);
    if (group.lastError === "LOCAL_USAGE_UNAVAILABLE") notes.push(ui.sync.syncError(group.syncDetail || group.lastError));
    else if (group.lastError === "UPLOAD_PENDING") notes.push(ui.sync.syncError(group.lastError));
    else if (group.lastError) notes.push(words("同步失败，显示缓存", "Sync failed, showing cached data"));
    else if (history) notes.push(history);
    if (notes.length || combined.staleMembers > 0) {
      const note=addText("p", "cq-group-reconciliation", notes.join(" · "), drawer);
      if (combined.staleMembers > 0) {
        if (notes.length) note.append(" · ");
        const lag = addText("span", "cq-usage-lag", words(`${combined.staleMembers} 台用量未更新`,
          `Usage pending on ${combined.staleMembers} device${combined.staleMembers === 1 ? "" : "s"}`), note);
        lag.prepend(toolIcon("clock","cq-usage-stale"));
      }
      note.title =
      words("成员用量按 5 分钟汇总，按每段起点归入所选区间。按已核对的用量判断是否过期，通常允许延迟 10 分钟，已确认空闲的设备允许 70 分钟。在线仅表示收到心跳。",
        "Each 5-minute usage bucket is counted by its start time. Verified coverage may lag by 10 minutes, or 70 minutes for verified idle devices. Online status only confirms a heartbeat.");
    }
  }
}
