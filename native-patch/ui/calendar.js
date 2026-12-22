import { localDayIndex, localDayKey } from "./config.js";

export function createCalendar(ui) {
  const {words, localWallStamp, localDate, localWallTime, localDayStart} = ui.config;
  const {stopMotion, slideSelection, toolIcon, animateLocalLayout} = ui.motion;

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
      const weekday = new Intl.DateTimeFormat(navigator.language,{weekday:"narrow",timeZone:"UTC"});
      const fullDate = new Intl.DateTimeFormat(navigator.language,{dateStyle:"full",timeZone:"UTC"});
      calendar.querySelector("strong").textContent=new Intl.DateTimeFormat(navigator.language,{year:"numeric",month:"long",timeZone:"UTC"}).format(new Date(month*86400000));
      for(const button of calendar.querySelectorAll("[data-month]"))button.disabled=Number(button.dataset.month)<0 ? month<=monthStart(min) : month>=monthStart(max);
      grid.replaceChildren();
      const weekdays=document.createElement("div");weekdays.setAttribute("role","row");grid.append(weekdays);
      for(let i=0;i<7;i++){
        const label=document.createElement("span");label.setAttribute("role","columnheader");
        label.textContent=weekday.format(new Date(Date.UTC(2026,9,26+i)));weekdays.append(label);
      }
      const start=month-(new Date(month*86400000).getUTCDay()+6)%7;
      for(let row=0;row<6;row++){
        const line=document.createElement("div");line.setAttribute("role","row");grid.append(line);
        for(let column=0;column<7;column++){
          const index=start+row*7+column,date=localDayKey(index),button=document.createElement("button");
          button.type="button";button.setAttribute("role","gridcell");button.dataset.date=date;button.textContent=String(Number(date.slice(8)));
          button.setAttribute("aria-label",fullDate.format(new Date(index*86400000)));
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
      [words("快捷时长","Quick durations"), [["30",words("30 分钟","30 min")],["60",words("1 小时","1 hr")],
        ["180",words("3 小时","3 hr")],["300",words("5 小时","5 hr")]]],
      [words("常用日期区间","Date range presets"), [["yesterday",words("昨日","Yesterday")],["1440",words("24 小时","24 hr"),words("近 24 小时","Last 24 hours")],
        ["10080",words("近 7 天","7 days"),words("近 7 天","Last 7 days")],["43200",words("近 30 天","30 days"),words("近 30 天","Last 30 days")]]],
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
      const duration = form.querySelector("output");
      const hours = Math.floor(seconds/3600);
      const minutes = Math.floor(seconds/60)%60;
      const secs = seconds%60;
      duration.textContent = !dates ? "" : seconds%86400===0
        ? seconds/86400 + words(" 天",seconds===86400 ? " day" : " days")
        : [hours && hours+words("小时","h"),minutes && minutes+words("分","m"),!hours && secs && secs+words("秒","s")].filter(Boolean).join(" ");
      duration.title=dates ? seconds+words(" 秒"," seconds") : "";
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
    const cancel = document.createElement("button");
    cancel.type = "button";
    cancel.className = "cq-interval-cancel";
    cancel.textContent = words("取消", "Cancel");
    cancel.onclick = () => {
      panel.cqCloseCalendar?.(false);
      animateLocalLayout(panel, () => panel.cqSetIntervalEditor(false));
      if (panel.cqBillingDirty && !ui.usage.readingUsage) ui.usage.requestLocalUsage(panel);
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
    form.querySelector('[type=submit]').before(cancel,setNow);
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
      ui.usage.requestLocalUsage(panel,()=>panel.cqSetIntervalEditor(false));
    };
    sync();
  };

  return {
    installLocalCalendar, installIntervalControls,
  };
}
