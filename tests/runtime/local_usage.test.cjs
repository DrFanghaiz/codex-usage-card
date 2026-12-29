const assert = require('node:assert/strict');
const {test} = require('node:test');
const {readFileSync} = require('node:fs');
const {createRuntimeFixture} = require('./_fixture.cjs');

const {
  source, officialPayload, update, settle, cssColors, open, collapse, close, geometry, fullyVisible, assertMotionClean,
  localUsagePayload, localUsageRequest, showLocalUsage, updateLocalUsage, fillInterval, applyCustom,
  customDailyRange, dailyChartPayload, pageFor, sharedPages,
} = createRuntimeFixture();

test('preview grid separates the primary estimate, account readout and visible usage groups',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);const data=localUsagePayload(range);
  await updateLocalUsage(page,data,id);
  assert.equal(await page.locator('.cq-local-tabs,[role=tablist],.cq-local-page,.cq-local-dates').count(),0);
  assert.equal(await page.locator('[data-period]').count(),4);assert.match(await page.locator('.cq-range-dates').innerText(),/^今日\s*\d\d:\d\d–\d\d:\d\d$/);
  assert.doesNotMatch(await page.locator('.cq-range-dates').innerText(),/周额度估算/);
  assert.match(await page.locator('.cq-local-primary-estimate').innerText(),/2/);
  assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'27,921,500 token');
  assert.match(await page.locator('.cq-local-cost > span:first-child').textContent(),/41\.60/);
  assert.equal(await page.locator('.cq-reading-mark').count(),0,'static reading marks are removed');
  const layout=await page.locator('.cq-local-result').evaluate(result=>{
    const primary=result.querySelector('.cq-local-primary-estimate'), label=result.querySelector('.cq-range-dates'), card=result.closest('#codex-quota-popover');
    return {font:getComputedStyle(primary).fontSize,weight:getComputedStyle(primary).fontWeight,alignment:getComputedStyle(primary).textAlign,
      sharedLeft:Math.abs(primary.getBoundingClientRect().left-label.getBoundingClientRect().left)<=2,
      inset:primary.getBoundingClientRect().left-card.getBoundingClientRect().left-parseFloat(getComputedStyle(card).borderLeftWidth)};
  });
  assert.deepEqual(layout,{font:'26px',weight:'600',alignment:'start',sharedLeft:true,inset:14});
  assert.equal(await page.locator('.cq-local-mix,.cq-local-foot').count(),0);
  assert.deepEqual(await page.locator('#cq-local-usage header button').evaluateAll(buttons=>buttons.map(n=>n.className)),
    ['cq-local-refresh','cq-settings-button']);
  assert.match(await page.locator('.cq-local-refresh').getAttribute('title'),/刚刚更新 · 点击刷新/);
  assert.equal(await page.locator('.cq-local-models').isVisible(),false);
  assert.equal(await page.locator('.cq-local-usage-details').evaluate(el=>el.open),false);
  assert.equal(await page.locator('.cq-local-highlights').isVisible(),true);
  assert.equal(await page.locator('.cq-local-reference').isVisible(),false);
  assert.equal(await page.locator('.cq-interval-controls').isVisible(),false);
 }finally{await close(page);}
});

test('today and week produce one exact local-time range and refresh advances only that range',async()=>{
 const page=await pageFor(officialPayload(),{width:1024,height:800},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});await showLocalUsage(page);let r=await localUsageRequest(page);
  assert.equal(r.range.start,'2026-11-04');assert.equal(r.range.end,'2026-11-04');assert.equal(r.range.intervalStart,'2026-11-03T16:00:00.000Z');
  assert.ok(Math.abs(Date.parse(r.range.intervalEnd)-Date.parse('2026-11-04T04:30:00Z'))<1000);
  await updateLocalUsage(page,localUsagePayload(r.range),r.id);await page.locator('[data-period=week]').click();r=await localUsageRequest(page);
  assert.equal(r.range.start,'2026-11-02');assert.equal(r.range.intervalStart,'2026-11-01T16:00:00.000Z');assert.equal(r.range.end,'2026-11-04');
  await updateLocalUsage(page,localUsagePayload(r.range),r.id);
  assert.match(await page.locator('.cq-range-dates').innerText(),/^本周\s*11\.02–11\.04$/,'calendar-week fallback stays explicit');
  await page.clock.runFor(2000);await page.locator('.cq-local-refresh').click();const next=await localUsageRequest(page);
  assert.equal(next.range.intervalStart,r.range.intervalStart);assert.ok(Date.parse(next.range.intervalEnd)>Date.parse(r.range.intervalEnd));
 }finally{await close(page);}
});

test('local-only pages show the interval and turn tokens and keep account requests disabled',async()=>{
 const page=await pageFor(null);try{
  await page.evaluate(()=>{
   __codexQuotaResetSession();
   __codexQuotaMode='local';
   __codexQuotaSessionScope='synthetic-guest';
   globalThis.modeRequests=[];
   const info=console.info;
   console.info=(...args)=>{modeRequests.push(args);info(...args);};
  });
  await page.evaluate(source);
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const payload=localUsagePayload(range,{reference:null});
  await updateLocalUsage(page,payload,id);
  assert.equal(await page.locator('#cq-local-title').innerText(),'仅本机统计');
  assert.equal(await page.locator('.cq-local-recent-account').count(),0);
  assert.match(await page.locator('.cq-local-cost').innerText(),/\$/);
  await page.evaluate(()=>{
   window.dispatchEvent(new Event('focus'));
   document.querySelector('#chat').innerHTML='<div data-content-search-turn-key="local-turn"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>';
  });
  await page.waitForFunction(()=>modeRequests.some(args=>args[0]==='__codexQuotaTurnUsageRequest__'));
  await page.evaluate(models=>{
   const [,id]=modeRequests.find(args=>args[0]==='__codexQuotaTurnUsageRequest__');
   __codexQuotaUpdateTurnUsage({turns:[{turnId:'local-turn',models,eventCount:1,partial:false,issues:[],status:'complete'}]},id);
  },payload.models);
  assert.match(await page.locator('.cq-turn-usage').innerText(),/token.*\$/);
  assert.equal(await page.evaluate(()=>modeRequests.filter(args=>args[0]==='__codexQuotaOfficialRequest__').length),0);
 }finally{await close(page);}
});

test('reopening retains the applied period, refreshes stale data and discards unfinished edits',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:800},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});
  await showLocalUsage(page);const first=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(first.range),first.id);
  await page.locator('[data-period=week]').click();const week=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(week.range),week.id);
  assert.equal(await page.locator('.cq-local-daily').isVisible(),true);
  assert.equal(await page.locator('.cq-local-chart-legend').count(),0);
  await collapse(page);await open(page);
  assert.equal((await localUsageRequest(page)).id,week.id);
  assert.equal(await page.locator('[data-period][aria-pressed=true]').getAttribute('data-period'),'week');
  await collapse(page);
  await page.clock.fastForward(31000);
  await open(page);
  const refreshed=await localUsageRequest(page);
  assert.notEqual(refreshed.id,week.id);
  assert.equal(refreshed.range.intervalStart,week.range.intervalStart);
  assert.equal(await page.locator('.cq-local-daily').isVisible(),true);
  await updateLocalUsage(page,localUsagePayload(week.range),week.id);
  assert.equal(await page.locator('.cq-local-result').getAttribute('aria-busy'),'true');
  await updateLocalUsage(page,localUsagePayload(refreshed.range),refreshed.id);
  await page.locator('[data-period=custom]').click();
  await page.locator('[data-date-field=intervalEnd]').click();
  await collapse(page);await open(page);
  assert.equal(await page.locator('.cq-interval-controls').isVisible(),false);
  assert.equal(await page.locator('.cq-local-calendar').isVisible(),false);
  assert.equal((await localUsageRequest(page)).id,refreshed.id);
  const custom=await applyCustom(page,'2026-10-01 9:30','2026-10-14 9:30:5');
  assert.equal(custom.range.intervalStart,'2026-10-01T01:30:00.000Z');
  assert.equal(custom.range.intervalEnd,'2026-10-14T01:30:05.000Z');
  await updateLocalUsage(page,localUsagePayload(custom.range),custom.id);
  await collapse(page);await open(page);
  assert.equal(await page.locator('[data-period][aria-pressed=true]').getAttribute('data-period'),'custom');
  assert.equal((await localUsageRequest(page)).id,custom.id);
  await page.locator('.cq-settings-button').click();
  await page.keyboard.press('Escape');await settle(page);
  assert.equal(await page.locator('#cq-settings').count(),0);
  assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),true);
  await page.keyboard.press('Escape');await settle(page);
  assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),false);
 }finally{await close(page);}
});

