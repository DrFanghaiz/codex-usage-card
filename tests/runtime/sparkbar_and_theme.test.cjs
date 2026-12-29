const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const fixture = createRuntimeFixture();
const {
  source, shell, officialPayload, setup, settle, cssColors, open, collapse, update, close, geometry,
  localUsagePayload, localUsageRequest, showLocalUsage, updateLocalUsage, applyCustom,
  releasePayload, replyRelease, unifiedSidebarShell, sparkbarModel,
} = fixture;

const sparkbarMarker = '__codexQuotaSparkbarRequest__';
const sparkbarDate = '2026-11-04T02:30:00Z';

function sparkbarPayload(range, counts, todayModel) {
  const start = Date.parse(range.start);
  const daily = counts.flatMap((tokens, index) => tokens ? [{
    date:new Date(start + index * 86400000).toISOString().slice(0,10),
    eventCount:1, partial:false, issues:[], models:[sparkbarModel(tokens, index === counts.length - 1 ? todayModel : undefined)],
  }] : []);
  return {...range, daily, models:daily.flatMap(day=>day.models), eventCount:daily.length, partial:false, issues:[], hasLogs:true};
}
async function sparkbarPage({footer=false, dark=false, initiallyHidden=false, data=officialPayload(), ...options} = {}) {
  const page = await fixture.browser.newPage({reducedMotion:'reduce',locale:'zh-CN',timezoneId:'UTC',...options});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
  await page.route('https://quota.test/**',route=>route.fulfill({contentType:'text/html; charset=utf-8',body:footer ? unifiedSidebarShell({dark}) : shell}));
  await page.goto('https://quota.test/');
  await page.clock.install({time:new Date(sparkbarDate)});
  await page.evaluate(initiallyHidden=>{
    globalThis.usageCalls=[];
    const info=console.info;
    console.info=(...args)=>{
      if (['__codexQuotaSparkbarRequest__','__codexQuotaLocalUsageRequest__','__codexQuotaReleaseRequest__'].includes(args[0])) usageCalls.push(args);
      info(...args);
    };
    if (initiallyHidden) Object.defineProperty(document,'visibilityState',{configurable:true,get:()=> 'hidden'});
  },initiallyHidden);
  await setup(page,data);
  return page;
}
async function sparkbarCalls(page) {
  return (await page.evaluate(()=>usageCalls)).filter(([name])=>name===sparkbarMarker);
}
async function sparkbarRects(page) {
  return page.locator('.cq-spark-bar').evaluateAll(nodes=>nodes.map(node=>({
    x:Number(node.getAttribute('x')), y:Number(node.getAttribute('y')),
    width:Number(node.getAttribute('width')), height:Number(node.getAttribute('height')),
    radius:Number(node.getAttribute('rx')), opacity:Number(node.getAttribute('opacity')),
    fill:getComputedStyle(node).fill, transition:getComputedStyle(node).transitionDuration,
  })));
}

test('sparkbar falls back until valid usage and maps peak, calm, and zero days to the approved geometry',async()=>{
 const page=await sparkbarPage({footer:true});try{
  const trigger=page.locator('#codex-quota-trigger'),icon=trigger.locator('.cq-trigger-icon');
  const fallback='M3.25 16h13.5M5.5 12.5V7.5M10 12.5V3.5M14.5 12.5v-3.5';
  assert.equal(await icon.locator('path').getAttribute('d'),fallback);
  assert.deepEqual(await icon.boundingBox().then(({width,height})=>[width,height]),[20,20]);
  const [[,id,inline]]=await sparkbarCalls(page),range=JSON.parse(inline);
  assert.deepEqual(range,{start:'2026-10-31',end:'2026-11-04',referencePlan:''});
  await updateLocalUsage(page,{...sparkbarPayload(range,[1,0,0,0,4]),end:'2026-11-05'},id);
  assert.equal(await icon.locator('path').getAttribute('d'),fallback);
  await page.clock.setSystemTime(new Date(Date.parse(sparkbarDate)+61000));
  await page.evaluate(()=>window.dispatchEvent(new Event('focus')));
  const [,next]= (await sparkbarCalls(page)).at(-1);
  await updateLocalUsage(page,sparkbarPayload(range,[0,0,0,0,0]),next);
  assert.equal(await icon.locator('path').getAttribute('d'),fallback);
  await trigger.hover();
  const tip=page.locator('#cq-refresh-message[data-cq-summary]');
  assert.deepEqual(await tip.locator(':scope > div').allTextContents(),['今日暂无本机记录','近 5 日 0']);

  await showLocalUsage(page);let panel=await localUsageRequest(page);
  const {start,end}=panel.range;
  assert.equal(start,end);
  // A week query returns the Helper's full calendar buckets beside the exact interval.
  await page.locator('[data-period=week]').click();
  panel=await localUsageRequest(page);
  const week=sparkbarPayload(panel.range,[10_000,7_700_000,11_000_000]);
  const data=localUsagePayload(panel.range,week);
  await updateLocalUsage(page,data,panel.id);
  let bars=await sparkbarRects(page);
  assert.deepEqual(bars.map(({x,y,width,height,radius,opacity})=>[x,y,width,height,radius,opacity]),[
    [2.9,12.55,1.85,1.85,.925,.45],[6,12.55,1.85,1.85,.925,.45],[9.1,11.8,1.85,2.6,.925,1],
    [12.2,6.7,1.85,7.7,.925,1],[15.3,3.4,1.85,11,.925,1],
  ]);
  const baseline=icon.locator('.cq-spark-base');
  assert.equal(await baseline.getAttribute('d'),'M2.6 16.4h14.8');
  assert.equal(await baseline.getAttribute('stroke-width'),'1.25');
  assert.equal(await baseline.getAttribute('stroke-linecap'),'round');
  const [base,past,today]=await cssColors(page,['color-mix(in srgb, #1d1d1f 20%, transparent)','color-mix(in srgb, #1d1d1f 24%, transparent)','#1d1d1f']);
  assert.equal(await baseline.evaluate(node=>getComputedStyle(node).stroke),base);
  assert.equal(bars[0].fill,past);
  assert.equal(bars[4].fill,today);
  assert.equal(bars[4].transition,'0s');

  await page.locator('[data-period=hour]').click();
  panel=await localUsageRequest(page);
  for (const tokens of [2_200_000,0]) {
    const fullDay=sparkbarPayload(panel.range,[tokens]);
    const exact=sparkbarPayload(panel.range,[tokens ? 100 : 0]);
    await updateLocalUsage(page,{...localUsagePayload(panel.range,exact),...fullDay},panel.id);
    bars=await sparkbarRects(page);
    assert.deepEqual(bars.map(bar=>bar.height),[1.85,1.85,2.6,11,tokens ? 3.1 : 1.85]);
    assert.equal(bars[4].opacity,tokens ? 1 : .65);
    assert.equal(bars[4].fill,today);
  }
 }finally{await close(page);}
});

