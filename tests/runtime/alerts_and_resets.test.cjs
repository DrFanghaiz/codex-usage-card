const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const {
  source, officialPayload, settle, open, collapse, update, close, fullyVisible, localUsagePayload,
  localUsageRequest, showLocalUsage, updateLocalUsage, applyCustom, pageFor, sharedPages,
} = createRuntimeFixture();

test('account sampling shows one compact readout and preserves missing and partial semantics',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:720},{deviceScaleFactor:1.25,timezoneId:'Asia/Shanghai'});try{
  await page.clock.install({time:new Date('2026-12-19T00:00:30+08:00')});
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
      assert.equal(await row.innerText(),account.status==='partial' ? '部分实测 0%' : '实测 0%');
      assert.equal(await coverage.isVisible(),false);
      await row.press('Enter');
      assert.equal(await coverage.isVisible(),true);
      assert.match(await coverage.innerText(),/账号采样 .*:.*–.*:/);
      if(account.hasGaps)assert.match(await coverage.innerText(),/采样有间断/);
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
  const gap=Math.min(60000,(Date.parse(segment.endAt)-Date.parse(segment.startAt))/4);
  const segments=[{...segment,endAt:new Date(boundary-gap).toISOString(),usedPercent:3},{...segment,startAt:new Date(boundary+gap).toISOString(),usedPercent:2}];
  data.interval.account={...sample,status:'partial',crossReset:true,resetAdjusted:true,usedPercent:5,segments};
  await updateLocalUsage(page,data,id);
  assert.equal(await row.innerText(),'部分实测 +5%');
  assert.match(await page.locator('.cq-account-coverage').textContent(),/跨周期.*含提前重置.*计入 2 段.*部分/);
  data.interval.account={...sample,status:'partial',crossReset:true,resetAdjusted:true,inCycleReset:true,usedPercent:5,segments};
  await updateLocalUsage(page,data,id);
  assert.match(await page.locator('.cq-account-coverage').textContent(),/跨周期.*含周期内重置.*计入 2 段.*部分/);
  data.interval.account={...sample,status:'partial',crossReset:true,weeklyReset:true,inCycleReset:true,resetAdjusted:true,usedPercent:5,segments};
  await updateLocalUsage(page,data,id);
  assert.match(await page.locator('.cq-account-coverage').textContent(),/跨周期.*含周重置与周期内重置.*计入 2 段.*部分/);
  data.interval.account={...sample,status:'partial',crossReset:true,weeklyReset:true,usedPercent:5,segments};
  await updateLocalUsage(page,data,id);
  assert.match(await page.locator('.cq-account-coverage').textContent(),/跨周期.*周自动重置.*计入 2 段.*部分/);
  data.interval.account={...sample,status:'partial',crossReset:true,earlyReset:true,inCycleReset:true,resetAdjusted:true,usedPercent:5,segments};
  await updateLocalUsage(page,data,id);
  assert.match(await page.locator('.cq-account-coverage').textContent(),/跨周期.*含提前重置与周期内重置.*计入 2 段.*部分/);
  assert.equal(await row.locator('summary, details').count(),0);
  data.interval.account.segments[1].startAt=segments[0].startAt;
  await updateLocalUsage(page,data,id);
  assert.equal(await row.count(),0);
 }finally{await close(page);}
});