test('the last ten minutes roll across midnight and the displayed result opens its own editable draft',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:800},{timezoneId:'Asia/Shanghai',locale:'en-US'});
 try {
  await page.clock.install({time:new Date('2026-11-04T00:05:00+08:00')});
  await showLocalUsage(page);
  const form=page.locator('.cq-interval-controls'),edit=page.locator('.cq-range-dates');
  await page.locator('[data-period=hour]').press('Enter');
  const first=await localUsageRequest(page);
  assert.equal(await form.isVisible(),false);
  assert.deepEqual([first.range.start,first.range.end],['2026-11-03','2026-11-04']);
  assert.equal(Date.parse(first.range.intervalEnd)-Date.parse(first.range.intervalStart),600000);
  await updateLocalUsage(page,localUsagePayload(first.range),first.id);
  await page.clock.runFor(2000);
  await page.locator('.cq-local-refresh').click();
  const refreshed=await localUsageRequest(page);
  assert.ok(Date.parse(refreshed.range.intervalStart)>Date.parse(first.range.intervalStart));
  assert.equal(Date.parse(refreshed.range.intervalEnd)-Date.parse(refreshed.range.intervalStart),600000);
  await updateLocalUsage(page,localUsagePayload(refreshed.range),refreshed.id);
  await page.locator('[data-period=week]').click();
  const loading=await localUsageRequest(page);
  await edit.press('Enter');
  assert.equal((await localUsageRequest(page)).id,loading.id);
  assert.equal(await edit.getAttribute('aria-expanded'),'true');
  assert.equal(await page.locator('[data-period=week]').getAttribute('aria-pressed'),'false');
  assert.equal(await page.locator('[data-period=custom]').getAttribute('aria-pressed'),'true');
  assert.equal(await form.locator('[name=intervalStart]').inputValue(),'2026-11-03');
  assert.equal(await form.locator('[name=intervalEnd]').inputValue(),'2026-11-04');
  assert.equal(await form.locator('[name=intervalStart]').evaluate(el=>el===document.activeElement),true);
  await page.locator('[data-period=custom]').click();
  assert.equal(await edit.getAttribute('aria-expanded'),'false');
  assert.equal(await page.locator('[data-period=hour]').getAttribute('aria-pressed'),'true','closing the draft restores the time period on screen');
  assert.equal((await localUsageRequest(page)).id,loading.id);
  await edit.click();
  await form.locator('[type=submit]').click();
  const applied=await localUsageRequest(page);
  assert.equal(await form.isVisible(),false);
  assert.equal(await edit.getAttribute('aria-expanded'),'false');
  assert.equal(await page.locator('[data-period=custom]').evaluate(el=>el===document.activeElement),true);
  for(const name of ['intervalStart','intervalEnd']) {
    assert.equal(Date.parse(applied.range[name]),Math.floor(Date.parse(refreshed.range[name])/1000)*1000);
  }
  await updateLocalUsage(page,localUsagePayload(applied.range),applied.id);
  const marker=await page.locator('.cq-local-period-marker').boundingBox();
  const active=await page.locator('[data-period=custom]').boundingBox();
  assert.ok(Math.abs(marker.x-active.x)<1 && Math.abs(marker.width-active.width)<1);
  assert.equal(await page.locator('.cq-local-periods button').evaluateAll(nodes=>nodes.every(node=>node.scrollWidth<=node.clientWidth)),true);
 } finally {await close(page);}
});

test('custom editor hides results until Apply and Escape restores the applied range',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:800},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});
  await showLocalUsage(page);let request=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(request.range),request.id);
  const original=await page.locator('.cq-local-interval-range').getAttribute('title');
  const custom=page.locator('[data-period=custom]'), form=page.locator('.cq-interval-controls');
  const result=page.locator('.cq-local-result'), refresh=page.locator('.cq-local-refresh');
  await custom.click();
  assert.equal(await form.isVisible(),true);assert.equal((await localUsageRequest(page)).id,request.id);
  assert.equal(await custom.getAttribute('aria-pressed'),'true');
  assert.equal(await custom.getAttribute('aria-expanded'),'true');
  assert.equal(await result.isVisible(),false);
  assert.equal(await refresh.isDisabled(),true);
  for(const minutes of [30,60,180,300,1440,10080,43200]){await form.locator(`[data-interval-minutes="${minutes}"]`).click();assert.equal((await localUsageRequest(page)).id,request.id);const range=await page.evaluate(()=>document.getElementById('cq-local-usage').cqGetInterval(false));assert.equal(Date.parse(range.intervalEnd)-Date.parse(range.intervalStart),minutes*60000);}
  await form.locator('[data-interval-preset=yesterday]').click();
  assert.deepEqual(await page.evaluate(()=>document.getElementById('cq-local-usage').cqGetInterval(false)),{
   intervalStart:'2026-11-02T16:00:00.000Z',intervalEnd:'2026-11-03T15:59:59.000Z',
  });
  await updateLocalUsage(page,localUsagePayload(request.range),request.id);
  assert.equal(await result.isVisible(),false,'a reply cannot show usage while editing');
  assert.equal(await refresh.isDisabled(),true);
  await page.keyboard.press('Escape');
  assert.equal(await form.isVisible(),false);
  assert.equal(await result.isVisible(),true);
  assert.equal(await refresh.isDisabled(),false);
  assert.equal(await page.locator('.cq-local-interval-range').getAttribute('title'),original);
  assert.equal((await localUsageRequest(page)).id,request.id);
  await custom.click();
  await fillInterval(form,'2026-10-01 08:13:21','2026-10-05 17:18:19');await form.locator('[data-date-field=intervalStart]').click();assert.equal(await page.locator('.cq-local-calendar').isVisible(),true);await page.keyboard.press('Escape');assert.equal(await page.locator('.cq-local-calendar').isVisible(),false);assert.equal(await form.locator('[name=intervalStartTime]').inputValue(),'08:13:21');
  await form.locator('[type=submit]').click();request=await localUsageRequest(page);assert.equal(await form.isVisible(),false);assert.equal(request.range.start,'2026-10-01');assert.equal(request.range.end,'2026-10-05');assert.equal(request.range.intervalStart,'2026-10-01T00:13:21.000Z');
  assert.equal(await custom.getAttribute('aria-pressed'),'false');
  assert.equal(await custom.getAttribute('aria-busy'),'true');
  assert.equal(await result.isVisible(),true,'the previous range keeps its label until the new query succeeds');
  assert.equal(await page.locator('.cq-local-interval-range').getAttribute('title'),original);
  await updateLocalUsage(page,localUsagePayload(request.range),request.id);assert.match(await page.locator('.cq-local-interval-range').getAttribute('title'),/2026-10-01/);
  assert.equal(await custom.getAttribute('aria-pressed'),'true');
  assert.equal(await result.isVisible(),true);
  assert.equal(await page.locator('.cq-local-chart-scale').isVisible(),true);
 }finally{await close(page);}
});

test('invalid drafts and stale or mismatched precise replies cannot replace applied results',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const old=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(old.range),old.id);const value=await page.locator('.cq-local-total strong').textContent();
  await page.locator('[data-period=custom]').click();const form=page.locator('.cq-interval-controls');
  for(const [start,end]of[['2026-10-05 00:00:00','2026-10-01 00:00:00'],['2026-02-30 00:00:00','2026-10-01 00:00:00'],['2030-01-01 00:00:00','2030-01-02 00:00:00']]){await fillInterval(form,start,end);await form.locator('[type=submit]').click();assert.equal((await localUsageRequest(page)).id,old.id);}
  await fillInterval(form,'2026-10-01 08:00:00','2026-10-02 09:00:00');await form.locator('[type=submit]').click();const current=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(old.range),old.id);assert.equal(await page.locator('.cq-local-result').getAttribute('aria-busy'),'true');assert.equal(await page.locator('.cq-local-total strong').textContent(),value);
  const bad=localUsagePayload(current.range);bad.interval.end=old.range.intervalEnd;await updateLocalUsage(page,bad,current.id);assert.equal(await page.locator('.cq-local-total strong').textContent(),value);assert.match(await page.locator('.cq-local-read-error').innerText(),/读取失败/);
 }finally{await close(page);}
});

test('primary estimates, totals and daily bars use the exact interval rather than outer full-day summaries',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);let {range,id}=await applyCustom(page);const data=dailyChartPayload(range);
  data.models=[{model:'gpt-6.1-sol',inputTokens:990000000,cachedInputTokens:0,outputTokens:10000000,totalTokens:1000000000}];data.daily=[{date:range.end,models:data.models,eventCount:2,partial:true,issues:data.issues}];
  await updateLocalUsage(page,data,id);assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'3,300,000 token');await page.locator('.cq-local-chart-nav button').first().click();assert.equal(await page.locator('.cq-local-day[data-date="2026-10-02"]').count(),1);
  const current=await page.locator('.cq-local-total strong').textContent();const broken=dailyChartPayload(range);broken.interval.local.daily[0].models=[{...broken.interval.local.daily[0].models[0],outputTokens:1,totalTokens:1000001}];
  await updateLocalUsage(page,broken,id);assert.equal(await page.locator('.cq-local-total strong').textContent(),current);assert.match(await page.locator('.cq-local-read-error').innerText(),/读取失败/);
 }finally{await close(page);}
});

test('first read shows a skeleton, retry is explicit and later loading retains the prior applied range',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);let r=await localUsageRequest(page);assert.equal(await page.locator('.cq-local-skeleton').isVisible(),true);
  await updateLocalUsage(page,{errorCode:'TIMEOUT'},r.id);assert.equal(await page.locator('.cq-local-skeleton').count(),0);assert.match(await page.locator('.cq-local-placeholder').innerText(),/暂不可用/);
  await page.locator('.cq-local-placeholder').getByRole('button',{name:'重试',exact:true}).click();r=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(r.range),r.id);
  const label=await page.locator('.cq-local-interval-range').getAttribute('title');await page.locator('[data-period=week]').click();const next=await localUsageRequest(page);assert.notEqual(next.id,r.id);assert.equal(await page.locator('.cq-local-interval-range').getAttribute('title'),label);assert.equal(await page.locator('.cq-local-skeleton').count(),0);
 }finally{await close(page);}
});

