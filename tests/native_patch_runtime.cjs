// Run: node --test tests/native_patch_runtime.cjs (Playwright + Edge; synthetic data only).
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const {test, before, after} = require('node:test');
const {chromium} = require('playwright');
const source = readFileSync(process.env.QUOTA_SCRIPT || join(__dirname, '../native-patch/native_patch.js'), 'utf8');
// Reduced November host fixture: native usage meter and profile share the bottom rail stack.
const shell = `<!doctype html><html lang="zh"><head><style>
*{box-sizing:border-box}svg{display:block}body{margin:0;font:13px 'Segoe UI',sans-serif;display:flex;height:100vh;background:#f4f1e8}
:root{--spacing:.25rem;--radius-2xl:20px;color-scheme:light;--color-surface-elevated-secondary:#f5f3eb;--color-text:#202522;--color-text-secondary:#63675d;--color-border:#e1ded5;--color-background-primary-ghost-hover:#e3e0d8}
nav[data-app-navigation-rail]{width:51px;display:flex;flex-direction:column;align-items:center;padding-bottom:8px;background:#eae7de;flex:none}
.rail-top{flex:1}.w-9{width:36px}.flex{display:flex}.flex-col{flex-direction:column}.items-center{align-items:center}.rail-stack{gap:8px}.profile{width:100%}
.sidebar-item button,#help{display:grid;place-items:center;width:36px;height:36px;padding:0;border:0;background:transparent}.rounded-full{display:block;width:24px;height:24px;border-radius:50%;background:#afbeb0}
.sidebar-navigation{position:relative;display:flex;flex-direction:column;width:238px;min-width:0;min-height:0;overflow:hidden;background:#f1eee4;flex:none}.contents{display:contents}.sidebar-navigation nav{display:flex;flex:1;min-height:0;flex-direction:column;padding:8px}.sidebar-navigation [data-app-action-sidebar-scroll]{flex:1;min-height:0;overflow:auto}.list-item{height:31px}main{flex:1;min-width:0}
#native-menu,#profile-menu{position:fixed;inset:auto;width:260px;left:60px;top:100px;margin:0;padding:16px;background:var(--color-surface-elevated-secondary);color:var(--color-text)}#profile-menu{width:228px}
[hidden]{display:none!important}@media(max-width:400px){.sidebar-navigation{width:220px}}
</style></head><body><nav data-app-navigation-rail="true"><div class="rail-top"><button id="collapse">折叠</button><button id="menu-trigger" popovertarget="native-menu">菜单</button></div><div class="relative shrink-0 w-9"><div class="flex items-center flex-col rail-stack"><div class="flex items-center flex-col"><button id="help" type="button" aria-label="用量" aria-haspopup="menu" aria-controls="native-menu" aria-description="每周用量：剩余72%" popovertarget="native-menu"><svg viewBox="0 0 28 28"><path pathLength="100" d="M14 2a12 12 0 1 1 0 24a12 12 0 1 1 0-24" fill="none" stroke="currentColor"></path></svg></button></div><div class="flex profile"><div class="sidebar-item"><div><button id="profile" type="button" aria-haspopup="menu" aria-controls="profile-menu" aria-expanded="false" popovertarget="profile-menu"><span><span id="avatar" class="rounded-full"></span></span></button></div></div></div></div></div></nav><div class="sidebar-navigation"><div class="contents"><nav role="navigation"><div>项目</div><div data-app-action-sidebar-scroll>${Array.from({length:80},(_,i)=>`<div class="list-item">项目 ${i}</div>`).join('')}</div></nav><div class="absolute inset-x-0 bottom-0 z-20"></div></div></div><main id="chat"><button id="outside">正文</button></main><div id="native-menu" role="menu" aria-labelledby="help" popover="auto">原生菜单</div><div id="profile-menu" role="menu" aria-labelledby="profile" popover="auto">头像菜单</div><script>document.getElementById("profile-menu").addEventListener("beforetoggle",event=>document.getElementById("profile").setAttribute("aria-expanded",String(event.newState==="open")));document.getElementById('collapse').onclick=()=>document.querySelector('.sidebar-navigation').hidden=!document.querySelector('.sidebar-navigation').hidden;</script></body></html>`;
const officialPayload = () => ({planName:'plus',windows:[{label:'5h',usedPercent:28,resetAt:Date.now()/1000+9000},{label:'Weekly',usedPercent:63,resetAt:Date.now()/1000+302400}]});
let browser;
before(async()=>{browser=await chromium.launch({headless:true,channel:'msedge'});});
after(async()=>{await browser?.close();});
async function setup(page,data=officialPayload()) {
  await page.evaluate(data=>{
    __codexQuotaMode='account';__codexQuotaSessionScope='synthetic-session';
    __codexQuotaOfficialLoaded=true;
    __codexQuotaOfficialLastSuccessAt=Date.now();
    if(data)__codexQuotaOfficialPayload=data;
    globalThis.layoutScans=0;
    const all=document.querySelectorAll.bind(document);
    document.querySelectorAll=selector=>{if(selector==='nav[data-app-navigation-rail="true"]')layoutScans++;return all(selector)};
  },data);
  await page.evaluate(source);await settle(page);
}
async function pageFor(data=officialPayload(),viewport={width:1024,height:720},options={}) {
  const page=await browser.newPage({reducedMotion:'reduce',locale:'zh-CN',viewport,...options});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
  await page.setContent(shell);await setup(page,data);return page;
}
async function sharedPages(count=1,options={}) {
  const context=await browser.newContext({reducedMotion:'reduce',locale:'zh-CN',...options});
  await context.route('https://quota.test/**',route=>route.fulfill({contentType:'text/html; charset=utf-8',body:shell}));
  const pages=[];
  for(let i=0;i<count;i++){const page=await context.newPage();await page.goto('https://quota.test/');await setup(page,null);pages.push(page);}
  return {context,pages};
}
async function settle(page){await page.evaluate(()=>new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r))));await page.waitForTimeout(70);}
async function open(page){await page.locator('#codex-quota-trigger').click();await settle(page);}
async function collapse(page){await page.locator('.cq-local-close').click();await settle(page);}
async function update(page,data){await page.evaluate(data=>__codexQuotaUpdateOfficial(data,globalThis.__codexQuotaOfficialRequestId),data);}
async function close(page){assert.deepEqual(page.errors||[],[]);await page.close();}
async function geometry(page){return page.evaluate(()=>{const rect=id=>{const r=document.querySelector(id).getBoundingClientRect();return {top:r.top,bottom:r.bottom,left:r.left,right:r.right,width:r.width,height:r.height}};return {trigger:rect('#codex-quota-trigger'),avatar:rect('#avatar'),column:rect('.sidebar-navigation'),popup:rect('#codex-quota-popover'),rail:rect('[data-app-navigation-rail]'),help:rect('#help'),overflow:document.documentElement.scrollWidth>innerWidth}});}
async function finishAnimations(page){await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))));await page.waitForFunction(()=>!document.querySelector('.cq-shared-layer,#codex-quota-popover[data-cq-opening]'),null,{timeout:1200});for(let pass=0;pass<2;pass++){await page.evaluate(()=>{for(const el of document.querySelectorAll('#codex-quota-popover,#codex-quota-trigger'))for(const animation of el.getAnimations({subtree:true}))if(animation.effect.getComputedTiming().endTime!==Infinity)animation.finish();});await settle(page);}}
async function assertMotionClean(page){assert.deepEqual(await page.locator('#codex-quota-popover').evaluate(el=>({height:el.style.height,clip:el.style.clipPath,transform:el.style.transform,opacity:el.style.opacity,animations:el.getAnimations({subtree:true}).length,dirtyChildren:[...el.children].filter(child=>child.style.opacity||child.style.transform).map(child=>child.id),sharedLayers:document.querySelectorAll('.cq-shared-layer').length,hiddenEndpoints:document.querySelectorAll('[data-cq-shared-hidden]').length})),{height:'',clip:'',transform:'',opacity:'',animations:0,dirtyChildren:[],sharedLayers:0,hiddenEndpoints:0});}


const localUsagePayload=(range,overrides={})=>{
  const models=[{model:'gpt-6-astra',inputTokens:4000000,cachedInputTokens:3000000,outputTokens:380000,totalTokens:4380000},
    {model:'gpt-6.1-sol',inputTokens:23000000,cachedInputTokens:22000000,outputTokens:540000,totalTokens:23540000},
    {model:'gpt-6-sol',inputTokens:1200,cachedInputTokens:1000,outputTokens:300,totalTokens:1500}];
  const data={...range,models,eventCount:3,partial:false,hasLogs:true,issues:[],reference:{planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'ok',models:{'gpt-6-astra':438000000,'gpt-6.1-sol':2354000000},lastSuccessAt:'2026-10-28T00:00:00Z',nextCheckAt:'2026-10-29T00:00:00Z'},...overrides};
  if(!Object.hasOwn(overrides,'daily'))data.daily=data.eventCount||data.partial||data.issues.length?[{date:range.end,models:data.models,eventCount:data.eventCount,partial:data.partial,issues:data.issues}]:[];
  if(!Object.hasOwn(overrides,'interval'))data.interval={start:range.intervalStart,end:range.intervalEnd,local:{start:range.start,end:range.end,models:data.models,eventCount:data.eventCount,partial:data.partial,hasLogs:data.hasLogs,issues:data.issues,daily:data.daily},account:{status:'insufficient_history',usedPercent:null,sampledStartAt:null,sampledEndAt:null,coverageStartAt:null,coverageEndAt:null}};
  return data;
};
async function localUsageRequest(page){return page.evaluate(()=>({range:globalThis.__codexQuotaLocalUsageRange,id:globalThis.__codexQuotaLocalUsageTestRequestId}));}
async function showLocalUsage(page){await page.evaluate(()=>{const info=console.info;console.info=(...args)=>{if(args[0]==='__codexQuotaLocalUsageRequest__')globalThis.__codexQuotaLocalUsageTestRequestId=args[1];info.apply(console,args);};});await open(page);await settle(page);}
async function updateLocalUsage(page,data,id){await page.evaluate(({data,id})=>__codexQuotaUpdateLocalUsage(data,id),{data,id});await settle(page);}
async function fillInterval(form,start,end){for(const [name,value]of[['intervalStart',start],['intervalEnd',end]]){const [date,time]=value.split(/[ T]/);await form.locator(`[name=${name}]`).fill(date);await form.locator(`[name=${name}Time]`).fill(time);}}
async function applyCustom(page,start='2026-10-01 00:00:00',end='2026-10-14 23:59:59'){await page.locator('[data-period=custom]').click();const form=page.locator('.cq-interval-controls');await fillInterval(form,start,end);await form.locator('[type=submit]').click();await settle(page);return localUsageRequest(page);}
async function customDailyRange(page){await showLocalUsage(page);return applyCustom(page);}
async function openReferences(page){await page.locator('.cq-settings-button').click();await page.locator('[data-settings=tools]').click();const ref=page.locator('.cq-local-reference');if(!await ref.evaluate(el=>el.open))await ref.locator(':scope > summary').click();return ref;}
const dailyChartPayload=range=>{
  const a={model:'gpt-6.1-sol',inputTokens:1000000,cachedInputTokens:500000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:100000,totalTokens:1100000};
  const b={...a,inputTokens:2000000,cachedInputTokens:1000000,outputTokens:200000,totalTokens:2200000};
  const issue={code:'SOURCE_UNCONFIRMED',count:1,missingTokens:900,affectsTotals:true,dateUnknown:false};
  return localUsagePayload(range,{models:[{...a,inputTokens:3000000,cachedInputTokens:1500000,outputTokens:300000,totalTokens:3300000}],eventCount:2,partial:true,issues:[issue],daily:[{date:'2026-10-01',models:[a],eventCount:1,partial:false,issues:[]},{date:'2026-10-02',models:[b],eventCount:1,partial:false,issues:[]},{date:'2026-10-04',models:[],eventCount:0,partial:true,issues:[issue]}]});
};

test('preview grid separates the primary estimate, account readout and visible usage groups',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);const data=localUsagePayload(range);
  await updateLocalUsage(page,data,id);
  assert.equal(await page.locator('.cq-local-tabs,[role=tablist],.cq-local-page,.cq-local-dates').count(),0);
  assert.equal(await page.locator('[data-period]').count(),4);assert.match(await page.locator('.cq-range-dates').innerText(),/^今日 · /);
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
  assert.deepEqual(layout,{font:'31px',weight:'600',alignment:'start',sharedLeft:true,inset:16});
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

test('conversation totals are on demand, anchored to the title and discard stale views',async()=>{
 const page=await pageFor(officialPayload(),{width:1024,height:720},{deviceScaleFactor:1.25});try{
  await page.evaluate(()=>{
   const info=console.info;globalThis.conversationRequests=[];globalThis.officialRequests=0;
   console.info=(...args)=>{
    if(args[0]==='__codexQuotaTurnUsageRequest__')conversationRequests.push({id:args[1],query:structuredClone(__codexQuotaTurnUsageQuery)});
    if(args[0]==='__codexQuotaOfficialRequest__')officialRequests++;
    info.apply(console,args);
   };
   document.querySelector('#chat').innerHTML=`<header data-app-shell-header-toolbar="true" class="flex items-center">
    <span class="text-conversation-title" style="min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">当前对话</span>
   </header><div data-content-search-turn-key="other-panel"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>
   <div data-thread-find-target style="position:absolute;top:1200px"><div data-content-search-turn-key="root-two" style="display:contents">历史轮次</div></div>`;
  });
  await page.waitForFunction(()=>conversationRequests.length===1);
  const first=await page.evaluate(()=>conversationRequests[0]);
  assert.deepEqual(first.query.turnIds,['other-panel']);
  await page.evaluate(id=>__codexQuotaUpdateTurnUsage({turns:[]},id),first.id);
  const trigger=page.locator('.text-conversation-title + #cq-conversation-trigger'),output=page.locator('#cq-conversation-total');
  assert.equal(await trigger.innerText(),'累计用量');
  assert.equal(await output.isVisible(),false);
  assert.equal(await page.evaluate(()=>conversationRequests.filter(x=>x.query.conversationTurnIds).length),0);
  await trigger.press('Enter');
  await page.waitForFunction(()=>conversationRequests.some(x=>x.query.conversationTurnIds));
  const request=await page.evaluate(()=>conversationRequests.find(x=>x.query.conversationTurnIds));
  assert.deepEqual(request.query.conversationTurnIds,['root-two']);
  const model={model:'gpt-6.2-sol',inputTokens:1000000,cachedInputTokens:0,outputTokens:100000,totalTokens:1100000};
  const reference={status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6.2-sol':100000000},apiModels:{'gpt-6.2-sol':200}};
  const result={reference,conversation:{eventCount:3,partial:true,models:[model],issues:[]}};
  await page.evaluate(({result,id})=>__codexQuotaUpdateTurnUsage(result,id),{result,id:request.id});
  assert.deepEqual(await output.locator('dt').allTextContents(),['周额度估算','Token','API 等值']);
  assert.deepEqual(await output.locator('dd').allTextContents(),['≈ 1.1–1.5%','110万','≈ $3.00']);
  assert.equal(await output.locator('dl').evaluate(el=>getComputedStyle(el).borderRadius),'10px');
  assert.equal(await output.locator('p').textContent(),'统计不完整');
  const details=await output.locator('dl > div:not(.cq-conversation-estimate) dd').evaluateAll(nodes=>nodes.map(node=>node.getBoundingClientRect().right));
  assert.ok(Math.abs(details[0]-details[1])<1,'detail values share a right edge');
  assert.match(await trigger.innerText(),/1\.1.*1\.5%/);
  const anchor=await trigger.boundingBox(), popup=await output.boundingBox();
  assert.ok(Math.abs(popup.x-anchor.x)<1 && popup.y>=anchor.y+anchor.height);
  await page.setViewportSize({width:390,height:600});
  const narrow=await output.boundingBox();
  assert.ok(narrow.x>=11 && narrow.x+narrow.width<=379 && narrow.y+narrow.height<=600);
  assert.equal(await page.evaluate(()=>officialRequests),0);
  await page.keyboard.press('Escape');
  assert.equal(await output.isVisible(),false);
  assert.match(await trigger.innerText(),/%/);
  assert.equal(await page.evaluate(()=>conversationRequests.filter(x=>x.query.conversationTurnIds).length),1);
  await trigger.click();
  await page.waitForFunction(()=>conversationRequests.filter(x=>x.query.conversationTurnIds).length===2);
  const stale=await page.evaluate(()=>conversationRequests.filter(x=>x.query.conversationTurnIds)[1].id);
  await page.evaluate(({result,id})=>{
   document.querySelector('.text-conversation-title').firstChild.data='另一个对话';
   __codexQuotaUpdateTurnUsage(result,id);
  },{result,id:stale});
  await page.waitForFunction(()=>document.querySelector('#cq-conversation-trigger').textContent==='累计用量');
  assert.equal(await output.isVisible(),false);
  assert.equal(await output.textContent(),'');
  assert.equal(await page.evaluate(()=>conversationRequests.filter(x=>x.query.conversationTurnIds).length),2);
  await page.evaluate(()=>{
   document.querySelector('[data-thread-find-target]').innerHTML=Array.from({length:51},(_,i)=>
    `<div data-content-search-turn-key="history-${i}">历史轮次</div>`).join('');
  });
  await trigger.click();
  await page.waitForFunction(()=>conversationRequests.filter(x=>x.query.conversationTurnIds).length===3);
  const long=await page.evaluate(()=>conversationRequests.filter(x=>x.query.conversationTurnIds).at(-1));
  assert.deepEqual(long.query.conversationTurnIds,Array.from({length:50},(_,i)=>`history-${i+1}`));
  const complete={reference,conversation:{...result.conversation,eventCount:51,partial:false,models:[
   {...model,inputTokens:5000000,outputTokens:500000,totalTokens:5500000},
  ]}};
  await page.evaluate(({complete,id})=>__codexQuotaUpdateTurnUsage(complete,id),{complete,id:long.id});
  assert.equal(await output.locator('dd').nth(1).textContent(),'550万');
  assert.equal(await output.locator('p').count(),0,'the anchors identify the conversation; the helper supplies its total');
 }finally{await close(page);}
});

test('today and week produce one exact local-time range and refresh advances only that range',async()=>{
 const page=await pageFor(officialPayload(),{width:1024,height:800},{timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});await showLocalUsage(page);let r=await localUsageRequest(page);
  assert.equal(r.range.start,'2026-11-04');assert.equal(r.range.end,'2026-11-04');assert.equal(r.range.intervalStart,'2026-11-03T16:00:00.000Z');
  assert.ok(Math.abs(Date.parse(r.range.intervalEnd)-Date.parse('2026-11-04T04:30:00Z'))<1000);
  await updateLocalUsage(page,localUsagePayload(r.range),r.id);await page.locator('[data-period=week]').click();r=await localUsageRequest(page);
  assert.equal(r.range.start,'2026-11-02');assert.equal(r.range.intervalStart,'2026-11-01T16:00:00.000Z');assert.equal(r.range.end,'2026-11-04');
  await updateLocalUsage(page,localUsagePayload(r.range),r.id);await page.clock.runFor(2000);await page.locator('.cq-local-refresh').click();const next=await localUsageRequest(page);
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
  assert.equal(await page.locator('[data-period=week]').getAttribute('aria-pressed'),'true');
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
  assert.equal(await custom.getAttribute('aria-pressed'),'true');
  assert.equal(await result.isVisible(),false,'the previous range stays hidden during a different custom query');
  await updateLocalUsage(page,localUsagePayload(request.range),request.id);assert.match(await page.locator('.cq-local-interval-range').getAttribute('title'),/2026-10-01/);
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
  const bad=localUsagePayload(current.range);bad.interval.end=old.range.intervalEnd;await updateLocalUsage(page,bad,current.id);assert.equal(await page.locator('.cq-local-total strong').textContent(),value);assert.match(await page.locator('.cq-local-status').innerText(),/读取失败/);
 }finally{await close(page);}
});