test('sparkbar warm reads stay out of panel IPC and reset across login and statistics time zones',async()=>{
 const page=await sparkbarPage({initiallyHidden:true});try{
  const trigger=page.locator('#codex-quota-trigger');
  const focus=()=>page.evaluate(()=>window.dispatchEvent(new Event('focus')));
  const visibility=()=>page.evaluate(()=>{
    delete document.visibilityState;
    document.dispatchEvent(new Event('visibilitychange'));
    return Date.now();
  });
  assert.equal((await sparkbarCalls(page)).length,0);
  await focus();assert.equal((await sparkbarCalls(page)).length,0);
  const requestedAt=await visibility();
  const [[,first,query]]=await sparkbarCalls(page),range=JSON.parse(query);
  assert.match(first,/^sparkbar-/);
  assert.deepEqual(await localUsageRequest(page),{range:undefined,id:undefined});
  await focus();await visibility();assert.equal((await sparkbarCalls(page)).length,1);
  await showLocalUsage(page);
  const active=await applyCustom(page,'2026-11-01 00:00:00','2026-11-03 23:59:59');
  assert.match(active.id,/^local-/);assert.notEqual(active.id,first);
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),first);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0);
  assert.deepEqual(await localUsageRequest(page),active);
  const busy=page.locator('.cq-local-result');
  assert.equal(await busy.getAttribute('aria-busy'),'true');

  await page.clock.setSystemTime(new Date(requestedAt+59000));
  await focus();assert.equal((await sparkbarCalls(page)).length,1);
  await collapse(page);
  await page.clock.setSystemTime(new Date(requestedAt+60000));
  await focus();assert.equal((await sparkbarCalls(page)).length,1,'in-flight panel blocks reads even while closed');
  await updateLocalUsage(page,localUsagePayload(active.range,sparkbarPayload(active.range,[1,2,3])),active.id);
  assert.equal(await busy.getAttribute('aria-busy'),'false');
  assert.equal(await trigger.locator('.cq-spark-bar').count(),5);
  assert.equal((await sparkbarCalls(page)).length,1,'time alone did not issue a read');
  await focus();assert.equal((await sparkbarCalls(page)).length,2);
  const [,second]=(await sparkbarCalls(page)).at(-1);
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),second);
  assert.deepEqual(await localUsageRequest(page),active);
  assert.equal(await busy.getAttribute('aria-busy'),'false');
  await showLocalUsage(page);
  assert.deepEqual(await localUsageRequest(page),active,'reopening retains the exact custom query');
  await page.clock.setSystemTime(new Date(requestedAt+121000));
  await focus();assert.equal((await sparkbarCalls(page)).length,2,'open panel blocks reads after cooldown');
  await collapse(page);
  await page.clock.fastForward(65000);
  assert.equal((await sparkbarCalls(page)).length,2,'no polling while the panel is closed');
  await focus();assert.equal((await sparkbarCalls(page)).length,3);
  const [,stale]=(await sparkbarCalls(page)).at(-1);
  await page.evaluate(()=>__codexQuotaResetSession());
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0);
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),stale);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0);
  await focus();assert.equal((await sparkbarCalls(page)).length,3,'a reset session cannot request more data for the old scope');
  await page.evaluate(()=>{__codexQuotaSessionScope='replacement-session';});
  await focus();
  const [,replacement]=(await sparkbarCalls(page)).at(-1);
  assert.notEqual(replacement,stale);
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),replacement);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),5);

  await page.evaluate(()=>{
    const key='codex-usage-card.settings.v2',newValue=JSON.stringify({timeZone:'America/Los_Angeles'});
    localStorage.setItem(key,newValue);
    window.dispatchEvent(new StorageEvent('storage',{key,newValue}));
  });
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0);
  const [,zoned,zonedQuery]=(await sparkbarCalls(page)).at(-1);
  assert.deepEqual(JSON.parse(zonedQuery),{start:'2026-10-30',end:'2026-11-03',timeZone:'America/Los_Angeles',referencePlan:''});
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),replacement);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0);
  await updateLocalUsage(page,sparkbarPayload(JSON.parse(zonedQuery),[0,0,0,0,5]),zoned);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),5);
  await page.evaluate(()=>{__codexQuotaSessionScope='another-session';});
  await focus();
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0,'scope changes also clear without an explicit reset');
 }finally{await close(page);}
});

test('full calendar panel reads renew the sparkbar cooldown across midnight',async()=>{
 const page=await sparkbarPage();try{
  const focus=()=>page.evaluate(()=>window.dispatchEvent(new Event('focus')));
  await page.clock.setSystemTime(new Date('2026-11-04T23:59:45Z'));
  await showLocalUsage(page);
  const panel=await applyCustom(page,'2026-10-31 00:00:00','2026-11-04 23:59:30');
  await updateLocalUsage(page,localUsagePayload(panel.range,sparkbarPayload(panel.range,[1,2,3,4,5])),panel.id);
  await collapse(page);
  await focus();
  assert.equal((await sparkbarCalls(page)).length,1,'a fresh five-day panel read covers the warm query');

  await page.clock.setSystemTime(new Date('2026-11-05T00:00:01Z'));
  await focus();
  const calls=await sparkbarCalls(page);
  assert.equal(calls.length,2,'the new day bypasses the previous day cooldown');
  const [,id,inline]=calls.at(-1),range=JSON.parse(inline);
  assert.deepEqual(range,{start:'2026-11-01',end:'2026-11-05',referencePlan:''});
  await focus();
  assert.equal((await sparkbarCalls(page)).length,2,'the midnight request is already pending');
  assert.equal((await sparkbarRects(page)).at(-1).height,1.85);
  await updateLocalUsage(page,sparkbarPayload(range,[2,3,4,5,6]),id);
  assert.equal((await sparkbarRects(page)).at(-1).height,11);
 }finally{await close(page);}
});

test('same-account login starts a fresh sparkbar read only after official session recovery',async()=>{
 const page=await sparkbarPage();try{
  const trigger=page.locator('#codex-quota-trigger');
  const [[,oldId,inline]]=await sparkbarCalls(page),range=JSON.parse(inline);
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),oldId);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),5);
  await page.evaluate(()=>__codexQuotaResetSession());
  await update(page,{errorCode:'UNAVAILABLE'});
  await page.evaluate(()=>window.dispatchEvent(new Event('focus')));
  await updateLocalUsage(page,sparkbarPayload(range,[1,2,3,4,5]),oldId);
  assert.equal(await page.evaluate(()=>__codexQuotaAwaitingFreshSession),true);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),0);
  assert.equal((await sparkbarCalls(page)).length,1);
  await update(page,officialPayload());
  const calls=await sparkbarCalls(page);
  assert.equal(await page.evaluate(()=>__codexQuotaSessionScope),'synthetic-session');
  assert.equal(await page.evaluate(()=>__codexQuotaAwaitingFreshSession),false);
  assert.equal(calls.length,2);
  const [,id,query]=calls.at(-1);
  assert.notEqual(id,oldId);
  await updateLocalUsage(page,sparkbarPayload(JSON.parse(query),[0,0,0,0,12]),id);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),5);
  assert.equal(await trigger.getAttribute('aria-expanded'),'false');
 }finally{await close(page);}
});