test('a period switch commits the label, members and exact interval together, even after a timeout', async () => {
  const page = await pageFor({...officialPayload(),planName:'pro'},{width:1100,height:704},{timezoneId:'Asia/Shanghai'});
  try {
    await page.evaluate(()=>{__codexQuotaSessionScope='group';__codexQuotaReferencePlan='pro200'});
    await page.evaluate(source);
    await page.clock.install({time:new Date('2026-12-26T17:18:42+08:00')});
    await page.evaluate(() => {
      const info = console.info;
      window.ticks = [];
      console.info = (...args) => {
        if (args[0] === '__codexQuotaLocalUsageRequest__' && args[1].startsWith('members-'))
          ticks.push({range:JSON.parse(args[2]),id:args[1]});
        info(...args);
      };
    });
    await showLocalUsage(page);
    const today = await localUsageRequest(page);
    const sample = n => ({model:'gpt-6-astra',inputTokens:n,cachedInputTokens:0,outputTokens:0,totalTokens:n});
    const data = localUsagePayload(today.range,{models:[sample(1000)],eventCount:1});
    data.interval.group = {enabled:true, combined:{models:[sample(10000)],eventCount:10},
      members:Array.from({length:10},(_,i)=>({nickname:'设备'+i,memberId:'m'+i,isLocal:i===0,presence:'online',models:data.models,eventCount:1}))};
    await updateLocalUsage(page,data,today.id);
    const stamp = page.locator('.cq-local-result-stamp');
    const prior = await stamp.getAttribute('data-updated-at');
    const selected = page.locator('[data-period][aria-pressed=true]');
    for (const expand of [false,true]) {
      if (expand) {
        await page.locator('.cq-group-usage > summary').click();
        await page.locator('.cq-group-more').click();
        await page.locator('.cq-local-body').evaluate(n=>n.scrollTop=n.scrollHeight);
      }
      await page.locator('[data-period=week]').press('Enter');
      const pending = await localUsageRequest(page);
      assert.equal(pending.range.period,'cycle');
      assert.equal(await selected.getAttribute('data-period'),'today');
      assert.match(await page.locator('.cq-range-dates').innerText(),/^今日/);
      assert.equal(await stamp.getAttribute('data-updated-at'),prior);
      await updateLocalUsage(page,{errorCode:'TIMEOUT'},pending.id);
      assert.equal(await selected.getAttribute('data-period'),'today');
      assert.equal(await stamp.getAttribute('data-updated-at'),prior);
      assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'1,000 token');
      assert.deepEqual(await page.evaluate(()=>__codexQuotaLocalUsageRange),today.range);
      const error = page.locator('.cq-local-read-error');
      assert.match(await error.innerText(),/本周期.*超时/);
      assert.equal(await error.evaluate(fullyVisible),true);
      assert.equal(await page.locator('.cq-group-usage').evaluate(n=>n.open),expand);
    }
    await page.clock.fastForward(60001);
    const tick = await page.evaluate(()=>ticks.at(-1));
    assert.deepEqual(tick.range,{...today.range,cacheOnly:true,membersOpen:true});
    await page.locator('.cq-local-read-error button').press('Enter');
    const retry = await localUsageRequest(page);
    assert.equal(retry.range.period,'cycle');
    await updateLocalUsage(page,{refreshInterval:true},tick.id);
    assert.equal((await localUsageRequest(page)).id,retry.id);
    const startAt = '2026-12-23T01:00:00.000Z';
    const actual = {...retry.range,start:'2026-12-23',intervalStart:startAt};
    const cycle = {startAt,kind:'weekly'};
    await updateLocalUsage(page,localUsagePayload(actual,{cycle,models:[sample(2000)]}),retry.id);
    assert.equal(await selected.getAttribute('data-period'),'week');
    assert.match(await page.locator('.cq-range-dates').innerText(),/12\.23–12\.26/);
    assert.equal(await page.locator('.cq-local-read-error').isVisible(),false);
    assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'2,000 token');
    // The Helper republishes the same request after local evidence or the peer snapshot changes.
    await updateLocalUsage(page,localUsagePayload(actual,{cycle,models:[sample(3000)]}),retry.id);
    assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'3,000 token');
    await updateLocalUsage(page,data,today.id);
    assert.deepEqual(await page.evaluate(()=>__codexQuotaLocalUsageRange),actual);
    await page.clock.fastForward(60001);
    assert.deepEqual(await page.evaluate(()=>ticks.at(-1).range),{...actual,cacheOnly:true,membersOpen:false});
  } finally {await close(page);}
});

test('an expired first delivery cannot switch the reading after a real timer and a cancelled edit', async () => {
  const page = await pageFor(officialPayload(),{width:390,height:720},{timezoneId:'Asia/Shanghai'});
  try {
    await page.clock.install({time:new Date('2026-12-26T17:18:42+08:00')});
    await showLocalUsage(page);
    const today = await localUsageRequest(page);
    await updateLocalUsage(page,localUsagePayload(today.range),today.id);
    const week = page.locator('[data-period=week]');
    await week.click();
    const pending = await localUsageRequest(page);
    await page.locator('[data-period=custom]').click();
    await page.locator('.cq-interval-cancel').click();
    assert.equal(await week.getAttribute('aria-busy'),'true');
    await page.clock.fastForward(60001);
    assert.match(await page.locator('.cq-local-read-error').innerText(),/本周期.*超时/);
    assert.equal(await week.getAttribute('aria-busy'),null);
    await updateLocalUsage(page,localUsagePayload(pending.range),pending.id);
    assert.equal(await page.locator('[data-period=today]').getAttribute('aria-pressed'),'true');
    assert.deepEqual((await localUsageRequest(page)).range,today.range);
    assert.equal(await page.locator('.cq-local-read-error button').isVisible(),true);
  } finally {await close(page);}
});

test('a weekly reset while changing from custom to cycle discards the old cycle and its late correction', async () => {
  const original = officialPayload();
  const page = await pageFor(original,{width:390,height:720},{timezoneId:'Asia/Shanghai'});
  try {
    await showLocalUsage(page);
    const custom = await applyCustom(page);
    await updateLocalUsage(page,localUsagePayload(custom.range),custom.id);
    await page.locator('[data-period=week]').click();
    const stale = await localUsageRequest(page);
    const resetAt = stale.range.cycleResetAt+604800;
    await update(page,{...original,windows:[original.windows[0],{label:'Weekly',usedPercent:0,resetAt}]});
    await updateLocalUsage(page,localUsagePayload(stale.range),stale.id);
    const fresh = await localUsageRequest(page);
    assert.notEqual(fresh.id,stale.id);
    assert.equal(fresh.range.cycleResetAt,resetAt);
    assert.equal(await page.locator('[data-period=custom]').getAttribute('aria-pressed'),'true');
    await updateLocalUsage(page,localUsagePayload(fresh.range),fresh.id);
    await updateLocalUsage(page,localUsagePayload(stale.range),stale.id);
    assert.equal(await page.locator('[data-period=week]').getAttribute('aria-pressed'),'true');
    assert.deepEqual((await localUsageRequest(page)).range,fresh.range);
  } finally {await close(page);}
});

test('a plan change cannot reveal stale readings on Cancel or while waiting for a different period',async()=>{
  const plus=officialPayload(), pro={...plus,planName:'pro'};
  const page=await pageFor(plus);
  try{
    await showLocalUsage(page);
    const first=await localUsageRequest(page);
    await updateLocalUsage(page,localUsagePayload(first.range),first.id);
    await page.locator('[data-period=custom]').click();
    await update(page,pro);
    await page.locator('.cq-interval-cancel').click();
    const current=await localUsageRequest(page);
    assert.notEqual(current.id,first.id);
    assert.equal(await page.locator('.cq-local-total').count(),0);
    await updateLocalUsage(page,localUsagePayload(current.range),current.id);
    await page.locator('[data-period=week]').click();
    const pending=await localUsageRequest(page);
    await update(page,plus);
    assert.equal((await localUsageRequest(page)).id,pending.id,'the pending request completes before re-reading');
    assert.equal(await page.locator('.cq-local-total').count(),0);
    assert.equal(await page.locator('.cq-local-skeleton').isVisible(),true);
    await updateLocalUsage(page,localUsagePayload(pending.range),pending.id);
    const next=await localUsageRequest(page);
    assert.notEqual(next.id,pending.id);
    assert.equal(next.range.period,'cycle');
    await updateLocalUsage(page,{errorCode:'TIMEOUT'},next.id);
    assert.equal(await page.locator('.cq-local-placeholder').isVisible(),true);
    assert.equal(await page.locator('.cq-local-total').count(),0);
  }finally{await close(page);}
});