test('primary estimates, totals and daily bars use the exact interval rather than outer full-day summaries',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);let {range,id}=await applyCustom(page);const data=dailyChartPayload(range);
  data.models=[{model:'gpt-6.1-sol',inputTokens:990000000,cachedInputTokens:0,outputTokens:10000000,totalTokens:1000000000}];data.daily=[{date:range.end,models:data.models,eventCount:2,partial:true,issues:data.issues}];
  await updateLocalUsage(page,data,id);assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'3,300,000 token');await page.locator('.cq-local-chart-nav button').first().click();assert.equal(await page.locator('.cq-local-day[data-date="2026-10-02"]').count(),1);
  const current=await page.locator('.cq-local-total strong').textContent();const broken=dailyChartPayload(range);broken.interval.local.daily[0].models=[{...broken.interval.local.daily[0].models[0],outputTokens:1,totalTokens:1000001}];
  await updateLocalUsage(page,broken,id);assert.equal(await page.locator('.cq-local-total strong').textContent(),current);assert.match(await page.locator('.cq-local-status').innerText(),/读取失败/);
 }finally{await close(page);}
});

test('dual Token and API reference estimates preserve same-model envelopes, partial coverage and actual zero',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',lastSuccessAt:null,referenceSnapshotAt:'2026-10-30',models:{'gpt-6-astra':849560154},apiModels:{'gpt-6-astra':1313.419998084}};
  const astra={model:'gpt-6-astra',inputTokens:1000000,cachedInputTokens:1000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const set=async(models,ref=reference)=>updateLocalUsage(page,localUsagePayload(range,{models,eventCount:1,reference:ref}),id);
  await set([astra]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0.08.*0.12/);
  await set([{...astra,cachedInputTokens:0}]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0.12.*0.76/);
  await set([astra,{...astra,model:'unknown-model'}]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0.08.*0.12/);assert.match(await page.locator('.cq-local-primary-estimate').getAttribute('title'),/1 \/ 2 个模型可估算/);assert.equal(await page.locator('.cq-local-primary-estimate .cq-local-partial').allTextContents().then(a=>a.some(x=>x.includes('部分统计'))),false);
  await set([{...astra,inputTokens:0,cachedInputTokens:0,totalTokens:0}]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0/);
  await set([{...astra,model:'unknown-model'}]);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);
 }finally{await close(page);}
});

test('other priced models use both API reference anchors without counting unknown models',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',models:{'gpt-6-astra':10000000,'gpt-6.1-sol':20000000},apiModels:{'gpt-6-astra':100,'gpt-6.1-sol':200}};
  const terra={model:'gpt-6.1-terra',inputTokens:1000000,cachedInputTokens:0,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const astra={...terra,model:'gpt-6-astra',cachedInputTokens:1000000};
  const set=async(models,ref=reference)=>updateLocalUsage(page,localUsagePayload(range,{models,eventCount:1,reference:ref}),id);
  await set([terra]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0.5.*1%/);
  assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').innerText(),/间接估算/);
  assert.match(await page.locator('.cq-local-method-note').textContent(),/间接估算/);
  await set([astra,terra]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/1.5.*11%/);
  const review={...terra,model:'codex-auto-review'};
  await set([terra,review]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0.5.*1%/);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').innerText(),/个模型可估算/);
  assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'2,000,000 token');
  await set([review]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);assert.match(await page.locator('.cq-local-primary-estimate').getAttribute('title'),/审核不占周额度/);
  assert.match(await page.locator('.cq-local-cost').innerText(),/未计价/);
  await set([review,{...terra,model:'unknown-model'}]);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);
  await set([terra],{...reference,apiModels:{'gpt-6-astra':100}});assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);
 }finally{await close(page)}
});

test('6.2 uses Standard API prices and the matching predecessor until a direct reference is available',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',models:{'gpt-6-astra':10000000,'gpt-6.1-sol':20000000},apiModels:{'gpt-6-astra':1000,'gpt-6.1-sol':200}};
  const astra={model:'gpt-6.2-astra',inputTokens:3000000,cachedInputTokens:1000000,cacheWriteInputTokens:1000000,cacheWriteKnown:true,outputTokens:1000000,totalTokens:4000000};
  const sol={model:'gpt-6.2-sol',inputTokens:1000000,cachedInputTokens:0,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const set=(models,ref=reference)=>updateLocalUsage(page,localUsagePayload(range,{models,eventCount:models.length,reference:ref}),id);
  const estimate=page.locator('.cq-local-primary-estimate');
  await set([astra,sol]);
  assert.equal(await estimate.textContent(),'≈ 6.84–7.84%');
  assert.match(await page.locator('.cq-local-cost > span:first-child').textContent(),/60\.40.*70\.40/);
  assert.match(await page.locator('.cq-local-method-note').textContent(),/间接估算/);
  await set([sol],{...reference,apiModels:{'gpt-6.1-sol':200}});
  assert.equal(await estimate.textContent(),'≈ 1%','a matching reference is enough');
  await set([astra],{...reference,apiModels:{'gpt-6.1-sol':200}});
  assert.equal(await estimate.textContent(),'—','the Sol reference cannot replace the Astra reference');
  await set([astra],{...reference,models:{...reference.models,[astra.model]:20000000},apiModels:{...reference.apiModels,[astra.model]:500}});
  assert.equal(await estimate.textContent(),'≈ 11.68–20%');
  assert.equal(await page.locator('.cq-local-method-note').count(),0);
 }finally{await close(page);}
});

test('long dual-estimate ranges stay aligned when the viewport narrows the popup',async()=>{
 const page=await pageFor(officialPayload(),{width:252,height:800});try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const model={model:'gpt-6-astra',inputTokens:1000000,cachedInputTokens:1000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const data=localUsagePayload(range,{models:[model],eventCount:1,reference:{planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',models:{'gpt-6-astra':1000000/1.0614},apiModels:{'gpt-6-astra':1/2.0909}}});
  await updateLocalUsage(page,data,id);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/106\.14.*209\.09/);
  assert.equal(await page.locator('.cq-local-primary-estimate').evaluate(el=>getComputedStyle(el).fontSize),'31px');
  assert.ok(Math.abs((await geometry(page)).popup.width-228)<1);

  const primary=await page.locator('.cq-local-primary-estimate, .cq-local-highlight-metrics strong').evaluateAll(nodes=>nodes.map(node=>{const r=node.getBoundingClientRect(),p=node.parentElement.getBoundingClientRect();return {text:node.textContent,width:node.clientWidth,scrollWidth:node.scrollWidth,left:r.left,right:r.right,parentLeft:p.left,parentRight:p.right}}));
  for(const metric of primary)assert.ok(metric.scrollWidth<=metric.width+1&&metric.left>=metric.parentLeft-1&&metric.right<=metric.parentRight+1,JSON.stringify(metric));
  data.reference={...data.reference,models:{'gpt-6-astra':1000000/11.844},apiModels:{'gpt-6-astra':1/12.765}};
  await updateLocalUsage(page,data,id);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/1,184\.4.*1,276\.5/);
  assert.equal(await page.locator('.cq-local-primary-estimate').evaluate(node=>node.scrollWidth<=node.clientWidth+1),true,'four-digit ranges wrap at the bound without horizontal overflow');

 }finally{await close(page);}
});

test('account sampling shows one compact readout and preserves missing and partial semantics',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:720},{deviceScaleFactor:1.25});try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const data=localUsagePayload(range);
  const segment={startAt:range.intervalStart,endAt:range.intervalEnd,usedPercent:0};
  const sample={sampledStartAt:segment.startAt,sampledEndAt:segment.endAt};
  const row=page.locator('.cq-local-recent-account');
  for(const [account,measured] of [
    [{...sample,status:'ok',usedPercent:0},true],
    [{...sample,status:'partial',usedPercent:0,crossReset:true,hasGaps:true,segments:[segment]},true],
    [{...sample,status:'partial',usedPercent:0,crossReset:false,hasGaps:true,segments:[segment]},true],
    [{...sample,status:'partial',usedPercent:4,crossReset:true,segments:[segment]},false],
    [{status:'reset',usedPercent:null,crossReset:true},false],
    [{status:'insufficient_history',usedPercent:null},false],
    [undefined,false]
  ]){
    data.interval.account=account;
    await updateLocalUsage(page,data,id);
    assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/2%/);
    assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'27,921,500 token');
    const coverage=page.locator('.cq-account-coverage');
    assert.equal(await row.count(),Number(measured));
    assert.equal(await coverage.count(),Number(measured));
    if(measured){
      assert.equal(await row.innerText(),'实测 0%');
      assert.equal(await coverage.isVisible(),false);
      await row.press('Enter');
      assert.equal(await coverage.isVisible(),true);
      assert.match(await coverage.innerText(),/采样首末时间[\s\S]*含其他设备/);
      if(account.hasGaps)assert.match(await coverage.innerText(),/部分.*采样有间断/);
      if(account.crossReset)assert.match(await coverage.innerText(),/跨周期.*计入 1 段/);
      const boxes=await row.evaluate(el=>{
        const pill=el.getBoundingClientRect(), range=el.closest('.cq-local-recent').querySelector('.cq-range-dates').getBoundingClientRect();
        return {overlap:range.right>pill.left, offset:Math.abs((pill.top+pill.height/2)-(range.top+range.height/2))};
      });
      assert.equal(boxes.overlap,false);
      assert.ok(boxes.offset<2,JSON.stringify(boxes));
      await row.press('Space');
      assert.equal(await coverage.isVisible(),false);
    }
    const lines=await page.locator('.cq-local-highlight-metrics > span').evaluateAll(nodes=>new Set(nodes.map(node=>node.getBoundingClientRect().top)).size);
    assert.equal(lines,1,'token and API equivalents fit together');
  }
  const boundary=Date.parse(segment.startAt)+(Date.parse(segment.endAt)-Date.parse(segment.startAt))/2;
  const segments=[{...segment,endAt:new Date(boundary-60000).toISOString(),usedPercent:3},{...segment,startAt:new Date(boundary+60000).toISOString(),usedPercent:2}];
  data.interval.account={...sample,status:'partial',crossReset:true,resetAdjusted:true,usedPercent:5,segments};
  await updateLocalUsage(page,data,id);
  assert.equal(await row.innerText(),'实测 +5%');
  assert.match(await page.locator('.cq-account-coverage').textContent(),/跨周期.*计入 2 段.*部分/);
  assert.equal(await row.locator('summary, details').count(),0);
  data.interval.account.segments[1].startAt=segments[0].startAt;
  await updateLocalUsage(page,data,id);
  assert.equal(await row.count(),0);
 }finally{await close(page);}
});

test('local log quota is a dated observation independent of account sampling', async () => {
 const page = await pageFor(officialPayload(), {width: 390, height: 800});
 try {
  await showLocalUsage(page);
  const {range, id} = await applyCustom(page);
  const data = localUsagePayload(range);
  const logQuota = {firstAt: range.intervalStart, lastAt: range.intervalEnd, latestUsedPercent: 0};
  data.interval.logQuota = logQuota;
  await updateLocalUsage(page, data, id);
  const log = page.locator('.cq-local-log-quota');
  await page.locator('.cq-local-highlights').click();
  assert.equal(await log.isVisible(),true);
  assert.match(await log.innerText(), /日志末次记录[\s\S]*周已用 0%[\s\S]*账号未核验/);
  assert.equal(await page.locator('#cq-local-usage').evaluate(n => n.scrollWidth <= n.clientWidth + 1), true);
  logQuota.latestUsedPercent = null;
  await updateLocalUsage(page, data, id);
  assert.equal(await log.locator('strong').innerText(), '—');
  assert.match(await log.innerText(), /读数不一致/);
  logQuota.lastAt = new Date(Date.parse(range.intervalEnd) + 1000).toISOString();
  await updateLocalUsage(page, data, id);
  assert.equal(await log.count(), 0);
 } finally { await close(page); }
});

test('first read shows a skeleton, retry is explicit and later loading retains the prior applied range',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);let r=await localUsageRequest(page);assert.equal(await page.locator('.cq-local-skeleton').isVisible(),true);
  await updateLocalUsage(page,{errorCode:'TIMEOUT'},r.id);assert.equal(await page.locator('.cq-local-skeleton').count(),0);assert.match(await page.locator('.cq-local-placeholder').innerText(),/暂不可用/);
  await page.locator('.cq-local-placeholder').getByRole('button',{name:'重试',exact:true}).click();r=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(r.range),r.id);
  const label=await page.locator('.cq-local-interval-range').getAttribute('title');await page.locator('[data-period=week]').click();const next=await localUsageRequest(page);assert.notEqual(next.id,r.id);assert.equal(await page.locator('.cq-local-interval-range').getAttribute('title'),label);assert.equal(await page.locator('.cq-local-skeleton').count(),0);
 }finally{await close(page);}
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
    ['rgb(199, 199, 204)','rgb(39, 39, 42)','rgb(142, 142, 147)']);
  assert.equal(await page.locator('.cq-local-composition-track:visible').count(),1);
  assert.match(await page.locator('.cq-local-composition-track').getAttribute('aria-description'),/缓存命中 .*25,001,000/);
  assert.equal(await page.locator('.cq-local-model').count(),3);assert.equal(await page.locator('.cq-local-model-share').count(),0);assert.equal(await page.locator('.cq-local-model-track[role=meter]').count(),3);
  await page.locator('.cq-local-usage-details > summary').click();await updateLocalUsage(page,localUsagePayload(range),id);
  assert.equal(await page.locator('.cq-local-usage-details').evaluate(el=>el.open),false);assert.equal(await page.locator('.cq-local-models').isVisible(),false);
  assert.equal((await localUsageRequest(page)).id,id);
 }finally{await close(page);}
});

test('reference selection lives in settings, preserves the selected exact range and stays singular through replies',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{const info=console.info;globalThis.__officialTests=[];console.info=(...args)=>{if(args[0]==='__codexQuotaOfficialRequest__')__officialTests.push(args[1]);info.apply(console,args);};});
  await showLocalUsage(page);let {range,id}=await localUsageRequest(page);const ref={planName:'pro',selectedPlan:null,status:'needs_plan',models:null,apiModels:null};
  await updateLocalUsage(page,localUsagePayload(range,{reference:ref}),id);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').innerText(),/0%/);
  await page.locator('.cq-choose-reference').click();
  const plan=page.locator('.cq-local-reference-plan');
  assert.equal(await plan.evaluate(el=>el===document.activeElement),true);
  assert.equal(await page.locator('#cq-settings .cq-local-reference').count(),1);
  await plan.selectOption('pro200-current');
  const catalog=await localUsageRequest(page);
  assert.equal(catalog.range.referencePlan,'pro200-current');
  assert.equal(catalog.range.saveReferencePlan,true);
  const model='gpt-6.2-astra';
  const sample={model,inputTokens:1000000,cachedInputTokens:1000000,outputTokens:0,totalTokens:1000000,cacheWriteKnown:true};
  const directReference={...ref,selectedPlan:'pro200-current',referenceKind:'current',status:'ok',models:{[model]:100000000},apiModels:{[model]:100}};
  await updateLocalUsage(page,localUsagePayload(catalog.range,{models:[sample],eventCount:1,reference:directReference}),catalog.id);
  assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0\.4–1%/);
  assert.equal(await page.locator('.cq-local-method-note').count(),0);
  await page.locator('.cq-local-reference-plan').selectOption('pro200');const next=await localUsageRequest(page);assert.equal(next.range.referencePlan,'pro200');assert.equal(next.range.intervalStart,range.intervalStart);
  for(let i=0;i<3;i++)await updateLocalUsage(page,localUsagePayload(next.range),next.id);assert.equal(await page.locator('.cq-local-estimate-methods').count(),1);
  const changed=localUsagePayload(next.range,{models:[{model:'gpt-6-astra',inputTokens:1000000,cachedInputTokens:1000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000}],eventCount:1});
  await updateLocalUsage(page,changed,next.id);
  const assertInside=frames=>{for(const frame of frames)assert.ok(frame.left>=11&&frame.top>=11&&frame.right<=1013&&frame.bottom<=709,JSON.stringify(frame));};
  assertInside([(await geometry(page)).popup]);await page.emulateMedia({reducedMotion:'no-preference'});await finishAnimations(page);
  const toggle=async(selector,rapid=false)=>{
   const sample=await page.locator(selector).evaluate(async(summary,rapid)=>{
    const popup=document.getElementById('codex-quota-popover'),frames=[];
    for(let i=0;i<20;i++){
     if(i===0||rapid&&(i===2||i===4))summary.click();
     const r=popup.getBoundingClientRect();frames.push({left:r.left,right:r.right,top:r.top,bottom:r.bottom,animations:popup.getAnimations({subtree:true}).length});
     await new Promise(requestAnimationFrame);
    }
    return frames;
   },rapid);
   assert.ok(sample[0].animations>0,'settings disclosures must animate');assertInside(sample);await finishAnimations(page);await assertMotionClean(page);
  };
  await page.locator('[data-settings=tools]').click();await finishAnimations(page);
  await page.locator('.cq-local-reference > summary').click();await finishAnimations(page);
  const referenceSummary='#cq-settings .cq-local-reference > summary',methodsSummary='#cq-settings .cq-local-estimate-methods > summary';
  await toggle(referenceSummary);assert.equal(await page.locator('.cq-local-reference').evaluate(el=>el.open),false);
  await toggle(referenceSummary);await toggle(methodsSummary);await toggle(methodsSummary,true);assert.equal(await page.locator('.cq-local-estimate-methods').evaluate(el=>el.open),false);
  await toggle(referenceSummary,true);assert.equal(await page.locator('.cq-local-reference').evaluate(el=>el.open),false);
  assert.equal(await page.locator('#cq-settings .cq-local-detail-body[aria-hidden=true]').count(),0);
  await page.locator('#cq-settings header button').click();await finishAnimations(page);assert.equal(await page.locator('.cq-local-reference').isVisible(),false);
  assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0\.23/);
  assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'1,000,000 token');assert.match(await page.locator('.cq-local-cost > span:first-child').textContent(),/1\.00/);
  assert.equal(await page.locator('.cq-local-reference').count(),1);assert.equal(await page.evaluate(()=>__officialTests.length),0);
  await page.locator('.cq-settings-button').click();await finishAnimations(page);assert.equal(await page.locator('#cq-settings .cq-local-reference').count(),1);
  await page.evaluate(()=>document.getElementById('codex-quota-popover').hidePopover());await finishAnimations(page);await open(page);await finishAnimations(page);
  assert.equal(await page.locator('.cq-local-reference').count(),1);assert.equal(await page.locator('#cq-local-usage .cq-local-reference').count(),1);assert.equal(await page.locator('.cq-local-reference').isVisible(),false);
  await page.locator('.cq-local-refresh').click();const reopened=await localUsageRequest(page);
  const afterClose=localUsagePayload(reopened.range,{models:[{model:'gpt-6-astra',inputTokens:2000000,cachedInputTokens:2000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:2000000}],eventCount:1});
  await updateLocalUsage(page,afterClose,reopened.id);await finishAnimations(page);
  assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0\.46/);
  assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'2,000,000 token');assert.match(await page.locator('.cq-local-cost > span:first-child').textContent(),/2\.00/);assert.equal(await page.locator('.cq-local-reference').count(),1);assert.equal(await page.evaluate(()=>__officialTests.length),0);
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
  assert.ok(Math.abs(layout.leftInset-14)<=1&&Math.abs(layout.rightInset-14)<=1,JSON.stringify({dark,...layout}));assert.equal(layout.columns.length,7);assert.ok(layout.columns.every(columns=>columns===7));assert.equal(layout.cells.length,42);assert.ok(layout.overflow<=1);
  for(const cell of layout.cells)assert.ok(cell.width>0&&cell.height>0&&cell.left>=bounds.x-1&&cell.right<=bounds.x+bounds.width+1&&cell.top>=bounds.y-1&&cell.bottom<=bounds.y+bounds.height+1,JSON.stringify({dark,cell,bounds}));
  console.log(JSON.stringify({calendarGeometry:{dark,leftInset:layout.leftInset,rightInset:layout.rightInset,rows:layout.columns.length,cells:layout.cells.length,overflow:layout.overflow}}));

  await page.keyboard.press('Escape');assert.equal(await page.locator('.cq-local-calendar').isVisible(),false);assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),true);
 }finally{await close(page);}}
});

