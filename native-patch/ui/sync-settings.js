import { localDayIndex, releaseDate } from "./config.js";

export function createSyncSettings(ui) {
  const {localOnly, requestEpoch} = ui;
  const {words} = ui.config;
  const {slideSelection, toolIcon, settingsLayout, animateLocalLayout, localDetailBodies} = ui.motion;

  const syncAge = stamp => {
    if (!releaseDate(stamp)) return words("待同步", "Pending sync");
    const minutes = Math.max(0, Math.floor((Date.now() - Date.parse(stamp)) / 60000));
    if (!minutes) return words("刚刚", "Just now");
    if (minutes < 60) return words(`${minutes}分钟前`, `${minutes} min ago`);
    return new Intl.RelativeTimeFormat(navigator.language).format(
      -Math.floor(minutes / (minutes < 1440 ? 60 : 1440)), minutes < 1440 ? "hour" : "day");
  };
  const syncPresence = value => ["active", "online", "offline", "unknown"].includes(value) ? value : null;
  const syncPresenceLabel = state => state === "active" ? words("运行中", "Running")
    : state === "online" ? words("在线", "Online")
    : state === "offline" ? words("离线", "Offline")
    : state === "unknown" ? words("状态未知", "Unknown") : "";
  const memberStatus = member => {
    const state = syncPresence(member.presence);
    const checked = releaseDate(member.usageThrough);
    const at = checked ? member.usageThrough : member.updatedAt;
    if (!state) return {text:syncAge(at), title:releaseDate(at) ? at : ""};
    const lastSeen = (state === "offline" || state === "unknown") && releaseDate(member.lastSeenAt) && syncAge(member.lastSeenAt);
    const issue = member.syncError && (state === "active" || state === "online");
    const text = issue ? words("同步异常", "Sync error") : state === "offline" && lastSeen ? lastSeen : syncPresenceLabel(state);
    const title = [syncPresenceLabel(state)];
    if (member.clientVersion) title.push("v" + member.clientVersion);
    if (issue) title.push(syncError(member.syncError));
    if (lastSeen) title.push(words("最后在线 ", "Last seen ") + lastSeen);
    title.push((checked ? words("用量核对至 ", "Usage checked through ") : words("用量更新 ", "Usage updated ")) + syncAge(at));
    return {text, title:title.join(" · ")};
  };
  const appendPresenceDot = (parent, state) => {
    if (!state) return;
    const dot = document.createElement("span");
    dot.className = "cq-presence-dot";
    dot.dataset.presence = state;
    dot.title = syncPresenceLabel(state);
    dot.setAttribute("aria-hidden", "true");
    parent.prepend(dot);
  };
  const historyWarning = code => code === "HISTORY_CORRUPT" || code === "HISTORY_READ_FAILED"
    ? words("官方额度历史暂不可用，用量仍可同步", "Official quota history unavailable. Usage can still sync.") : "";
  const syncError = code => {
    switch (code) {
      case "SYNC_ACCOUNT_REQUIRED": return words("请先登录 ChatGPT 账号", "Sign in to ChatGPT first");
      case "SYNC_ACCOUNT_MISMATCH": return words("与当前账号不匹配", "Wrong ChatGPT account");
      case "SYNC_INVITE_INVALID": return words("邀请码无效", "Invalid invite code");
      case "SYNC_PROVIDER_UNSUPPORTED": return words("当前版本不支持此同步方式", "This version does not support this sync method");
      case "SYNC_RELAY_URL_INVALID": return words("中继地址无效或不兼容（不支持 IPv6 字面地址）", "Invalid or unsupported relay URL (IPv6 literals disallowed)");
      case "SYNC_AUTH_FAILED": return words("密钥无效或已移出", "Invalid key or removed");
      case "SYNC_MEMBER_LIMIT": return words("成员数已达上限", "Member limit reached");
      case "SYNC_DISABLED": return words("同步已关闭", "Sync is off");
      case "SYNC_ESTIMATE_INVALID": return words("估算方式无效", "Invalid estimate method");
      case "UPLOAD_PENDING": return words("本机用量待上传", "Local usage pending upload");
      case "HISTORY": return words("历史用量不匹配，已保留旧记录", "History mismatch. Previous usage retained.");
      case "CONFLICT": return words("远端用量已变化，等待重新核对", "Remote usage changed. Pending reconciliation.");
      case "AUTH": return words("同步凭据无效", "Invalid credentials");
      case "NETWORK": return words("中继连接失败", "Relay unreachable");
      case "READ":
      case "LOCAL_USAGE_UNAVAILABLE": return words("本机日志暂时无法读取，已保留上次用量", "Local logs unavailable. Previous usage retained.");
      case "SYNC_NETWORK_ERROR": case "REQUEST_TIMEOUT": case "TIMEOUT":
        return words("连接失败，请检查网络或代理", "Connection failed; check network");
      default: return words("同步失败", "Sync failed");
    }
  };
  const createSyncSection = panel => {
    const section = document.createElement("section");
    section.className = "cq-sync";
    const controls = document.createElement("fieldset"), feedback = document.createElement("p");
    const fallback = document.createElement("div");
    controls.setAttribute("aria-label", words("用量同步", "Shared sync"));
    feedback.setAttribute("role", "status");
    fallback.append(feedback);
    section.append(controls, fallback);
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
    const reveal = node => node.scrollIntoView({block:"nearest", inline:"nearest", behavior:"instant"});
    const confirmAction = (trigger, warning, confirm, commit, targetName) => {
      if (pending || !controls.contains(trigger)) return;
      const strip = document.createElement("div");
      strip.className = "cq-sync-confirm";
      if (warning) add(strip, "span", warning);
      const actions = add(strip, "div");
      const origin = trigger.querySelector("input") || trigger;
      const close = () => {
        strip.remove();
        trigger.hidden = false;
      };
      const cancel = button(actions, words("取消", "Cancel"), () => {
        animateLocalLayout(panel, close);
        origin.focus({preventScroll:true});
        reveal(trigger);
      });
      const accept = button(actions, confirm, event => {
        // A refresh, cancellation or a second confirmation invalidates the old action.
        if (event.detail > 1 || pending || !controls.contains(strip)) return;
        animateLocalLayout(panel, close);
        commit(origin);
      });
      accept.dataset.confirm = "";
      // Keep Cancel at the old Remove position for accidental double clicks.
      if (targetName) {
        accept.setAttribute("aria-label",words(`确认移出 ${targetName}`,`Confirm removal of ${targetName}`));
        actions.prepend(accept);
      }
      animateLocalLayout(panel, () => {
        controls.querySelector(".cq-sync-confirm")?.cqCancel();
        strip.cqCancel = close;
        trigger.hidden = trigger.tagName === "BUTTON";
        trigger.after(strip);
        reveal(strip.closest(".cq-sync-member") || strip);
        reveal(actions);
      });
      cancel.focus({preventScroll:true});
    };
    let pending, timer, membership, inviteCode = "", copySequence = 0, syncChanged = false, membersExpanded = false;
    const send = (query, origin = document.activeElement) => {
      if (pending || localOnly || !section.isConnected || !globalThis.__codexQuotaUpdateSync) return;
      controls.querySelector(".cq-sync-confirm")?.cqCancel();
      // The user may have switched groups in another window since these controls were rendered.
      if (membership && query.action !== "status") query = {...query, ...membership};
      const id = `sync-${requestEpoch}-${++ui.requestSequence}`;
      pending = {id, origin:controls.contains(origin) ? origin : null};
      controls.dataset.pending = query.action;
      controls.disabled = true;
      if (feedback.textContent) settingsLayout(section, () => {
        feedback.textContent = "";
        fallback.append(feedback);
      });
      timer = setTimeout(() => globalThis.__codexQuotaUpdateSync?.({ok:false, errorCode:"TIMEOUT"}, id), 20000);
      // The console retains arguments. Pass credentials only to the Helper's one-time read.
      globalThis.__codexQuotaTakeSyncRequest = requestId => {
        if (id !== requestId || pending?.id !== id || !query) return null;
        delete globalThis.__codexQuotaTakeSyncRequest;
        const text = JSON.stringify(query);
        query = null;
        return text;
      };
      console.debug("__codexQuotaSyncRequest__", id);
    };
    const copyInvite = async (output, status, automatic = false) => {
      const sequence = ++copySequence, origin = document.activeElement;
      let copied = true;
      try { await navigator.clipboard.writeText(output.value); }
      catch { copied = false; }
      if (!output.isConnected || sequence !== copySequence) return;
      status.textContent = copied ? words(automatic ? "邀请码已自动复制" : "已复制邀请码", "Invite copied")
        : words("请手动复制", "Select and copy");
      if (pending || document.activeElement !== origin || !controls.contains(origin)) return;
      if (!copied) {
        output.focus({preventScroll:true});
        output.select();
      }
      reveal(status.parentElement);
    };
    const render = (data, sameGroup) => {
      const moreOpen = sameGroup && controls.querySelector(".cq-sync-more")?.open;
      const adminOpen = sameGroup && controls.querySelector(".cq-sync-admin-fold")?.open;
      const accuracyOpen = sameGroup && controls.querySelector(".cq-sync-accuracy")?.open;
      const draft = sameGroup && data.action !== "create_invite" ? controls.querySelector("[name=sync-new-member]")?.value : "";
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
        const invite = field(join, "sync-invite", "", words("粘贴邀请码", "Paste invite code"));
        invite.setAttribute("aria-label", words("邀请码", "Invite code"));
        button(join, words("加入同步组", "Join group"), () => send({action:"join_invite", inviteCode:invite.value.trim()}), [invite]).className = "cq-sync-primary";
        const relay = field(create, "sync-relay-url", words("中继地址", "Relay URL"), "https://...");
        const secret = field(create, "sync-admin-secret", words("管理员密钥", "Admin secret"), "", "password");
        const owner = field(create, "sync-owner-nickname", words("我的昵称", "Nickname"), words("房主", "Owner"));
        button(create, words("创建并启用", "Create & enable"), () => send({action:"create_group", relayUrl:relay.value.trim(),
          adminSecret:secret.value, nickname:owner.value.trim()}), [relay, secret, owner]).className = "cq-sync-primary";
        add(controls, "p", words("组内共享加密用量、额度采样和在线状态，不含对话或登录凭据。",
          "The group shares encrypted usage, quota samples and online status. Chats and login credentials stay local.")).className = "cq-sync-privacy";
        const select = (index, animate) => {
          feedback.textContent = "";
          fallback.append(feedback);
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
      const save = origin => send({action:"update_settings", enabled:enabled.checked,
        nickname:nickname.value.trim(), syncIntervalMinutes:Number(interval.value)}, origin);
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
        const track = add(wrap, "span");
        track.className = "cq-switch-track";
        track.setAttribute("aria-hidden", "true");
        return input;
      };
      const card = add(controls, "div");
      card.className = "cq-sync-card";
      const enabled = toggle(card, "sync-enabled", "", data.enabled);
      const top = enabled.closest("label");
      enabled.onchange = () => {
        if (enabled.checked) { save(enabled); return; }
        enabled.checked = true;
        confirmAction(top, words("关闭后停止上传，本机不再计入合计","Pausing stops uploads and excludes this device"),
          words("确认关闭","Turn off"), () => { enabled.checked = false; save(enabled); });
      };
      const title = document.createElement("span");
      top.prepend(title);
      const dot = add(title, "i");
      dot.className = "cq-sync-dot";
      dot.dataset.state = data.lastError ? "error" : data.enabled ? "on" : "off";
      add(title, "span", words("同步用量", "Shared sync"));
      const bottom = add(card, "div");
      bottom.className = "cq-setting-row";
      const error = data.lastError === "LOCAL_USAGE_UNAVAILABLE" ? data.syncDetail || data.lastError : data.lastError;
      const lastSync = add(bottom, "small", error ? syncError(error) :
        releaseDate(data.lastSyncAt) ? words("上次同步 ", "Last sync ") + syncAge(data.lastSyncAt) : syncAge(data.lastSyncAt));
      lastSync.toggleAttribute("data-cq-warning", !!data.lastError);
      const refresh = (parent, label, action, iconOnly) => {
        const btn = button(parent, iconOnly ? "" : label, event => {
          event.preventDefault();
          event.stopPropagation();
          send({action}, btn);
        });
        btn.setAttribute("aria-label", label);
        btn.dataset.action = action;
        btn.prepend(toolIcon("refresh", "cq-sync-refresh"));
      };
      refresh(bottom, words("立即同步", "Sync"), "sync_now", false);
      const history = historyWarning(data.historyError);
      if (data.relayIncompatible)
        add(controls, "p", words("当前旧中继地址不兼容（不支持 IPv6 字面地址），请退出同步组后更换有效中继地址。", "This legacy relay URL is unsupported (IPv6 literals are disallowed). Leave the group and rejoin with a supported relay URL.")).setAttribute("data-cq-warning", "");
      else if (data.enabled && !data.lastError && history) add(controls, "p", history).setAttribute("data-cq-warning", "");
      else if (data.enabled && !data.lastError && data.billingOmitted)
        add(controls, "p", words("计费时段同步不完整", "Billing periods partially synced")).setAttribute("data-cq-warning", "");
      if (data.lastError !== "SYNC_AUTH_FAILED") {
        const isAdmin=data.role==="admin";
        const admin = add(controls, "section");
        admin.className = "cq-sync-admin";
        if (data.enabled && ["rolling", "modeldial"].includes(data.estimateMode)) {
          const box = add(admin, "div");
          box.className = "cq-sync-estimate";
          const label = words("全组周额度估算", "Group weekly estimate");
          const methods = {rolling:words("滑动估计", "Rolling"), modeldial:"ModelDial"};
          if (isAdmin) {
            const scores = data.estimateAccuracy;
            const count = scores?.sampleCount;
            const errors = {rolling:scores?.rollingMaePp, modeldial:scores?.modelDialMaePp};
            const historical = scores?.status === "historical";
            const comparable = Number.isSafeInteger(count) && count > 0 &&
              Object.values(errors).every(value => Number.isFinite(value) && value >= 0) &&
              (historical ? typeof scores.asOf === "string" && /^\d{4}-\d{2}-\d{2}$/.test(scores.asOf)
                : scores.status == null || scores.status === "current");
            const accuracyState = !comparable ? "none" : historical ? "historical" : "current";
            box.dataset.accuracyState = accuracyState;
            const heading = add(box, "span", label);
            if (comparable) add(heading, "small", words("误差越小越准", "Lower is better"));
            const options = add(box, "div");
            options.setAttribute("role", "group");
            options.setAttribute("aria-label", label);
            for (const [mode, name] of Object.entries(methods)) {
              const selected = data.estimateMode === mode;
              const option = button(options, name, () => {
                if (!selected) send({action:"set_estimate_mode",groupId:data.groupId,memberId:data.memberId,estimateMode:mode}, option);
              });
              option.dataset.estimate = mode;
              option.setAttribute("aria-pressed", String(selected));
              if (comparable) {
                const value = errors[mode];
                const error = value > 0 && value < 0.01 ? "<0.01" : value.toFixed(2);
                add(option, "small", error + words(" 个百分点", " pp"));
              }
            }
            const accuracy = add(box, "details");
            accuracy.className = "cq-sync-accuracy";
            accuracy.open = Boolean(accuracyOpen);
            const summary = add(accuracy, "summary");
            const measure = add(summary, "span", accuracyState === "current"
              ? words("近 14 天平均绝对误差", "14-day mean absolute error")
              : accuracyState === "historical"
                ? words(`上次可信误差（${scores.asOf}）`, `Last valid error (${scores.asOf})`)
                : words("暂无可比样本", "No comparable samples"));
            if (comparable) add(measure, "span", words(` · ${count} 个样本`, ` · ${count} sample${count === 1 ? "" : "s"}`));
            summary.append(toolIcon("chevron","cq-local-detail-arrow"));
            add(accuracy, "p", words("对照官方周额度变化，每个模型每天最多一个样本。切换从今天起生效，成员同步后采用。",
              "Compared with official weekly usage, with at most one sample per model per day. Changes apply from today and reach members on sync."));
            if (data.estimateMode === "rolling" && Array.isArray(data.carriedDates)) {
              const dates = data.carriedDates.filter(d => typeof d === "string" && /^\d{4}-\d{2}-\d{2}$/.test(d));
              if (dates.length) {
                const ranges = add(summary, "span", words("沿用校准值 · ", "Prior calibration · "));
                for (let i = 0; i < dates.length; i++) {
                  const first = dates[i];
                  while (i+1 < dates.length && localDayIndex(dates[i+1]) === localDayIndex(dates[i])+1) i++;
                  const last = dates[i];
                  const end = first.slice(0,4) === last.slice(0,4) ? last.slice(5) : last;
                  const range = first === last ? first : first + words(" 至 ", " to ") + end;
                  add(ranges, "span", i < dates.length-1 ? range + words("、", ", ") : range);
                }
                if (dates.length > 1) {
                  const all = add(accuracy, "p");
                  for (const date of dates) add(all, "span", date);
                }
              }
            }
          } else add(box, "span", label + " · " + methods[data.estimateMode]);
        }
        const fold = add(admin, "details");
        fold.className = "cq-sync-admin-fold";
        fold.open = Boolean(adminOpen);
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
          label.value = draft || "";
          label.placeholder = words("新成员昵称", "Nickname");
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
          }
        }
        const ordered = [...members].sort((a, b) => Number(b.isLocal === true) - Number(a.isLocal === true));
        const limit = 4;
        if (ordered.length <= limit) membersExpanded = false;
        const appendMember = member => {
          const item = add(adminCard, "div");
          item.className = "cq-sync-member";
          const presence = syncPresence(member.presence);
          const nickname = member.nickname || words("成员", "Member");
          const name = add(item, "span", nickname);
          appendPresenceDot(name, presence);
          if (member.isLocal) add(name, "span", words("本机", "You")).className = "cq-mini-tag";
          if (member.clientVersion) add(name, "span", "v" + member.clientVersion).className = "cq-mini-tag";
          const {text, title} = memberStatus(member);
          const status = add(item, "small", text);
          status.title = title;
          if (member.syncError && ["active","online"].includes(presence)) status.setAttribute("data-cq-warning","");
          else if (presence === "active") status.dataset.presence = presence;
          const id = member.memberId;
          if (isAdmin && id && !member.isLocal && id !== data.memberId) button(item, words("移出", "Remove"), event =>
            confirmAction(event.currentTarget, words("一并移出已验证的旧身份", "Includes verified prior IDs"), words("确认移出", "Confirm removal"),
              trigger => send({action:"revoke_member", memberId:id}, trigger), nickname));
          if (isAdmin && data.enabled) {
            if (releaseDate(member.gapBefore)) {
              const end = new Date(member.gapBefore).toLocaleString(navigator.language,
                {month:"numeric",day:"numeric",hour:"2-digit",minute:"2-digit",hourCycle:"h23"});
              const line = add(item, "small", words("缺口起点未知", "Unknown gap start"));
              add(line, "span", words(` · 截至 ${end}`, ` · until ${end}`));
            }
            const {gapTraining:t, gapValidation:v} = member;
            if ([t,v].every(n => Number.isSafeInteger(n) && n >= 0) && (t || v)) {
              const gap = add(item, "small", words("缺口涉及", "Gap overlaps "));
              add(gap, "span", words(`训练 ${t} 段、`, `${t} training / `));
              add(gap, "span", words(`验证 ${v} 段`, `${v} validation intervals`));
            }
          }
          return item;
        };
        (membersExpanded ? ordered : ordered.slice(0,limit)).forEach(appendMember);
        if (ordered.length > limit) {
          const hiddenCount = ordered.length - limit;
          const caption = () => membersExpanded ? words("收起成员", "Show fewer") : words(`展开其余 ${hiddenCount} 人`, `Show ${hiddenCount} more`);
          const toggleMore = button(adminCard, caption(), () => animateLocalLayout(panel, () => {
            controls.querySelector(".cq-sync-confirm")?.cqCancel();
            membersExpanded = !membersExpanded;
            toggleMore.setAttribute("aria-expanded", String(membersExpanded));
            toggleMore.textContent = caption();
            let focus = toggleMore;
            if (membersExpanded) {
              focus = appendMember(ordered[limit]);
              ordered.slice(limit+1).forEach(appendMember);
              adminCard.append(toggleMore);
              focus.tabIndex = -1;
            } else {
              [...adminCard.querySelectorAll(".cq-sync-member")].slice(limit).forEach(row=>row.remove());
            }
            focus.focus({preventScroll:true});
            reveal(focus);
          }));
          toggleMore.className = "cq-sync-members-toggle";
          toggleMore.setAttribute("aria-expanded", String(membersExpanded));
        }
      }
      const more = add(controls, "details");
      more.className = "cq-sync-more";
      more.open = Boolean(moreOpen || data.relayIncompatible);
      add(more, "summary", words("同步选项", "Sync options")).append(toolIcon("chevron","cq-local-detail-arrow"));
      const nickRow = add(more, "label", words("我的昵称", "Nickname"));
      nickRow.className = "cq-setting-row";
      const nickname = add(nickRow, "input");
      nickname.name = "sync-nickname";
      nickname.setAttribute("aria-label", words("我的昵称", "Nickname"));
      nickname.value = data.nickname || "";
      nickname.onblur = () => { if (nickname.value.trim() !== (data.nickname || "")) save(nickname); };
      nickname.onkeydown = event => { if (event.key === "Enter" && !event.isComposing) { event.preventDefault(); nickname.blur(); } };
      const cadenceRow = add(more, "label");
      cadenceRow.className = "cq-setting-row";
      add(cadenceRow, "span", words("同步频率", "Frequency"));
      const interval = add(cadenceRow, "select");
      interval.name = "sync-interval";
      interval.setAttribute("aria-label", words("同步频率", "Sync frequency"));
      for (const [value, zh, en] of [[0,"仅打开时","On open"],[2,"每 2 分钟","Every 2 min"],[5,"每 5 分钟","Every 5 min"],[15,"每 15 分钟","Every 15 min"],[30,"每 30 分钟","Every 30 min"]])
        interval.add(new Option(words(zh, en), String(value)));
      const confirmedInterval = String([0, 2, 5, 15, 30].includes(data.syncIntervalMinutes) ? data.syncIntervalMinutes : 5);
      interval.value = confirmedInterval;
      interval.dataset.confirmed = confirmedInterval;
      interval.onchange = () => save(interval);
      button(more, words("退出同步组", "Leave group"), event =>
        confirmAction(event.currentTarget, words("重新加入需新的邀请码","You will need a new invite code to rejoin"),
          words("确认退出","Leave group"), trigger => send({action:"leave_group"},trigger))).className="cq-sync-leave";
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
        if (ui.disposed || !section.isConnected || !pending || id !== pending.id || scope !== globalThis.__codexQuotaSessionScope) return;
        // Disabling the fieldset can move focus to body. Don't take it back if the
        // user has already navigated to another control while awaiting the reply.
        const {origin} = pending;
        const follow = document.activeElement === document.body || document.activeElement === origin;
        clearTimeout(timer);
        pending = null;
        delete controls.dataset.pending;
        delete globalThis.__codexQuotaTakeSyncRequest;
        controls.disabled = false;
        if (data?.ok !== true || typeof data.configured !== "boolean" || !Array.isArray(data.members)) {
          if (membership && ["SYNC_ACCOUNT_REQUIRED","SYNC_ACCOUNT_MISMATCH","SYNC_PROVIDER_UNSUPPORTED"].includes(data?.errorCode)) {
            // A different window may have left or replaced this group. Refresh once,
            // without replaying the failed operation against the new membership.
            membership = null;
            inviteCode = "";
            membersExpanded = false;
            controls.replaceChildren();
            ui.usage.invalidateMembers();
            syncChanged = true;
            send({action:"status"});
            return;
          }
          settingsLayout(section, () => {
            if (data?.errorCode === "SYNC_AUTH_FAILED") {
              controls.querySelector(".cq-sync-admin")?.remove();
              inviteCode = "";
              ui.usage.invalidateMembers();
              syncChanged = true;
            }
            for (const toggle of controls.querySelectorAll('[role="switch"]')) toggle.checked = toggle.defaultChecked;
            for (const select of controls.querySelectorAll("select[data-confirmed]")) select.value = select.dataset.confirmed;
            skeleton.remove();
            if (!controls.children.length) button(controls, words("重试", "Retry"), () => send({action:"status"}));
            const target = controls.contains(origin) && origin.closest(
              ".cq-sync-estimate > div,.cq-sync-member,.cq-sync-composer,.cq-sync-form-card,.cq-setting-row,.cq-sync-leave");
            const fold = origin?.closest(".cq-sync-admin-fold,.cq-sync-more");
            const card = controls.querySelector(".cq-sync-card");
            if (fold?.isConnected && (!fold.open || !target)) fold.before(feedback);
            else if (target) target.after(feedback);
            else if (card) card.after(feedback);
            else fallback.append(feedback);
            feedback.textContent = syncError(data?.errorCode === "LOCAL_USAGE_UNAVAILABLE" ? data.syncDetail || data.errorCode : data?.errorCode);
            if (follow) {
              origin?.focus({preventScroll:true});
              reveal(feedback);
            }
          });
          return;
        }
        feedback.textContent = "";
        if (data.enabled === false || data.lastError === "SYNC_AUTH_FAILED" || data.action === "revoke_member") {
          if (document.querySelector("#cq-local-usage .cq-group-usage")) syncChanged = true;
          ui.usage.invalidateMembers();
        }
        if (["create_group", "join_invite", "update_settings", "set_estimate_mode", "sync_now", "revoke_member", "leave_group"].includes(data.action)) syncChanged = true;
        const sameGroup = !membership || (data.provider === membership.provider && data.groupId === membership.groupId &&
          data.memberId === membership.selfMemberId);
        if (!sameGroup) { inviteCode = ""; membersExpanded = false; }
        membership = data.configured && data.provider && data.groupId && data.memberId
          ? {provider:data.provider, groupId:data.groupId, selfMemberId:data.memberId} : null;
        if (sameGroup && data.action === "create_invite") inviteCode = data.inviteCode;
        else if (data.action === "revoke_member" || data.lastError === "SYNC_AUTH_FAILED") inviteCode = "";
        animateLocalLayout(panel, () => {
          render(data, sameGroup);
          if (follow && origin && sameGroup) {
            const destination = origin.name ? `[name="${origin.name}"]` :
              origin.dataset.action ? `[data-action="${origin.dataset.action}"]` :
              origin.dataset.estimate ? `[data-estimate="${origin.dataset.estimate}"]` :
              data.action === "create_invite" ? "[name=sync-new-member]" :
              data.action === "revoke_member" ? ".cq-sync-admin-fold > summary" : "[name=sync-enabled]";
            const target = controls.querySelector(destination) || controls.querySelector("input");
            target?.focus({preventScroll:true});
            if (target) reveal(target);
          }
          const output = controls.querySelector("[name=sync-created-invite]");
          if (data.action === "create_invite" && output)
            copyInvite(output, output.closest(".cq-sync-invite-bar").querySelector("[role=status]"), true);
        });
      };
      send({action:"status"});
    };
    panel.cqSyncDirty = () => { const dirty = syncChanged; syncChanged = false; return dirty; };
    panel.cqCloseSync = () => {
      clearTimeout(timer);
      pending = null;
      membership = null;
      inviteCode = "";
      membersExpanded = false;
      fallback.append(feedback);
      delete globalThis.__codexQuotaTakeSyncRequest;
      delete globalThis.__codexQuotaUpdateSync;
      controls.replaceChildren();
      delete controls.dataset.pending;
      controls.disabled = false;
      feedback.textContent = "";
    };
    return section;
  };

  return {
    syncAge, syncPresence, memberStatus, appendPresenceDot, createSyncSection, syncPresenceLabel, historyWarning, syncError,
  };
}