test('a failed custom query can be retried exactly without replacing the prior interval or an open draft', async () => {
  const page = await pageFor(officialPayload(),{width:390,height:720},{timezoneId:'Asia/Shanghai'});
  try {
    await showLocalUsage(page);
    const first = await localUsageRequest(page);
    await updateLocalUsage(page,localUsagePayload(first.range,{partial:true}),first.id);
    const custom = await applyCustom(page,'2026-10-02 08:20:00','2026-10-03 09:20:00');
    await updateLocalUsage(page,{errorCode:'INVALID_RANGE'},custom.id);
    assert.equal(await page.locator('[data-period=today]').getAttribute('aria-pressed'),'true');
    assert.match(await page.locator('.cq-local-status').innerText(),/统计不完整/);
    assert.match(await page.locator('.cq-local-read-error').innerText(),/自选.*无效/);
    await page.locator('.cq-local-read-error button').click();
    const retry = await localUsageRequest(page);
    assert.deepEqual(retry.range,custom.range);
    assert.notEqual(retry.id,custom.id);
    await page.locator('[data-period=custom]').click();
    const form = page.locator('.cq-interval-controls');
    await form.locator('[name=intervalStart]').fill('2026-10-04');
    await updateLocalUsage(page,{errorCode:'TIMEOUT'},custom.id);
    await updateLocalUsage(page,localUsagePayload(retry.range),retry.id);
    assert.equal(await form.locator('[name=intervalStart]').inputValue(),'2026-10-04');
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('[data-period=custom]').getAttribute('aria-pressed'),'true');
    assert.match(await page.locator('.cq-local-interval-range').getAttribute('title'),/2026-10-02/);
    assert.equal(await page.locator('.cq-local-read-error').isVisible(),false);
    await page.locator('[data-period=week]').click();
    const week = await localUsageRequest(page);
    await updateLocalUsage(page,{errorCode:'TIMEOUT'},week.id);
    await page.locator('.cq-local-refresh').click();
    assert.deepEqual((await localUsageRequest(page)).range,custom.range);
  } finally {await close(page);}
});

test('refreshing a ten minute reading leaves the range, primary value and timestamp in place', async () => {
  const page = await pageFor(officialPayload(),{width:252,height:800},{timezoneId:'Asia/Shanghai'});
  try {
    await page.clock.install({time:new Date('2026-12-26T17:18:42+08:00')});
    await showLocalUsage(page);
    await page.locator('[data-period=hour]').click();
    const {range,id} = await localUsageRequest(page);
    const data = localUsagePayload(range);
    data.interval.account = {status:'ok',usedPercent:11.82,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
    await updateLocalUsage(page,data,id);
    const layout = () => page.locator('.cq-range-dates,.cq-local-primary-estimate,.cq-local-result-stamp').evaluateAll(nodes=>
      nodes.map(n=>[n.innerText,n.getBoundingClientRect().toJSON()]));
    const before = await layout();
    await page.locator('.cq-local-refresh').click();
    await settle(page);
    assert.equal(await page.locator('.cq-local-refresh').getAttribute('aria-busy'),'true');
    assert.deepEqual(await layout(),before);
  } finally {await close(page);}
});

test('daily selection and keyboard navigation do not replace whole-range totals or issue another request',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await applyCustom(page);await updateLocalUsage(page,dailyChartPayload(range),id);const before=await page.locator('.cq-local-total strong').getAttribute('title');
  await page.locator('.cq-local-chart-nav button').first().click();await page.locator('.cq-local-day[data-date="2026-10-01"]').click();assert.match(await page.locator('.cq-local-day-detail').innerText(),/1\.1M/);assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),before);
  const labels=await page.locator('.cq-local-day-values > div > span').evaluateAll(nodes=>nodes.map(node=>({text:node.textContent,width:node.getBoundingClientRect().width})));
  assert.deepEqual(labels.map(label=>label.text),['当日 token','API 等值']);
  assert.ok(labels.every(label=>label.width>0),'daily metric labels remain in the accessibility tree');
  await page.keyboard.press('ArrowRight');assert.equal(await page.locator('.cq-local-day[data-date="2026-10-02"]').getAttribute('aria-pressed'),'true');assert.equal((await localUsageRequest(page)).id,id);
  await page.locator('.cq-local-day[data-date="2026-10-04"]').click();assert.match(await page.locator('.cq-local-day-detail').innerText(),/暂不可用/);
 }finally{await close(page);}
});

test('a second delivery keeps the inspected day, page and focused disclosure in a long chart',async()=>{
  const page=await pageFor();
  try {
    await showLocalUsage(page);
    const {range,id}=await applyCustom(page);
    const data=dailyChartPayload(range);
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-local-chart-nav button').first().click();
    await page.locator('.cq-local-day[data-date="2026-10-02"]').press('Enter');
    const heading=page.locator('.cq-local-day-models > summary');
    await heading.press('Enter');
    await updateLocalUsage(page,data,id);
    assert.equal(await page.locator('.cq-local-day[aria-pressed=true]').getAttribute('data-date'),'2026-10-02');
    assert.equal(await heading.evaluate(n=>n===document.activeElement && n.parentElement.open),true);
    await page.locator('[data-period=today]').click();
    const next=await localUsageRequest(page);
    await updateLocalUsage(page,localUsagePayload(next.range),next.id);
    assert.equal(await page.locator('.cq-local-daily').count(),0);
  } finally {await close(page);}
});

