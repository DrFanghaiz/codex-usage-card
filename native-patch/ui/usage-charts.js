import { moneyText, localPercent } from "./pricing.js";
import { compactLocalTokens, numberText, localDayIndex, localDayKey } from "./config.js";

export function createUsageCharts(ui) {
  const {localOnly} = ui;
  const {words, localWallStamp, localDate} = ui.config;
  const {move, slideSelection, toolIcon, stopLocalMotions} = ui.motion;
  const {apiPricing, speedTierSummary} = ui.pricing;
  const {openSettings} = ui.settings;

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
    const time = ui.config.preferences.hour12 ? date.toLocaleTimeString(navigator.language,{hour:"numeric",minute:"2-digit",hour12:true,timeZone:ui.config.preferences.timeZone || undefined}) :
      wall.slice(11,16);
    return `${day.slice(0,4)===localDate(new Date()).slice(0,4) ? day.slice(5) : day} ${time}`;
  };
  const syncLocalClock = () => {
    const foot = document.querySelector("#cq-local-usage .cq-local-result-stamp[data-updated-at]");
    if (!foot) return;
    const panel=foot.closest("#cq-local-usage");
    panel.querySelector(".cq-local-recent")?.cqSyncClock?.();
    const updated = new Date(foot.dataset.updatedAt);
    const timeZone = ui.config.preferences.timeZone || undefined;
    const time = updated.toLocaleTimeString(navigator.language,{hour:"2-digit",minute:"2-digit",hour12:ui.config.preferences.hour12,timeZone});
    foot.textContent = words(`${time} 更新`,`Updated ${time}`);
    foot.title = `${foot.dataset.appliedInterval} · ${updated.toLocaleString(navigator.language,{hour12:ui.config.preferences.hour12,timeZone})}`;
    const refresh=panel.querySelector(".cq-local-refresh");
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
      const {start,end}=globalThis.__codexQuotaLocalUsageRange;
      const showDays=panel.cqPeriod==="week" || panel.cqPeriod==="custom" && start!==end;
      skeleton.innerHTML=`<section class="cq-local-recent"><i class="cq-skeleton-range"></i>${localOnly ? "" : '<i class="cq-skeleton-hero"></i>'}<div class="cq-skeleton-kpi"><i></i><i></i></div></section>
        ${showDays ? '<i class="cq-local-skeleton-chart"></i><i class="cq-local-skeleton-row"></i>' : '<i class="cq-local-skeleton-mix"></i>'}`;
      placeholder.append(skeleton);
    } else {
      const label=document.createElement("p");label.textContent=words("本机用量暂不可用","Local usage unavailable");
      const reason=document.createElement("p");reason.className="cq-local-failure-reason";
      reason.textContent=errorCode==="TIMEOUT" ? words("读取超时，请重试或运行自检。","Reading timed out. Retry or run diagnosis.") : words("未能读取统计结果，请重试或运行自检。","Usage could not be read. Retry or run diagnosis.");
      const retry=document.createElement("button");retry.type="button";retry.textContent=words("重试","Retry");retry.onclick=()=>ui.usage.requestLocalUsage(panel);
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
      addText("small","cq-comp-vol",compactLocalTokens(value).text,row).title=quantity;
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
      if(share!==null && models.length>1) amount.append(` · ${localPercent(share)}%`);
      const meter = addText("div","cq-local-model-track","",line);
      meter.hidden = models.length === 1;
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
      const {cost, partial} = apiPricing([row]);
      const cache = row.inputTokens ? `${localPercent(row.cachedInputTokens/row.inputTokens*100)}%` : "—";
      const price = cost ? moneyText(cost[0])+(cost[1]>cost[0] ? " – "+moneyText(cost[1]) : "") : words("未计价", "Not priced");
      const speed = speedTierSummary([row]);
      const speedParts = [];
      if (speed.ultrafastTokens) speedParts.push(`Ultrafast ${localPercent(speed.ultrafastShare)}%`);
      if (speed.fastTokens) speedParts.push(`Fast ${localPercent(speed.fastShare)}%`);
      const speedNote = speedParts.length ? words(` · 加速档 ${speedParts.join(" / ")}`, ` · Speed ${speedParts.join(" / ")}`) : "";
      line.title=words(`输入 ${numberText(row.inputTokens)} · 缓存 ${numberText(row.cachedInputTokens)} (${cache}) · 输出 ${numberText(row.outputTokens)} · API 等值 ${price}`,
        `In ${numberText(row.inputTokens)} · Cached ${numberText(row.cachedInputTokens)} (${cache}) · Out ${numberText(row.outputTokens)} · API equivalent ${price}`) +
        (cost && partial ? words("（部分）"," (partial)") : "") + speedNote;
      line.setAttribute("aria-description",line.title);
    }
  };
  const renderLocalDaily = (data, group, addText, previousBars, selectedDay, modelsOpen) => {
    const weekly=group.closest('#cq-local-usage').cqPeriod==="week" && !data.cycle?.startAt;
    if(data.start===data.end && !weekly)return;
    const chart = addText("section", "cq-local-daily", "", group);
    chart.setAttribute("aria-label", words("每日 token 用量", "Daily token usage"));
    if (!data.daily) {addText("p", "cq-local-day-note", words("每日明细暂不可用，请更新 Helper。", "Daily details unavailable; update the helper."),chart);return;}
    const dayHead = addText("div", "cq-local-day-head", "", chart);
    const models = addText("details","cq-local-day-models","",dayHead);
    models.open = Boolean(selectedDay && modelsOpen);
    const modelSummary = addText("summary","","",models);
    const detail = addText("div", "cq-local-day-detail", "", modelSummary);
    detail.setAttribute("role","status");detail.setAttribute("aria-atomic","true");
    const modelBody=addText("div","cq-local-detail-body","",models);
    modelSummary.addEventListener("click", event => { if (models.hasAttribute("data-empty")) event.preventDefault(); });
    const heading = addText("div", "cq-local-chart-heading", "", dayHead);
    const peak = addText("span", "cq-local-chart-scale", "", heading);
    const navigation = addText("span", "cq-local-chart-nav", "", heading);
    const previous = addText("button", "", "", navigation);
    const next = addText("button", "", "", navigation);
    previous.type = next.type = "button";
    previous.append(toolIcon("back", ""));next.append(toolIcon("back", "cq-local-chart-next"));
    previous.setAttribute("aria-label", words("查看更早日期", "Earlier dates"));next.setAttribute("aria-label",words("查看更晚日期", "Later dates"));
    const plot = addText("div", "cq-local-chart-plot", "", chart);
    plot.setAttribute("role","group");plot.setAttribute("aria-label",words("按日期选择用量", "Select a usage date"));
    const peakGuide = document.createElement("span");
    peakGuide.className = "cq-local-peak-guide";
    peakGuide.setAttribute("aria-hidden", "true");
    const first = localDayIndex(data.start), last = localDayIndex(data.end),today=localDayIndex(localDate(new Date()));
    const pageSize=7;
    const pageCount=Math.ceil((last-first+1)/pageSize);
    const weekday = new Intl.DateTimeFormat(navigator.language,{weekday:"short",timeZone:"UTC"});
    const narrowWeekday = new Intl.DateTimeFormat(navigator.language,{weekday:"narrow",timeZone:"UTC"});
    if(weekly)chart.dataset.week="";
    const days = new Map(data.daily.map(day=>[day.date,day]));
    let selected=selectedDay && selectedDay>=data.start && selectedDay<=data.end ? selectedDay : data.end;
    let pageIndex=Math.floor((localDayIndex(selected)-first)/pageSize), shown=false;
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
      const {cost, partial} = apiPricing(day?.models || []);
      const costValue = addText("strong", "", cost ? `${moneyText(cost[0])}${cost[1] > cost[0] ? ` – ${moneyText(cost[1])}` : ""}`
        : day?.eventCount ? words("未计价", "Not priced") : "—", api);
      costValue.title = cost ? `${costValue.textContent} USD · ${words("估算", "Estimate")}` : costValue.textContent;
      const apiLabel = addText("span", "", words("API 等值", "API equivalent"), api);
      if (partial) {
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
      peakGuide.hidden = peak.hidden;
      peak.textContent = words(`峰值 ${compactLocalTokens(maximum).text}`,`Peak ${compactLocalTokens(maximum).text}`);
      peak.title = `${numberText(maximum)} token`;
      plot.style.gridTemplateColumns = `repeat(${visible.length},minmax(0,1fr))`;
      if (!peakGuide.hidden) plot.append(peakGuide);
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

  return {
    syncLocalClock, localBarSnapshots, localShortStamp, syncLocalPeriod, showLocalPlaceholder,
    renderLocalComposition, renderLocalModelRows, renderLocalDaily,
  };
}