test('fold animations reverse on the visible frame and leave no layers after closing or reinjection',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:720},{reducedMotion:'no-preference'});try{
  await showLocalUsage(page);const r=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(r.range),r.id);await finishAnimations(page);
  await page.locator('.cq-local-usage-details > summary').click();await finishAnimations(page);
  const summary=page.locator('.cq-local-usage-details > summary');await summary.click();await page.waitForTimeout(40);await summary.click();await page.waitForTimeout(30);await summary.click();await finishAnimations(page);
  assert.equal(await page.locator('.cq-local-usage-group .cq-local-composition-values').isVisible(),false);await summary.press('Enter');await finishAnimations(page);
  assert.equal(await page.locator('.cq-local-usage-group .cq-local-composition-values').isVisible(),true);
  await collapse(page);await finishAnimations(page);await assertMotionClean(page);
  await page.evaluate(source);await settle(page);assert.equal(await page.locator('#codex-quota-trigger').count(),1);assert.equal(await page.locator('.cq-shared-layer,.cq-shared-surface').count(),0);
 }finally{await close(page);}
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
  await updateLocalUsage(page,{errorCode:'LOCAL_USAGE_UNAVAILABLE'},id);assert.equal(await page.locator('.cq-local-status').innerText(),'读取失败，显示上次结果');assert.match(await page.locator('.cq-local-primary-estimate').innerText(),/2/);
  await updateLocalUsage(page,localUsagePayload(range,{models:[{model:'gpt-6-astra',inputTokens:1,cachedInputTokens:0,outputTokens:0,totalTokens:1}]}),id);assert.match(await page.locator('.cq-local-primary-estimate').innerText(),/<0\.01/);
  await page.evaluate(()=>__codexQuotaResetSession());assert.equal(await page.locator('#cq-local-usage').count(),0);await updateLocalUsage(page,localUsagePayload(range),id);assert.equal(await page.locator('#cq-local-usage').count(),0);
 }finally{await close(page);}
});

test('API equivalent retains cache-read/write ranges, rejects inconsistent counts and explains unpriced models',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const row={model:'gpt-6.1-sol',inputTokens:2000000,cachedInputTokens:1000000,cacheWriteInputTokens:500000,cacheWriteKnown:true,outputTokens:100000,totalTokens:2100000};
  await updateLocalUsage(page,localUsagePayload(range,{models:[row],partial:true,issues:[{code:'SOURCE_UNCONFIRMED',count:2,missingTokens:12345,affectsTotals:true,dateUnknown:false}]}),id);
  assert.match(await page.locator('.cq-local-cost > span:first-child').textContent(),/\$3\.35.*\$4\.60/);assert.equal(await page.locator('.cq-local-status').innerText(),'统计不完整');assert.match(await page.locator('.cq-local-status').getAttribute('title'),/来源未确认 2/);
  assert.equal(await page.locator('.cq-local-primary-estimate').getAttribute('title'),'统计不完整');
  assert.equal(await page.locator('.cq-local-status[data-cq-quiet]').count(),1);
  await page.locator('.cq-local-highlights').click();
  await page.locator('.cq-local-issues summary').click();assert.match(await page.locator('.cq-local-issues').innerText(),/12,345 token/);
  await updateLocalUsage(page,localUsagePayload(range,{models:[{...row,cacheWriteKnown:false}]}),id);await openReferences(page);assert.match(await page.locator('.cq-local-api-reference').innerText(),/写缓存计数不完整/);await page.locator('#cq-settings header button').click();
  await updateLocalUsage(page,localUsagePayload(range,{models:[{...row,cacheWriteInputTokens:1500000}]}),id);assert.match(await page.locator('.cq-local-status').innerText(),/读取失败/);
  await updateLocalUsage(page,localUsagePayload(range,{models:[{...row,model:'unknown-model'}]}),id);assert.match(await page.locator('.cq-local-cost').innerText(),/未计价/);assert.equal(await page.locator('.cq-local-models .cq-local-excluded').count(),0);
  await openReferences(page);assert.match(await page.locator('.cq-local-weekly-reference .cq-local-excluded').textContent(),/无周参考/);assert.match(await page.locator('.cq-local-api-reference .cq-local-excluded').textContent(),/未计价/);
 }finally{await close(page);}
});

test('local Standard credit equivalents stay separate from account charges and weekly sampling',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const astra={model:'gpt-6.2-astra',inputTokens:2000000,cachedInputTokens:1000000,cacheWriteInputTokens:500000,cacheWriteKnown:true,outputTokens:100000,totalTokens:2100000};
  const sol={...astra,model:'gpt-6.2-sol',cacheWriteInputTokens:0,cacheWriteKnown:false};
  const review={...astra,model:'codex-auto-review'};
  const unpriced={...astra,model:'unknown-model'};
  const rows=page.locator('.cq-local-credit-row');
  const render=async(models,partial=false)=>{
    const data=localUsagePayload(range,{models,partial,eventCount:models.length});
    data.interval.account={status:'ok',usedPercent:2,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
    await updateLocalUsage(page,data,id);
  };
  for(const [models,partial,expected] of [
    [[astra,sol,review],false,'≈ 387.5'], [[astra,unpriced],false,'≈ 310（部分）'],
    [[astra],true,'≈ 310（部分）'], [[review],false,'≈ 0'], [[unpriced],false,'未计价'],
  ]){
    await render(models,partial);
    const details=page.locator('.cq-local-highlights');
    if (!await rows.first().isVisible()) await details.click();
    assert.equal(await rows.locator('a').innerText(), '折算 '+expected+' Credits');
    assert.match(await rows.locator('a').getAttribute('title'),/查看账号实扣明细/);
    assert.equal(await page.locator('.cq-local-recent-account').innerText(),'实测 +2%');
  }
  const link=rows.locator('.cq-official-usage-link');
  const officialUsage='https://chatgpt.com/codex/settings/usage';
  assert.equal(await link.getAttribute('href'),officialUsage);
  assert.equal(await link.getAttribute('rel'),'noopener noreferrer');
  await page.context().route(officialUsage,route=>route.fulfill({body:'Official usage fixture'}));
  const [destination]=await Promise.all([page.context().waitForEvent('page'),link.click()]);
  await destination.waitForURL(officialUsage);
  await destination.close();
  await page.locator('.cq-local-highlights').click();
  assert.equal(await rows.first().isVisible(),false);
  await render([]);
  assert.equal(await rows.count(),0);
 }finally{await close(page);}
});

test('stale reference checks retain the confirmed tier and never fall back to an unmatched Pro baseline',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro100',status:'stale',lastSuccessAt:'2026-10-28T00:00:00Z',lastAttemptAt:'2026-10-29T00:00:00Z',nextCheckAt:'2026-10-30T00:00:00Z',models:{'gpt-6-astra':438000000,'gpt-6.1-sol':2354000000}};
  await updateLocalUsage(page,localUsagePayload(range,{reference}),id);await openReferences(page);assert.equal(await page.locator('.cq-local-reference-status').textContent(),'');
  const link=page.locator('.cq-modeldial-link'), stamp=page.locator('.cq-modeldial-status');
  assert.match(await stamp.innerText(),/^更新失败 · 上次核对 /);
  assert.match(await stamp.getAttribute('title'),/上次成功.*上次尝试.*下次检查/);
  assert.equal(await link.getAttribute('href'),'https://modeldial.com/subscriptions?period=week&view=insights');
  await updateLocalUsage(page,localUsagePayload(range,{reference:{...reference,status:'ok'}}),id);assert.match(await stamp.innerText(),/已核对/);
  for(const ref of [{...reference,models:{'gpt-6-astra':0}},undefined]){await updateLocalUsage(page,localUsagePayload(range,{reference:ref}),id);assert.equal(await page.locator('.cq-local-estimate-methods').evaluate(el=>el.hidden),true);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);}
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
  assert.deepEqual(palette,dark?{ink:'rgb(245, 245, 247)',localSurface:'#131315',popupSurface:'#131315',popupInk:'#f5f5f7'}:{ink:'rgb(17, 17, 19)',localSurface:'#ffffff',popupSurface:'#ffffff',popupInk:'#111113'});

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

test('native-meter entry is singular, independent of sidebar width and never replaces official controls',async()=>{
  for(const dpr of [1,1.25,2]) {
    const page=await pageFor(officialPayload(),{width:1024,height:800},{deviceScaleFactor:dpr});
    try {
      for(const width of [238,.009,0,196]) {
        await page.locator('.sidebar-navigation').evaluate((el,width)=>el.style.width=width+'px',width);
        if(width===196)await page.locator('#help').evaluate(el=>{el.setAttribute('aria-label','Usage');el.setAttribute('aria-description','Weekly remaining 72%');});await settle(page);
        const view=await page.evaluate(()=>{
          const t=document.getElementById('codex-quota-trigger'),n=document.getElementById('help'),a=t.getBoundingClientRect(),b=n.getBoundingClientRect();
          return {kind:t.dataset.cqKind,siblings:t.parentElement===n.parentElement&&t.nextElementSibling===n,above:a.bottom<=b.top,center:Math.abs(a.left+a.width/2-b.left-b.width/2),clickable:t.contains(document.elementFromPoint(a.left+a.width/2,a.top+a.height/2)),footers:document.querySelectorAll('#codex-quota-footer').length,old:document.querySelectorAll('#codex-official-usage-host').length};
        });
        assert.deepEqual(view,{kind:'local',siblings:true,above:true,center:0,clickable:true,footers:0,old:0});
      }
      await showLocalUsage(page);const request=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(request.range),request.id);
      assert.equal(await page.locator('#cq-local-usage h2').innerText(),'本机用量');
      assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),true);
      assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),'27,921,500 token');
      assert.match(await page.locator('.cq-local-cost > span:first-child').textContent(),/41\.60/);
      assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/2/,'the local quota estimate leads the main page');
      await page.locator('#help').click();assert.equal(await page.locator('#native-menu').evaluate(el=>el.matches(':popover-open')),true);
      assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),false);
      await page.locator('#codex-quota-trigger').click();assert.equal(await page.locator('#native-menu').evaluate(el=>el.matches(':popover-open')),false);
    }finally{await close(page);}
  }
});

test('reinjection restores old native visibility markers without replacing host feature flags',async()=>{
  const page=await pageFor();
  try {
    await page.evaluate(()=>{
      const original=()=>({get:(name,fallback)=>fallback});
      globalThis.__originalLayer=original;globalThis.__STATSIG__={instance:()=>globalThis.__fixtureStatsig};globalThis.__fixtureStatsig={getLayer:original};
      const source=document.createElement('div');source.id='native-source';source.setAttribute('role','status');source.setAttribute('data-codex-quota-source','');source.textContent='native quota';document.body.append(source);
    });
    await page.evaluate(source);await settle(page);
    assert.equal(await page.locator('#native-source').isVisible(),true);
    assert.equal(await page.locator('#native-source').getAttribute('data-codex-quota-source'),null);
    assert.equal(await page.evaluate(()=>__fixtureStatsig.getLayer===__originalLayer),true);
    assert.equal(await page.locator('#codex-quota-trigger').count(),1);
    await showLocalUsage(page);const old=await localUsageRequest(page);
    await page.evaluate(()=>__codexQuotaResetSession());
    assert.equal(await page.locator('#cq-local-usage').count(),0);
    assert.equal(await page.locator('#codex-quota-trigger').getAttribute('data-cq-kind'),'local');
    await updateLocalUsage(page,localUsagePayload(old.range),old.id);
    assert.equal(await page.locator('#cq-local-usage').count(),0);
    await page.evaluate(source);assert.equal(await page.locator('#codex-quota-trigger').count(),1);
  }finally{await close(page);}
});

test('rail popup supports keyboard, light dismissal and uninterrupted reversal with intact material',async()=>{
  const page=await pageFor(officialPayload(),{width:1024,height:800},{reducedMotion:'no-preference'});
  try {
    await page.locator('#codex-quota-trigger').focus();await page.keyboard.press('Enter');await page.waitForTimeout(45);
    assert.equal(await page.locator('#cq-local-usage').isVisible(),true);
    const origin=await page.locator('#codex-quota-trigger').boundingBox();
    const sample=await page.evaluate(()=>{
      const p=document.getElementById('codex-quota-popover'),animations=p.getAnimations();
      for(const a of animations){a.pause();a.currentTime=100;}
      const s=getComputedStyle(p);const result={opacity:Number(s.opacity),transform:s.transform,radius:s.borderTopLeftRadius,background:s.backgroundColor,animations:animations.length};
      p.hidePopover();return result;
    });
    assert.ok(sample.animations>0);assert.ok(sample.opacity>0&&sample.opacity<1);
    assert.equal(sample.radius,'20px');assert.doesNotMatch(sample.transform,/scale/);
    await page.waitForTimeout(40);
    await page.locator('#codex-quota-trigger').click();await page.waitForTimeout(30);
    assert.deepEqual(await page.locator('#codex-quota-trigger').boundingBox(),origin,'entry remains stationary and clickable throughout');
    await finishAnimations(page);assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),true);
    await page.keyboard.press('Escape');await finishAnimations(page);
    assert.equal(await page.locator('#codex-quota-trigger').evaluate(el=>el===document.activeElement),true);
    await page.keyboard.press('Space');await finishAnimations(page);
    await page.locator('#outside').click();await finishAnimations(page);
    assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),false);
    await page.emulateMedia({reducedMotion:'reduce'});await open(page);
    assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.getAnimations({subtree:true}).length),0);
  }finally{await close(page);}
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
    assert.equal(await page.locator('.cq-local-status').innerText(),'读取失败，显示上次结果');
    assert.equal(await page.evaluate(()=>__officialTests.length),0);
  }finally{await close(page);}
});


test('low quota has a shape cue and exposes details on rail hover and keyboard focus',async()=>{
 const {context,pages:[page]}=await sharedPages();
 try {
  await open(page);await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=alerts]').click();
  await page.locator('label').filter({has:page.locator('input[name=alerts]')}).click();
  await page.locator('#cq-settings header button').click();await collapse(page);
  const trigger=page.locator('#codex-quota-trigger'),original=await trigger.boundingBox();
  await page.mouse.move(400,200);
  const data=officialPayload();data.windows.find(item=>item.label==='Weekly').usedPercent=94;
  await update(page,data);await page.locator('#codex-quota-trigger[data-cq-alert-visible]').waitFor();
  assert.deepEqual(await trigger.boundingBox(),original);
  assert.equal(await trigger.evaluate(node=>getComputedStyle(node,'::after').content),'"!"');
  assert.match(await trigger.getAttribute('aria-label'),/本周剩余 6%/);
  const hint=page.locator('#cq-refresh-message[role=tooltip]');
  await trigger.hover();assert.match(await hint.innerText(),/本周剩余 6%/);
  const bounds=await hint.boundingBox(),view=page.viewportSize();
  assert.ok(bounds.x>=7 && bounds.y>=7 && bounds.x+bounds.width<=view.width-7 && bounds.y+bounds.height<=view.height-7);
  await page.mouse.move(400,200);assert.equal(await hint.count(),0);
  await page.keyboard.press('Tab');await trigger.focus();assert.match(await hint.innerText(),/本周剩余 6%/);
  await trigger.press('Escape');assert.equal(await hint.count(),0);
  await trigger.press('Enter');await settle(page);
  assert.equal(await hint.count(),0);
  assert.equal(await page.locator('#codex-quota-popover').evaluate(node=>node.matches(':popover-open')),true);
 } finally {await context.close();}
});