test('narrow English date presets and large API amounts stay readable as whole units',async()=>{
  const page=await pageFor(officialPayload(),{width:252,height:780},{locale:'en-US',timezoneId:'Asia/Shanghai'});
  try {
    await page.clock.install({time:new Date('2026-12-26T17:18:42+08:00')});
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const data=localUsagePayload(range,{models:[{model:'gpt-6-astra',inputTokens:1000000000,cachedInputTokens:0,outputTokens:900000000,totalTokens:1900000000,cacheWriteInputTokens:0,cacheWriteKnown:true}]});
    data.interval.account={status:'partial',usedPercent:99.99,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
    await updateLocalUsage(page,data,id);
    const lines = node => {
      const range=document.createRange();
      range.selectNodeContents(node);
      return new Set([...range.getClientRects()].filter(r=>r.width>1).map(r=>Math.round(r.bottom))).size;
    };
    const price=page.locator('.cq-local-cost > span').first();
    assert.match(await price.textContent(),/^≈ \$[\d,]+\.\d\d$/);
    assert.equal(await price.evaluate(lines),1,'a currency amount must not strand its approximation sign');
    assert.equal(await price.evaluate(fullyVisible),true);
    await page.locator('[data-period=custom]').click();
    const yesterday=page.locator('[data-interval-preset=yesterday]');
    assert.equal(await yesterday.innerText(),'Yesterday');
    assert.equal(await yesterday.evaluate(lines),1);
    await yesterday.press('Enter');
    assert.equal(await yesterday.getAttribute('aria-pressed'),'true');
    assert.equal(await yesterday.evaluate(n=>n.scrollWidth<=n.clientWidth+1),true);
  } finally {await close(page);}
});

test('daily models and report downloads use the applied interval data without another query',async()=>{
 const page=await pageFor();try{
  const {range,id}=await customDailyRange(page);
  const payload=dailyChartPayload(range);
  payload.interval.local.models[0].sessionBody='private fixture';
  await updateLocalUsage(page,payload,id);
  await page.locator('.cq-local-chart-nav button').first().click();
  await page.locator('.cq-local-day[data-date="2026-10-01"]').click();
  const dailyModels=page.locator('.cq-local-day-models');
  await dailyModels.locator('summary').click();
  assert.match(await dailyModels.innerText(),/GPT-6\.1-sol/);
  assert.match(await dailyModels.locator('.cq-local-model').getAttribute('title'),/缓存.*API 等值/);
  await page.locator('.cq-local-highlights').click();
  const reports=page.locator('.cq-local-reports');
  await page.evaluate(()=>Object.defineProperty(navigator,'clipboard',{configurable:true,value:{
    writeText(text){globalThis.copiedUsage=text;return Promise.resolve();}
  }}));
  await reports.getByRole('button',{name:'复制摘要'}).click();
  assert.match(await page.evaluate(()=>copiedUsage),/Token: 3,300,000/);
  const downloads={};
  for(const format of ['JSON','CSV']){
    const pending=page.waitForEvent('download');
    await reports.getByRole('button',{name:format,exact:true}).click();
    const file=await pending;
    downloads[format]=readFileSync(await file.path(),'utf8');
    assert.doesNotMatch(downloads[format],/private fixture|sessionBody/);
  }
  const report=JSON.parse(downloads.JSON);
  assert.equal(report.intervalStart,range.intervalStart);
  assert.equal(report.models[0].totalTokens,3300000);
  assert.deepEqual(report.daily.map(day=>day.date),['2026-10-01','2026-10-02','2026-10-04']);
  assert.match(downloads.CSV,/"2026-10-01","gpt-6\.1-sol"/);
  assert.equal((await localUsageRequest(page)).id,id);
 }finally{await close(page);}
});

test('cache hit summary uses input while the composition keeps total token shares',async()=>{
 for(const locale of ['zh-CN','en-US']){
  const page=await pageFor(officialPayload(),{width:252,height:680},{locale});
  try{
   await showLocalUsage(page);
   const {range,id}=await localUsageRequest(page);
   const models=['gpt-6.3-astra','gpt-6.1-sol'].map(model=>({model,inputTokens:500000,cachedInputTokens:450000,outputTokens:250000,totalTokens:750000}));
   await updateLocalUsage(page,localUsagePayload(range,{models}),id);
   const summary=page.locator('.cq-local-details-action');
   assert.match(await summary.innerText(),locale==='zh-CN'?/缓存命中 90%/:/Cache hit 90%/);
   assert.match(await summary.getAttribute('title'),/90%/);
   assert.ok(await page.locator('.cq-local-highlights').evaluate(n=>n.scrollWidth<=n.clientWidth));
   await summary.click();
   assert.equal(await page.locator('[data-composition-kind=cache] dd').innerText(),'60%');
   const many=Array.from({length:12},(_,i)=>({...models[0],model:'gpt-6.'+i+'-sol',cachedInputTokens:462950}));
   await updateLocalUsage(page,localUsagePayload(range,{models:many}),id);
   assert.match(await summary.innerText(),/92\.59%.*12/);
   assert.ok(await page.locator('.cq-local-highlights').evaluate(n=>[...n.children].every(child=>child.getBoundingClientRect().height<20)));
   await updateLocalUsage(page,localUsagePayload(range,{models:[{...models[0],inputTokens:0,cachedInputTokens:0,totalTokens:250000}]}),id);
   assert.match(await summary.innerText(),/—/);
  }finally{await close(page);}
 }
});

test('daily scale stays fixed across pages and small positive days keep distinct heights',async()=>{
 const page=await pageFor();
 try{
  const {range,id}=await customDailyRange(page);
  const model=n=>({model:'gpt-6.1-sol',inputTokens:n,cachedInputTokens:0,outputTokens:0,totalTokens:n});
  const daily=[1000000,40000,1000,0,0,0,0,100000].flatMap((n,i)=>n?[{
    date:'2026-10-0'+(i+1),models:[model(n)],eventCount:1,partial:false,issues:[]}]:[]);
  await updateLocalUsage(page,localUsagePayload(range,{models:[model(1141000)],eventCount:4,daily}),id);
  const peak=page.locator('.cq-local-chart-scale'), bars=page.locator('.cq-local-day-bar');
  assert.equal(await peak.innerText(),'峰值 1M');
  const smallPage=(await bars.first().boundingBox()).height;
  await page.getByRole('button',{name:'查看更早日期'}).click();
  assert.equal(await peak.innerText(),'峰值 1M');
  const [high,medium,tiny]=await bars.evaluateAll(nodes=>nodes.map(el=>el.getBoundingClientRect().height));
  assert.ok(Math.abs(smallPage/high-.1)<.001 && Math.abs(medium/high-.04)<.001);
  assert.ok(tiny>=1 && tiny<medium);
 }finally{await close(page);}
});

test('composition and model folds preserve precise quantities and semantic shares without duplicate primary values',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(range),id);
  await page.locator('.cq-local-usage-details > summary').click();
  assert.equal(await page.locator('.cq-local-usage-group .cq-local-composition-values > div').count(),3);assert.equal(await page.locator('.cq-local-day').count(),0);
  const legend=page.locator('.cq-local-usage-group .cq-local-composition-values dd');
  assert.deepEqual(await legend.allTextContents(),['7%','90%','3%']);
  assert.deepEqual(await legend.evaluateAll(nodes=>nodes.map(node=>node.title.match(/[0-9,]+ token/)[0])),
    ['2,000,200 token','25,001,000 token','920,300 token']);
  assert.equal(await legend.evaluateAll(nodes=>new Set(nodes.map(node=>node.getBoundingClientRect().top)).size),1);
  assert.deepEqual(await page.locator('.cq-local-composition-track i').evaluateAll(nodes=>nodes.map(node=>getComputedStyle(node).backgroundColor)),
    await cssColors(page,[
      'color-mix(in oklab, #64748b 88%, #202522)',
      'color-mix(in oklab, #16a34a 88%, #f5f3eb)',
      'color-mix(in oklab, #2563eb 88%, #f5f3eb)',
    ]));
  assert.deepEqual(await page.locator('.cq-local-usage-group .cq-comp-vol').allTextContents(),['2M','25M','920.3K']);
  assert.equal(await page.locator('.cq-local-composition-track:visible').count(),1);
  assert.match(await page.locator('.cq-local-composition-track').getAttribute('aria-description'),/缓存命中 .*25,001,000/);
  assert.equal(await page.locator('.cq-local-model').count(),3);assert.equal(await page.locator('.cq-local-model-share').count(),0);assert.equal(await page.locator('.cq-local-model-track[role=meter]').count(),3);
  await page.locator('.cq-local-usage-details > summary').click();await updateLocalUsage(page,localUsagePayload(range),id);
  assert.equal(await page.locator('.cq-local-usage-details').evaluate(el=>el.open),false);assert.equal(await page.locator('.cq-local-models').isVisible(),false);
  assert.equal((await localUsageRequest(page)).id,id);
 }finally{await close(page);}
});

test('custom calendar respects theme, Escape, leap dates and viewport bounds without submitting',async()=>{
 for(const dark of [false,true]){const page=await pageFor(officialPayload(),{width:320,height:600},{deviceScaleFactor:1.25});try{
  if(dark)await page.addStyleTag({content:':root{color-scheme:dark;--color-surface-elevated-secondary:#262724;--color-text:#f1f1eb;--color-text-secondary:#b0b2a8;--color-border:#494b43}'});
  await showLocalUsage(page);const r=await localUsageRequest(page);await page.locator('[data-period=custom]').click();const form=page.locator('.cq-interval-controls');await fillInterval(form,'2024-02-29 08:13:21','2024-03-01 09:14:22');
  const dateTarget=await form.locator('[data-date-field=intervalStart]').boundingBox();assert.ok(dateTarget.width>=28&&dateTarget.height>=28);
  await form.locator('[name=intervalStart]').focus();await page.keyboard.press('ArrowDown');assert.equal(await page.locator('.cq-local-calendar').isVisible(),true);await page.keyboard.press('ArrowRight');await page.keyboard.press('Enter');assert.equal(await form.locator('[name=intervalStartTime]').inputValue(),'08:13:21');assert.equal((await localUsageRequest(page)).id,r.id);
  await form.locator('[data-date-field=intervalEnd]').click();const bounds=await page.locator('.cq-local-calendar').boundingBox();const p=await page.locator('#codex-quota-popover').boundingBox();assert.ok(bounds.y>=p.y-1&&bounds.y+bounds.height<=p.y+p.height+1);
  const layout=await page.locator('.cq-local-calendar').evaluate(calendar=>{const c=calendar.getBoundingClientRect(),popup=calendar.closest('#codex-quota-popover'),p=popup.getBoundingClientRect(),s=getComputedStyle(popup);return {leftInset:c.left-p.left-parseFloat(s.borderLeftWidth),rightInset:p.right-c.right-parseFloat(s.borderRightWidth),columns:[...calendar.querySelectorAll('.cq-calendar-grid > [role=row]')].map(row=>row.children.length),cells:[...calendar.querySelectorAll('[role=gridcell]')].map(cell=>{const r=cell.getBoundingClientRect();return {left:r.left,right:r.right,top:r.top,bottom:r.bottom,width:r.width,height:r.height};}),overflow:calendar.scrollWidth-calendar.clientWidth};});
  assert.ok(Math.abs(layout.leftInset-12)<=1&&Math.abs(layout.rightInset-12)<=1,JSON.stringify({dark,...layout}));assert.equal(layout.columns.length,7);assert.ok(layout.columns.every(columns=>columns===7));assert.equal(layout.cells.length,42);assert.ok(layout.overflow<=1);
  for(const cell of layout.cells)assert.ok(cell.width>0&&cell.height>0&&cell.left>=bounds.x-1&&cell.right<=bounds.x+bounds.width+1&&cell.top>=bounds.y-1&&cell.bottom<=bounds.y+bounds.height+1,JSON.stringify({dark,cell,bounds}));
  console.log(JSON.stringify({calendarGeometry:{dark,leftInset:layout.leftInset,rightInset:layout.rightInset,rows:layout.columns.length,cells:layout.cells.length,overflow:layout.overflow}}));

  await page.keyboard.press('Escape');assert.equal(await page.locator('.cq-local-calendar').isVisible(),false);assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),true);
 }finally{await close(page);}}
});

test('empty, partial and tiny local usage remain distinct and session reset rejects old replies',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(range),id);
  const empty=localUsagePayload(range,{models:[],eventCount:0});
  await updateLocalUsage(page,empty,id);
  assert.equal(await page.locator('.cq-local-primary-estimate').innerText(),'暂无记录');
  assert.equal(await page.locator('.cq-local-summary-details').count(),0);
  assert.doesNotMatch(await page.locator('.cq-local-result').innerText(),/未计价|总 token/);
  await updateLocalUsage(page,localUsagePayload(range,{partial:true}),id);assert.match(await page.locator('.cq-local-status').innerText(),/统计不完整/);
  await updateLocalUsage(page,{errorCode:'LOCAL_USAGE_UNAVAILABLE'},id);assert.match(await page.locator('.cq-local-read-error').innerText(),/读取失败，显示上次结果/);assert.match(await page.locator('.cq-local-primary-estimate').innerText(),/2/);
  await updateLocalUsage(page,localUsagePayload(range,{models:[{model:'gpt-6-astra',inputTokens:1,cachedInputTokens:0,outputTokens:0,totalTokens:1}]}),id);assert.match(await page.locator('.cq-local-primary-estimate').innerText(),/<0\.01/);
  await page.evaluate(()=>__codexQuotaResetSession());assert.equal(await page.locator('#cq-local-usage').count(),0);await updateLocalUsage(page,localUsagePayload(range),id);assert.equal(await page.locator('#cq-local-usage').count(),0);
 }finally{await close(page);}
});