test('sparkbar reuses only today’s verified plan estimate and never prices Credits as quota',async()=>{
 const page=await sparkbarPage({footer:true,locale:'en-US'});
 try {
  const trigger=page.locator('#codex-quota-trigger'),tip=page.locator('#cq-refresh-message[data-cq-summary]');
  const reference={planName:'plus',selectedPlan:'plus',status:'ok',models:{'gpt-6.2-sol':1e8}};
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const data=localUsagePayload(range,{models:[sparkbarModel(1500000)],reference});
  data.interval.billing={included:[sparkbarModel(500000)],credits:[sparkbarModel(1000000)],unknown:[],
    state:'included',stateAt:Math.floor(Date.parse(range.intervalEnd)/1000)};
  await updateLocalUsage(page,data,id);
  assert.match(await page.locator('.cq-local-primary-estimate').innerText(),/0\.5%/);
  await collapse(page);await page.locator('#chat').hover();await trigger.hover();
  assert.match(await tip.innerText(),/Today 1\.5M · Weekly equiv. ≈ 0\.5%/);
  await page.clock.fastForward(61000);
  await page.locator('#chat').hover();await trigger.hover();await page.clock.runFor(250);
  const [,warm,query]=(await sparkbarCalls(page)).at(-1);
  await updateLocalUsage(page,{...sparkbarPayload(JSON.parse(query),[0,0,0,0,1500000]),reference},warm);
  assert.match(await tip.innerText(),/Today 1\.5M · ≈ \$3\.00/);
  assert.doesNotMatch(await tip.innerText(),/%/);
 }finally{await close(page);}
});

async function showVerifiedToday(page,data) {
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const models=data.daily.at(-1).models;
  const today=localUsagePayload(range,{models,reference:data.reference});
  today.interval.billing={included:models,credits:[],unknown:[]};
  await updateLocalUsage(page,today,id);
  await collapse(page);
  await page.locator('#chat').hover();
}

test('sparkbar preserves usage but suppresses proxy percentages for a suspect model',async()=>{
 const page=await sparkbarPage({footer:true,locale:'en-US'});try{
  const [[,id,inline]]=await sparkbarCalls(page),range=JSON.parse(inline);
  const data=sparkbarPayload(range,[0,0,0,0,1000000],'gpt-6.3-astra');
  data.reference={status:'ok',planName:'plus',selectedPlan:'plus',basis:'cycle',suspect:['gpt-6.3-astra'],
    models:{'gpt-6-astra':10000000,'gpt-6.1-sol':20000000},apiModels:{'gpt-6-astra':1000,'gpt-6.1-sol':200}};
  await updateLocalUsage(page,data,id);
  await showVerifiedToday(page,data);
  await page.locator('#codex-quota-trigger').hover();
  const tip=await page.locator('#cq-refresh-message[data-cq-summary]').innerText();
  assert.doesNotMatch(tip,/%/);
  assert.match(tip,/Today 1M.*mismatch/s);
 }finally{await close(page);}
});