test('background pages publish a single system notification for newly observed low quota',async()=>{
  const {context,pages:[page]}=await sharedPages(1);
  try {
    await page.evaluate(()=>{
      localStorage.setItem('codex-usage-card.settings.v2',JSON.stringify({alerts:true,thresholds:'20,10',system:true}));
      Object.defineProperty(document,'visibilityState',{configurable:true,value:'hidden'});
      globalThis.notifications=[];
      globalThis.Notification=class {
        static permission='granted';
        constructor(title,options){notifications.push({title,body:options.body});}
      };
    });
    await page.evaluate(source);
    const data=officialPayload();
    data.windows.find(window=>window.label==='Weekly').usedPercent=94;
    await update(page,data);
    await page.waitForFunction(()=>notifications.length===1);
    await update(page,data);
    await settle(page);
    assert.equal(await page.evaluate(()=>notifications.length),1);
    assert.equal(await page.locator('[data-cq-alert-visible]').count(),0);
  } finally {await context.close();}
});

test('every rail exit frame keeps content attached to the fading material',async()=>{
  const page=await pageFor(officialPayload(),{width:1024,height:800},{reducedMotion:'no-preference'});
  try {
    await showLocalUsage(page);const request=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(request.range),request.id);await finishAnimations(page);
    const frames=await page.evaluate(()=>{
      const p=document.getElementById('codex-quota-popover'),content=document.getElementById('cq-local-usage');p.hidePopover();
      const animations=p.getAnimations().filter(a=>a.effect.getTiming().duration>0);
      for(const a of animations)a.pause();
      const duration=Math.max(...animations.map(a=>a.effect.getTiming().duration));
      return [0,.1,.3,.5,.8,.95].map(fraction=>{
        for(const a of animations)a.currentTime=duration*fraction;
        const a=getComputedStyle(p),b=getComputedStyle(content),r=p.getBoundingClientRect();
        return {fraction,opacity:Number(a.opacity),content:Number(b.opacity),display:a.display,height:r.height,background:a.backgroundColor,transform:a.transform};
      });
    });
    for(const frame of frames) {
      assert.equal(frame.content,1,JSON.stringify(frame));assert.notEqual(frame.display,'none');assert.ok(frame.height>100);
      assert.doesNotMatch(frame.transform,/scale/);assert.doesNotMatch(frame.background,/rgba\([^)]*, 0\)$/);
    }
    assert.ok(frames[0].opacity>frames.at(-1).opacity);await finishAnimations(page);await assertMotionClean(page);
  }finally{await close(page);}
});

test('group-free and disabled replies keep the original statistics and geometry', async () => {
  const page = await pageFor();
  try {
    await showLocalUsage(page);
    const {range, id} = await localUsageRequest(page), data = localUsagePayload(range);
    await updateLocalUsage(page, data, id);
    const layout = () => page.locator('.cq-local-result').evaluate(result => [...result.children].map(el => {
      const {width, height, x, y} = el.getBoundingClientRect();
      return [el.className, el.textContent, width, height, x, y];
    }));
    const original = await layout();
    assert.equal(await page.locator('.cq-group-usage').count(), 0);
    for (const enabled of [false, 'true', undefined, true]) {
      data.interval.group = {enabled, members:enabled === true ? [] : [{models:data.models}], combined:{models:data.models}};
      await updateLocalUsage(page, data, id);
      assert.deepEqual(await layout(), original);
    }
  } finally { await close(page); }
});

test('shared members reconcile real estimates, shares, freshness and sample bounds at native widths', async () => {
  for (const locale of ['zh-CN', 'en-US']) for (const dark of [false, true]) for (const width of [228, 260]) {
    const page = await pageFor(officialPayload(), {width:width + 24, height:850}, {locale});
    try {
      if (dark) await page.addStyleTag({content:':root{color-scheme:dark;--color-surface-elevated-secondary:#262724;--color-text:#eeeeec}'});
      await page.locator('#profile-menu').evaluate((el, w) => el.style.width = w + 'px', width);
      await page.locator('#profile').click();
      await settle(page);
      await showLocalUsage(page);
      assert.equal((await geometry(page)).popup.width, width);
      assert.equal(await page.locator('#codex-quota-popover').evaluate(el => el.hasAttribute('data-cq-dark')), dark);
      const {range, id} = await localUsageRequest(page), data = localUsagePayload(range);
      const models = factor => [{model:'gpt-6-astra', inputTokens:1e6 * factor, cachedInputTokens:1e6 * factor,
        cacheWriteInputTokens:0, cacheWriteKnown:true, outputTokens:0, totalTokens:1e6 * factor}];
      data.reference.models = {'gpt-6-astra':1e8};
      data.reference.apiModels = {'gpt-6-astra':50};
      data.interval.account = {status:'ok', usedPercent:2.75, sampledStartAt:range.intervalStart,
        sampledEndAt:range.intervalEnd, mergedFromSync:true};
      const other = {nickname:'Peer', memberId:'other', models:models(1), eventCount:1, updatedAt:new Date(Date.now()-360000).toISOString(), stale:true};
      const self = {...other, memberId:'self', nickname:'Me', isLocal:true, stale:false, updatedAt:new Date().toISOString()};
      data.interval.group = {enabled:true, members:[other, self, {...other, nickname:'LargestMemberWithoutSpaces'.repeat(2), models:models(2)},
        {...other, nickname:'Empty', models:[], eventCount:0, updatedAt:null, stale:false}], combined:{models:models(4), eventCount:3, partial:true, staleMembers:2}};
      await updateLocalUsage(page, data, id);
      const fold = page.locator('.inset-group > .cq-group-usage:last-child'), zh = locale === 'zh-CN';
      assert.equal(await fold.evaluate(el => el.open), false);
      assert.equal(await fold.locator(':scope > .cq-local-detail-body').count(), 1);
      await fold.locator('summary').click();
      assert.match(await fold.locator('summary').innerText(), zh ? /合计 ≈ 4–8%/ : /Total ≈ 4–8%/);
      assert.equal(await fold.locator('summary small').innerText(), zh ? '部分' : 'Partial');
      const entries = fold.locator('.cq-local-detail-body > .cq-group-drawer > .cq-group-member');
      assert.deepEqual(await entries.locator('strong').allTextContents(), ['≈ 2–4%', '≈ 1–2%', '≈ 1–2%', zh ? '无记录' : 'No records']);
      assert.equal(await entries.nth(1).locator('.cq-mini-tag').innerText(), zh ? '本机' : 'You');
      assert.deepEqual(await entries.nth(2).locator('.cq-group-meta > span').allTextContents(),
        zh ? ['25% · 1M','6分钟前'] : ['25% · 1M','6 min ago']);
      assert.equal(await entries.nth(2).locator('[title]').first().getAttribute('title'), '1,000,000 token');
      assert.equal(await entries.nth(2).locator('[title]').nth(1).getAttribute('title'), other.updatedAt);
      assert.equal(await entries.nth(2).locator('[data-cq-warning]').count(), 1);
      assert.match(await entries.last().innerText(), zh ? /待同步/ : /Pending sync/);
      assert.deepEqual(await entries.locator('i').evaluateAll(bars => bars.map(bar =>
        Math.round(100 * bar.getBoundingClientRect().width / bar.parentElement.getBoundingClientRect().width))), [50, 25, 25, 0]);
      assert.match(await fold.locator('p').getAttribute('title'), /5/);
      assert.match(await fold.locator('p').innerText(), zh ? /^账号实测 \+2.75 pp · 2 人滞后$/ :
        /^Account measured \+2.75 pp · 2 stale members/);
      await page.locator('.cq-account-sampling > summary').click();
      assert.match(await page.locator('.cq-account-coverage').innerText(), zh ? /含成员合并采样/ : /Includes merged member samples/);
      for (const disclosure of ['.cq-account-sampling','.cq-local-usage-details']) {
        assert.ok(await page.locator(disclosure).evaluate(el => el.scrollWidth <= el.clientWidth));
      }
      assert.equal(await fold.evaluate(el => [el, ...el.querySelectorAll('*')].filter(n => n.clientWidth).every(n => n.scrollWidth <= n.clientWidth)), true);
      await fold.locator('summary').click();
      await updateLocalUsage(page, data, id);
      assert.equal(await fold.evaluate(el => el.open), false);
      delete data.interval.group;
      await updateLocalUsage(page, data, id);
      data.interval.account = {status:'insufficient_history'};
      data.interval.group = {enabled:true, members:[self], combined:{models:self.models}};
      await updateLocalUsage(page, data, id);
      assert.equal(await fold.evaluate(el => el.open), false);
      assert.equal(await fold.locator('.cq-group-reconciliation').count(), 0);
      for (const period of ['hour','today','week','custom']) {
        await page.locator(`[data-period=${period}]`).click();
        if (period === 'custom') {
          await page.locator('[data-date-field=intervalStart]').click();
          assert.equal(await page.locator('.cq-local-calendar + .cq-interval-endpoint').evaluate(el => getComputedStyle(el).borderTopWidth),'1px');
        } else {
          const request = await localUsageRequest(page);
          await updateLocalUsage(page, localUsagePayload(request.range), request.id);
        }
        for (const pane of ['#cq-local-usage','.cq-local-body']) {
          assert.ok(await page.locator(pane).evaluate(el => el.scrollWidth <= el.clientWidth), `${locale} ${width}px ${period}`);
        }
      }
    } finally { await close(page); }
  }
});

const syncOff = {ok:true, configured:false, enabled:false, role:'', members:[]};
const syncSelf = {memberId:'self', nickname:'Owner', isLocal:true, updatedAt:new Date().toISOString()};
const syncOn = {ok:true, configured:true, enabled:true, role:'admin', memberId:'self', nickname:'Owner', shareSamples:true,
  lastSyncAt:new Date().toISOString(), members:[syncSelf]};
async function openSync(page) {
  await page.evaluate(() => {
    window.syncCalls = [];
    const debug = console.debug;
    console.debug = (...args) => {
      if (args[0] === '__codexQuotaSyncRequest__') {
        if (args.length !== 2) throw new Error('Sync query leaked into console arguments');
        const take = window.__codexQuotaTakeSyncRequest;
        if (take('wrong-id') !== null) throw new Error('Uncorrelated sync query');
        syncCalls.push({id:args[1], query:JSON.parse(take(args[1]))});
        if (window.__codexQuotaTakeSyncRequest || take(args[1]) !== null) throw new Error('Sync query retained after read');
      }
      else debug(...args);
    };
  });
  await open(page);
  await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=sync]').click();
}
async function syncReply(page, query, response) {
  const call = await page.evaluate(() => syncCalls.shift());
  assert.deepEqual(call?.query, query);
  await page.evaluate(({data,id}) => __codexQuotaUpdateSync(data,id), {data:{action:query.action, ...response}, id:call.id});
}

test('four settings segments fit in both locales and an invited teammate can retry and join', async () => {
  for (const locale of ['zh-CN', 'en-US']) for (const width of [228, 260]) {
    const page = await pageFor(officialPayload(), {width:width+24, height:720}, {locale});
    try {
      await openSync(page);
      assert.equal(await page.locator('.cq-sync-skeleton i').count(), 2);
      await syncReply(page, {action:'status'}, syncOff);
      assert.equal((await geometry(page)).popup.width, width);
      const tabs = page.locator('.cq-settings-tabs');
      assert.deepEqual(await tabs.locator('button').evaluateAll(els => els.map(el => el.dataset.settings)), ['display','alerts','sync','tools']);
      assert.deepEqual(await tabs.locator('button').allTextContents(), locale === 'zh-CN' ? ['通用','提醒','同步','更多'] : ['General','Alerts','Sync','More']);
      const markerError = await tabs.evaluate(el => {
        const rect = selector => el.querySelector(selector).getBoundingClientRect();
        return Math.max(...['left','right'].map(edge => Math.abs(rect('i')[edge] - rect('[aria-pressed=true]')[edge])));
      });
      assert.ok(markerError < 0.2);
      assert.equal(await tabs.locator('button').evaluateAll(els => els.every(el => el.scrollWidth === el.clientWidth)), true);
      const section = page.locator('.cq-sync'), modes = section.locator('.cq-sync-modes');
      assert.equal(await section.locator('input').count(), 1);
      for (const index of [1,0]) {
        await modes.locator('button').nth(index).click();
        assert.ok(await modes.evaluate(el => Math.abs(el.querySelector('i').getBoundingClientRect().left -
          el.querySelector('[aria-pressed=true]').getBoundingClientRect().left) < 0.2));
        assert.equal(await section.locator('input').count(), index ? 3 : 1);
        assert.equal(await section.evaluate(el => [el, ...el.querySelectorAll('*')].filter(n => n.clientWidth).every(n => n.scrollWidth <= n.clientWidth)), true);
      }
      const invite = 'codexbar-sync://v1/test-invite', join = section.locator('.cq-sync-primary');
      await section.locator('[name=sync-invite]').fill(invite);
      await join.click();
      await syncReply(page, {action:'join_invite',inviteCode:invite}, {ok:false,errorCode:'SYNC_ACCOUNT_MISMATCH'});
      assert.equal(await section.getByRole('status').innerText(), locale === 'zh-CN' ? '与当前账号不匹配' : 'Wrong ChatGPT account');
      await section.locator('[name=sync-invite]').press('Enter');
      await syncReply(page, {action:'join_invite',inviteCode:invite}, {...syncOn,role:'member',nickname:'Teammate'});
      assert.equal(await section.locator('.cq-sync-composer,[name=sync-invite],[data-action=list_members]').count(),0);
      assert.equal(await section.locator('.cq-sync-member').count(),1);
      assert.equal(await section.locator('[name=sync-nickname]').inputValue(), 'Teammate');
      const card = section.locator('.cq-sync-card');
      assert.deepEqual(await card.locator(':scope > *').evaluateAll(rows => rows.map(row => row.offsetHeight)), [36,36,36,36]);
      assert.equal(await card.locator('[role=switch]').boundingBox().then(box => box.width), 30);
      const nickname = card.locator('[name=sync-nickname]');
      await nickname.fill(' Teammate ');
      await nickname.press('Enter');
      assert.equal(await page.evaluate(() => syncCalls.length),0);
      for (const tab of ['sync','display','alerts','tools']) {
        await tabs.locator(`[data-settings=${tab}]`).click();
        const detail = {sync:'.cq-sync-more',alerts:'.cq-budget',tools:'.cq-local-reference'}[tab];
        if (detail) {
          const summary = page.locator(detail + ' > summary');
          const rotation = () => summary.locator('.cq-local-detail-arrow').evaluate(el => new DOMMatrix(getComputedStyle(el).transform).b);
          assert.equal(await rotation(),0);
          await summary.click();
          assert.equal(await rotation(), 1);
        }
        const overflow = await page.locator('#cq-settings .cq-settings-body').evaluate(el =>
          [el,...el.querySelectorAll('section,details,summary,label,div,button,a')].filter(n => n.clientWidth && n.scrollWidth > n.clientWidth)
            .map(n => [n.className || n.tagName,n.scrollWidth,n.clientWidth]));
        assert.deepEqual(overflow, [], `${locale} ${width}px ${tab}: ${JSON.stringify(overflow)}`);
      }
      await tabs.locator('[data-settings=sync]').click();
      await syncReply(page, {action:'status'}, {...syncOn,members:[syncSelf,{memberId:'peer',nickname:'LongMemberName'.repeat(5)}]});
      assert.equal(await section.locator('.cq-sync-admin-card > .cq-sync-member').count(), 2);
      assert.ok(await section.locator('.cq-sync-admin-card').evaluate(el =>
        [el,...el.querySelectorAll('div,button')].every(n => n.scrollWidth <= n.clientWidth)));
    } finally { await close(page); }
  }
});

