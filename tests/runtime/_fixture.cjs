// Run: node --test tests/runtime/*.test.cjs (Playwright + Edge; synthetic data only).
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const {beforeEach, after} = require('node:test');
let chromium;
try { ({chromium} = require('playwright-core')); } catch { ({chromium} = require('playwright')); }
const source = readFileSync(process.env.QUOTA_SCRIPT || join(__dirname, '../../native-patch/native_patch.js'), 'utf8');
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

async function setup(page,data=officialPayload()) {
  await page.evaluate(data=>{
    __codexQuotaMode='account';__codexQuotaSessionScope='synthetic-session';
    __codexQuotaOfficialLoaded=true;
    __codexQuotaOfficialLastSuccessAt=Date.now();
    if(data)__codexQuotaOfficialPayload=data;
    globalThis.layoutScans=0;
    const all=document.querySelectorAll.bind(document);
    document.querySelectorAll=selector=>{if(['nav[data-app-navigation-rail="true"]','[data-sidebar-navigation-root="true"]'].includes(selector))layoutScans++;return all(selector)};
  },data);
  await page.evaluate(source);await settle(page);
}
async function settle(page){await page.evaluate(()=>new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r))));await page.waitForTimeout(70);}
async function cssColors(page,colors) {
  return page.evaluate(colors=>{
    const sample=document.createElement('span');
    sample.style.forcedColorAdjust='none';
    document.body.append(sample);
    const values=colors.map(color=>{sample.style.color=color;return getComputedStyle(sample).color;});
    sample.remove();
    return values;
  },colors);
}
async function open(page){await page.locator('#codex-quota-trigger').click();await settle(page);}
async function collapse(page){await page.locator('.cq-local-close').click();await settle(page);}
async function update(page,data){await page.evaluate(data=>__codexQuotaUpdateOfficial(data,globalThis.__codexQuotaOfficialRequestId),data);}
async function close(page){assert.deepEqual(page.errors||[],[]);await page.close();}
// A visible DOM node can still be below a scrollport, clipped by the host, or screen-reader only.
function fullyVisible(node) {
  if (!node.checkVisibility({opacityProperty:true,visibilityProperty:true})) return false;
  const rect = node.getBoundingClientRect();
  if (rect.width <= 1 || rect.height <= 1) return false;
  let top = 0, left = 0, bottom = innerHeight, right = innerWidth;
  for (let parent = node.parentElement; parent; parent = parent.parentElement) {
    const style = getComputedStyle(parent), box = parent.getBoundingClientRect();
    if (style.overflowX !== 'visible') { left = Math.max(left, box.left); right = Math.min(right, box.right); }
    if (style.overflowY !== 'visible') { top = Math.max(top, box.top); bottom = Math.min(bottom, box.bottom); }
    if (parent.matches(':popover-open')) break;
  }
  return rect.top >= top - 1 && rect.bottom <= bottom + 1 && rect.left >= left - 1 && rect.right <= right + 1;
}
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