test('same-day hover refreshes expired usage once and marks incomplete readings as lower bounds',async()=>{
 const page=await sparkbarPage({footer:true,locale:'en-US'});try{
  const trigger=page.locator('#codex-quota-trigger'),tip=page.locator('#cq-refresh-message[data-cq-summary]');
  const [[,id,inline]]=await sparkbarCalls(page),range=JSON.parse(inline);
  const data=sparkbarPayload(range,[0,0,0,0,1000000],'gpt-6.3-astra');
  data.reference={status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6.3-astra':100000000}};
  data.partial=data.daily[0].partial=true;
  await updateLocalUsage(page,data,id);
  await page.clock.setSystemTime(new Date(Date.parse(sparkbarDate)+7200000));
  assert.equal((await sparkbarCalls(page)).length,1);
  await trigger.hover();
  await page.clock.runFor(250);
  const calls=await sparkbarCalls(page);
  assert.equal(calls.length,2);
  assert.deepEqual(await tip.locator(':scope > div').allTextContents(),['Today ≥ 1M','Last 5 days ≥ 1M']);
  await page.locator('#chat').hover();
  await trigger.hover();
  await page.clock.runFor(250);
  assert.equal((await sparkbarCalls(page)).length,2);
  data.daily[0].partial=false;
  data.daily[0].models=[sparkbarModel(2000000,'gpt-6.3-astra')];
  data.models=data.daily[0].models;
  await updateLocalUsage(page,data,calls.at(-1)[1]);
  assert.deepEqual(await tip.locator(':scope > div').allTextContents(),['Today ≥ 2M','Last 5 days ≥ 2M']);
 }finally{await close(page);}
});

test('unknown cache writes hide API prices and API-based estimates while preserving token ratios',async()=>{
 for(const mode of ['direct','proxy','tokens']){
  const page=await sparkbarPage({footer:true,locale:'en-US'});try{
    const [[,id,inline]]=await sparkbarCalls(page);
    const data=sparkbarPayload(JSON.parse(inline),[0,0,0,0,1000000],'gpt-6.3-astra');
    data.daily[0].models[0].cacheWriteKnown=false;
    data.reference={status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6.3-astra':100000000},
      apiModels:mode==='tokens'?{}:{'gpt-6.3-astra':300}};
    if(mode==='proxy') {
      data.reference.models={};
      data.reference.apiModels={'gpt-6.2-astra':100};
    }
    await updateLocalUsage(page,data,id);
    await showVerifiedToday(page,data);
    await page.locator('#codex-quota-trigger').hover();
    const tip=page.locator('#cq-refresh-message[data-cq-summary]');
    assert.equal(await tip.locator(':scope > div').first().innerText(),mode==='tokens'?'Today 1M · Weekly equiv. ≈ 1%':'Today 1M');
    assert.doesNotMatch(await tip.innerText(),/\$/);
  }finally{await close(page);}
 }
});

test('6.3 Astra hover uses calibrated estimates and prefers direct references',async()=>{
 for(const [mixed,direct,expected] of [[false,false,'Today 1M · Weekly equiv. ≈ 0.28–0.37%'],[true,false,'Today 2M · Weekly equiv. ≈ 2.28–2.37%'],[false,true,'Today 1M · Weekly equiv. ≈ 1%']]){
  const page=await sparkbarPage({footer:true,locale:'en-US'});try{
    const [[,id,inline]]=await sparkbarCalls(page),range=JSON.parse(inline);
    const data=sparkbarPayload(range,[0,0,0,0,1000000],'gpt-6.3-astra');
    data.reference={status:'ok',planName:'plus',selectedPlan:'plus',
      models:{'gpt-6-astra':10000000,'gpt-6.1-sol':20000000,'gpt-6.2-sol':50000000},
      apiModels:{'gpt-6-astra':1000,'gpt-6.1-sol':200}};
    if(direct)data.reference.models['gpt-6.3-astra']=100000000;
    if(mixed){
      data.daily[0].models.push(sparkbarModel(1000000));
      data.models=data.daily[0].models;
      data.eventCount=data.daily[0].eventCount=2;
    }
    await updateLocalUsage(page,data,id);
    await showVerifiedToday(page,data);
    await page.locator('#codex-quota-trigger').hover();
    const tip=page.locator('#cq-refresh-message[data-cq-summary]');
    assert.equal(await tip.locator(':scope > div').first().innerText(),expected);
    assert.match(await tip.innerText(),/%/);
  }finally{await close(page);}
 }
});

test('calendar-only sparkbar reads never infer quota from references and refresh on plan and tier changes',async()=>{
 const page=await sparkbarPage({footer:true,locale:'en-US',viewport:{width:390,height:260}});try{
  const trigger=page.locator('#codex-quota-trigger'),tip=page.locator('#cq-refresh-message[data-cq-summary]');
  const lines=()=>tip.locator(':scope > div').allTextContents();
  const counts=[5_000_000,5_000_000,5_000_000,5_000_000,10_700_000];
  const plus={planName:'plus',selectedPlan:'plus',status:'ok',models:{'gpt-6.2-sol':3_000_000_000}};
  const [[,id,inline]]=await sparkbarCalls(page),range=JSON.parse(inline);
  await trigger.hover();
  await updateLocalUsage(page,{...sparkbarPayload(range,counts),reference:plus},id);
  assert.deepEqual(await lines(),['Today 10.7M · ≈ $21.40','Last 5 days 30.7M']);
  const releaseId=await page.evaluate(()=>usageCalls.find(([name])=>name==='__codexQuotaReleaseRequest__')[1]);
  await replyRelease(page,releasePayload(),releaseId);
  assert.deepEqual(await lines(),['Today 10.7M · ≈ $21.40','Last 5 days 30.7M · Update available']);
  const box=await tip.boundingBox();
  assert.ok(box.x>=8 && box.x+box.width<=382);

  await update(page,{...officialPayload(),planName:'pro'});
  assert.deepEqual(await lines(),['Today 10.7M · ≈ $21.40','Last 5 days 30.7M · Update available']);
  const calls=await sparkbarCalls(page);
  assert.equal(calls.length,2,'changing the official plan refreshes during cooldown');
  const [,proId,proInline]=calls.at(-1);
  const proRange=JSON.parse(proInline);
  await updateLocalUsage(page,{...sparkbarPayload(proRange,counts),reference:plus},proId);
  assert.deepEqual(await lines(),['Today 10.7M · ≈ $21.40','Last 5 days 30.7M · Update available']);

  await page.setViewportSize({width:1024,height:720});
  await showLocalUsage(page);
  const panel=await applyCustom(page,'2026-10-31 00:00:00','2026-11-04 02:00:00');
  const calendar=sparkbarPayload(panel.range,counts);
  await updateLocalUsage(page,localUsagePayload(panel.range,{...calendar,reference:{planName:'pro',selectedPlan:null,status:'needs_plan'}}),panel.id);
  await page.locator('.cq-choose-reference').click();
  await page.locator('.cq-local-reference-plan').selectOption('pro200');
  const selected=await localUsageRequest(page);
  assert.equal(selected.range.referencePlan,'pro200');
  const todayReference={...plus,planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',models:{'gpt-6.2-sol':5_350_000_000}};
  await updateLocalUsage(page,{...localUsagePayload(selected.range,{...calendar,reference:{...todayReference,
    models:{'gpt-6.2-sol':2_675_000_000}}}),todayReference},selected.id);
  await page.locator('#cq-settings header button').click();
  await collapse(page);
  await page.locator('#chat').hover();
  await trigger.hover();
  assert.deepEqual(await lines(),['Today 10.7M · ≈ $21.40','Last 5 days 30.7M · Update available']);
  assert.equal((await sparkbarCalls(page)).length,2,'the panel supplied the new reference and calendar data');
 }finally{await close(page);}
});

test('footer summary matches the light mockup, tracks prices and updates, and dismisses on pointer, key, scroll, resize, or open',async()=>{
 const page=await sparkbarPage({footer:true,viewport:{width:390,height:260}});try{
  const trigger=page.locator('#codex-quota-trigger'),tip=page.locator('#cq-refresh-message[data-cq-summary]');
  const lines=()=>tip.locator(':scope > div').allTextContents();
  await trigger.hover();
  assert.deepEqual(await lines(),['本机用量','点开查看本机用量统计']);
  assert.equal(await trigger.getAttribute('title'),'');
  assert.equal(await trigger.getAttribute('aria-label'),'本机用量');
  assert.equal(await trigger.getAttribute('aria-describedby'),'cq-refresh-message');
  assert.equal(await tip.getAttribute('popover'),'manual');
  assert.equal(await tip.getAttribute('role'),'tooltip');
  assert.deepEqual(await tip.evaluate(node=>{const css=getComputedStyle(node);return [css.backgroundColor,css.color,css.fontVariantNumeric,css.boxShadow!=='none'];}),
    ['rgb(255, 255, 255)','rgb(29, 29, 31)','tabular-nums',true]);
  const anchor=await trigger.boundingBox(),box=await tip.boundingBox();
  assert.ok(Math.abs(box.x+box.width/2-anchor.x-anchor.width/2)<1 && box.y+box.height<=anchor.y-7);
  const [[,id,inline]]=await sparkbarCalls(page);
  await updateLocalUsage(page,sparkbarPayload(JSON.parse(inline),[5_000_000,5_000_000,5_000_000,5_000_000,10_700_000]),id);
  assert.deepEqual(await lines(),['今日 10.7M · ≈ $21.40','近 5 日 30.7M']);
  const releaseId=await page.evaluate(()=>usageCalls.find(([name])=>name==='__codexQuotaReleaseRequest__')[1]);
  await replyRelease(page,releasePayload(),releaseId);
  assert.deepEqual(await lines(),['今日 10.7M · ≈ $21.40','近 5 日 30.7M · 有新版本可用']);
  assert.match(await trigger.getAttribute('aria-label'),/可更新/);
  await page.keyboard.press('Escape');
  assert.equal(await tip.count(),0);
  assert.equal(await trigger.getAttribute('aria-describedby'),null);
  for (const dismiss of [
    ()=>page.mouse.move(380,100),
    ()=>page.locator('#chat').evaluate(node=>node.dispatchEvent(new Event('scroll'))),
    ()=>page.setViewportSize({width:370,height:260}),
    ()=>trigger.click(),
  ]) {
    await page.mouse.move(360,100);await trigger.hover();assert.equal(await tip.isVisible(),true);
    await dismiss();await tip.waitFor({state:'detached',timeout:1000});
  }
  assert.equal(await page.locator('#codex-quota-popover').evaluate(node=>node.matches(':popover-open')),true);
 }finally{await close(page);}
});

test('rail summary supports English keyboard focus, dark colors, reduced motion and forced-color emphasis',async()=>{
 const page=await sparkbarPage({locale:'en-US',reducedMotion:'no-preference'});try{
  const trigger=page.locator('#codex-quota-trigger'),tip=page.locator('#cq-refresh-message[data-cq-summary]');
  await page.addStyleTag({content:':root.dark{color-scheme:dark;--color-surface-elevated-secondary:#1c1c1f;--color-text:#f5f5f7;--color-text-secondary:#98989d}'});
  await page.evaluate(()=>document.documentElement.classList.add('dark'));await settle(page);
  const [[,id,inline]]=await sparkbarCalls(page);
  await updateLocalUsage(page,sparkbarPayload(JSON.parse(inline),[0,0,0,9_000_000,1_200_000],'unknown-model'),id);
  await page.keyboard.press('Tab');await trigger.focus();await tip.waitFor();
  assert.deepEqual(await tip.locator(':scope > div').allTextContents(),['Today 1.2M','Last 5 days 10.2M']);
  assert.equal(await tip.evaluate(node=>getComputedStyle(node).backgroundColor),'rgb(28, 28, 31)');
  const anchor=await trigger.boundingBox(),box=await tip.boundingBox();
  assert.ok(box.x>=anchor.x+anchor.width+7 && box.y>=8 && box.y+box.height<=712);
  let bars=await sparkbarRects(page);
  const [past,today]=await cssColors(page,['color-mix(in srgb, #f5f5f7 24%, transparent)','#f5f5f7']);
  assert.equal(bars[0].fill,past);
  assert.equal(bars[4].fill,today);
  assert.match(bars[4].transition,/0\.34s/);
  await page.locator('#outside').focus();assert.equal(await tip.count(),0);
  await trigger.evaluate(node=>node.setAttribute('data-cq-instant',''));
  assert.equal((await sparkbarRects(page))[4].transition,'0s');

  await page.emulateMedia({forcedColors:'active',reducedMotion:'reduce'});
  const color=await page.evaluate(()=>{
    const probe=document.createElement('span');
    probe.style.forcedColorAdjust='none';document.body.append(probe);
    const values=['GrayText','CanvasText','Highlight'].map(name=>{probe.style.color=name;return getComputedStyle(probe).color;});
    probe.remove();
    return values;
  });
  bars=await sparkbarRects(page);
  assert.equal(bars[0].fill,color[0]);assert.equal(bars[4].fill,color[1]);
  assert.equal(await trigger.locator('.cq-spark-base').evaluate(node=>getComputedStyle(node).stroke),color[0]);
  await trigger.hover();
  assert.equal((await sparkbarRects(page))[4].fill,color[2]);
 }finally{await close(page);}
});

function contrastRatio(foreground,background) {
  const luminance=color=>color.match(/\d+/g).map(value=>Number(value)/255)
    .map(channel=>channel<=.04045?channel/12.92:((channel+.055)/1.055)**2.4)
    .reduce((sum,channel,i)=>sum+channel*[.2126,.7152,.0722][i],0);
  const ratio=(luminance(foreground)+.05)/(luminance(background)+.05);
  return Math.max(ratio,1/ratio);
}

test('small usage labels stay legible on both the panel and its tinted surfaces',async()=>{
  for(const dark of [false,true]){
    const page=await sparkbarPage({footer:true,dark,colorScheme:dark?'dark':'light'});
    try{
      await showLocalUsage(page);
      const {range,id}=await localUsageRequest(page);
      const data=localUsagePayload(range);
      data.reference.basis='cycle';
      await updateLocalUsage(page,data,id);
      await page.locator('.cq-local-usage-details > summary').click();
      const colors=await page.locator('.cq-kpi-label,.cq-weekly-basis,.cq-local-result-stamp,.cq-comp-vol').evaluateAll(nodes=>{
        // Compose the translucent card and each inset over the fixture background.
        const ctx=document.createElement('canvas').getContext('2d',{willReadFrequently:true});
        const rgb=()=>Array.from(ctx.getImageData(0,0,1,1).data).slice(0,3).join(',');
        const paint=color=>{ctx.fillStyle=color;ctx.fillRect(0,0,1,1);};
        return nodes.map(node=>{
          const layers=[];
          for(let el=node;el;el=el.parentElement) layers.push(getComputedStyle(el).backgroundColor);
          ctx.clearRect(0,0,1,1);
          layers.reverse().forEach(paint);
          const background=rgb();
          paint(getComputedStyle(node).color);
          return [node.className,background,rgb()];
        });
      });
      assert.equal(new Set(colors.map(([name])=>name)).size,4);
      for(const [name,bg,fg] of colors) assert.ok(contrastRatio(fg,bg)>=4.5,JSON.stringify({dark,name,bg,fg}));
    }finally{await close(page);}
  }
});

test('warm custom theme colors and fonts follow the host across the usage widget',async()=>{
 const page=await sparkbarPage({footer:true});try{
  await page.addStyleTag({content:`
    :root[data-appearance-preset=absolutely]{--font-ui-family:"Inter",sans-serif;--font-code-family:"JetBrains Mono",monospace}
    [data-appearance-preset=absolutely] [data-sidebar-navigation-root]{
      --font-ui-family:initial;--font-code-family:initial;--app-color-background-elevated-primary-opaque:rgb(251,250,246);
      --color-surface-elevated-secondary:rgb(251,250,244);--color-surface-card:#faf9f3;--color-text:#2a2723;--color-text-secondary:#655a51;
      --color-border:#e9e3d8;--color-border-overlay:#ded4c6;--shadow-dropdown-overlay:0 0 0 .5px rgb(42 39 35 / .24),0 6px 18px rgb(42 39 35 / .18);
      --color-background-segmented-form-track:#efeae1;--color-background-segmented-form-selected:#fffdf8;
      --color-accent:#4db6ac;--color-text-accent:#2e6d67;--color-background-accent-solid:#4db6ac;--color-text-accent-solid:#000000;
      --color-background-accent-soft-alpha:rgba(77,182,172,.12)
    }
  `});
  await page.evaluate(()=>{
    Object.assign(document.documentElement.dataset,{appearancePreset:'absolutely',accentSource:'custom'});
    const key='codex-usage-card.settings.v2';
    localStorage.setItem(key,JSON.stringify({transparency:'solid',hour12:true}));
    dispatchEvent(new StorageEvent('storage',{key}));
  });
  const trigger=page.locator('#codex-quota-trigger'),popup=page.locator('#codex-quota-popover');
  const [[,id,inline]]=await sparkbarCalls(page);
  await updateLocalUsage(page,sparkbarPayload(JSON.parse(inline),[1,2,3,4,5]),id);
  await trigger.hover();
  const tip=page.locator('#cq-refresh-message[data-cq-summary]');
  assert.deepEqual(await tip.evaluate(node=>{
    const s=getComputedStyle(node);
    return [s.backgroundColor,s.color,s.borderTopColor,s.fontFamily,s.boxShadow,getComputedStyle(node.lastChild).color];
  }),['rgb(251, 250, 246)','rgb(42, 39, 35)','rgb(222, 212, 198)','Inter, sans-serif','rgba(42, 39, 35, 0.24) 0px 0px 0px 0.5px, rgba(42, 39, 35, 0.18) 0px 6px 18px 0px','rgb(101, 90, 81)']);
  const [base,past]=await cssColors(page,['color-mix(in srgb,#2a2723 20%,transparent)','color-mix(in srgb,#2a2723 24%,transparent)']);
  assert.equal(await trigger.locator('.cq-spark-base').evaluate(node=>getComputedStyle(node).stroke),base);
  assert.deepEqual((await sparkbarRects(page)).map(bar=>bar.fill),[past,past,past,past,'rgb(42, 39, 35)']);
  const releaseId=await page.evaluate(()=>usageCalls.find(([name])=>name==='__codexQuotaReleaseRequest__')[1]);
  await replyRelease(page,releasePayload(),releaseId);
  assert.deepEqual(await trigger.locator('.cq-trigger-update').evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).color]),
    ['rgb(77, 182, 172)','rgb(0, 0, 0)']);

  await showLocalUsage(page);
  const request=await localUsageRequest(page);
  const local=localUsagePayload(request.range);
  local.interval.account={status:'ok',usedPercent:2,sampledStartAt:request.range.intervalStart,sampledEndAt:request.range.intervalEnd};
  await updateLocalUsage(page,local,request.id);
  assert.deepEqual(await popup.evaluate(node=>{
    const s=getComputedStyle(node);
    return [s.backgroundColor,s.color,s.borderTopColor,s.borderTopWidth,s.backdropFilter,s.boxShadow];
  }),['rgb(251, 250, 246)','rgb(42, 39, 35)','rgb(222, 212, 198)','1px','none',
    'rgba(0, 0, 0, 0) 0px 1px 0px 0px inset, rgba(0, 0, 0, 0.04) 0px 1px 2px 0px, rgba(0, 0, 0, 0.09) 0px 10px 26px -8px, rgba(0, 0, 0, 0.08) 0px 24px 48px -18px']);
  for(const selector of ['#codex-quota-trigger','#codex-quota-popover','#cq-local-usage']){
    assert.deepEqual(await page.locator(selector).evaluate(node=>[
      getComputedStyle(node).fontFamily,node.style.getPropertyValue('--font-code-family'),node.style.getPropertyValue('--color-surface-card'),
    ]),['Inter, sans-serif','"JetBrains Mono",monospace','#faf9f3']);
  }
  const [inset,segmentTrack]=await cssColors(page,['color-mix(in srgb,#2a2723 3.4%,transparent)','color-mix(in srgb,#2a2723 5.2%,transparent)']);
  assert.equal(await page.locator('.inset-group').first().evaluate(node=>getComputedStyle(node).backgroundColor),inset);
  assert.deepEqual(await page.locator('.cq-account-sampling > summary').evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).color]),
    ['rgba(77, 182, 172, 0.12)','rgb(46, 109, 103)']);
  assert.equal(await page.locator('.cq-local-periods').evaluate(node=>getComputedStyle(node).backgroundColor),segmentTrack);
  assert.equal(await page.locator('.cq-local-period-marker').evaluate(node=>getComputedStyle(node).backgroundColor),'rgb(255, 253, 248)');
  await page.locator('[data-period=custom]').click();
  const submit=page.locator('.cq-interval-actions [type=submit]');
  await submit.hover();
  assert.deepEqual(await submit.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).color]),['rgb(77, 182, 172)','rgb(0, 0, 0)']);
  await page.locator('[data-period=custom]').click();
  await page.locator('.cq-settings-button').click();
  const settings=page.locator('#cq-settings'), track=settings.locator('[name=hour12] + .cq-switch-track');
  assert.equal(await settings.evaluate(node=>getComputedStyle(node).fontFamily),'Inter, sans-serif');
  assert.equal(await settings.locator('pre').evaluate(node=>getComputedStyle(node).fontFamily),'"JetBrains Mono", monospace');
  const [fill,thumb,thumbShadow]=await track.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node,'::after').backgroundColor,getComputedStyle(node,'::after').boxShadow]);
  assert.deepEqual([fill,thumb],['rgb(77, 182, 172)','rgb(255, 255, 255)']);
  assert.notEqual(thumbShadow,'none');
  assert.equal(await settings.locator('.cq-settings-tabs').evaluate(node=>getComputedStyle(node).backgroundColor),segmentTrack);
  await page.locator('[data-settings=tools]').click();
  assert.deepEqual(await page.locator('.cq-self-update').evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).color]),[fill,'rgb(0, 0, 0)']);
  await page.emulateMedia({forcedColors:'active'});
  const [highlight, highlightText, border]=await cssColors(page,['Highlight','HighlightText','ButtonBorder']);
  assert.deepEqual(await trigger.locator('.cq-trigger-update').evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).color]),[highlight,highlightText]);
  assert.deepEqual(await popup.evaluate(node=>[getComputedStyle(node).borderTopColor,getComputedStyle(node).borderTopWidth,getComputedStyle(node).boxShadow]),[border,'1px','none']);
 }finally{await close(page);}
});