test('weekly sampling identifies partial coverage before expansion independently of the local estimate', async () => {
  for (const locale of ['zh-CN','en-US']) {
    const page = await pageFor({...officialPayload(),planName:'pro'}, {width:252,height:720},
      {locale,timezoneId:'Asia/Shanghai',forcedColors:locale==='en-US'?'active':'none'});
    try {
      await page.clock.install({time:new Date('2026-12-26T17:18:42+08:00')});
      await showLocalUsage(page);
      const {range,id} = await localUsageRequest(page);
      const data = localUsagePayload(range);
      data.interval.billing = {included:data.models,credits:[],unknown:[],state:'included',stateAt:Math.floor(Date.parse(range.intervalEnd)/1000)};
      const account = data.interval.account = {status:'ok',usedPercent:11.82,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
      await updateLocalUsage(page,data,id);
      const reading = page.locator('.cq-local-primary-estimate'), badge = page.locator('.cq-account-sampling > summary');
      const estimate = await reading.innerText();
      assert.doesNotMatch(await badge.innerText(),/部分|partial/i);
      for (const reason of [{},{hasGaps:true},{clockChanged:true}]) {
        data.interval.account = {...account,status:'partial',sampledStartAt:new Date(Date.parse(range.intervalStart)+3600000).toISOString(),...reason};
        await updateLocalUsage(page,data,id);
        assert.equal(await badge.evaluate(fullyVisible),true);
        assert.match(await badge.innerText(),/部分.*\+11\.82 pp|partial.*\+11\.82 pp/i);
        assert.match(await badge.ariaSnapshot(),/部分|partial/i);
        assert.equal(await reading.innerText(),estimate);
        assert.equal(await page.locator('.cq-account-coverage').isVisible(),false);
        await badge.press('Enter');
        const coverage = await page.locator('.cq-account-coverage').innerText();
        assert.match(coverage,/01:00/);
        if (reason.hasGaps) assert.match(coverage,/间断|Sampling gaps/);
        if (reason.clockChanged) assert.match(coverage,/时钟回拨|clock change/);
        await badge.press('Space');
      }
    } finally {await close(page);}
  }
});

test('alerts recognize weekly auto-reset, early resetAt shift, and same-deadline reset cards without false triggers on minor dips', async () => {
  const baseReset = Math.floor(Date.now() / 1000) + 302400;
  const payload = (usedPercent, resetAt) => ({planName:'pro', windows:[{label:'Weekly', usedPercent, resetAt}]});
  const {context, pages:[page]} = await sharedPages(1);
  try {
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=alerts]').click();
    await page.locator('label').filter({has:page.locator('input[name=alerts]')}).click();
    await page.locator('label').filter({has:page.locator('input[name=recovery]')}).click();
    await page.locator('#cq-settings header button').click();
    await collapse(page);
    const push = async (usedPercent, resetAt) => {
      await update(page, payload(usedPercent, resetAt));
      await page.waitForTimeout(80);
    };
    const trigger = page.locator('#codex-quota-trigger');
    const announcement = page.locator('#cq-inline-announcement');
    // Seed initial baseline then drop into low quota (<=20% remaining).
    await push(70, baseReset);
    await push(85, baseReset);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'low');
    assert.match(await announcement.textContent(), /本周剩余 15%/);
    // Minor counter wobble (85 -> 82, same resetAt) must NOT trigger recovery or clear sent thresholds.
    await push(82, baseReset);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'low');
    // Same-deadline reset card (82 -> 0, same resetAt) must dismiss low alert, fire recovery, and re-arm 20% threshold.
    await push(0, baseReset);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'recovery');
    assert.match(await announcement.textContent(), /本周已恢复 100%/);
    await push(85, baseReset);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'low');
    assert.match(await announcement.textContent(), /本周剩余 15%/);
    // Same-deadline reset card with immediate post-reset usage (85 -> 4, same resetAt) must also fire recovery and re-arm.
    await push(4, baseReset);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'recovery');
    assert.match(await announcement.textContent(), /本周已恢复 96%/);
    await push(88, baseReset);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'low');
    // Early official reset shifting resetAt earlier (baseReset - 3600) must also fire recovery and re-arm.
    await push(0, baseReset - 3600);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'recovery');
    assert.match(await announcement.textContent(), /本周已恢复 100%/);
    await push(86, baseReset - 3600);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'low');
    // Scheduled weekly auto-reset (resetAt + 604800) fires recovery as before.
    await push(0, baseReset + 604800);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'recovery');
    assert.match(await announcement.textContent(), /本周已恢复 100%/);
    // P2-1: Expired resetAt must NOT trigger recovery.
    await push(85, baseReset + 604800);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'low');
    await push(0, 0);
    assert.equal(await trigger.getAttribute('data-cq-alert'), null, 'expired resetAt clears stale low alert without fake recovery');
    // P2-2: 85 -> 84 with resetAt + 2s stays in low-quota territory (must emit ONLY low alert, not dual recovery+low).
    await page.evaluate(() => {
      globalThis.__notifs = [];
      globalThis.Notification = class {
        static permission = 'granted';
        static requestPermission = async () => 'granted';
        constructor(t, o) { globalThis.__notifs.push(o.body); }
      };
    });
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=alerts]').click();
    await page.locator('label').filter({has:page.locator('input[name=system]')}).click();
    await page.locator('#cq-settings header button').click();
    await collapse(page);
    const r2 = baseReset + 1209600;
    await push(85, r2);
    await page.evaluate(() => { globalThis.__notifs.length = 0; });
    await push(84, r2 + 2);
    const dualNotifs = await page.evaluate(() => globalThis.__notifs.slice());
    assert.equal(dualNotifs.some(b => /已恢复/.test(b)), false, JSON.stringify(dualNotifs));
    assert.equal(dualNotifs.some(b => /偏低/.test(b)), true, JSON.stringify(dualNotifs));
    // P1-2a: With recovery OFF, same-deadline reset card immediately clears stale red low alert without needing resize.
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=alerts]').click();
    await page.locator('label').filter({has:page.locator('input[name=recovery]')}).click();
    await page.locator('#cq-settings header button').click();
    await collapse(page);
    await push(0, r2 + 2);
    assert.equal(await trigger.getAttribute('data-cq-alert'), null, 'stale low alert clears immediately on reset even with recovery off');
    // P1-2b: With only recovery ON, burning back to 85% clears green recovery banner instead of showing "已恢复 15%".
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=alerts]').click();
    await page.locator('label').filter({has:page.locator('input[name=alerts]')}).click();
    await page.locator('label').filter({has:page.locator('input[name=recovery]')}).click();
    await page.locator('#cq-settings header button').click();
    await collapse(page);
    await push(85, r2 + 2);
    await push(0, r2 + 2);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'recovery');
    await push(85, r2 + 2);
    assert.equal(await trigger.getAttribute('data-cq-alert'), null, 'recovery banner clears on sharp reversal instead of showing 已恢复 15%');
    // P2-4: Corrupt JSON or null remaining in localStorage recovers cleanly.
    await page.evaluate(() => localStorage.setItem('codex-usage-card.alerts.v2', '{"scope":"bad",NaN}'));
    await push(85, r2 + 2);
    await push(0, r2 + 2);
    assert.equal(await trigger.getAttribute('data-cq-alert'), 'recovery', 'corrupt alert history self-heals');
  } finally { await context.close(); }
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