test('model breakdown keeps exact accessible shares, aligned numbers and host-compatible themes',async()=>{
 for(const dark of [false,true]){const page=await pageFor(officialPayload(),{width:390,height:800},{deviceScaleFactor:1.25});try{
  if(dark)await page.addStyleTag({content:':root{color-scheme:dark;--color-surface-elevated-secondary:#262724;--color-text:#f1f1eb;--color-text-secondary:#b0b2a8;--color-border:#494b43}'});
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);const models=[{model:'codex-auto-review',inputTokens:40000,cachedInputTokens:20000,outputTokens:10000,totalTokens:50000},{model:'gpt-6-astra',inputTokens:140000,cachedInputTokens:100000,outputTokens:10000,totalTokens:150000},{model:'gpt-6.1-sol',inputTokens:700000,cachedInputTokens:600000,outputTokens:100000,totalTokens:800000}];
  await updateLocalUsage(page,localUsagePayload(range,{models}),id);await page.locator('.cq-local-highlights').click();
  assert.deepEqual(await page.locator('.cq-local-model-value').evaluateAll(nodes=>nodes.map(n=>n.getAttribute('aria-label'))),['800,000 token','150,000 token','50,000 token']);assert.deepEqual(await page.locator('.cq-local-model-track').evaluateAll(nodes=>nodes.map(n=>Number(n.getAttribute('aria-valuenow')))),[80,15,5]);
  const rows=await page.locator('.cq-local-model').evaluateAll(nodes=>nodes.map(el=>{const rect=n=>{const r=n.getBoundingClientRect();return {left:r.left,right:r.right,width:r.width}};return {name:rect(el.querySelector('.cq-local-model-name')),value:rect(el.querySelector('strong')),track:rect(el.querySelector('.cq-local-model-track')),fill:rect(el.querySelector('i'))}}));
  for(const row of rows)for(const [part,edge]of [['name','left'],['value','right'],['track','left'],['track','right']])assert.ok(Math.abs(row[part][edge]-rows[0][part][edge])<.5);
  rows.forEach((row,i)=>assert.ok(Math.abs(row.fill.width/row.track.width*100-[80,15,5][i])<.5));assert.equal(await page.locator('#cq-local-usage').evaluate(el=>el.scrollWidth-el.clientWidth),0);
  assert.equal(await page.locator('.cq-local-model-track i').evaluateAll(nodes=>new Set(nodes.map(n=>getComputedStyle(n).backgroundColor)).size),1);
  const palette=await page.locator('#cq-local-usage').evaluate(el=>{const local=getComputedStyle(el),popup=getComputedStyle(el.closest('#codex-quota-popover'));return {ink:local.color,localSurface:local.getPropertyValue('--cq-solid').trim().toLowerCase(),popupSurface:popup.getPropertyValue('--cq-solid').trim().toLowerCase(),popupInk:popup.getPropertyValue('--cq-ink').trim().toLowerCase()};});
  assert.deepEqual(palette,dark?{ink:'rgb(241, 241, 235)',localSurface:'#262724',popupSurface:'#262724',popupInk:'#f1f1eb'}:{ink:'rgb(32, 37, 34)',localSurface:'#f5f3eb',popupSurface:'#f5f3eb',popupInk:'#202522'});

  await updateLocalUsage(page,localUsagePayload(range,{models:[{...models[0],inputTokens:0,cachedInputTokens:0,outputTokens:0,totalTokens:0}]}),id);assert.equal(await page.locator('.cq-local-model-track').getAttribute('role'),'img');assert.equal(await page.locator('.cq-local-model-track').getAttribute('aria-valuenow'),null);assert.equal(await page.locator('.cq-local-model-track i').getAttribute('hidden'),'');
 }finally{await close(page);}}
});

test('statistics inner motion retargets selection immediately and preserves exact values and requests',async()=>{
  const page=await pageFor(officialPayload(),{width:1024,height:1000});
  try {
    const {range,id}=await customDailyRange(page);await updateLocalUsage(page,dailyChartPayload(range),id);

    while(!await page.locator('.cq-local-day[data-date="2026-10-01"]').count())await page.getByRole('button',{name:'查看更早日期'}).click();
    await page.emulateMedia({reducedMotion:'no-preference'});
    const sample=await page.evaluate(()=>{
      const plot=document.querySelector('.cq-local-chart-plot'),detail=document.querySelector('.cq-local-day-detail');
      plot.querySelector('[data-date="2026-10-01"]').click();
      const animation=detail.getAnimations()[0];
      animation.pause();animation.currentTime=60;
      const before=Number(getComputedStyle(detail).opacity);
      plot.querySelector('[data-date="2026-10-02"]').click();
      const replacement=detail.getAnimations()[0];
      replacement.pause();replacement.currentTime=0;
      const selected=plot.querySelector('[aria-pressed=true]');
      const bar=selected.querySelector('.cq-local-day-bar');
      return {before,after:Number(getComputedStyle(detail).opacity),pressed:selected.dataset.date,
        value:detail.querySelector('strong').title, cost:detail.querySelectorAll('strong')[1].textContent,
        duration:replacement.effect.getTiming().duration, outline:getComputedStyle(bar).outlineWidth,
        barTransition:getComputedStyle(bar).transitionDuration, legacy:plot.querySelector('.cq-local-day-selection')!==null};
    });
    assert.ok(Math.abs(sample.before-sample.after)<.1,'day text retargets from its visible opacity');
    assert.equal(sample.pressed,'2026-10-02');assert.equal(sample.value,'2,200,000 token');assert.equal(sample.cost,'$4.10');
    assert.equal(sample.duration,140);assert.equal(sample.outline,'0px');assert.equal(sample.barTransition,'0.16s');
    assert.equal(sample.legacy,false);
    assert.equal((await localUsageRequest(page)).id,id);
    await page.emulateMedia({reducedMotion:'reduce'});await settle(page);
    const animations=await page.locator('#cq-local-usage').evaluate(el=>el.getAnimations({subtree:true}).map(animation=>({
      type:animation.constructor.name, property:animation.transitionProperty, target:animation.effect.target.className,
      state:animation.playState, time:animation.currentTime, frames:animation.effect.getKeyframes()
    })));
    assert.deepEqual(animations,[]);
    await page.keyboard.press('ArrowLeft');
  } finally {await close(page);}
});

test('statistics chart range transitions use current bar heights and shrink empty slots without new requests',async()=>{
  const page=await pageFor(officialPayload(),{width:1024,height:1000});
  try {
    const {range,id}=await customDailyRange(page);await updateLocalUsage(page,dailyChartPayload(range),id);

    while(!await page.locator('.cq-local-day[data-date="2026-10-01"]').count())await page.getByRole('button',{name:'查看更早日期'}).click();
    await page.emulateMedia({reducedMotion:'no-preference'});
    const shrinking=await page.evaluate(()=>{
      const plot=document.querySelector('.cq-local-chart-plot');
      const later=document.querySelector('[aria-label="查看更晚日期"]');
      const earlier=document.querySelector('[aria-label="查看更早日期"]');
      const bar=()=>plot.querySelector('.cq-local-day-bar');
      later.click();
      const animation=bar().getAnimations()[0];
      const frames=animation.effect.getKeyframes();
      animation.pause();animation.currentTime=80;
      const before=bar().getBoundingClientRect().height;
      earlier.click();
      const reversal=bar().getAnimations()[0];
      reversal.pause();reversal.currentTime=0;
      const after=bar().getBoundingClientRect().height;
      return {before,after,frames,duration:animation.effect.getTiming().duration};
    });
    assert.ok(parseFloat(shrinking.frames[0].height)>2);
    assert.equal(shrinking.frames.at(-1).height,'2px');
    assert.equal(shrinking.duration,220);
    assert.ok(Math.abs(shrinking.before-shrinking.after)<.1,JSON.stringify(shrinking));
    assert.equal((await localUsageRequest(page)).id,id);
    await page.emulateMedia({reducedMotion:'reduce'});await settle(page);
    assert.equal(await page.locator('.cq-local-day-bar').evaluateAll(bars=>bars.every(bar=>!bar.getAnimations().length)),true);
    await page.emulateMedia({reducedMotion:'no-preference'});
    const refreshed=await page.evaluate(({range,id,payload})=>{
      __codexQuotaUpdateLocalUsage(payload,id);
      const popup=document.getElementById('codex-quota-popover');
      return {animations:popup.getAnimations({subtree:true}).length,overflow:popup.scrollWidth-popup.clientWidth};
    },{range,id,payload:dailyChartPayload(range)});
    assert.ok(refreshed.animations>0);assert.equal(refreshed.overflow,0);
    await page.keyboard.press('Escape');await page.waitForTimeout(800);await assertMotionClean(page);
  } finally {await close(page);}
});

