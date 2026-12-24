export function createMotion(ui) {
  const {animate, spring, createElement} = __codexQuotaLibraries;

  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
  const motions = new Map();
  let sharedPopover = null;
  let paneMotion = null;
  let localLayout = null;
  let summaryFocusFrame;
  let breakdownTimer = null;
  let breakdownPendingOwner = null;
  let breakdownWarmUntil = 0;
  const hideRefreshMessage = (root) => {
    if (!root || root.id === "codex-quota-trigger") cancelAnimationFrame(summaryFocusFrame);
    if (breakdownTimer && (!root || !breakdownPendingOwner || root.contains(breakdownPendingOwner))) {
      clearTimeout(breakdownTimer);
      breakdownTimer = null;
      breakdownPendingOwner = null;
    }
    const message = document.getElementById("cq-refresh-message");
    if (message && (!root || root.contains(message.cqOwner))) {
      if (message.hasAttribute("data-cq-breakdown")) breakdownWarmUntil = Date.now() + 260;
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
    ui.layout.applyHostTheme(message, ui.layout.getHostTheme());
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
  const showBreakdownHint = (track, anchor, items, immediate = false) => {
    if (!items.length || !track.isConnected || !track.getClientRects().length || document.visibilityState !== "visible" ||
        typeof HTMLElement.prototype.showPopover !== "function") return;
    clearTimeout(breakdownTimer);
    breakdownTimer = null;
    breakdownPendingOwner = null;
    if (!immediate && !reducedMotion.matches && !document.querySelector("#cq-refresh-message[data-cq-breakdown]") &&
        Date.now() > breakdownWarmUntil) {
      breakdownPendingOwner = track;
      breakdownTimer = setTimeout(() => {
        breakdownTimer = null;
        breakdownPendingOwner = null;
        if (!ui.disposed && track.isConnected && track.matches(":hover")) showBreakdownHint(track, anchor, items, true);
      }, 180);
      return;
    }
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
    ui.layout.applyHostTheme(message, ui.layout.getHostTheme());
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
      const from = motions.has(marker) ? getComputedStyle(marker).transform : (marker.style.transform || "translateX(0%)");
      move(marker, {transform:[from,target]}, {duration:.2,ease:[.22,1,.36,1]}, () => {marker.style.transform=target;});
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
    clock: [["circle", {cx:"8",cy:"8",r:"6"}], ["path", {d:"M8 4.5V8l2.5 1.5"}]],
    // Six teeth, symmetric about (8,8). Bounds x=[2.29,13.71], y=[2.1,13.9].
    settings: [["circle", {cx:"8",cy:"8",r:"2.25"}], ["path", {d:"M6.8 2.1H9.2L9.5 3.7Q10.35 3.98 10.97 4.55L12.51 4.01 13.71 6.09 12.47 7.15Q12.65 8 12.47 8.85L13.71 9.91 12.51 11.99 10.97 11.45Q10.35 12.02 9.5 12.3L9.2 13.9H6.8L6.5 12.3Q5.65 12.02 5.03 11.45L3.49 11.99 2.29 9.91 3.53 8.85Q3.35 8 3.53 7.15L2.29 6.09 3.49 4.01 5.03 4.55Q5.65 3.98 6.5 3.7Z"}]],
    done: [["path", {d: "m3.5 8.25 3 3 6.25-6.5"}]],
    warning: [["circle", {cx: "8", cy: "8", r: "5.5"}], ["path", {d: "M8 4.75v3.5M8 11.25h.01"}]],
    back: [["path", {d: "M10 3.5 5.5 8 10 12.5"}]],
    chevron: [["path", {d: "M6.2 3.8 10.4 8l-4.2 4.2"}]],
    close: [["path", {d: "m4 4 8 8M12 4l-8 8"}]],
    calendar: [["rect", {x:"2.2",y:"3.2",width:"11.6",height:"10.6",rx:"2"}], ["path", {d:"M5.2 1.8v2.4M10.8 1.8v2.4M2.2 6.5h11.6"}]],
    users: [["circle", {cx:"6",cy:"5.5",r:"2.25"}], ["path", {d:"M2 13c.4-2.2 1.9-3.5 4-3.5s3.6 1.3 4 3.5"}], ["circle", {cx:"11.2",cy:"6",r:"1.75"}], ["path", {d:"M11.4 9.7c1.4.2 2.4 1.2 2.7 3.3"}]],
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
    ui.alerts.suspendInlineAlert();
    finishMotion();
    ui.alerts.syncInlineAlert();
    ui.official.syncQuotaRetry();
    document.querySelectorAll('#cq-settings button, #cq-settings a').forEach(button => button.cqRelease?.());
    document.querySelectorAll("#cq-local-usage").forEach(ui.usage.syncLocalRefresh);
  };
  reducedMotion.addEventListener("change", onMotionPreference);
  document.addEventListener("visibilitychange", onMotionPreference);
  window.addEventListener("blur", onMotionPreference);
  globalThis.__codexQuotaMotionCleanup = () => {
    ui.disposed = true;
    ui.alerts.removeNotice();
    clearInterval(ui.installRetryTimer);
    clearTimeout(breakdownTimer);
    breakdownTimer = null;
    breakdownPendingOwner = null;
    ui.official.cancelTimers();
    ui.usage.stopMembers();

    hideRefreshMessage();
    finishMotion();
    reducedMotion.removeEventListener("change", onMotionPreference);
    document.removeEventListener("visibilitychange", onMotionPreference);
    window.removeEventListener("blur", onMotionPreference);
    window.removeEventListener("focus", ui.usage.warmSparkbar);
    document.removeEventListener("visibilitychange", ui.usage.warmSparkbar);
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

  const stopLocalMotions = root => {
    hideRefreshMessage(root);
    for (const node of [...motions.keys()]) if (node === root || root.contains(node)) stopMotion(node);
  };
  const finishLocalLayout = (retargeting=false) => {
    const state = localLayout;
    if (!state) return;
    localLayout = null;
    for (const animation of state.animations) {animation.onfinish = null;animation.cancel();}
    state.popup.removeAttribute("data-cq-layout-motion");
    for (const [node, styles] of state.styles) for (const [name,value,priority] of styles) {
      if (value) node.style.setProperty(name,value,priority);else node.style.removeProperty(name);
    }
    for (const ghost of state.ghosts) ghost.remove();
    state.popup.scrollTop=state.scroll;
    ui.layout.positionPopover();
    if(!retargeting && !ui.disposed && ui.release.selfUpdate?.status==="succeeded") ui.release.syncReleaseUI();
  };
  const localBlocks = panel => [...(panel.id === "cq-settings" ? panel.querySelector("form") : panel).children]
    .flatMap(node => node.matches(".cq-local-body,.cq-settings-body") ? [...node.children] : [node])
    .flatMap(node => node.matches(".cq-local-result,.cq-more-pane") ? [...node.children] :
      node.matches(".cq-sync") ? [...node.querySelector("fieldset").children,node.lastElementChild] : [node]);
  const blockKey = node => {
    if (node.parentElement?.classList.contains("cq-local-result")) {
      for (const name of ["cq-local-recent", "cq-local-daily", "rows", "cq-local-budget-status", "cq-local-placeholder"])
        if (node.classList.contains(name)) return "result:" + name;
    }
    return node;
  };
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
    if (!enabled) {finishLocalLayout();change();localDetailBodies(panel);ui.layout.positionPopover();return;}
    const oldBox = popup.getBoundingClientRect(), clip = verticalClip(popup);
    const before = new Map(localBlocks(panel).filter(node=>node.getClientRects().length && !node.hasAttribute("data-cq-quiet"))
      .map(node => [blockKey(node), {node, rect: node.getBoundingClientRect()}]));
    const beforeInsetDetails = new Map([...panel.querySelectorAll(".inset-group > details")]
      .filter(node => node.getClientRects().length)
      .map(node => [node.className, node.getBoundingClientRect()]));
    const priorDailyNode = panel.querySelector(".cq-local-result:not([hidden]) > .cq-local-daily");
    const priorDaily = priorDailyNode?.getClientRects().length ? (() => {
      const scroller = priorDailyNode.closest(".cq-local-body") || panel;
      const area = scroller.getBoundingClientRect();
      return {
        rect: priorDailyNode.getBoundingClientRect(),
        areaTop: area.top, areaLeft: area.left, scrollTop: scroller.scrollTop,
        copy: priorDailyNode.cloneNode(true),
      };
    })() : null;
    const arrows = new Map([...panel.querySelectorAll(".cq-local-detail-arrow")].map(node => [node,getComputedStyle(node).transform]));
    const bodies = [...panel.querySelectorAll("details[open] > .cq-local-detail-body"),...(localLayout?.ghosts || [])]
      .filter(body=>body.getClientRects().length && !body.classList.contains("cq-local-daily"))
      .map(visible => {
        const css=getComputedStyle(visible);
        const source=visible.cqSource || visible;
        return {node:source,className:source.parentElement?.className || "",box:visible.getBoundingClientRect(),copy:visible.cloneNode(true),opacity:css.opacity,transform:css.transform,padding:css.padding};
      });
    finishLocalLayout(true);
    change();localDetailBodies(panel);ui.layout.positionPopover();
    if (!panel.isConnected) return;
    // Batch all post-mutation reads before writing layout-motion styles.
    const end = popup.getBoundingClientRect(), targets = new Map(localBlocks(panel).map(node=>[node,node.getBoundingClientRect()]));
    const targetInsetDetails = new Map([...panel.querySelectorAll(".inset-group > details")]
      .filter(node => node.getClientRects().length)
      .map(node => [node, node.getBoundingClientRect()]));
    const panelBox = panel.getBoundingClientRect(), css = getComputedStyle(popup);
    const arrowTargets = new Map([...arrows.keys()].filter(a=>a.isConnected).map(a=>[a,getComputedStyle(a).transform]));
    const closingBodies = bodies.filter(({node}) => node.isConnected && !node.parentElement.open &&
      !node.parentElement.parentElement.closest("details:not([open])") && !node.closest(".cq-local-page")?.inert)
      .map(item => {
        const scroller = item.node.closest(".cq-local-body,.cq-settings-body") || panel;
        return {...item, scroller, area: scroller.getBoundingClientRect(), scrollTop: scroller.scrollTop};
      });
    const openingBodies = [...panel.querySelectorAll("details[open] > .cq-local-detail-body")]
      .filter(body => body.getClientRects().length && !body.closest(".cq-local-page")?.inert);
    const scale = popup.currentCSSZoom || end.width/(parseFloat(css.width) || end.width || 1) || 1;
    const oldTop = oldBox.top + clip.top*scale, oldBottom = oldBox.bottom - clip.bottom*scale;
    const state = {popup,scroll:popup.scrollTop,animations:[],ghosts:[],styles:[[popup,["height","top","overflow"]],[panel,["position","left","top","width"]]]
      .map(([node,names])=>[node,names.map(name=>[name,node.style.getPropertyValue(name),node.style.getPropertyPriority(name)])])};
    const canvasTop=Math.min(oldTop,end.top), canvasBottom=Math.max(oldBottom,end.bottom);
    popup.setAttribute("data-cq-layout-motion","");
    popup.style.height = (canvasBottom-canvasTop)/scale + "px";
    // The opening spring's translation is already included in the measured rectangles.
    const sharedY = sharedPopover ? new DOMMatrixReadOnly(css.transform).m42 : 0;
    popup.style.top = (canvasTop/scale - sharedY) + "px";
    popup.style.overflow = "clip";
    const boxTop = canvasTop;
    const boxBottom = canvasBottom;
    const from = (oldTop-boxTop)/scale, to = (end.top-boxTop)/scale;
    Object.assign(panel.style,{position:"absolute",left:css.paddingLeft,top:(parseFloat(css.paddingTop)-state.scroll)+"px",width:panelBox.width/scale+"px"});
    localLayout = state;
    const run = (node,frames,duration=200) => {
      const animation = node.animate(frames,{duration,easing:"cubic-bezier(.22,1,.36,1)",fill:"both"});
      state.animations.push(animation);return animation;
    };
    const inset = (top, bottom) => `inset(${Math.max(0,top)}px 0 ${Math.max(0,(boxBottom-bottom)/scale)}px 0 round ${css.borderTopLeftRadius})`;
    const clock = run(popup,{clipPath:[inset(from,oldBottom),inset(to,end.bottom)]});
    if (Math.abs(from-to)>.05)run(panel,{transform:[`translateY(${from}px)`,`translateY(${to}px)`]});
    const blockOffsets = new Map();
    for (const [node, target] of targets) {
      const key = blockKey(node);
      const old = before.get(key)?.rect;
      if (old && target.height) {
        const offset=(old.top-target.top-oldTop+end.top)/scale;
        blockOffsets.set(key, offset);
        if (Math.abs(offset)>.05)run(node,{transform:[`translateY(${offset}px)`,"translateY(0px)"]});
      }
      else if (target.height && !node.hasAttribute("data-cq-quiet")) {
        const isFooter = node.classList.contains("cq-local-footer");
        run(node, isFooter
          ? {opacity:[0,1]}
          : {opacity:[0,1],transform:["translateY(-6px)","translateY(0px)"]});
      }
    }
    const rowsOffset = blockOffsets.get("result:rows") || 0;
    for (const [node, target] of targetInsetDetails) {
      const old = beforeInsetDetails.get(node.className);
      if (old && target.height) {
        const offset=(old.top-target.top-oldTop+end.top)/scale - rowsOffset;
        if (Math.abs(offset)>.05)run(node,{transform:[`translateY(${offset}px)`,"translateY(0px)"]});
      }
    }
    const resultNode = panel.querySelector(".cq-local-result");
    if (priorDaily && resultNode && !resultNode.hidden && !resultNode.querySelector(":scope > .cq-local-daily")) {
      const scroller = resultNode.closest(".cq-local-body") || panel;
      const ghost = priorDaily.copy;
      ghost.setAttribute("aria-hidden","true");ghost.inert=true;
      Object.assign(ghost.style,{
        position:"absolute",
        left:(priorDaily.rect.left-priorDaily.areaLeft)/scale+"px",
        top:((priorDaily.rect.top-priorDaily.areaTop)/scale+scroller.scrollTop)+"px",
        width:priorDaily.rect.width/scale+"px",
        pointerEvents:"none",margin:"0",zIndex:"0",
      });
      scroller.append(ghost);state.ghosts.push(ghost);
      run(ghost,{opacity:[1,0],transform:["translateY(0px)","translateY(-10px)"]},130);
    }
    for (const [arrow, transform] of arrows) {
      const target = arrowTargets.get(arrow);
      if (target && transform!==target)run(arrow,{transform:[transform,target]},180);
    }
    for (const {node,box:bodyBox,copy,opacity,transform,padding,scroller,area,scrollTop} of closingBodies) {
      copy.setAttribute("aria-hidden","true");copy.inert=true;copy.cqSource=node;
      copy.className=node.className+" "+node.parentElement.className;
      Object.assign(copy.style,{position:"absolute",left:(bodyBox.left-area.left)/scale+"px",top:((bodyBox.top-area.top)/scale+scrollTop)+"px",width:bodyBox.width/scale+"px",pointerEvents:"none",margin:"0",padding,boxSizing:"border-box",border:"0"});
      scroller.append(copy);state.ghosts.push(copy);
      run(copy,{opacity:[opacity,0],transform:[transform==="none"?"translateY(0px)":transform,"translateY(-4px)"]},180);
    }
    for (const body of openingBodies) {
      const cls = body.parentElement?.className || "";
      const prior = bodies.find(item=>item.node===body || (cls && item.className===cls));
      if (!prior || Number(prior.opacity)<1 || prior.transform!=="none") run(body,{opacity:[prior?.opacity || .25,1],transform:[prior?.transform && prior.transform!=="none" ? prior.transform : "translateY(-4px)","translateY(0px)"]});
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
    panel.addEventListener("toggle", () => {if (!paneMotion && !localLayout) ui.layout.positionPopover();},true);
    localDetailBodies(panel);
  };

  const settingsLayout = (node,change) => {
    const panel=node.closest("#cq-settings");
    if(panel && !paneMotion && !panel.inert && node.getClientRects().length) animateLocalLayout(panel,change);
    else change();
  };

  const finishSharedPopover = () => {
    const state=sharedPopover;
    if(!state)return;
    sharedPopover=null;
    for(const animation of state.animations || []) {animation.onfinish=null;animation.cancel();}
    const popup=ui.layout.quotaShell.popup;
    for(const name of ["transform","opacity"]) popup.style.removeProperty(name);
    popup.removeAttribute("data-cq-rail-motion");
    ui.layout.positionPopover();
  };

  // Both navigation paths share one sampled spring and the browser's animation clock.
  const playSpring = (state, target, complete) => {
    const elapsed = Number(state.animations?.[0]?.currentTime || 0);
    const current = state.generator ? state.generator.next(elapsed).value : state.initial;
    const velocity = state.generator ? state.generator.velocity(elapsed) : state.velocity || 0;
    for (const animation of state.animations || []) { animation.onfinish = null; animation.cancel(); }
    const generator = spring({keyframes: [current, target], velocity,
      stiffness: 520, damping: 44, mass: 1, restDelta: .003, restSpeed: .03});
    const samples = [];
    for (let time = 0; ; time += 1000 / 60) {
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
        if(state.panel?.id==="cq-settings")animation.playbackRate=duration/240;
        return animation;
      }));
    const clock = state.animations[0];
    clock.onfinish = () => { if (state.animations[0] === clock) complete(); };
  };

  const settlePopoverMotion = () => {
    if (!ui.layout.quotaShell) return null;
    const {popup} = ui.layout.quotaShell;
    finishLocalLayout();
    const local = document.getElementById("cq-local-usage");
    if (local) stopLocalMotions(local);
    finishPaneMotion();
    finishSharedPopover();
    stopMotion(popup);
    for (const child of popup.children) stopMotion(child);
    ui.layout.positionPopover();
    return popup.getBoundingClientRect();
  };
  const animatePopover = (open) => {
    const {popup,trigger}=ui.layout.quotaShell;
    if(paneMotion) {animatePane(paneMotion.host,paneMotion.panel,!open && paneMotion.settings,open);return;}
    finishLocalLayout();
    if(reducedMotion.matches || document.visibilityState!=="visible" || !ui.layout.visible(trigger)) {finishSharedPopover();return;}
    if(!sharedPopover) {
      ui.layout.positionPopover();
      const isFooter = ui.layout.anchors?.placement === "footer";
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
    const {popup, trigger, collapse} = ui.layout.quotaShell;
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
    ui.layout.positionPopover();
    ui.release.syncReleaseUI();
    ui.usage.scheduleMembers();
  };
  const animatePane = (host, panel, settings, open = ui.layout.quotaShell.popup.matches(":popover-open"), change) => {
    const {popup, trigger, collapse} = ui.layout.quotaShell;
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
        ui.layout.positionPopover();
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
    const isFooter = ui.layout.anchors?.placement === "footer";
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
    if (reducedMotion.matches || document.visibilityState !== "visible" || !ui.layout.visible(trigger)) { finishPaneMotion(); return; }
    playSpring(state, 1, () => { if (paneMotion === state) finishPaneMotion(); });
  };

  return {
    reducedMotion, motions, hideRefreshMessage, showTriggerHint, showBreakdownHint, stopMotion,
    finalStyle, move, slideSelection, finishMotion, finishLocalLayout, icon, toolIcon, settingsLayout,
    animateLocalLayout, playSpring, localDetailBodies, animatePane, installLocalDetails,
    stopLocalMotions, settlePopoverMotion, animatePopover,
    get sharedPopover() { return sharedPopover; },
    get paneMotion() { return paneMotion; },
    get localLayout() { return localLayout; },
    scheduleSummaryFocus(callback) { summaryFocusFrame = requestAnimationFrame(callback); },
  };
}