test('dark preset, accent source, and font changes repaint open surfaces without scanning continuously',async()=>{
 const page=await sparkbarPage({footer:true});try{
  await page.addStyleTag({content:`
    :root{--font-ui-family:Inter,sans-serif;--font-code-family:monospace;--radius-full:9999px}
    :root[data-appearance-preset=midnight]{color-scheme:dark;--color-text-secondary:#c9bdaf}
    [data-appearance-preset=midnight] [data-sidebar-navigation-root]{
      --app-color-background-elevated-primary-opaque:#24201d;--color-text:#f1e8dc;--color-border-overlay:#4c4039;
      --color-text-warning-surface:#ffd28a;--color-background-warning-surface:#4b3524
    }
    [data-accent-source=custom] [data-sidebar-navigation-root]{
      --color-accent:#4d347b;--color-text-accent:#cdb8f0;--color-background-accent-solid:#4d347b;--color-text-accent-solid:#ffffff
    }
  `});
  await page.evaluate(()=>{
    document.querySelector('#chat').innerHTML='<div data-app-shell-header-toolbar="true"><button class="text-conversation-title">Today</button></div><div data-content-search-turn-key="themed-turn"><div class="text-size-chat text-secondary"><button style="color:var(--color-text-secondary)">用时 8m</button></div></div>';
    const key='codex-usage-card.settings.v2';
    localStorage.setItem(key,JSON.stringify({transparency:'solid',hour12:true}));
    dispatchEvent(new StorageEvent('storage',{key}));
  });
  const popup=page.locator('#codex-quota-popover'),trigger=page.locator('#codex-quota-trigger');
  const [[,id,inline]]=await sparkbarCalls(page);
  await updateLocalUsage(page,sparkbarPayload(JSON.parse(inline),[1,2,3,4,5]),id);
  await trigger.hover();
  const tip=page.locator('#cq-refresh-message[data-cq-summary]');
  await tip.waitFor();
  await page.evaluate(()=>document.documentElement.dataset.appearancePreset='midnight');
  await page.waitForFunction(()=>getComputedStyle(document.getElementById('cq-refresh-message')).backgroundColor==='rgb(36, 32, 29)');
  assert.equal(await tip.evaluate(node=>getComputedStyle(node).borderTopColor),'rgb(76, 64, 57)');
  const conversation=page.locator('#cq-conversation-total');
  const conversationButton=page.locator('#cq-conversation-trigger');
  await conversationButton.click();
  await conversation.waitFor();
  assert.deepEqual(await conversationButton.evaluate(node=>[getComputedStyle(node).borderRadius,getComputedStyle(node).fontFamily]),
    ['9999px','Inter, sans-serif']);
  assert.deepEqual(await conversation.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).color]),
    ['rgb(36, 32, 29)','rgb(241, 232, 220)']);
  await page.keyboard.press('Escape');
  await page.evaluate(()=>delete document.documentElement.dataset.appearancePreset);
  await open(page);
  await page.locator('.cq-settings-button').click();
  const settings=page.locator('#cq-settings'), track=settings.locator('[name=hour12] + .cq-switch-track');
  assert.equal(await popup.evaluate(node=>getComputedStyle(node).backgroundColor),'rgb(255, 255, 255)');
  await page.evaluate(()=>{
    window.themePopup=document.getElementById('codex-quota-popover');
    window.themeTrigger=document.getElementById('codex-quota-trigger');
    document.documentElement.dataset.appearancePreset='midnight';
  });
  await page.waitForFunction(()=>getComputedStyle(themePopup).backgroundColor==='rgb(36, 32, 29)' && themeTrigger.hasAttribute('data-cq-dark'));
  assert.equal((await sparkbarRects(page))[4].fill,'rgb(241, 232, 220)');
  await page.evaluate(()=>document.documentElement.dataset.accentSource='custom');
  await page.waitForFunction(()=>getComputedStyle(document.querySelector('[name=hour12] + .cq-switch-track')).backgroundColor==='rgb(77, 52, 123)');
  const [fill,thumb]=await track.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node,'::after').backgroundColor]);
  assert.deepEqual([fill,thumb],['rgb(77, 52, 123)','rgb(255, 255, 255)']);
  assert.ok(contrastRatio(thumb,fill)>=4.5);
  await page.evaluate(()=>document.documentElement.style.setProperty('--font-ui-family','"Aptos", sans-serif'));
  await page.waitForFunction(()=>getComputedStyle(themePopup).fontFamily==='Aptos, sans-serif' &&
    getComputedStyle(document.querySelector('.cq-turn-usage')).fontFamily==='Aptos, sans-serif');
  assert.equal(await conversationButton.evaluate(node=>getComputedStyle(node).fontFamily),'Aptos, sans-serif');
  assert.deepEqual(await page.locator('.cq-turn-usage').evaluate(node=>[getComputedStyle(node).fontFamily,getComputedStyle(node).color]),
    ['Aptos, sans-serif','rgb(201, 189, 175)']);
  assert.equal(await page.evaluate(()=>themePopup.matches(':popover-open')&&themeTrigger.isConnected&&themePopup===document.getElementById('codex-quota-popover')),true);
  await settle(page);
  const scans=await page.evaluate(()=>layoutScans);
  await settle(page);
  assert.equal(await page.evaluate(()=>layoutScans),scans);

  await page.evaluate(()=>{
    const key='codex-usage-card.settings.v2';
    localStorage.setItem(key,JSON.stringify({transparency:'blur',hour12:true}));
    dispatchEvent(new StorageEvent('storage',{key}));
  });
  const cdp=await page.context().newCDPSession(page);
  const transparency=value=>cdp.send('Emulation.setEmulatedMedia',{features:[{name:'prefers-reduced-transparency',value}]});
  await transparency('no-preference');
  assert.equal(await popup.evaluate(node=>getComputedStyle(node).backdropFilter),'blur(8px)');
  const [blur]=await cssColors(page,['color-mix(in srgb,#24201d 97%,transparent)']);
  assert.equal(await popup.evaluate(node=>getComputedStyle(node).backgroundColor),blur);
  await transparency('reduce');
  assert.deepEqual(await popup.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).backdropFilter]),
    ['rgb(36, 32, 29)','none']);
  await transparency('no-preference');
  await page.emulateMedia({forcedColors:'active'});
  const [highlight,highlightText,canvas]=await cssColors(page,['Highlight','HighlightText','Canvas']);
  assert.deepEqual(await track.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node,'::after').backgroundColor]),[highlight,highlightText]);
  assert.deepEqual(await popup.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node).backdropFilter]),[canvas,'none']);
  await page.emulateMedia({forcedColors:'none'});
  await page.evaluate(()=>{
    delete document.documentElement.dataset.accentSource;
    const key='codex-usage-card.settings.v2';
    localStorage.setItem(key,JSON.stringify({transparency:'solid',hour12:true}));
    dispatchEvent(new StorageEvent('storage',{key}));
  });
  await page.addStyleTag({content:`
    :root,[data-appearance-preset=midnight] [data-sidebar-navigation-root]{
      --app-color-background-elevated-primary-opaque:initial;--color-surface-elevated-secondary:initial;--color-text:initial
    }
  `});
  await page.waitForFunction(()=>getComputedStyle(themePopup).backgroundColor==='rgb(19, 19, 21)');
  assert.equal(await popup.evaluate(node=>getComputedStyle(node).color),'rgb(245, 245, 247)');
  assert.equal(await trigger.getAttribute('data-cq-custom-accent'),null);
  const switchColors=()=>track.evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node,'::after').backgroundColor]);
  assert.deepEqual(await switchColors(),['rgb(245, 245, 247)','rgb(19, 19, 21)']);
  const [darkTrack,darkThumb]=await cssColors(page,['color-mix(in srgb,#f5f5f7 6.8%,transparent)','color-mix(in srgb,#f5f5f7 11%,#131315)']);
  assert.deepEqual(await settings.locator('.cq-settings-tabs').evaluate(node=>[getComputedStyle(node).backgroundColor,getComputedStyle(node.querySelector('i')).backgroundColor]),[darkTrack,darkThumb]);
  await page.evaluate(()=>delete document.documentElement.dataset.appearancePreset);
  await page.waitForFunction(()=>getComputedStyle(themePopup).backgroundColor==='rgb(255, 255, 255)');
  assert.equal(await popup.evaluate(node=>getComputedStyle(node).color),'rgb(17, 17, 19)');
  assert.deepEqual(await switchColors(),['rgb(17, 17, 19)','rgb(255, 255, 255)']);
 }finally{await close(page);}
});