test('local refresh keeps prior results and never emits an extra official quota request',async()=>{
  const page=await pageFor();
  try {
    await page.evaluate(()=>{const info=console.info;globalThis.__officialTests=[];console.info=(...args)=>{if(args[0]==='__codexQuotaOfficialRequest__')__officialTests.push(args[1]);info.apply(console,args);};});
    await showLocalUsage(page);let request=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(request.range),request.id);
    const value=await page.locator('.cq-local-total strong').textContent();
    await page.locator('.cq-local-refresh').click();const refresh=await localUsageRequest(page);
    assert.notEqual(refresh.id,request.id);assert.equal(await page.locator('.cq-local-total strong').textContent(),value);
    assert.equal(await page.locator('.cq-local-refresh').isDisabled(),true);
    await updateLocalUsage(page,{errorCode:'TIMEOUT'},refresh.id);
    assert.equal(await page.locator('.cq-local-refresh').isDisabled(),false);assert.equal(await page.locator('.cq-local-total strong').textContent(),value);
    assert.match(await page.locator('.cq-local-read-error').innerText(),/今日读取超时，显示上次结果/);
    assert.equal(await page.evaluate(()=>__officialTests.length),0);
  }finally{await close(page);}
});

test('week chart keeps seven local-day slots, distinguishes missing logs and excludes future days from interaction',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:800},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});await showLocalUsage(page);
  await page.locator('[data-period=week]').click();const {range,id}=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(range),id);
  assert.equal(await page.locator('.cq-local-daily').isVisible(),true);
  const slots=page.locator('.cq-local-chart-plot > .cq-local-day[data-date]');
  assert.deepEqual(await slots.evaluateAll(nodes=>nodes.map(n=>n.dataset.date)),['2026-11-02','2026-11-03','2026-11-04','2026-11-05','2026-11-06','2026-11-07','2026-11-08']);
  assert.equal(await slots.locator('button').count(),0,'slot elements themselves represent past/current buttons; no nested future actions');
  for(const date of ['2026-11-02','2026-11-03']){
   const slot=page.locator(`.cq-local-day[data-date="${date}"]`);assert.equal(await slot.evaluate(el=>el.tagName),'BUTTON');assert.match(await slot.getAttribute('aria-label'),/无记录/);
   await slot.click();assert.match(await page.locator('.cq-local-day-detail').innerText(),/无记录/);assert.doesNotMatch(await page.locator('.cq-local-day-detail strong').first().innerText(),/^0(?:\D|$)/);
  }
  const selected=await page.locator('.cq-local-day[aria-pressed=true]').getAttribute('data-date');
  const future=page.locator('.cq-local-day[data-date]');
  const states=await future.evaluateAll(nodes=>nodes.filter(n=>n.dataset.date>'2026-11-04').map(n=>({date:n.dataset.date,tag:n.tagName,role:n.getAttribute('role'),tab:n.tabIndex,pointer:getComputedStyle(n).pointerEvents})));
  assert.equal(states.length,4);for(const state of states){assert.notEqual(state.tag,'BUTTON');assert.notEqual(state.role,'button');assert.ok(state.tab<0);assert.equal(state.pointer,'none');}
  await future.evaluateAll(nodes=>nodes.filter(n=>n.dataset.date>'2026-11-04').forEach(n=>n.dispatchEvent(new MouseEvent('click',{bubbles:true}))));
  assert.equal(await page.locator('.cq-local-day[aria-pressed=true]').getAttribute('data-date'),selected);assert.equal((await localUsageRequest(page)).id,id);
  const zero={model:'gpt-6-astra',inputTokens:0,cachedInputTokens:0,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:0};
  const withZero=localUsagePayload(range,{eventCount:4});withZero.interval.local.daily=[{date:'2026-11-02',models:[zero],eventCount:1,partial:false,issues:[]},{...withZero.interval.local.daily[0],eventCount:3}];
  await updateLocalUsage(page,withZero,id);await page.locator('.cq-local-day[data-date="2026-11-02"]').click();assert.match(await page.locator('.cq-local-day-detail strong').first().innerText(),/^0/);assert.doesNotMatch(await page.locator('.cq-local-day-detail').innerText(),/无记录/);assert.equal((await localUsageRequest(page)).id,id);

 }finally{await close(page);}
});

test('statistics time zone sets day and week boundaries and handles DST in custom time',async()=>{
 const {context,pages:[page]}=await sharedPages(1,{timezoneId:'Asia/Shanghai'});try{
  await page.clock.setFixedTime(new Date('2026-03-09T02:00:00Z'));
  await showLocalUsage(page);
  const system=await localUsageRequest(page);
  assert.equal(system.range.start,'2026-03-09');
  await updateLocalUsage(page,localUsagePayload(system.range),system.id);
  await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=display]').click();
  await page.getByRole('combobox',{name:'统计时区'}).selectOption('America/New_York');
  const eastern=await localUsageRequest(page);
  assert.notEqual(eastern.id,system.id);
  assert.equal(eastern.range.timeZone,'America/New_York');
  assert.equal(eastern.range.start,'2026-03-08');
  assert.equal(eastern.range.intervalStart,'2026-03-08T05:00:00.000Z');
  assert.equal(await page.evaluate(()=>JSON.parse(localStorage.getItem('codex-usage-card.settings.v2')).timeZone),'America/New_York');
  await page.keyboard.press('Escape');
  await page.locator('[data-period=week]').click();
  const weekly=await localUsageRequest(page);
  assert.equal(weekly.range.intervalStart,'2026-03-02T05:00:00.000Z');
  await updateLocalUsage(page,localUsagePayload(weekly.range),weekly.id);
  assert.match(await page.locator('.cq-local-interval-range').getAttribute('title'),/America\/New_York/);
  await page.locator('[data-period=custom]').click();
  const form=page.locator('.cq-interval-controls');
  await fillInterval(form,'2026-03-08 02:30:00','2026-03-08 03:00:01');
  await form.getByRole('button',{name:'应用'}).click();
  assert.equal((await localUsageRequest(page)).id,weekly.id,'the spring gap is invalid');
  await fillInterval(form,'2026-03-08 01:59:59','2026-03-08 03:00:01');
  await form.getByRole('button',{name:'应用'}).click();
  const spring=await localUsageRequest(page);
  assert.equal(spring.range.intervalStart,'2026-03-08T06:59:59.000Z');
  assert.equal(spring.range.intervalEnd,'2026-03-08T07:00:01.000Z');
  await updateLocalUsage(page,localUsagePayload(spring.range),spring.id);
  await page.clock.setFixedTime(new Date('2026-11-01T07:30:00Z'));
  await page.locator('[data-period=custom]').click();
  await form.locator('[data-interval-minutes="60"]').click();
  await form.getByRole('button',{name:'应用'}).click();
  const fall=await localUsageRequest(page);
  assert.equal(fall.range.intervalStart,'2026-11-01T06:30:00.000Z','a preset retains the second occurrence of 01:30');
  await updateLocalUsage(page,localUsagePayload(fall.range),fall.id);
  await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=display]').click();
  await page.getByRole('combobox',{name:'统计时区'}).selectOption('UTC');
  const rebucketed=await localUsageRequest(page);
  assert.equal(rebucketed.range.timeZone,'UTC');
  assert.equal(rebucketed.range.intervalStart,fall.range.intervalStart);
  assert.equal(rebucketed.range.intervalEnd,fall.range.intervalEnd);
  await page.keyboard.press('Escape');
  await updateLocalUsage(page,localUsagePayload(fall.range),fall.id);
  await updateLocalUsage(page,{errorCode:'TIMEOUT'},rebucketed.id);
  assert.equal(await page.locator('.cq-local-total').count(),0,'old-zone totals are not reused');
  assert.equal(await page.locator('.cq-local-footer').isVisible(),false);
  await page.locator('.cq-local-placeholder').getByRole('button',{name:'重试',exact:true}).click();
  const retry=await localUsageRequest(page);
  assert.deepEqual(retry.range,rebucketed.range);
  await updateLocalUsage(page,localUsagePayload(retry.range),retry.id);
  assert.match(await page.locator('.cq-local-interval-range').getAttribute('title'),/UTC/);
 }finally{await context.close();}
});

test('the clock preference updates the applied range and sampling times in place without another read',async()=>{
 const {context,pages:[page]}=await sharedPages(1,{timezoneId:'Asia/Shanghai',locale:'en-US'});
 try{
  await page.clock.setFixedTime(new Date('2026-12-26T09:18:42Z'));
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const data=localUsagePayload(range);
  data.interval.account={status:'partial',usedPercent:1.8,sampledStartAt:'2026-12-26T06:21:42Z',sampledEndAt:range.intervalEnd};
  await updateLocalUsage(page,data,id);
  await page.locator('.cq-account-sampling > summary').click();
  const stamp=await page.locator('.cq-local-result-stamp').getAttribute('data-updated-at');
  for(const use12 of [true,false]){
   await page.locator('.cq-settings-button').click();
   await page.locator('[data-settings=display]').click();
   await page.locator('input[name=hour12]').setChecked(use12);
   await page.keyboard.press('Escape');
   assert.match(await page.locator('.cq-range-dates').innerText(),use12?/5:18\s*PM/:/17:18/);
   assert.match(await page.locator('.cq-account-coverage').innerText(),use12?/2:21:42\s*PM/:/14:21:42/);
   assert.equal(await page.locator('.cq-local-result-stamp').getAttribute('data-updated-at'),stamp);
   assert.equal((await localUsageRequest(page)).id,id);
  }
 }finally{await context.close();}
});