const unifiedSidebarShell = ({includeOfficial = true, dark = false} = {}) => `<!doctype html><html lang="zh"${dark ? ' class="dark"' : ''}><head><style>
*{box-sizing:border-box}svg{display:block}body{margin:0;font:13px 'Segoe UI',sans-serif;height:100vh;background:${dark ? '#111113' : '#f7f7f5'}}
:root{--spacing:.25rem;--radius-2xl:20px;color-scheme:${dark ? 'dark' : 'light'};--color-surface-elevated-secondary:${dark ? '#1c1c1f' : '#ffffff'};--color-text:${dark ? '#f5f5f7' : '#1d1d1f'};--color-text-secondary:${dark ? '#98989d' : '#6e6e73'};--color-text-tertiary:${dark ? '#6e6e73' : '#86868b'};--color-border:${dark ? '#2c2c2e' : '#e5e5ea'};--color-background-primary-ghost-hover:${dark ? 'rgba(255,255,255,.08)' : 'rgba(0,0,0,.05)'}}
[data-app-shell-frame]{display:flex;height:100%;width:100%;overflow:hidden}
#app-shell-sidebar{width:260px;flex:none;contain:layout paint;display:flex}
[data-app-shell-frame][data-app-shell-sidebar-open="false"] #app-shell-sidebar{width:0}
[data-sidebar-navigation-root]{position:relative;display:flex;flex:1;min-width:260px;min-height:0;flex-direction:column;overflow:hidden;background:${dark ? '#18181b' : '#f4f4f2'}}
.contents{display:contents}
nav[role="navigation"]{display:flex;flex:1;min-height:0;flex-direction:column;padding:8px;overflow:auto}
nav[role="navigation"] .sidebar-item button{height:32px;width:100%;display:flex;align-items:center;gap:8px;border:0;background:transparent}
.footer-wrap{position:relative;z-index:20;flex-shrink:0}
.footer-box{position:relative;flex-shrink:0;width:100%}
.footer-row{display:flex;align-items:center;height:46px;gap:8px;padding-inline:8px}
.footer-leading{min-width:0;flex:1}
.footer-leading .sidebar-item{display:flex;min-width:0;flex:1;align-items:center}
#profile{display:flex;align-items:center;gap:8px;width:100%;height:36px;padding:0 8px;border:0;border-radius:10px;background:transparent;color:var(--color-text);text-align:left}
.rounded-full{display:block;width:22px;height:22px;border-radius:50%;background:#afbeb0;flex:none}
.footer-trailing{display:flex;align-items:center;gap:4px;padding-inline-end:8px}
.footer-trailing:empty{display:none}
#official-ring{--button-text-color:var(--color-text-secondary-ghost);--button-text-color-hover:var(--color-text-secondary-ghost-hover);--button-background-color:var(--color-background-secondary-ghost-hover);display:grid;place-items:center;width:36px;height:36px;padding:0;border:0;border-radius:9999px;background:transparent;color:var(--button-text-color)}
#official-ring:hover{background:var(--button-background-color);color:var(--button-text-color-hover)}
:root{--color-text-secondary-ghost:light-dark(#62626a,#aaaab0);--color-text-secondary-ghost-hover:light-dark(#212127,#dedee3);--color-background-secondary-ghost-hover:light-dark(rgba(0,0,0,.05),rgba(255,255,255,.08))}
main{flex:1;min-width:0}
#profile-menu{position:fixed;inset:auto;width:240px;left:12px;bottom:60px;margin:0;padding:12px}
[hidden]{display:none!important}
</style></head><body><div data-app-shell-frame="true" data-app-shell-sidebar-open="true"><div id="app-shell-sidebar"><div data-sidebar-navigation-root="true" class="sidebar-navigation"><div class="contents"><nav role="navigation" aria-label="Home"><div class="sidebar-item"><button type="button" id="nav-item"><span class="rounded-full"></span><span>新聊天</span></button></div><div id="project-list"><div class="list-item">项目 A</div></div></nav><div class="footer-wrap relative z-20 shrink-0"><div class="footer-box relative shrink-0 w-full"><div class="footer-row flex items-center h-toolbar gap-2 px-row-x"><div class="footer-leading min-w-0 flex-1"><div class="sidebar-item"><div style="display:flex;min-width:0;flex:1"><button id="profile" type="button" aria-haspopup="menu" aria-controls="profile-menu" aria-expanded="false"><span id="avatar" class="rounded-full"></span><span>SleepZ</span></button></div></div></div><div class="footer-trailing flex items-center empty:hidden gap-1 pe-row-x">${includeOfficial ? '<button id="official-ring" type="button" aria-label="Usage" aria-haspopup="menu" data-color="secondary" data-variant="ghost" data-pill data-size="xl" data-uniform><svg width="28" height="28" viewBox="0 0 28 28"><path pathLength="100" d="M14 2a12 12 0 1 1 0 24a12 12 0 1 1 0-24" fill="none" stroke="currentColor"></path></svg></button>' : ''}</div></div></div></div></div></div></div><main id="chat"><button id="outside">正文</button></main></div><div id="profile-menu" role="menu" aria-labelledby="profile" popover="auto">头像菜单</div></body></html>`;

const sparkbarModel = (tokens, model = 'gpt-6.2-sol') => ({
  model, inputTokens:tokens, cachedInputTokens:0, outputTokens:0, totalTokens:tokens,
});

function createRuntimeFixture() {
  let browser;
  // A name filter can exclude a whole file. Start Edge only for a test that runs.
  beforeEach(async()=>{browser ??= await chromium.launch({headless:true,channel:'msedge'});});
  after(async()=>{await browser?.close();});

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

  return {
    get browser() { return browser; },
    source, shell, officialPayload, setup, settle, cssColors, open, collapse, update, close,
    geometry, fullyVisible, finishAnimations, assertMotionClean, localUsagePayload, localUsageRequest,
    showLocalUsage, updateLocalUsage, fillInterval, applyCustom, customDailyRange, openReferences,
    dailyChartPayload, releasePayload, releaseProbe, replyRelease, unifiedSidebarShell,
    sparkbarModel, pageFor, sharedPages,
  };
}

module.exports = {createRuntimeFixture};