test('layout and hints reuse the bundled stylesheet and theme snapshot until their inputs change',async()=>{
 const page=await sparkbarPage({footer:true});try{
  const hostStyle=await page.addStyleTag({content:':root{--font-ui-family:Inter,sans-serif}'});
  const popup=page.locator('#codex-quota-popover'),trigger=page.locator('#codex-quota-trigger');
  const tip=page.locator('#cq-refresh-message[data-cq-summary]');
  await page.waitForFunction(()=>getComputedStyle(document.getElementById('codex-quota-popover')).fontFamily==='Inter, sans-serif');
  await settle(page);
  const hash=await page.evaluate(()=>{
    const style=globalThis.testStyle=document.getElementById('codex-native-compact-usage-style');
    const {get,set}=Object.getOwnPropertyDescriptor(Node.prototype,'textContent');
    globalThis.styleReads=globalThis.styleWrites=globalThis.themeReads=0;
    Object.defineProperty(style,'textContent',{
      get(){styleReads++;return get.call(this);},
      set(value){styleWrites++;set.call(this,value);},
    });
    const computed=new WeakSet(),read=getComputedStyle,getProperty=CSSStyleDeclaration.prototype.getPropertyValue;
    window.getComputedStyle=(...args)=>{const css=read(...args);computed.add(css);return css;};
    CSSStyleDeclaration.prototype.getPropertyValue=function(name){
      if(computed.has(this) && name==='--font-ui-family')themeReads++;
      return getProperty.call(this,name);
    };
    return style.dataset.cqBuild;
  });
  assert.match(hash,/^[\da-f]{64}$/);
  const counts=()=>page.evaluate(()=>[styleReads,styleWrites,themeReads]);
  await trigger.hover();
  await tip.waitFor();
  const scans=await page.evaluate(()=>layoutScans);
  await page.setViewportSize({width:900,height:640});
  await page.waitForFunction(scans=>layoutScans>scans,scans);
  await page.locator('#chat').hover();
  await trigger.hover();
  assert.deepEqual(await counts(),[0,0,0]);

  await hostStyle.evaluate(node=>{node.firstChild.nodeValue=':root{--font-ui-family:Georgia,serif}';});
  await page.waitForFunction(()=>getComputedStyle(document.getElementById('cq-refresh-message')).fontFamily==='Georgia, serif');
  assert.deepEqual(await popup.evaluate(node=>getComputedStyle(node).fontFamily),'Georgia, serif');
  assert.deepEqual((await counts()).slice(0,2),[0,0]);
  assert.ok((await counts())[2]>0);

  await page.evaluate(()=>document.querySelector('[data-sidebar-navigation-root]').style.setProperty('--font-ui-family','Aptos,sans-serif'));
  await page.waitForFunction(()=>getComputedStyle(document.getElementById('cq-refresh-message')).fontFamily==='Aptos, sans-serif');
  await page.evaluate(()=>document.querySelector('[data-sidebar-navigation-root]').classList.add('nested-theme'));
  await hostStyle.evaluate(node=>{node.textContent='.nested-theme{--color-text:#773322}';});
  await page.waitForFunction(()=>getComputedStyle(document.getElementById('cq-refresh-message')).color==='rgb(119, 51, 34)');
  await page.evaluate(()=>document.body.style.setProperty('--font-code-family','monospace'));
  await page.waitForFunction(()=>document.getElementById('codex-quota-popover').style.getPropertyValue('--font-code-family')==='monospace');
  await page.evaluate(()=>document.documentElement.dataset.theme='dark');
  await page.waitForFunction(()=>document.getElementById('cq-refresh-message').hasAttribute('data-cq-dark'));

  const nextHash='f'.repeat(64);
  const nextBuild=source.replace(`"hash":"${hash}"`,`"hash":"${nextHash}"`);
  assert.notEqual(nextBuild,source);
  await page.evaluate(nextBuild);
  await settle(page);
  assert.deepEqual((await counts()).slice(0,2),[0,1]);
  assert.equal(await page.evaluate(()=>testStyle===document.getElementById('codex-native-compact-usage-style')),true);
  assert.equal(await page.evaluate(()=>testStyle.dataset.cqBuild),nextHash);
 }finally{await close(page);}
});