test('first-read skeleton provides content at a comparable height before the result arrives',async()=>{
 for(const period of ['today','week']){const page=await pageFor(officialPayload(),{width:390,height:1000},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});await showLocalUsage(page);
  if(period==='week')await page.locator('[data-period=week]').click();const {range,id}=await localUsageRequest(page);
  assert.equal(await page.locator('.cq-local-skeleton').isVisible(),true);const before=(await geometry(page)).popup.height;

  const row={model:'gpt-6-astra',inputTokens:1000000,cachedInputTokens:500000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:100000,totalTokens:1100000};
  const payload=localUsagePayload(range,{models:[row],eventCount:1});
  await updateLocalUsage(page,payload,id);const after=(await geometry(page)).popup.height;
  console.log(JSON.stringify({skeletonGeometry:{period,before,after,delta:after-before}}));
  assert.ok(before>180&&Math.abs(after-before)<=60,`${period}: skeleton height ${before}, data height ${after}`);
  assert.equal(await page.locator('.cq-local-skeleton').count(),0);assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'1,100,000 token');
 }finally{await close(page);}}
});

test('cycle period sends reset context and renders reset-anchored cycle days cleanly',async()=>{
 const resetAt=Math.floor(Date.parse('2026-11-10T05:00:00Z')/1000);
 const page=await pageFor({...officialPayload(),windows:[{label:'Weekly',usedPercent:18,resetAt}]},{width:390,height:800},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-05T14:00:00+08:00')});
  await showLocalUsage(page);
  const first=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(first.range),first.id);
  const cycleBtn=page.locator('[data-period=week]');
  assert.equal(await cycleBtn.innerText(),'本周期');
  await cycleBtn.click();
  const req=await localUsageRequest(page);
  assert.equal(req.range.period,'cycle');
  assert.equal(req.range.cycleResetAt,resetAt);
  const cycleStart='2026-11-03T05:00:00.000Z';
  const cycleRange={...req.range,start:'2026-11-03',intervalStart:cycleStart};
  const payload=localUsagePayload(cycleRange,{cycle:{startAt:cycleStart,resetAt,kind:'in_cycle'}});
  await updateLocalUsage(page,payload,req.id);
  assert.equal(await page.locator('.cq-range-dates').innerText(),'11.03–11.05');
  assert.match(await page.locator('.cq-local-interval-range').getAttribute('title'),/周期内重置/);
  assert.equal(await page.locator('.cq-local-day').count(),3);
  await page.locator('.cq-local-highlights').click();
  const reports=page.locator('.cq-local-reports');
  await page.evaluate(()=>Object.defineProperty(navigator,'clipboard',{configurable:true,value:{
    writeText(text){globalThis.copiedUsage=text;return Promise.resolve();}
  }}));
  await reports.getByRole('button',{name:'复制摘要'}).click();
  assert.ok((await page.evaluate(()=>copiedUsage)).includes(cycleStart));
  for(const format of ['JSON','CSV']){
    const pending=page.waitForEvent('download');
    await reports.getByRole('button',{name:format,exact:true}).click();
    const report=readFileSync(await (await pending).path(),'utf8');
    assert.ok(report.includes(cycleStart));
    assert.ok(!report.includes(req.range.intervalStart));
  }
 }finally{await close(page);}
});

test('narrow cycle summary aligns both estimates and distinguishes incomplete sampling from pending usage',async()=>{
 const resetAt=Date.parse('2027-01-03T06:00:00Z')/1000;
 const model=n=>({model:'gpt-6.3-astra',inputTokens:n,cachedInputTokens:n,outputTokens:0,totalTokens:n});
 for(const locale of ['zh-CN','en-US']){
  const page=await pageFor({planName:'pro',windows:[{label:'Weekly',usedPercent:79,resetAt}]},
   {width:252,height:604},{locale,deviceScaleFactor:1.25,timezoneId:'Asia/Shanghai'});
  try{
   await page.clock.install({time:new Date('2026-12-28T00:09:30+08:00')});
   await page.evaluate(()=>{__codexQuotaSessionScope='cycle';__codexQuotaReferencePlan='pro200-current'});
   await showLocalUsage(page);
   await page.locator('[data-period=week]').click();
   const {range,id}=await localUsageRequest(page), startAt='2026-12-27T06:00:00.000Z';
   const data=localUsagePayload({...range,start:'2026-12-27',intervalStart:startAt},{
    cycle:{startAt,resetAt,kind:'weekly'},models:[model(24690000)]});
   data.reference.apiModels={'gpt-6.3-astra':40};
   const row=data.interval, peer=[model(58490000)];
   row.billing={included:[model(24680000)],unknown:[model(10000)],credits:[],state:'included',stateAt:Math.floor(Date.parse(row.end)/1000)};
   row.account={status:'partial',hasGaps:true,usedPercent:79,sampledStartAt:row.start,sampledEndAt:row.end,mergedFromSync:true};
   row.group={enabled:true,combined:{models:[model(83180000)],eventCount:5},members:[
    {memberId:'a',nickname:'Lab',isLocal:true,models:data.models,eventCount:3,billing:row.billing},
    {memberId:'b',nickname:'Office',isLocal:false,models:peer,eventCount:2,billing:{included:peer,credits:[],unknown:[]}}]};
   await updateLocalUsage(page,data,id);
   const local=page.locator('.cq-local-primary-estimate'), total=page.locator('.cq-member-estimate-total');
   const badge=page.locator('.cq-account-sampling > summary'), dates=page.locator('.cq-range-dates');
   assert.match(await local.innerText(),/24\.68%/);
   assert.match(await total.innerText(),/83\.17%/);
   const a=await local.boundingBox(), b=await total.boundingBox(), chip=await badge.boundingBox();
   assert.ok(a.x+a.width<b.x && b.y>=a.y && b.y+b.height<=a.y+a.height+1,'both numbers share a line');
   assert.ok(Math.abs(b.x+b.width-chip.x-chip.width)<1,'member total aligns with measurement');
   assert.equal(await dates.innerText(),'12.27–12.28');
   assert.ok((await dates.boundingBox()).height<=chip.height,'calendar and dates stay together');
   assert.match(await badge.innerText(),/^(部分实测|Partial) \+79 pp$/);
   assert.equal(await local.locator('.cq-mini-tag').evaluate(fullyVisible),false);
   assert.match(await local.ariaSnapshot(),/部分|Partial/);
   assert.match(await local.getAttribute('aria-description'),/仅计已确认|Confirmed plan usage only/);
   assert.match(await total.getAttribute('aria-label'),/83\.17%.*(部分|partial)/);
   data.reference.apiModels['gpt-6.3-astra']=7.5;
   await updateLocalUsage(page,data,id);
   assert.match(await local.innerText(),/131\.63%/);
   assert.match(await total.innerText(),/443\.57%/);
   const large=await local.boundingBox(), sum=await total.boundingBox();
   assert.ok(large.x+large.width<sum.x && sum.y+sum.height<=large.y+large.height+1,'three-digit estimates with two coverage marks fit');
   await badge.click();
   assert.match(await page.locator('.cq-account-coverage').innerText(),/采样有间断|Sampling gaps/);
  }finally{await close(page);}
 }
});

test('v2 layout keeps 252px width, cancel action, in-place copy feedback, and pinned status footer',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:320},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(range),id);
  const box=(await geometry(page)).popup;
  assert.equal(Math.round(box.width),252);
  const footer=page.locator('.cq-local-footer');
  assert.equal(await footer.isVisible(),true);
  assert.match(await footer.locator('.cq-local-version').textContent(),/^v\d+\.\d+\.\d+$/);
  await page.locator('.cq-local-usage-details > summary').click();
  await settle(page);
  assert.equal(await footer.isVisible(),true,'pinned footer remains visible when details expand in a short viewport');
  assert.equal(await footer.evaluate(el=>el.hasAttribute('data-cq-scrolled')),true);
  const copyBtn=page.locator('.cq-local-reports').getByRole('button',{name:'复制摘要'});
  await page.evaluate(()=>Object.defineProperty(navigator,'clipboard',{configurable:true,value:{
    writeText(text){globalThis.copiedUsage=text;return Promise.resolve();}
  }}));
  const beforeReportsH=await page.locator('.cq-local-reports').evaluate(el=>el.getBoundingClientRect().height);
  await copyBtn.click();
  assert.equal(await copyBtn.getAttribute('data-copied'),'true');
  assert.match(await copyBtn.innerText(),/已复制/);
  const afterReportsH=await page.locator('.cq-local-reports').evaluate(el=>el.getBoundingClientRect().height);
  assert.ok(Math.abs(afterReportsH-beforeReportsH)<=1,'in-place copy feedback does not shift report height');
  await page.locator('[data-period=custom]').click();
  assert.equal(await page.locator('.cq-interval-controls').isVisible(),true);
  assert.notEqual(await page.evaluate(()=>document.activeElement?.name),'intervalStart','pointer click on Custom does not auto-focus date input');
  assert.equal(await footer.isVisible(),false,'footer hides while custom interval editor is open');
  await page.locator('.cq-interval-cancel').click();
  await settle(page);
  assert.equal(await page.locator('.cq-interval-controls').isVisible(),false);
  assert.equal(await footer.isVisible(),true);
  assert.equal((await localUsageRequest(page)).id,id,'cancel restores view without sending a query');
 }finally{await close(page);}
});