test('admin sync actions use correlated IPC, ephemeral invites and inline confirmations', async () => {
  const {context, pages:[page]} = await sharedPages(1, {locale:'en-US'});
  try {
    await page.evaluate(() => Object.defineProperty(navigator, 'clipboard', {value:{writeText:async value => window.testClipboard = value}}));
    await openSync(page);
    await page.evaluate(() => __codexQuotaUpdateSync({ok:true,configured:true,members:[]}, 'wrong-id'));
    await syncReply(page, {action:'status'}, syncOff);
    const section = page.locator('.cq-sync'), click = name => section.getByRole('button',{name,exact:true}).click();
    await section.locator('.cq-sync-modes button').nth(1).click();
    const relay = 'https://example.test', secret = 'synthetic-admin-secret', invite = 'codexbar-sync://v1/synthetic-member-secret';
    await section.locator('[name=sync-relay-url]').fill(relay);
    assert.equal(await section.locator('[name=sync-admin-secret]').getAttribute('type'), 'password');
    await section.locator('[name=sync-admin-secret]').fill(secret);
    await section.locator('[name=sync-owner-nickname]').fill('Owner');
    await section.locator('.cq-sync-primary').click();
    await syncReply(page, {action:'create_group',relayUrl:relay,adminSecret:secret,nickname:'Owner'}, syncOn);
    const more = section.locator('.cq-sync-more');
    assert.equal(await more.evaluate(el => el.open), false);
    await more.locator('summary').click();
    await section.getByRole('switch',{name:'Merge official samples'}).uncheck();
    const saved = {...syncOn,shareSamples:false,syncIntervalMinutes:5};
    await syncReply(page, {action:'update_settings',enabled:true,shareSamples:false,nickname:'Owner',syncIntervalMinutes:5}, saved);
    assert.equal(await section.locator('[name=sync-interval]').inputValue(), '5');
    await section.locator('[name=sync-interval]').selectOption('15');
    saved.syncIntervalMinutes = 15;
    await syncReply(page, {action:'update_settings',enabled:true,shareSamples:false,nickname:'Owner',syncIntervalMinutes:15}, saved);
    assert.equal(await section.locator('[name=sync-interval]').inputValue(), '15');
    await section.locator('[name=sync-nickname]').fill('Host');
    await section.locator('[name=sync-nickname]').press('Enter');
    saved.nickname = 'Host';
    await syncReply(page, {action:'update_settings',enabled:true,shareSamples:false,nickname:'Host',syncIntervalMinutes:15}, saved);
    await click('Sync');
    await syncReply(page, {action:'sync_now'}, {...saved,lastError:'SYNC_DISABLED'});
    assert.match(await section.innerText(), /Sync is off/);
    await click('Sync');
    await syncReply(page, {action:'sync_now'}, {...saved,lastError:'private server detail'});
    assert.match(await section.innerText(), /Sync failed/);
    assert.doesNotMatch(await section.innerText(), /private server detail/);
    await section.locator('[name=sync-nickname]').fill('Host Two');
    await section.locator('[name=sync-nickname]').blur();
    saved.nickname = 'Host Two';
    await syncReply(page, {action:'update_settings',enabled:true,shareSamples:false,nickname:'Host Two',syncIntervalMinutes:15}, saved);
    await section.locator('[name=sync-new-member]').fill('Peer');
    await click('Invite');
    const peer = {memberId:'peer',nickname:'Peer',isLocal:false,updatedAt:null};
    const members = {...saved,members:[syncSelf,peer]};
    await syncReply(page, {action:'create_invite',label:'Peer'}, {...members,memberId:'self',invitedMemberId:'peer',inviteCode:invite});
    const output = section.locator('[name=sync-created-invite]');
    assert.equal(await output.inputValue(), invite);
    assert.equal(await output.evaluate(el => el.readOnly), true);
    assert.equal(await page.evaluate(() => testClipboard), invite);
    assert.equal(await section.locator('.cq-sync-invite-bar [role=status]').innerText(), 'Invite copied');
    await click('Copy');
    assert.equal(await page.evaluate(() => testClipboard), invite);
    assert.equal(await section.getByRole('button',{name:'Remove',exact:true}).count(), 1);
    assert.equal(await section.locator('.cq-sync-card label:first-child small').innerText(), '2 members');
    assert.equal(await section.locator('.cq-sync-admin-card .cq-mini-tag').innerText(), 'You');
    assert.equal(await section.evaluate(el => [el,...el.querySelectorAll('*')].filter(n => n.clientWidth && n.tagName !== 'INPUT')
      .every(n => n.scrollWidth <= n.clientWidth)), true);
    await click('Refresh members');
    await syncReply(page, {action:'list_members'}, members);
    await click('Remove');
    assert.equal(await page.evaluate(() => syncCalls.length), 0);
    await click('Confirm');
    await syncReply(page, {action:'revoke_member',memberId:'peer'}, {...saved,members:[syncSelf,{...peer,revokedAt:new Date().toISOString()}]});
    assert.equal(await section.getByRole('button',{name:'Remove',exact:true}).count(), 0);
    assert.equal(await output.count(), 0);
    await section.locator('[name=sync-new-member]').fill('Peer');
    await click('Invite');
    await syncReply(page, {action:'create_invite',label:'Peer'}, {...members,memberId:'self',invitedMemberId:'peer',inviteCode:invite});
    await page.evaluate(() => {
      window.localRefreshes = 0;
      const info = console.info;
      console.info = (...args) => { if (args[0] === '__codexQuotaLocalUsageRequest__') window.localRefreshes++; info(...args); };
    });
    await click('Sync');
    const stale = await page.evaluate(() => syncCalls.shift().id);
    await page.locator('#cq-settings header button').click();
    assert.equal(await page.evaluate(() => window.localRefreshes), 1);
    assert.equal(await page.evaluate(() => typeof __codexQuotaUpdateSync), 'undefined');
    assert.equal(await page.locator('[name=sync-created-invite]').count(), 0);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=sync]').click();
    await page.evaluate(({id,data}) => __codexQuotaUpdateSync(data,id), {id:stale,data:{...members,action:'create_invite',inviteCode:invite}});
    await syncReply(page, {action:'status'}, members);
    assert.equal(await output.count(), 0);
    await more.locator('summary').click();
    await click('Leave group');
    assert.equal(await page.evaluate(() => syncCalls.length), 0);
    await click('Confirm');
    await syncReply(page, {action:'leave_group'}, syncOff);
    assert.equal(await section.locator('[name=sync-invite]').inputValue(), '');
    const storage = await page.evaluate(() => JSON.stringify([localStorage,sessionStorage]));
    for (const sensitive of [secret,invite]) assert.ok(!storage.includes(sensitive));
    await page.evaluate(source);
    assert.equal(await page.evaluate(() => typeof __codexQuotaUpdateSync), 'undefined');
  } finally { await context.close(); }
});

test('sync motion, clipboard denial and forced colors work in the narrow popover', async () => {
  const page = await pageFor(officialPayload(), {width:252,height:780}, {locale:'en-US',reducedMotion:'no-preference',forcedColors:'active'});
  try {
    await page.evaluate(() => Object.defineProperty(navigator,'clipboard',{value:{writeText:async () => { throw new Error('denied'); }}}));
    await openSync(page);
    await syncReply(page,{action:'status'},{...syncOn,members:[
      {...syncSelf,presence:'active'},
      {memberId:'peer-online',nickname:'Peer Online',isLocal:false,updatedAt:new Date().toISOString(),presence:'online'},
      {memberId:'peer-offline',nickname:'Peer Offline',isLocal:false,updatedAt:new Date(Date.now()-3600000).toISOString(),presence:'offline'}
    ]});
    assert.equal(await page.locator('.cq-sync-member .cq-presence-dot[data-presence=active]').count(),1);
    assert.equal(await page.locator('.cq-sync-member .cq-presence-dot[data-presence=online]').count(),1);
    assert.equal(await page.locator('.cq-sync-member .cq-presence-dot[data-presence=offline]').count(),1);
    assert.ok(await page.locator('.cq-sync').evaluate(el => el.scrollWidth <= el.clientWidth));
    const section = page.locator('.cq-sync'), more = section.locator('.cq-sync-more');
    await more.locator('summary').click();
    assert.equal(await more.locator(':scope > .cq-local-detail-body').isVisible(), true);
    await section.locator('[name=sync-new-member]').fill('Peer');
    await section.locator('[name=sync-new-member]').press('Enter');
    const invite = 'codexbar-sync://v1/synthetic-fallback';
    await syncReply(page,{action:'create_invite',label:'Peer'},{...syncOn,inviteCode:invite,invitedMemberId:'peer'});
    assert.equal(await section.locator('.cq-sync-invite-bar [role=status]').innerText(),'Select and copy');
    assert.equal(await section.locator('.cq-sync-invite-bar input').inputValue(),invite);
    assert.ok(await section.evaluate(el => el.scrollWidth <= el.clientWidth));
    for (const [action,label] of [['sync_now','Sync'],['list_members','Refresh members']]) {
      const btn = section.getByRole('button',{name:label,exact:true});
      assert.equal(await btn.evaluate(el => el.scrollHeight <= el.clientHeight && el.getBoundingClientRect().height <= 26), true);
      await btn.click();
      assert.equal(await btn.locator('svg').evaluate(svg => getComputedStyle(svg).animationName),'cq-sync-spin');
      await syncReply(page,{action},syncOn);
      assert.equal(await btn.locator('svg').evaluate(svg => getComputedStyle(svg).animationName),'none');
    }
    await page.emulateMedia({reducedMotion:'reduce'});
    await section.getByRole('button',{name:'Refresh members'}).click();
    assert.equal(await section.locator('[data-action=list_members] svg').evaluate(svg => getComputedStyle(svg).animationName),'none');
    await page.locator('#cq-settings header button').click();
    assert.equal(await page.locator('.cq-sync-invite-bar').count(),0);
  } finally { await close(page); }
});

test('more than four members collapse by default in both usage drawer and admin sync card', async () => {
  const page = await pageFor(officialPayload(), {width:284,height:780}, {locale:'zh-CN'});
  try {
    await showLocalUsage(page);
    const {range, id} = await localUsageRequest(page);
    const models = count => [{model:'gpt-6-astra', inputTokens:count, cachedInputTokens:0, outputTokens:0, totalTokens:count}];
    const now = new Date().toISOString();
    const tenMembers = Array.from({length:10}, (_, i) => ({
      memberId: `m${i}`,
      nickname: i === 7 ? 'Me-PC' : `Peer-${i + 1}`,
      isLocal: i === 7,
      eventCount: 1,
      updatedAt: now,
      stale: false,
      presence: i === 7 ? 'active' : (i === 0 ? 'online' : (i === 1 ? 'offline' : 'online')),
      models: models((10 - i) * 100000),
    }));
    const data = localUsagePayload(range);
    data.interval.group = {enabled:true, members:tenMembers, combined:{models:models(5500000), eventCount:10, partial:false, staleMembers:0}};
    await updateLocalUsage(page, data, id);
    const fold = page.locator('.cq-group-usage');
    await fold.locator('summary').click();
    const visibleDrawerMembers = fold.locator('.cq-group-member:not([hidden])');
    assert.equal(await visibleDrawerMembers.count(), 4);
    assert.equal(await visibleDrawerMembers.locator('.cq-mini-tag').innerText(), '本机');
    assert.equal(await visibleDrawerMembers.locator('.cq-presence-dot[data-presence=active]').count(), 1);
    assert.equal(await visibleDrawerMembers.locator('.cq-presence-dot[data-presence=online]').count(), 2);
    assert.equal(await visibleDrawerMembers.locator('.cq-presence-dot[data-presence=offline]').count(), 1);
    assert.match(await fold.innerText(), /运行中/);
    assert.match(await fold.innerText(), /在线/);
    assert.equal(await visibleDrawerMembers.locator('.cq-presence-dot[data-presence=offline]').getAttribute('title'), '离线');
    const drawerMore = fold.locator('.cq-group-more');
    assert.equal(await drawerMore.innerText(), '展开其余 6 人');
    await drawerMore.click();
    assert.equal(await visibleDrawerMembers.count(), 10);
    assert.equal(await drawerMore.innerText(), '收起成员');
    await drawerMore.click();
    assert.equal(await visibleDrawerMembers.count(), 4);

    await page.locator('.cq-settings-button').click();
    await page.evaluate(() => {
      globalThis.syncCalls = [];
      const debug = console.debug;
      console.debug = (...args) => {
        if (args[0] === '__codexQuotaSyncRequest__') syncCalls.push({id:args[1], query:JSON.parse(__codexQuotaTakeSyncRequest(args[1]))});
        debug.apply(console, args);
      };
    });
    await page.locator('[data-settings=sync]').click();
    await syncReply(page, {action:'status'}, {...syncOn, members:tenMembers});
    const adminCard = page.locator('.cq-sync-admin-card');
    assert.equal(await adminCard.locator(':scope > :first-child').evaluate(el => el.className), 'cq-sync-composer');
    assert.equal(await adminCard.locator('.cq-sync-member').count(), 4);
    assert.equal(await adminCard.locator('.cq-sync-member').first().locator('.cq-mini-tag').innerText(), '本机');
    const adminMore = adminCard.locator('.cq-sync-members-toggle');
    assert.equal(await adminMore.innerText(), '展开其余 6 人');
    await adminMore.click();
    assert.equal(await adminCard.locator('.cq-sync-member').count(), 10);
    assert.equal(await adminMore.innerText(), '收起成员');
    await adminMore.click();
    assert.equal(await adminCard.locator('.cq-sync-member').count(), 4);
    assert.ok(await adminCard.evaluate(el => el.scrollWidth <= el.clientWidth));
  } finally { await close(page); }
});

test('local-only sync requires a signed-in account and issues no sync request', async () => {
  const page = await pageFor(null);
  try {
    await page.evaluate(() => { __codexQuotaResetSession(); __codexQuotaMode = 'local'; });
    await page.evaluate(source);
    await openSync(page);
    assert.match(await page.locator('.cq-sync').innerText(), /请先登录 ChatGPT 账号/);
    assert.equal(await page.locator('.cq-sync input,.cq-sync button').count(), 0);
    assert.equal(await page.evaluate(() => syncCalls.length), 0);
  } finally { await close(page); }
});

test('sync timeouts restore confirmed switches and late replies cannot cross panel or session boundaries', async () => {
  const page = await pageFor(officialPayload(), {width:500, height:720}, {locale:'en-US'});
  try {
    await page.clock.install();
    await openSync(page);
    await syncReply(page, {action:'status'}, syncOn);
    const enabled = page.locator('[name=sync-enabled]');
    const cadence = page.locator('[name=sync-interval]');
    assert.equal(await cadence.inputValue(), '5');
    await cadence.selectOption('30');
    const cadenceTimedOut = await page.evaluate(() => syncCalls.shift());
    assert.deepEqual(cadenceTimedOut.query, {action:'update_settings', enabled:true, nickname:'Owner', shareSamples:true, syncIntervalMinutes:30});
    await page.clock.fastForward(20001);
    assert.equal(await cadence.inputValue(), '5');
    await enabled.uncheck();
    const timedOut = await page.evaluate(() => syncCalls.shift());
    assert.deepEqual(timedOut.query, {action:'update_settings', enabled:false, nickname:'Owner', shareSamples:true, syncIntervalMinutes:5});
    await page.clock.fastForward(20001);
    assert.equal(await page.locator('.cq-sync [role=status]').innerText(), 'Connection failed; check network');
    assert.equal(await enabled.isChecked(), true);
    await page.evaluate(({data,id}) => __codexQuotaUpdateSync(data,id), {data:syncOff,id:timedOut.id});
    assert.equal(await enabled.isChecked(), true);
    for (const cleanup of ['dismiss', 'reinject', 'reset']) {
      await page.locator('.cq-sync').getByRole('button', {name:'Sync'}).click();
      await page.evaluate(({reason,data}) => {
        const callback = __codexQuotaUpdateSync, {id} = syncCalls.shift();
        if (reason === 'dismiss') document.querySelector('#codex-quota-popover').hidePopover();
        if (reason === 'reset') __codexQuotaResetSession();
        window.lateSync = () => callback(data, id);
      }, {reason:cleanup,data:{...syncOn,action:'create_invite',inviteCode:'late-invite'}});
      if (cleanup === 'reinject') await page.evaluate(source);
      await page.evaluate(() => lateSync());
      assert.equal(await page.evaluate(() => typeof __codexQuotaUpdateSync), 'undefined');
      assert.equal(await page.locator('[name=sync-created-invite]').count(), 0);
      if (cleanup === 'reset') break;
      if (cleanup === 'dismiss') await open(page);
      await page.locator('.cq-settings-button').click();
      await page.locator('[data-settings=sync]').click();
      await syncReply(page, {action:'status'}, syncOn);
    }
  } finally { await close(page); }
});

const releasePayload=(overrides={})=>({currentVersion:'2.7.0',latestVersion:'2.8.0',releaseUrl:'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v2.8.0',lastSuccessAt:new Date().toISOString(),lastAttemptAt:new Date().toISOString(),nextCheckAt:new Date(Date.now()+86400000).toISOString(),errorCode:null,...overrides});
async function releaseProbe(page){
  await page.evaluate(()=>{
    const info=console.info;
    globalThis.__releaseRequests=[];globalThis.__releaseArgs=[];globalThis.__selfUpdateArgs=[];
    console.info=(...args)=>{
      if(args[0]==='__codexQuotaReleaseRequest__'){__releaseRequests.push(args[1]);__releaseArgs.push(args.slice(1));}
      if(args[0]==='__codexQuotaSelfUpdateRequest__')__selfUpdateArgs.push(args.slice(1));
      info.apply(console,args);
    };
  });
  await page.evaluate(source);await settle(page);return page.evaluate(()=>__releaseRequests.at(-1));
}
async function replyRelease(page,data,id){await page.evaluate(({data,id})=>__codexQuotaUpdateRelease(data,id),{data,id});await settle(page);}

async function openMaintenance(page){
  if(!await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')))await open(page);
  await page.locator('.cq-settings-button').click();
  const more=page.locator('[data-settings=tools]');
  if(await more.getAttribute('aria-pressed')!=='true')await more.click();
  await settle(page);
}

test('maintenance forces a check, handles update stages and retries, then shows the new Helper result once',async()=>{
  const page=await pageFor();
  const data=releasePayload();
  const update=page.locator('.cq-self-update'), check=page.locator('.cq-check-release'), status=page.locator('.cq-self-update-status');
  try {
    const releaseId=await releaseProbe(page);
    assert.deepEqual(await page.evaluate(()=>__releaseArgs.at(-1)),[releaseId]);
    await replyRelease(page,{...data,latestVersion:data.currentVersion,releaseUrl:data.releaseUrl.replace('2.8.0','2.7.0')},releaseId);
    await openMaintenance(page);
    assert.equal(await update.isVisible(),false);
    await check.click();
    const forced=await page.evaluate(()=>__releaseArgs.at(-1));
    assert.deepEqual(forced,[await page.evaluate(()=>__releaseRequests.at(-1)),'force']);
    await replyRelease(page,data,forced[0]);
    assert.equal(await update.innerText(),'立即更新');
    assert.equal(await page.locator('.cq-release-link').getAttribute('href'),data.releaseUrl);
    await update.click();
    const [id,target]=await page.evaluate(()=>__selfUpdateArgs.at(-1));
    assert.equal(target,'2.8.0');
    const respond=(reply,request=id)=>page.evaluate(({reply,request})=>__codexQuotaUpdateSelfUpdate(reply,request),{reply:{targetVersion:target,...reply},request});
    await respond({stage:'verifying'},'unrelated-request');
    assert.equal(await update.innerText(),'正在确认…');
    assert.equal(await check.isDisabled(),true);
    assert.equal(await update.isDisabled(),true);
    for (const [stage,label] of [['downloading','正在下载…'],['verifying','正在校验…'],['installing','正在安装…']]) {
      await respond({stage});
      assert.equal(await update.innerText(),label);
    }
    assert.equal(await status.innerText(),'校验通过，正在切换助手…');
    await respond({status:'failed',errorCode:'SELF_UPDATE_HASH_MISMATCH',completedAt:new Date().toISOString()});
    assert.equal(await status.innerText(),'安装包校验失败。');
    assert.equal(await update.innerText(),'重试更新');
    assert.equal(await check.isEnabled(),true);
    await update.click();
    const [retry]=await page.evaluate(()=>__selfUpdateArgs.at(-1));
    assert.notEqual(retry,id);
    await respond({stage:'installing'},retry);
    await page.evaluate(({data,target})=>{
      __codexQuotaInstalledVersion=target;
      __codexQuotaReleasePayload={...data,currentVersion:target};
      __codexQuotaSelfUpdateStatus={status:'installing',targetVersion:target};
    },{data,target});
    await page.evaluate(source);await settle(page);
    await openMaintenance(page);
    assert.equal(await update.innerText(),'正在安装…');
    assert.equal(await check.isDisabled(),true);
    await page.waitForFunction(()=>__releaseRequests.length===3);
    const success={status:'succeeded',targetVersion:target,completedAt:new Date().toISOString()};
    await replyRelease(page,{...data,currentVersion:target,selfUpdate:success},await page.evaluate(()=>__releaseRequests.at(-1)));
    assert.equal(await status.innerText(),'已更新至 v2.8.0');
    assert.equal(await update.isVisible(),false);
    assert.equal(await check.isEnabled(),true);
    assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),0);
    await page.evaluate(success=>{__codexQuotaSelfUpdateStatus=success;},success);
    await page.evaluate(source);await settle(page);
    await openMaintenance(page);
    assert.equal(await status.isVisible(),false);
  }finally{await close(page);}
});