test('appearance settings adapt accent modes, data palettes, and 1x ClearType clarity without overflow',async()=>{
 for(const [locale,width] of [['zh-CN',228],['en-US',252]]){
  const page=await sparkbarPage({footer:true,locale,viewport:{width:900,height:720},deviceScaleFactor:1});try{
   await page.addStyleTag({content:`[data-sidebar-navigation-root]{--color-accent:#4d347b;--color-text-accent:#4d347b;--color-background-accent-solid:#4d347b;--color-text-accent-solid:#ffffff}`});
   await showLocalUsage(page);
   const {range,id}=await localUsageRequest(page);
   await updateLocalUsage(page,localUsagePayload(range),id);
   await page.locator('.cq-local-usage-details > summary').click();
   const popup=page.locator('#codex-quota-popover');
   assert.equal(await popup.evaluate(el=>getComputedStyle(el).webkitFontSmoothing),'auto','1x DPI hands font smoothing to OS ClearType');
   await page.locator('.cq-settings-button').click();
   const settings=page.locator('#cq-settings');
   await popup.evaluate((el,w)=>{el.style.width=w+'px';},width);
   const accentSelect=settings.locator('select[name=accentMode]');
   const paletteSelect=settings.locator('select[name=dataPalette]');
   const track=settings.locator('[name=turnBadges] + .cq-switch-track');

   // Custom accent with automatic contrast ink + zero overflow when swatch row opens.
   await accentSelect.selectOption('custom');
   assert.equal(await popup.getAttribute('data-cq-accent-mode'),'custom');
   assert.equal(await settings.locator('.cq-accent-color-row').isVisible(),true);
   const overflow=await settings.evaluate(el=>[el,...el.querySelectorAll('section,div,label,button')].filter(n=>n.clientWidth&&n.scrollWidth>n.clientWidth).map(n=>n.className||n.tagName));
   assert.deepEqual(overflow,[],`${locale} ${width}px custom swatches`);
   await settings.locator('.cq-accent-swatch[data-color="#2563eb"]').click();
   assert.deepEqual(await track.evaluate(el=>[getComputedStyle(el).backgroundColor,getComputedStyle(el,'::after').backgroundColor]),
     ['rgb(37, 99, 235)','rgb(255, 255, 255)']);
   await settings.locator('input[name=accentColor]').fill('#eab308');
   await settings.locator('input[name=accentColor]').dispatchEvent('input');
   assert.deepEqual(await track.evaluate(el=>[getComputedStyle(el).backgroundColor,getComputedStyle(el,'::after').backgroundColor]),
     ['rgb(234, 179, 8)','rgb(17, 17, 19)']);

   // System AccentColor and neutral modes.
   await accentSelect.selectOption('system');
   assert.equal(await popup.getAttribute('data-cq-accent-mode'),'system');
   const [sysBg,sysFg]=await cssColors(page,['AccentColor','AccentColorText']);
   assert.deepEqual(await track.evaluate(el=>[getComputedStyle(el).backgroundColor,getComputedStyle(el,'::after').backgroundColor]),[sysBg,sysFg]);
   await accentSelect.selectOption('neutral');
   assert.equal(await popup.getAttribute('data-cq-accent-mode'),'neutral');
   assert.deepEqual(await track.evaluate(el=>[getComputedStyle(el).backgroundColor,getComputedStyle(el,'::after').backgroundColor]),
     ['rgb(29, 29, 31)','rgb(255, 255, 255)']);

   // Data palette switches composition bars between semantic, monochrome, and colorblind-safe Okabe-Ito.
   await paletteSelect.selectOption('monochrome');
   assert.equal(await popup.getAttribute('data-cq-data-palette'),'monochrome');
   await settings.locator('header button').click();
   assert.deepEqual(await page.locator('.cq-local-composition-track i').evaluateAll(nodes=>nodes.map(n=>getComputedStyle(n).backgroundColor)),
     await cssColors(page,[22,86,48].map(p=>`color-mix(in srgb, #1d1d1f ${p}%, #ffffff)`)));
   await page.locator('.cq-settings-button').click();
   await settings.locator('select[name=dataPalette]').selectOption('colorblind');
   await settings.locator('header button').click();
   assert.deepEqual(await page.locator('.cq-local-composition-track i').evaluateAll(nodes=>nodes.map(n=>getComputedStyle(n).backgroundColor)),
     ['rgb(100, 116, 139)','rgb(0, 114, 178)','rgb(213, 94, 0)']);

   // Persistence in localStorage.
   const saved=await page.evaluate(()=>JSON.parse(localStorage.getItem('codex-usage-card.settings.v2')));
   assert.equal(saved.accentMode,'neutral');
   assert.equal(saved.accentColor,'#eab308');
   assert.equal(saved.dataPalette,'colorblind');
  }finally{await close(page);}
 }
 // HiDPI keeps antialiased smoothing.
 const hidpi=await sparkbarPage({footer:true,viewport:{width:900,height:720},deviceScaleFactor:2});try{
  await open(hidpi);
  assert.equal(await hidpi.locator('#codex-quota-popover').evaluate(el=>getComputedStyle(el).webkitFontSmoothing),'antialiased');
 }finally{await close(hidpi);}
});