test('inline update controls fit 228px and 260px in both locales and all contrast modes',async()=>{
  for (const locale of ['zh-CN','en-US']) for (const width of [228,260]) for (const mode of ['light','dark','forced']) {
    const page=await pageFor(officialPayload(),{width:width+24,height:720},{
      locale,colorScheme:mode==='dark'?'dark':'light',forcedColors:mode==='forced'?'active':'none'
    });
    try {
      if(mode==='dark')await page.evaluate(()=>document.documentElement.style.colorScheme='dark');
      const data=releasePayload({latestVersion:'3.12.34',releaseUrl:'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v3.12.34'});
      const id=await releaseProbe(page);
      await replyRelease(page,data,id);
      await openMaintenance(page);
      assert.equal((await geometry(page)).popup.width,width);
      const update=page.locator('.cq-self-update');
      assert.equal(await update.innerText(),locale==='zh-CN'?'立即更新':'Update now');
      const idleHeight=(await update.boundingBox()).height;
      await update.click();
      await page.evaluate(targetVersion=>__codexQuotaUpdateSelfUpdate({targetVersion,stage:'downloading'},__selfUpdateArgs.at(-1)[0]),data.latestVersion);
      assert.equal(await update.innerText(),locale==='zh-CN'?'正在下载…':'Downloading…');
      const layout=await update.evaluate(el=>{
        const box=node=>node.getBoundingClientRect(), style=getComputedStyle(el);
        const row=el.parentElement, link=row.querySelector('.cq-release-link');
        return {
          display:style.display,whiteSpace:style.whiteSpace,fit:box(el).right<=box(row).right&&box(link).right<=box(el).left,
          overflow:[el,link,row,row.parentElement,row.closest('.cq-settings-body')].some(node=>node.scrollWidth>node.clientWidth),
          svg:getComputedStyle(el.firstElementChild).display,anim:getComputedStyle(el.firstElementChild).animationName,height:box(el).height
        };
      });
      assert.deepEqual(layout,{display:'flex',whiteSpace:'nowrap',fit:true,overflow:false,svg:'block',anim:'none',height:idleHeight},`${locale} ${width}px ${mode}`);
      if(locale==='en-US' && width===228 && mode==='light'){
        await page.emulateMedia({reducedMotion:'no-preference'});
        assert.equal(await update.locator('svg').evaluate(el=>getComputedStyle(el).animationName),'cq-sync-spin');
      }
    }finally{await close(page);}
  }
});

test('version reminders stay in settings, reject unsafe metadata and acknowledge only a visible row',async()=>{
  const page=await pageFor();
  try {
    const id=await releaseProbe(page);await open(page);const data=releasePayload();
    await replyRelease(page,{...data,releaseUrl:'https://example.invalid/update'},id);
    assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),0);
    assert.equal(await page.locator('#codex-quota-trigger[data-cq-update]').count(),0);
    assert.equal(await page.locator('#codex-quota-trigger .cq-trigger-update').isVisible(),false);
    const bounds=await page.locator('.cq-settings-button').boundingBox();
    const triggerBounds=await page.locator('#codex-quota-trigger').boundingBox();
    await replyRelease(page,data,id);assert.deepEqual(await page.locator('.cq-settings-button').boundingBox(),bounds);
    assert.deepEqual(await page.locator('#codex-quota-trigger').boundingBox(),triggerBounds);
    assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),1);
    assert.equal(await page.locator('#codex-quota-trigger[data-cq-update]').count(),1);
    assert.equal(await page.locator('#codex-quota-trigger .cq-trigger-update').isVisible(),true);
    assert.equal(await page.locator('[popover]:popover-open').count(),1);
    await page.evaluate(()=>{Object.defineProperty(document,'visibilityState',{configurable:true,get:()=> 'hidden'});document.dispatchEvent(new Event('visibilitychange'));});
    await page.locator('.cq-settings-button').evaluate(el=>el.click());
    assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),1);
    await page.evaluate(()=>{delete document.visibilityState;document.dispatchEvent(new Event('visibilitychange'));});await settle(page);
    assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),0);
    assert.equal(await page.evaluate(()=>globalThis.__codexQuotaReleaseSeen),'2.8.0');
    assert.equal(await page.locator('.cq-release-link').getAttribute('href'),data.releaseUrl);
  }finally{await close(page);}
});


test('DPR and CSS zoom preserve the native-sized popup gap, clipping and independent entry',async()=>{
  for(const dpr of [1,1.25,2])for(const zoom of [.8,1,1.25,2]) {
    const page=await pageFor(officialPayload(),{width:720,height:800},{deviceScaleFactor:dpr});
    try {
      await page.evaluate(zoom=>{document.body.style.zoom=String(zoom);document.body.style.height=(innerHeight/zoom)+'px';document.querySelector('.sidebar-navigation').style.width='.009px';},zoom);await settle(page);
      await showLocalUsage(page);const request=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(request.range),request.id);
      const g=await geometry(page);
      assert.ok(g.popup.left>=12-1&&g.popup.right<=720-12+1&&g.popup.top>=12-1&&g.popup.bottom<=800-12+1,JSON.stringify({dpr,zoom,g}));
      assert.ok(Math.abs(g.popup.left-g.trigger.right-4*zoom)<1,`native gap drifted at DPR ${dpr}, zoom ${zoom}: ${JSON.stringify(g)}`);
      assert.ok(Math.abs(g.popup.width-280*zoom)<1);
      assert.ok(g.trigger.bottom<=g.help.top);
    }finally{await close(page);}
  }
});

test('replaced native anchors and streamed main content preserve a single stable entry without observer loops',async()=>{
  const page=await pageFor();
  try {
    await page.evaluate(()=>{
      const n=document.getElementById('help'),copy=n.cloneNode(true);copy.id='help';n.replaceWith(copy);
      const stream=document.createElement('div');stream.id='synthetic-stream';document.getElementById('chat').append(stream);
      for(let i=0;i<50;i++)stream.textContent='token '+i;
    });await settle(page);
    assert.equal(await page.locator('#codex-quota-trigger').count(),1);
    assert.equal(await page.locator('#codex-quota-trigger').evaluate(t=>t.nextElementSibling===document.getElementById('help')),true);
    const scans=await page.evaluate(()=>layoutScans);await page.waitForTimeout(250);assert.equal(await page.evaluate(()=>layoutScans),scans);
    await page.evaluate(()=>document.getElementById('help').remove());await settle(page);
    assert.equal(await page.locator('#codex-quota-trigger').isVisible(),true,'older host fallback is still a rail entry, never a footer');
    assert.equal(await page.locator('#codex-quota-footer').count(),0);
  }finally{await close(page);}
});


test('late notification permission cannot override a newer toggle or resurrect a disposed settings view',async()=>{
  for(const action of ['turn-off','other-window','reinjection','leave-settings']){
    const {context,pages:[page,other]}=await sharedPages(action==='other-window'?2:1);try{
      await update(page,officialPayload());await open(page);await page.locator('.cq-settings-button').click();await page.locator('[data-settings=alerts]').click();await page.locator('[name=alerts]').check();
      await page.evaluate(()=>Object.defineProperty(Notification,'requestPermission',{configurable:true,value:()=>new Promise(resolve=>globalThis.permissionReply=resolve)}));
      await page.locator('[name=system]').check();
      if(action==='turn-off')await page.locator('[name=system]').uncheck();
      else if(action==='other-window'){
        await other.evaluate(()=>localStorage.setItem('codex-usage-card.settings.v2',JSON.stringify({system:false})));
        await page.waitForFunction(()=>!document.querySelector('[name=system]').checked);
      }
      else if(action==='reinjection')await page.evaluate(source);
      else await page.locator('#cq-settings header button').click();
      await page.evaluate(()=>permissionReply('granted'));await settle(page);
      assert.equal(await page.locator('#codex-quota-trigger').count(),1);
      assert.equal(await page.locator('#codex-quota-popover').count(),1);
      assert.notEqual(await page.evaluate(()=>JSON.parse(localStorage.getItem('codex-usage-card.settings.v2')||'{}').system),true);
      if(action==='turn-off'||action==='other-window')assert.equal(await page.locator('[name=system]').isChecked(),false);
      else assert.equal(await page.locator('#cq-settings').count(),0);
    }finally{await context.close();}
  }
});



test('self-drawn switches expose only relevant controls and survive host reset and synced preferences',async()=>{
  const {context,pages:[page,other]}=await sharedPages(2);try{
    await page.addStyleTag({content:'input[type=checkbox]{appearance:none;background:transparent;border:0}'});
    await update(page,officialPayload());await open(page);await page.locator('.cq-settings-button').click();
    assert.deepEqual(await page.locator('.cq-settings-tabs button').allTextContents(),['通用','提醒','同步','更多']);
    assert.equal(await page.locator('[name=hour12]').isVisible(),true);
    await page.locator('[data-settings=alerts]').click();
    assert.equal(await page.locator('#cq-settings .cq-alert-options input[type=checkbox][role=switch]').count(),3);
    assert.equal(await page.locator('[name=hour12]').isVisible(),false,'time format belongs in General');
    assert.equal(await page.locator('[name=thresholds]').isVisible(),false);
    assert.equal(await page.locator('[name=system]').isVisible(),false);
    assert.equal(await page.locator('.cq-copy').isVisible(),false);
    const alerts=page.locator('[name=alerts]'),track=page.locator('[name=alerts] + .cq-switch-track');
    const off=await track.evaluate(el=>getComputedStyle(el).backgroundColor);
    await alerts.focus();await page.keyboard.press('Space');assert.equal(await alerts.isChecked(),true);
    assert.equal(await page.locator('[name=thresholds]').isVisible(),true);
    assert.equal(await page.locator('[name=system]').isVisible(),true);
    for(const current of await page.locator('.cq-switch-track:visible').all()){
      const box=await current.boundingBox();assert.equal(box.width,30);assert.equal(box.height,17);
      assert.equal(await current.evaluate(el=>getComputedStyle(el,'::after').width),'13px');assert.equal(await current.evaluate(el=>getComputedStyle(el,'::after').height),'13px');
    }
    assert.notEqual(await track.evaluate(el=>getComputedStyle(el).backgroundColor),off);
    assert.equal(await track.evaluate(el=>new DOMMatrixReadOnly(getComputedStyle(el,'::after').transform).m41),13);
    assert.equal(await track.evaluate(el=>getComputedStyle(el).outlineWidth),'2px');
    assert.equal(await track.evaluate(el=>getComputedStyle(el,'::after').transitionDuration),'0s');
    await page.emulateMedia({reducedMotion:'no-preference'});assert.equal(await track.evaluate(el=>getComputedStyle(el,'::after').transitionDuration),'0.16s');await page.emulateMedia({reducedMotion:'reduce'});
    await page.evaluate(()=>Object.defineProperty(Notification,'requestPermission',{configurable:true,value:async()=> 'denied'}));
    await page.locator('[name=system]').click();await page.waitForFunction(()=>document.querySelector('[name=system]').checked===false);
    assert.equal(await page.locator('[name=system] + .cq-switch-track').evaluate(el=>getComputedStyle(el).backgroundColor),off);
    await other.evaluate(()=>{const key='codex-usage-card.settings.v2';localStorage.setItem(key,JSON.stringify({...JSON.parse(localStorage.getItem(key)),alerts:false}));});
    await page.waitForFunction(()=>document.querySelector('[name=alerts]').checked===false);assert.equal(await track.evaluate(el=>getComputedStyle(el).backgroundColor),off);
    assert.equal(await page.locator('[name=thresholds]').isVisible(),false);
    assert.equal(await page.locator('[name=system]').isVisible(),false);
    assert.equal(await track.evaluate(el=>{const transform=getComputedStyle(el,'::after').transform;return transform==='none'?0:new DOMMatrixReadOnly(transform).m41}),0);
    await page.locator('[name=recovery]').check();assert.equal(await page.locator('[name=system]').isVisible(),true);
    assert.equal(await page.locator('[name=thresholds]').isVisible(),false,'recovery alerts do not enable low-quota thresholds');
    await alerts.check();
    await page.locator('[name=thresholds]').fill(' 20，10 ');
    await page.locator('[name=thresholds]').press('Tab');
    assert.equal(await page.locator('[name=thresholds]').inputValue(),'20,10');
    assert.ok(await page.locator('label:has([name=thresholds])').evaluate(el=>getComputedStyle(el,'::before').height==='1px' && getComputedStyle(el,'::before').left==='12px'));
    assert.equal(await page.locator('.cq-tools').isVisible(),false);
    await page.emulateMedia({forcedColors:'active'});assert.equal(await track.isVisible(),true);
    assert.notEqual(await track.evaluate(el=>getComputedStyle(el).backgroundColor),await page.locator('[name=system] + .cq-switch-track').evaluate(el=>getComputedStyle(el).backgroundColor));
    await page.emulateMedia({forcedColors:'none'});
    await page.locator('[data-settings=tools]').click();
    await page.evaluate(()=>{const debug=console.debug;console.debug=(...args)=>{if(args[0]==='__codexQuotaDoctorRequest__')globalThis.testDiagnosisId=args[1];debug(...args);};});
    await page.locator('.cq-doctor').click();await page.evaluate(()=>__codexQuotaUpdateDiagnosis(null,testDiagnosisId));assert.equal(await page.locator('.cq-copy').isVisible(),false);
    await page.locator('.cq-doctor').click();
    await page.evaluate(()=>__codexQuotaUpdateDiagnosis({errorCode:'TIMEOUT'},'stale-request'));
    assert.match(await page.locator('#cq-diagnosis').innerText(),/正在检查/);
    await page.evaluate(()=>__codexQuotaUpdateDiagnosis({CardVisible:false,StageCodes:['CARD_NOT_VISIBLE']},testDiagnosisId));assert.match(await page.locator('#cq-diagnosis').innerText(),/CARD_NOT_VISIBLE/);
    assert.equal(await page.locator('.cq-copy').isVisible(),true,'a successful diagnostic response can be copied even when it reports an unhealthy entry');
    const build=await page.evaluate(()=>globalThis.__codexQuotaUiBuild);
    assert.match(build.version,/^\d+\.\d+\.\d+$/);
    assert.match(build.hash,/^[a-f0-9]{64}$/);
    await page.locator('.cq-doctor').click();
    await page.evaluate(version=>__codexQuotaUpdateDiagnosis({HelperVersion:version,UiVersion:'3.1.2',UiBuildMatches:false,StageCodes:['UI_BUILD_MISMATCH']},testDiagnosisId),build.version);
    const diagnosis=page.locator('#cq-diagnosis');
    assert.ok((await diagnosis.innerText()).includes(`后台版本: v${build.version}`));
    assert.match(await diagnosis.innerText(),/已加载界面: v3\.1\.2[\s\S]*版本一致性: 不匹配/);
    await page.locator('.cq-doctor').click();
    await page.evaluate(version=>__codexQuotaUpdateDiagnosis({errorCode:'PWSH7_NOT_FOUND',HelperVersion:version,UiVersion:version,UiBuildMatches:true},testDiagnosisId),build.version);
    assert.match(await diagnosis.innerText(),/请安装 PowerShell 7/);
    assert.match(await diagnosis.innerText(),/版本一致性: 匹配/);
    assert.equal(await page.locator('.cq-copy').isVisible(),true,'version evidence is copyable when the shell check fails');
    await page.locator('#cq-settings header button').click();assert.equal(await page.locator('.cq-settings-button').evaluate(el=>el===document.activeElement),true);
    await page.evaluate(source);await page.locator('.cq-settings-button').click();assert.equal(await page.locator('[name=alerts]').isChecked(),true);assert.equal(await page.locator('#codex-quota-popover').count(),1);
  }finally{await context.close();}
});

test('background account samples reject mismatched and old-session callbacks independently of the local popup',async()=>{
  const page=await pageFor(null);
  try {
    await page.evaluate(()=>{delete globalThis.__codexQuotaOfficialLoaded;globalThis.__codexQuotaOfficialNextAutoAttemptAt=0;});
    await page.evaluate(source);await settle(page);
    const first=await page.evaluate(()=>__codexQuotaOfficialRequestId);assert.equal(typeof first,'string');
    const good=officialPayload();
    await page.evaluate(data=>__codexQuotaUpdateOfficial(data,'retired-request'),good);
    assert.equal(await page.evaluate(()=>globalThis.__codexQuotaOfficialPayload||null),null);
    await page.evaluate(({data,id})=>__codexQuotaUpdateOfficial(data,id),{data:good,id:first});
    assert.deepEqual(await page.evaluate(()=>__codexQuotaOfficialPayload),good);
    await showLocalUsage(page);const local=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(local.range),local.id);
    await page.evaluate(()=>{globalThis.__codexQuotaSessionScope='second-account';__codexQuotaResetSession();});
    await page.evaluate(source);await settle(page);
    const second=await page.evaluate(()=>__codexQuotaOfficialRequestId);assert.notEqual(second,first);
    await page.evaluate(({data,id})=>__codexQuotaUpdateOfficial(data,id),{data:good,id:first});
    assert.equal(await page.evaluate(()=>globalThis.__codexQuotaOfficialPayload||null),null);
    const failure={errorCode:'NETWORK_ERROR',retryReason:'server',retryAt:new Date(Date.now()+120000).toISOString()};
    await page.evaluate(({data,id})=>__codexQuotaUpdateOfficial(data,id),{data:failure,id:second});
    assert.equal(await page.locator('#codex-quota-trigger').isVisible(),true);assert.equal(await page.locator('#codex-quota-trigger').getAttribute('data-cq-kind'),'local');
    assert.ok(await page.evaluate(()=>__codexQuotaOfficialCooldownUntil>Date.now()));
    assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),false);
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=tools]').click();
    assert.match(await page.locator('#cq-quota-retry').innerText(),/官方要求等待.*重试/);
    await update(page,{...failure,retryReason:'network'});
    assert.match(await page.locator('#cq-quota-retry').innerText(),/网络故障.*重试/);
  }finally{await close(page);}
});


test('viewed versions persist across reinjection and cannot regress between two windows',async()=>{
  const {context,pages}=await sharedPages(2);
  try {
    for(const page of pages){const id=await releaseProbe(page);await open(page);await replyRelease(page,releasePayload(),id);assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),1);}
    await pages[0].locator('.cq-settings-button').click();await pages[1].waitForFunction(()=>!document.querySelector('.cq-settings-button[data-cq-update]'));
    assert.equal(await pages[0].evaluate(()=>localStorage.getItem('codex-usage-card.release-seen.v1')),'2.8.0');
    await pages[0].locator('#cq-settings header button').click();
    const second=pages[1];
    await second.locator('.cq-settings-button').click();
    await second.locator('[data-settings=tools]').click();
    await second.locator('.cq-check-release').click();
    const id=await second.evaluate(()=>__releaseRequests.at(-1));
    assert.equal(await second.evaluate(()=>__releaseRequests.length),2);
    await second.locator('#cq-settings header button').click();
    await replyRelease(second,releasePayload({latestVersion:'2.9.0',releaseUrl:'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v2.9.0'}),id);
    assert.equal(await pages[1].locator('.cq-settings-button[data-cq-update]').count(),1);
    await pages[1].locator('.cq-settings-button').click();await pages[0].waitForFunction(()=>localStorage.getItem('codex-usage-card.release-seen.v1')==='2.9.0');
    await pages[0].locator('.cq-settings-button').click();
    for(const page of pages)assert.equal(await page.evaluate(()=>localStorage.getItem('codex-usage-card.release-seen.v1')),'2.9.0','an older cached window cannot lower the read version');
    await pages[0].evaluate(source);await settle(pages[0]);assert.equal(await pages[0].locator('.cq-settings-button[data-cq-update]').count(),0);
    assert.equal(await pages[0].evaluate(()=>__releaseRequests.length),1,'reinjection keeps the cached next check time');
  }finally{for(const page of pages)await close(page);await context.close();}
});

test('proxy settings send only validated endpoints and retry local transport failures without bypassing the server',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install();
    await page.evaluate(()=>{
      globalThis.networkRequests=[];
      const debug=console.debug;
      console.debug=(...args)=>{if(args[0]==='__codexQuotaNetworkRequest__') networkRequests.push({id:args[1],query:JSON.parse(args[2])});debug(...args);};
    });
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=tools]').click();
    assert.deepEqual(await page.evaluate(()=>networkRequests[0].query),{});
    await page.evaluate(()=>__codexQuotaUpdateNetwork({NetworkMode:'system'},networkRequests[0].id));
    await page.locator('[name=proxy-mode]').selectOption('proxy');
    const endpoint=page.locator('[name=proxy-endpoint]');
    await endpoint.fill('http://user:fixture@localhost:8080');
    await page.locator('.cq-network button').click();
    assert.equal(await page.evaluate(()=>networkRequests.length),1);
    await endpoint.fill('http://127.0.0.1:8080');
    await page.locator('.cq-network button').click();
    assert.deepEqual(await page.evaluate(()=>networkRequests[1].query),{mode:'proxy',endpoint:'http://127.0.0.1:8080'});
    await page.evaluate(()=>__codexQuotaUpdateNetwork({NetworkMode:'proxy',ProxyEndpoint:'http://127.0.0.1:8080'},networkRequests[1].id));
    assert.equal(await endpoint.inputValue(),'http://127.0.0.1:8080');
    const retryAt=new Date(Date.now()+120000).toISOString();
    await update(page,{errorCode:'DNS_FAILED',retryReason:'network',networkGeneration:0,retryAt});
    await page.evaluate(()=>__codexQuotaNetworkChanged(1));
    assert.equal(await page.evaluate(()=>__codexQuotaOfficialCooldownUntil),0);
    await page.clock.runFor(1050);
    await page.waitForFunction(()=>globalThis.__codexQuotaOfficialRequestId);
    await update(page,{errorCode:'RATE_LIMITED',retryReason:'server',networkGeneration:1,retryAt});
    const deadline=await page.evaluate(()=>__codexQuotaOfficialCooldownUntil);
    await page.evaluate(()=>__codexQuotaNetworkChanged(2));
    assert.equal(await page.evaluate(()=>__codexQuotaOfficialCooldownUntil),deadline);
  }finally{await close(page);}
});

test('display and local budget settings use loaded usage without extra account requests',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install({time:new Date('2026-11-04T12:30:00')});
    await showLocalUsage(page);
    const pending=await localUsageRequest(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=display]').click();
    await page.locator('[name=hour12]').check();
    await page.locator('[name=turnUnit]').selectOption('tokens');
    await page.locator('[name=turnBadges]').uncheck();
    assert.equal(await page.locator('[name=turnUnit]').isVisible(),false);
    await page.locator('[data-settings=alerts]').click();
    await page.locator('.cq-budget summary').click();
    await page.locator('[name=budgetPeriod]').selectOption('today');
    await page.locator('[name=budgetLimit]').fill('1000');
    await page.locator('[name=budgetLimit]').press('Tab');
    await page.evaluate(()=>{
      globalThis.testNotificationTags=[];
      globalThis.Notification=class {
        static permission='granted';
        static requestPermission(){return Promise.resolve('granted');}
        constructor(title, options){testNotificationTags.push(options.tag);}
      };
    });
    await page.locator('[name=system]').check();
    await page.getByRole('button',{name:'发送测试通知'}).click();
    assert.deepEqual(await page.evaluate(()=>testNotificationTags),['codex-usage-card-test']);
    await page.locator('#cq-settings header button').click();
    await updateLocalUsage(page,localUsagePayload(pending.range),pending.id);
    assert.match(await page.locator('.cq-local-budget-status').innerText(),/已达到今日预算.*1,000 token/);
    assert.match(await page.locator('.cq-local-result-stamp').textContent(),/下午|AM|PM/);
    assert.equal(await page.locator('.cq-local-result-stamp').isVisible(),false);
    assert.equal((await localUsageRequest(page)).id,pending.id);
    assert.equal(await page.evaluate(()=>Boolean(globalThis.__codexQuotaOfficialRequestId)),false);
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

test('all usage-card pickers share the theme, fit a short window and dismiss before their panels',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:420});try{
  const inspectPicker=async picker=>{
    await picker.click();
    await picker.waitFor({state:'visible'});
    const metrics=await picker.evaluate(el=>{
      const picker=getComputedStyle(el,'::picker(select)'),card=getComputedStyle(el.closest('#codex-quota-popover'));
      const row=el.selectedOptions[0].getBoundingClientRect();
      return {open:el.matches(':open'),appearance:picker.appearance,background:picker.backgroundColor,card:card.backgroundColor,
        radius:picker.borderRadius,height:parseFloat(picker.height),maximum:innerHeight/2,
        overflow:picker.overflowY,top:row.top,left:row.left,right:row.right,viewport:innerWidth};
    });
    assert.equal(metrics.open,true);
    assert.equal(metrics.appearance,'base-select');
    assert.equal(metrics.background,metrics.card);
    assert.equal(metrics.radius,'12px');
    assert.equal(metrics.overflow,'auto');
    assert.ok(metrics.height>0&&metrics.height<=metrics.maximum&&metrics.top>=0&&metrics.left>=0&&metrics.right<=metrics.viewport,JSON.stringify(metrics));
    await page.keyboard.press('Escape');
    assert.equal(await picker.evaluate(el=>el.matches(':open')),false);
    assert.equal(await picker.isVisible(),true,'Escape keeps the parent pane open');
    assert.equal(await picker.evaluate(el=>document.activeElement===el),true);
  };
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:null,status:'needs_plan',models:null,apiModels:null};
  await updateLocalUsage(page,localUsagePayload(range,{reference}),id);
  await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=display]').click();
  const picker=page.getByRole('combobox',{name:'统计时区'});
  await inspectPicker(picker);
  await inspectPicker(page.locator('[name=turnUnit]'));
  await page.locator('[data-settings=alerts]').click();
  await page.locator('.cq-budget summary').click();
  const budgetPeriod=page.locator('[name=budgetPeriod]');
  await inspectPicker(budgetPeriod);
  await budgetPeriod.selectOption('today');
  await inspectPicker(page.locator('[name=budgetUnit]'));
  await page.locator('[data-settings=tools]').click();
  await inspectPicker(page.locator('[name=proxy-mode]'));
  await page.locator('[data-settings=display]').click();
  await inspectPicker(page.locator('.cq-local-reference-plan'));
  await page.locator('#cq-settings header button').click();
  await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=display]').click();
  await picker.click();
  await picker.getByRole('option',{name:'新西兰',exact:true}).click();
  assert.equal(await picker.inputValue(),'Pacific/Auckland');
  assert.equal((await localUsageRequest(page)).range.timeZone,'Pacific/Auckland');
 }finally{await close(page);}
});

test('settings body keeps a thin scroll indicator and a fixed header',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:420});try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(range),id);
  await openReferences(page);await settle(page);
  const reference=page.locator('#cq-settings .cq-local-reference');
  assert.equal(await reference.evaluate(el=>el.open),true);
  assert.equal(await page.locator('[data-settings=tools]').getAttribute('aria-pressed'),'true');
  await page.locator('#cq-settings .cq-local-estimate-methods > summary').click();await page.locator('#cq-settings .cq-local-caveats > summary').click();await settle(page);
  const body=page.locator('#cq-settings .cq-settings-body'),header=page.locator('#cq-settings header');
  const before=await header.boundingBox();
  const info=await body.evaluate(el=>{const s=getComputedStyle(el);const before=el.scrollTop;el.scrollTop=el.scrollHeight;return {overflow:s.overflowY,scrollbar:s.scrollbarWidth,webkit:getComputedStyle(el,'::-webkit-scrollbar').width,height:el.clientHeight,total:el.scrollHeight,before,after:el.scrollTop};});
  assert.ok(['auto','scroll'].includes(info.overflow),JSON.stringify(info));assert.equal(info.scrollbar,'thin');assert.ok(info.total>info.height&&info.after>info.before,JSON.stringify(info));
  const after=await header.boundingBox();assert.ok(Math.abs(before.y-after.y)<.5,'settings title stays anchored while its body scrolls');
  const popup=(await geometry(page)).popup;assert.ok(popup.top>=11&&popup.bottom<=409&&popup.left>=11&&popup.right<=379,JSON.stringify(popup));
  await page.locator('#cq-settings header button').click();await page.locator('.cq-settings-button').click();await settle(page);
  assert.equal(await page.locator('#cq-settings .cq-settings-body').evaluate(el=>el.scrollTop),0);
 }finally{await close(page);}
});


test('popup uses a 280px minimum across host zoom and follows wider avatar menus',async()=>{
 for(const zoom of [1,1.25,1.5]){const page=await pageFor(officialPayload(),{width:720,height:800});try{
  await page.evaluate(zoom=>{document.body.style.zoom=String(zoom);document.body.style.height=(innerHeight/zoom)+'px';},zoom);await settle(page);
  await page.locator('#native-menu').evaluate(el=>el.style.width='320px');
  await page.locator('#help').click();await settle(page);
  await page.locator('#codex-quota-trigger').click();await settle(page);
  assert.ok(Math.abs((await geometry(page)).popup.width-280*zoom)<1,'the quota menu does not supply the width');
  await collapse(page);
  for(const width of [228,300]){
   await page.locator('#profile-menu').evaluate((el,width)=>el.style.width=width+'px',width);
   await page.locator('#profile').click();await settle(page);
   const nativeWidth=(await page.locator('#profile-menu').boundingBox()).width;
   await page.locator('#codex-quota-trigger').click();await settle(page);
   assert.equal(await page.locator('#profile-menu').evaluate(el=>el.matches(':popover-open')),false);
   const popup=(await geometry(page)).popup;
   assert.ok(Math.abs(popup.width-Math.max(280*zoom,nativeWidth))<1,JSON.stringify({zoom,width,nativeWidth,popup}));
   assert.ok(popup.left>=11&&popup.right<=709);
   await collapse(page);
  }
 }finally{await close(page);}}
});

test('a new Pro account can choose a reference tier before it has usage', async () => {
 const page = await pageFor({...officialPayload(), planName:'pro'});
 try {
  await showLocalUsage(page);
  let {range, id} = await localUsageRequest(page);
  const reference = {status:'needs_plan', planName:'pro', selectedPlan:null, models:null};
  await updateLocalUsage(page, {...localUsagePayload(range, {models:[], eventCount:0}), reference}, id);
  const choose = page.getByRole('button', {name:'选择 Pro 参考档位以开启估算'});
  await choose.click();
  const plan = page.getByRole('combobox', {name:'Pro 参考套餐'});
  assert.equal(await plan.inputValue(), '');
  await plan.selectOption('pro100');
  ({range} = await localUsageRequest(page));
  assert.equal(range.referencePlan, 'pro100');
  assert.equal(range.saveReferencePlan, true);
 } finally { await close(page); }
});

test('account tier survives helper reinjection and stays isolated between accounts',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{__codexQuotaSessionScope='account-a-first';__codexQuotaReferencePlan='pro200'});
  await page.evaluate(source);await settle(page);await showLocalUsage(page);
  let {range,id}=await localUsageRequest(page);assert.equal(range.referencePlan,'pro200');
  await updateLocalUsage(page,localUsagePayload(range),id);
  await page.locator('.cq-settings-button').click();
  assert.equal(await page.locator('[data-settings=display]').getAttribute('aria-pressed'),'true');
  assert.equal(await page.locator('.cq-local-reference-plan').inputValue(),'pro200');
  await page.locator('.cq-local-reference-plan').selectOption('pro100');
  ({range,id}=await localUsageRequest(page));assert.equal(range.referencePlan,'pro100');assert.equal(range.saveReferencePlan,true);
  await updateLocalUsage(page,{...localUsagePayload(range),referencePlanSaveError:true},id);
  assert.match(await page.locator('.cq-local-reference-status').textContent(),/保存失败/);
  await page.evaluate(()=>{__codexQuotaSessionScope='account-a-restarted';__codexQuotaReferencePlan='pro100'});
  await page.evaluate(source);await settle(page);await showLocalUsage(page);
  ({range}=await localUsageRequest(page));assert.equal(range.referencePlan,'pro100');
  await page.evaluate(()=>{__codexQuotaSessionScope='account-b';__codexQuotaReferencePlan=''});
  await page.evaluate(source);await settle(page);await showLocalUsage(page);
  ({range}=await localUsageRequest(page));assert.equal(range.referencePlan,'');
 }finally{await close(page)}
});

test('previous-message summaries use the same single-turn quota lookup',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{
   const info=console.info;globalThis.turnRequests=[];
   console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')turnRequests.push({id:args[1],query:structuredClone(__codexQuotaTurnUsageQuery)});info.apply(console,args)};
   document.querySelector('#chat').innerHTML=`<div data-content-search-turn-key="turn-zh"><div class="text-size-chat text-secondary"><button>上 1,089 条消息</button></div></div><div data-content-search-turn-key="turn-en"><div class="text-size-chat text-secondary"><button>1 previous message</button></div></div><div data-content-search-turn-key="turn-en-many"><div class="text-size-chat text-secondary"><button>23 previous messages</button></div></div><div data-content-search-turn-key="turn-worked"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div><div data-content-search-turn-key="unrelated"><div class="text-size-chat text-secondary"><button>上 89 条消息记录</button></div></div>`;
  });
  await page.waitForFunction(()=>turnRequests.length===1);const req=await page.evaluate(()=>turnRequests[0]);
  assert.deepEqual(req.query.turnIds,['turn-zh','turn-en','turn-en-many','turn-worked']);
  const reference={status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6-astra':10000000},apiModels:{'gpt-6-astra':100}};
  const row=id=>({turnId:id,models:[{model:'gpt-6-astra',inputTokens:100000,cachedInputTokens:50000,outputTokens:10000,totalTokens:110000}],eventCount:1,partial:false,issues:[],status:'complete'});
  await page.evaluate(({req,reference,rows})=>__codexQuotaUpdateTurnUsage({reference,turns:rows},req.id),{req,reference,rows:[row('turn-zh'),{...row('turn-en'),models:[],eventCount:0,status:'unavailable'},row('turn-en-many'),row('turn-worked')]});
  assert.match(await page.locator('[data-content-search-turn-key="turn-zh"] .cq-turn-usage').innerText(),/估算.*%/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-en"] .cq-turn-usage').innerText(),/暂不可用/);
  assert.equal(await page.locator('[data-content-search-turn-key="unrelated"] .cq-turn-usage').count(),0);
  await page.locator('[data-content-search-turn-key="unrelated"] button').evaluate(button=>{button.firstChild.data='上89条消息'});
  await page.waitForFunction(()=>turnRequests.length===2);const changed=await page.evaluate(()=>turnRequests[1]);
  assert.deepEqual(changed.query.turnIds,['unrelated']);
  await page.evaluate(({changed,reference,row})=>__codexQuotaUpdateTurnUsage({reference,turns:[row]},changed.id),{changed,reference,row:{...row('unrelated'),models:[],eventCount:0,status:'unavailable'}});
  assert.match(await page.locator('[data-content-search-turn-key="unrelated"] .cq-turn-usage').innerText(),/暂不可用/);
  await page.locator('[data-content-search-turn-key="turn-worked"] button').evaluate(button=>{button.textContent='上3条消息'});
  await page.waitForTimeout(300);assert.equal(await page.locator('[data-content-search-turn-key="turn-worked"] .cq-turn-usage').count(),1);
  assert.equal(await page.evaluate(()=>turnRequests.length),2);
 }finally{await close(page)}
});

test('running turns in different replies keep independent refresh deadlines and missing turns retry once',async()=>{
 const page=await pageFor();try{
  await page.clock.install();
  await page.evaluate(()=>{
   globalThis.observedTurns=[];
   const info=console.info;
   console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')observedTurns.push({id:args[1],ids:JSON.parse(args[2]).turnIds});info(...args);};
  });
  const add=(ids)=>page.evaluate(ids=>{for(const id of ids)document.querySelector('#chat').insertAdjacentHTML('beforeend',
    `<div data-content-search-turn-key="${id}"><div class="text-size-chat text-secondary"><button>用时 1m</button><button>上 2 条消息</button></div></div>`);},ids);
  const reply=(index,statuses)=>page.evaluate(({index,statuses})=>{
   const {id,ids}=observedTurns[index];
   const turns=ids.map((turnId,i)=>({turnId,models:[],eventCount:0,partial:false,issues:[],status:statuses[i]}));
   __codexQuotaUpdateTurnUsage({turns},id);
   return ids;
  },{index,statuses});
  await add(['turn-a']);await page.clock.runFor(300);
  assert.deepEqual(await reply(0,['running']),['turn-a']);
  await page.clock.fastForward(2000);
  await add(['turn-b','turn-c']);await page.clock.runFor(300);
  assert.deepEqual(await reply(1,['running','unavailable']),['turn-b','turn-c']);
  assert.equal(await page.locator('.cq-turn-usage').count(),3);
  await page.clock.runFor(8000);
  assert.deepEqual(await reply(2,['complete']),['turn-a']);
  await page.clock.runFor(2500);
  assert.deepEqual(await reply(3,['complete']),['turn-b']);
  await page.clock.runFor(21000);
  assert.deepEqual(await reply(4,['unavailable']),['turn-c']);
  await page.clock.fastForward(31000);
  assert.equal(await page.evaluate(()=>observedTurns.length),5);
 }finally{await close(page);}
});

test('scrolling unchanged turns does not rewrite quota labels',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{
   const info=console.info;globalThis.turnRequests=[];
   console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')turnRequests.push(args[1]);info.apply(console,args)};
   document.querySelector('#chat').innerHTML='<div data-content-search-turn-key="stable-turn"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>';
  });
  await page.waitForFunction(()=>turnRequests.length===1);
  await page.evaluate(()=>__codexQuotaUpdateTurnUsage({reference:{status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6-astra':10000000},apiModels:{'gpt-6-astra':100}},turns:[{turnId:'stable-turn',models:[{model:'gpt-6-astra',inputTokens:100000,cachedInputTokens:50000,outputTokens:10000,totalTokens:110000}],eventCount:1,partial:false,issues:[],status:'complete'}]},turnRequests[0]));
  await page.waitForFunction(()=>document.querySelector('.cq-turn-usage')?.textContent.includes('%'));
  await page.waitForTimeout(300);
  await page.evaluate(()=>{globalThis.labelChanges=0;const label=document.querySelector('.cq-turn-usage');globalThis.labelChangeObserver=new MutationObserver(records=>labelChanges+=records.length);labelChangeObserver.observe(label,{attributes:true,childList:true,subtree:true,characterData:true})});
  for(let i=0;i<3;i++){await page.evaluate(()=>document.dispatchEvent(new Event('scroll')));await page.waitForTimeout(260)}
  assert.equal(await page.evaluate(()=>labelChanges),0,'unchanged scroll must not rewrite label text or attributes');
  assert.equal(await page.evaluate(()=>turnRequests.length),1,'unchanged scroll must not query logs again');
 }finally{await close(page)}
});

test('a Pro reply without a reference opens reference settings by keyboard',async()=>{
  const page=await pageFor({...officialPayload(),planName:'pro'});
  try {
    await page.evaluate(()=>{
      const info=console.info;
      console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')globalThis.missingReferenceRequest=args[1];info.apply(console,args);};
      document.getElementById('chat').innerHTML='<div data-content-search-turn-key="turn-pro"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>';
    });
    await page.waitForFunction(()=>globalThis.missingReferenceRequest);
    await page.evaluate(()=>__codexQuotaUpdateTurnUsage({turns:[{turnId:'turn-pro',status:'complete',eventCount:1,partial:false,issues:[],
      models:[{model:'gpt-6-astra',inputTokens:20,cachedInputTokens:0,outputTokens:4,totalTokens:24}]}]},missingReferenceRequest));
    const badge=page.getByRole('button',{name:/缺少基准/});
    await badge.press('Enter');
    await page.locator('#cq-settings .cq-local-reference-plan').waitFor();
    assert.equal(await page.locator('[data-settings=display]').getAttribute('aria-pressed'),'true');
    assert.equal(await page.locator('.cq-local-reference-plan').evaluate(el=>el===document.activeElement),true);
  } finally {await close(page);}
});

test('turn estimates follow native duration controls and reject stale or incomplete replies',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{
   const info=console.info;globalThis.turnRequests=[];
   console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')turnRequests.push({id:args[1],query:structuredClone(__codexQuotaTurnUsageQuery)});info.apply(console,args);};
   const chat=document.querySelector('#chat');chat.innerHTML=`<style>
     #chat .text-size-chat {font:430 14px/21px sans-serif}
     #chat .text-size-chat button {display:inline-flex;align-items:center;vertical-align:middle;border:0;padding:0;font:inherit;color:rgba(42,39,35,.494)}
     #chat .tabular-nums {font-variant-numeric:tabular-nums}
     </style>
     <div data-content-search-turn-key="turn-1"><div class="text-size-chat text-secondary"><button><span class="text-inherit tabular-nums">用时 8m 56s</span><svg width="12" height="12" aria-hidden="true"></svg></button></div></div>
     <div data-content-search-turn-key="turn-2"><div class="text-size-chat text-secondary"><button><span><span class="text-inherit tabular-nums">上 23 条消息</span></span><svg width="12" height="12" aria-hidden="true"></svg></button></div></div>`;
  });
  await page.waitForFunction(()=>turnRequests.length===1);const req=await page.evaluate(()=>turnRequests[0]);
  assert.deepEqual(req.query.turnIds,['turn-1','turn-2']);
  const model={model:'gpt-6-astra',inputTokens:100000,cachedInputTokens:50000,outputTokens:10000,totalTokens:110000};
  const reference={status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6-astra':10000000},apiModels:{'gpt-6-astra':100}};
  const row=(turnId,other={})=>({turnId,models:[model],eventCount:1,partial:false,issues:[],status:'complete',...other});
  await page.evaluate(({req,reference,row1,row2})=>__codexQuotaUpdateTurnUsage({reference,turns:[row1,row2]},req.id),{req,reference,row1:row('turn-1'),row2:row('turn-2',{partial:true})});
  const badge=page.locator('[data-content-search-turn-key="turn-1"] .cq-turn-usage');
  assert.match(await badge.innerText(),/周估算/);
  assert.match(await badge.getAttribute('title'),/11万 token · 缓存命中 50% · API 等值 ≈ \$/);
  await page.waitForTimeout(300);
  assert.match(await page.locator('[data-content-search-turn-key="turn-1"] .cq-turn-usage').innerText(),/估算.*%/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-2"] .cq-turn-usage').innerText(),/不完整/);
  assert.equal(await page.locator('.cq-turn-usage').count(),2);
  for(const zoom of [1,1.25,1.5]){
   await page.locator('#chat').evaluate((chat,zoom)=>{chat.style.zoom=zoom},zoom);
   const rows=await page.locator('.cq-turn-usage').evaluateAll(labels=>labels.map(label=>{
    const text=label.previousElementSibling.querySelector('.text-inherit');
    const metrics=node=>{
     const range=document.createRange();range.selectNodeContents(node);
     const rect=range.getBoundingClientRect(),s=getComputedStyle(node);
     return {top:rect.top,bottom:rect.bottom,typography:[s.fontFamily,s.fontSize,s.fontWeight,s.lineHeight,s.fontVariantNumeric,s.color]};
    };
    return [metrics(label),metrics(text)];
   }));
   for(const [label,native] of rows){
    assert.deepEqual(label.typography,native.typography);
    assert.ok(Math.abs(label.top-native.top)<.5 && Math.abs(label.bottom-native.bottom)<.5,JSON.stringify({zoom,label,native}));
   }
  }
  assert.equal(await page.evaluate(()=>turnRequests.length),1);
  await page.evaluate(()=>{document.querySelector('[data-content-search-turn-key="turn-1"]').remove();const e=document.createElement('div');e.dataset.contentSearchTurnKey='turn-3';e.innerHTML='<div class="text-size-chat text-secondary"><button>用时 1m</button></div>';document.querySelector('#chat').append(e);});
  await page.waitForFunction(()=>turnRequests.length===2);const next=await page.evaluate(()=>turnRequests[1]);
  assert.deepEqual(next.query.turnIds,['turn-3']);
  await page.evaluate(({req,reference,row1})=>__codexQuotaUpdateTurnUsage({reference,turns:[row1]},req.id),{req,reference,row1:row('turn-3')});
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-3"] .cq-turn-usage').innerText(),/%/);
  await page.evaluate(({next,reference,row3})=>__codexQuotaUpdateTurnUsage({reference,turns:[row3]},next.id),{next,reference,row3:row('turn-3',{models:[{...model,model:'unknown-model'}]})});
  assert.match(await page.locator('[data-content-search-turn-key="turn-3"] .cq-turn-usage').innerText(),/缺少基准/);
  await page.evaluate(()=>{document.querySelector('[data-content-search-turn-key="turn-3"]').dataset.contentSearchTurnKey='turn-4';});
  await page.waitForFunction(()=>turnRequests.length===3);const recycled=await page.evaluate(()=>turnRequests[2]);
  assert.deepEqual(recycled.query.turnIds,['turn-4']);
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').innerText(),/%/);
  const proxyReference={...reference,models:{...reference.models,'gpt-6.1-sol':20000000},apiModels:{...reference.apiModels,'gpt-6.1-sol':200}};
  const sol={...model,model:'gpt-6.2-sol'};
  await page.evaluate(({recycled,reference,row4})=>__codexQuotaUpdateTurnUsage({reference,turns:[row4]},recycled.id),{recycled,reference:proxyReference,row4:row('turn-4',{models:[sol,{...sol,model:'codex-auto-review'}]})});
  assert.match(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').innerText(),/间接估算.*0\.1%/);
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').innerText(),/不完整/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').getAttribute('title'),/周 API 等值/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').getAttribute('title'),/审核不占周额度/);
  await page.evaluate(()=>{document.querySelector('[data-content-search-turn-key="turn-4"]').dataset.contentSearchTurnKey='turn-5'});
  await page.waitForFunction(()=>turnRequests.length===4);const exempt=await page.evaluate(()=>turnRequests[3]);
  await page.evaluate(({exempt,reference,row5})=>__codexQuotaUpdateTurnUsage({reference,turns:[row5]},exempt.id),{exempt,reference:proxyReference,row5:row('turn-5',{models:[{...sol,model:'codex-auto-review'}]})});
  assert.match(await page.locator('[data-content-search-turn-key="turn-5"] .cq-turn-usage').innerText(),/估算.*0%/);
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-5"] .cq-turn-usage').innerText(),/不完整/);
  await page.evaluate(()=>{__codexQuotaSessionScope='another-account';__codexQuotaResetSession();});
  await page.waitForFunction(()=>turnRequests.length===5);const third=await page.evaluate(()=>turnRequests[4]);
  await page.evaluate(({next,reference,row2})=>__codexQuotaUpdateTurnUsage({reference,turns:[row2]},next.id),{next,reference,row2:row('turn-2')});
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-2"] .cq-turn-usage').innerText(),/%/);
  await page.evaluate(id=>__codexQuotaUpdateTurnUsage({errorCode:'LOCAL_USAGE_UNAVAILABLE'},id),third.id);
  assert.match(await page.locator('[data-content-search-turn-key="turn-2"] .cq-turn-usage').innerText(),/暂不可用/);
 }finally{await close(page);}
});


test('shared columns, selection markers and popup animation edges align under CSS zoom',async()=>{
 for (const zoom of [1.25,1.5]) {
  const page=await pageFor(officialPayload(),{width:720,height:800},{locale:'en-US',deviceScaleFactor:1.25,timezoneId:'Asia/Shanghai'});
  try {
   await page.clock.install({time:new Date('2026-11-18T12:30:00+08:00')});
   await page.evaluate(zoom=>{document.body.style.zoom=String(zoom);document.body.style.height=(innerHeight/zoom)+'px';},zoom);
   await showLocalUsage(page);const {range,id}=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(range),id);
   await page.locator('[data-period=custom]').click();await page.locator('[data-interval-minutes="60"]').click();
   const alignment=await page.evaluate(()=>{
    const rect=s=>document.querySelector(s).getBoundingClientRect(), center=r=>r.top+r.height/2;
    const compare=(first,second,edges)=>Math.max(...edges.map(edge=>Math.abs(rect(first)[edge]-rect(second)[edge])));
    return {
     date:compare('[name=intervalStart]','[name=intervalEnd]',['left','right']),
     time:compare('[name=intervalStartTime]','[name=intervalEndTime]',['left','right']),
     icons:Math.abs(center(rect('.cq-settings-button svg'))-center(rect('.cq-local-refresh svg'))),
     period:compare('[data-period][aria-pressed=true]','.cq-local-period-marker',['left','top','right','bottom']),
     preset:compare('[data-interval-minutes][aria-pressed=true]','.cq-interval-preset-marker:not([hidden])',['left','top','right','bottom']),
    };
   });
   for(const [name,error] of Object.entries(alignment))assert.ok(error<.2,`${zoom} ${name} is off by ${error}px`);
   await page.locator('[data-period=custom]').click();await page.emulateMedia({reducedMotion:'no-preference'});
   const compareFrames=async(selector,pane,reverse=false)=>{
    const result=await page.evaluate(({selector,pane,reverse})=>{
     const popup=document.getElementById('codex-quota-popover');
     const sample=()=>{
      const r=popup.getBoundingClientRect(),style=getComputedStyle(popup),scale=r.width/parseFloat(style.width);
      const edges=/^inset\(([^)]*?)(?: round|\))/.exec(style.clipPath)?.[1].split(' ').map(parseFloat);
      return {top:r.top+(edges?.[0]||0)*scale,bottom:r.bottom-(edges?.[2]??edges?.[0]??0)*scale,width:r.width,pane:document.querySelector(pane)?.getBoundingClientRect().width};
     };
     const pause=time=>{for(const a of popup.getAnimations()){a.pause();a.currentTime=time;}};
     const button=document.querySelector(selector),before=sample();button.click();pause(0);const after=sample();
     if(!reverse)return {before,after};
     pause(75);const midpoint=sample();button.click();pause(0);return {before,after,midpoint,reversed:sample()};
    },{selector,pane,reverse});
    for(const [first,last] of [[result.before,result.after],...(reverse?[[result.midpoint,result.reversed]]:[])]) {
     for(const edge of ['top','bottom','width'])assert.ok(Math.abs(first[edge]-last[edge])<.75,JSON.stringify({zoom,edge,first,last}));
     assert.ok(last.pane<=last.width&&last.width-last.pane<4,JSON.stringify({zoom,last}));
    }
    await finishAnimations(page);await assertMotionClean(page);
   };
   await compareFrames('.cq-local-highlights','#cq-local-usage',true);
   await compareFrames('.cq-settings-button','#cq-settings');
   await page.emulateMedia({reducedMotion:'reduce'});
   const settingsError=await page.locator('.cq-settings-tabs').evaluate(tabs=>Math.abs(tabs.querySelector('button[aria-pressed=true]').getBoundingClientRect().left-tabs.querySelector('i').getBoundingClientRect().left));
   assert.ok(settingsError<.2);
   await page.locator('#cq-settings header button').click();await page.locator('[data-period=week]').click();
   const week=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(week.range),week.id);
   const chartError=await page.locator('.cq-local-chart-plot').evaluate(plot=>{
    const center=node=>{const rect=node.getBoundingClientRect();return rect.left+rect.width/2;};
    const selected=plot.querySelector('[aria-pressed=true]');
    return Math.abs(center(selected.querySelector('.cq-local-day-bar'))-center(selected));
   });
   assert.ok(chartError<.2,`${zoom} selected bar is off center by ${chartError}px`);
  } finally {await close(page);}
 }
});

test('settings inherits the visible opening frame when today loads mid-animation',async()=>{
 const page=await pageFor(officialPayload(),{width:720,height:800},{reducedMotion:'no-preference'});
 try {
  await page.evaluate(()=>{
   const info=console.info;
   console.info=(...args)=>{if(args[0]==='__codexQuotaLocalUsageRequest__')globalThis.__codexQuotaLocalUsageTestRequestId=args[1];info.apply(console,args);};
  });
  await page.locator('#codex-quota-trigger').click();
  await page.waitForFunction(()=>document.querySelector('#codex-quota-popover[data-cq-rail-motion]'));
  const {range,id}=await localUsageRequest(page);
  const frames=await page.evaluate(({payload,id})=>{
   const popup=document.getElementById('codex-quota-popover');
   const hold=(animation,time)=>{animation.pause();animation.currentTime=time;};
   const sample=()=>{
    const r=popup.getBoundingClientRect(),css=getComputedStyle(popup);
    const inset=/^inset\(([^)]*?)(?: round|\))/.exec(css.clipPath)?.[1].split(' ').map(parseFloat);
    return {left:r.left,top:r.top+(inset?.[0]||0),bottom:r.bottom-(inset?.[2]??inset?.[0]??0),opacity:Number(css.opacity)};
   };
   for(const animation of popup.getAnimations())hold(animation,75);
   __codexQuotaUpdateLocalUsage(payload,id);
   const resize=popup.getAnimations().find(animation=>animation.effect.getKeyframes()[0].clipPath);
   if(resize)hold(resize,55);
   const before=sample();document.querySelector('.cq-settings-button').click();
   for(const animation of popup.getAnimations())hold(animation,0);
   return {before,after:sample(),resize:Boolean(resize)};
  },{payload:localUsagePayload(range),id});
  assert.equal(frames.resize,true,'a reply during opening still animates the height');
  for(const edge of ['top','bottom','left','opacity'])assert.ok(Math.abs(frames.before[edge]-frames.after[edge])<(edge==='opacity'?.01:.75),JSON.stringify({edge,...frames}));
  await finishAnimations(page);await assertMotionClean(page);
 } finally {await close(page);}
});

test('preview panes follow their content and keep the full date editor reachable in short windows',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:720},{timezoneId:'Asia/Shanghai',locale:'en-US'});try{
  await page.clock.install({time:new Date('2026-11-04T12:30:00+08:00')});
  await showLocalUsage(page);let {range,id}=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(range),id);
  const today=(await geometry(page)).popup;
  await page.locator('[data-period=week]').click();({range,id}=await localUsageRequest(page));await updateLocalUsage(page,localUsagePayload(range),id);
  const week=(await geometry(page)).popup;assert.ok(week.height>today.height&&week.width===today.width);
  await page.locator('.cq-settings-button').click();await settle(page);
  const settings=(await geometry(page)).popup;assert.equal(settings.width,today.width);
  const panelHeight=await page.locator('#cq-settings').evaluate(el=>el.getBoundingClientRect().height);
  assert.ok(Math.abs(settings.height-panelHeight)<=2,'settings fits its grouped cards');
  for(const section of ['tools','alerts','display']){
   await page.locator(`[data-settings=${section}]`).click();
   assert.equal(await page.locator(`[data-settings=${section}]`).getAttribute('aria-pressed'),'true');
  }
  await page.locator('#cq-settings header button').click();
  await page.setViewportSize({width:224,height:360});await settle(page);
  await page.locator('[data-period=custom]').click();
  assert.equal(await page.locator('.cq-interval-presets button').evaluateAll(nodes=>nodes.every(node=>node.scrollWidth<=node.clientWidth+1)),true);
  await page.locator('[data-date-field=intervalEnd]').click();await settle(page);
  const small=(await geometry(page)).popup;
  assert.ok(small.top>=11&&small.bottom<=349&&small.height<=336&&small.left>=11&&small.right<=213,JSON.stringify(small));
  const scroller=page.locator('.cq-local-body');
  assert.ok(await scroller.evaluate(el=>el.scrollHeight>el.clientHeight&&getComputedStyle(el).scrollbarWidth==='thin'));
  await page.locator('.cq-local-calendar [data-close]').click();await page.locator('.cq-interval-actions [type=submit]').click();
  assert.notEqual((await localUsageRequest(page)).id,id);
 }finally{await close(page);}
});
