const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const {
  source, shell, officialPayload, setup, settle, open, update, close, geometry, fullyVisible, finishAnimations,
  localUsagePayload, localUsageRequest, showLocalUsage, updateLocalUsage, openReferences,
  releasePayload, releaseProbe, replyRelease, pageFor, sharedPages,
} = createRuntimeFixture();

test('release check accepts a slow three-request lookup',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install();
    const id=await releaseProbe(page), data=releasePayload();
    await page.clock.fastForward(44000);
    await replyRelease(page,data,id);
    assert.equal(await page.evaluate(()=>__codexQuotaReleasePayload.latestVersion),data.latestVersion);
  } finally { await close(page); }
});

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
    const progress=page.locator('.cq-self-update-progress'),track=progress.getByRole('progressbar');
    const verify=async(value,active)=>{
      assert.equal(await progress.isVisible(),true);
      assert.equal(await page.locator('.cq-release-row').isVisible(),false);
      assert.equal(await track.getAttribute('aria-valuenow'),String(value));
      assert.equal(await track.getAttribute('aria-valuemin'),'0');
      assert.equal(await track.getAttribute('aria-valuemax'),'100');
      assert.ok(await track.getAttribute('aria-label'));
      assert.equal(await progress.locator('.cq-self-update-percent').innerText(),value+'%');
      assert.equal(await progress.locator('.cq-self-update-fill').evaluate(el=>el.style.width),value+'%');
      assert.deepEqual(await progress.locator('.cq-self-update-steps span').evaluateAll(nodes=>nodes.map(n=>n.dataset.state)),
        [0,1,2,3].map(i=>i<active?'done':i===active?'active':'pending'));
    };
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
    assert.equal(await progress.isVisible(),false);
    assert.equal(await page.locator('.cq-release-link').getAttribute('href'),data.releaseUrl);
    await update.click();
    const [id,target]=await page.evaluate(()=>__selfUpdateArgs.at(-1));
    assert.equal(target,'2.8.0');
    const respond=(reply,request=id)=>page.evaluate(({reply,request})=>__codexQuotaUpdateSelfUpdate(reply,request),{reply:{targetVersion:target,...reply},request});
    await respond({stage:'verifying'},'unrelated-request');
    assert.equal(await progress.locator('.cq-self-update-label').innerText(),'正在确认 v2.8.0');
    assert.equal(await check.isDisabled(),true);
    assert.equal(await update.isDisabled(),true);
    await verify(8,0);
    await respond({stage:'downloading'});
    assert.equal(await progress.locator('.cq-self-update-label').innerText(),'正在下载 v2.8.0');
    await verify(12,1);
    await respond({stage:'downloading',progress:15,receivedBytes:32768});
    const label=progress.locator('.cq-self-update-progress-head');
    assert.match(await label.innerText(),/正在下载 v2.8.0 · 32 KB/);
    await respond({stage:'downloading',progress:50,receivedBytes:184*1024,totalBytes:312*1024});
    await verify(50,1);
    assert.match(await label.innerText(),/184 KB \/ 312 KB/);
    await respond({stage:'downloading',progress:31,receivedBytes:185*1024});
    await verify(50,1);
    assert.match(await label.innerText(),/185 KB \/ 312 KB/);
    await respond({stage:'checking',progress:8});
    await verify(50,1);
    await respond({stage:'verifying'});
    assert.equal(await progress.locator('.cq-self-update-label').innerText(),'正在校验 v2.8.0');
    await verify(82,2);
    assert.doesNotMatch(await label.innerText(),/KB/);
    await respond({stage:'installing'});
    assert.equal(await progress.locator('.cq-self-update-label').innerText(),'正在安装 v2.8.0');
    await verify(90,3);
    assert.equal(await status.innerText(),'正在安装 v2.8.0');
    await respond({status:'failed',errorCode:'SELF_UPDATE_HASH_MISMATCH',completedAt:new Date().toISOString()});
    assert.equal(await status.innerText(),'安装包校验失败。');
    assert.equal(await status.isVisible(),true);
    assert.equal(await progress.isVisible(),false);
    assert.equal(await update.innerText(),'重试更新');
    assert.equal(await check.isEnabled(),true);
    await update.click();
    const [retry]=await page.evaluate(()=>__selfUpdateArgs.at(-1));
    assert.notEqual(retry,id);
    await verify(8,0);
    await respond({stage:'installing'},retry);
    await page.evaluate(({data,target})=>{
      __codexQuotaInstalledVersion=target;
      __codexQuotaReleasePayload={...data,currentVersion:target};
      __codexQuotaSelfUpdateStatus={status:'installing',targetVersion:target};
    },{data,target});
    await page.evaluate(source);await settle(page);
    await openMaintenance(page);
    assert.equal(await progress.isVisible(),false);
    assert.equal(await check.isEnabled(),true);
    await check.click();
    await page.waitForFunction(()=>__releaseRequests.length===3);
    const success={status:'succeeded',targetVersion:target,completedAt:new Date().toISOString()};
    await replyRelease(page,{...data,currentVersion:target,selfUpdate:success},await page.evaluate(()=>__releaseRequests.at(-1)));
    assert.equal(await status.innerText(),'已更新至 v2.8.0');
    await verify(100,4);
    assert.equal(await update.isVisible(),false);
    assert.equal(await check.isEnabled(),true);
    assert.equal(await page.locator('.cq-settings-button[data-cq-update]').count(),0);
    await page.evaluate(success=>{__codexQuotaSelfUpdateStatus=success;},success);
    await page.evaluate(source);await settle(page);
    await openMaintenance(page);
    assert.equal(await status.isVisible(),false);
  }finally{await close(page);}
});

test('publisher-required update progress arrives through release check and polls passive status without triggering extra checks', async () => {
 const page = await pageFor();
 try {
  await page.evaluate(() => {
    const info = console.info;
    globalThis.__selfUpdateStatusArgs = [];
    console.info = (...args) => {
      if (args[0] === '__codexQuotaSelfUpdateStatusRequest__') __selfUpdateStatusArgs.push(args.slice(1));
      info.apply(console, args);
    };
  });
  const first = await releaseProbe(page);
  const release = releasePayload();
  const targetVersion = release.latestVersion;
  await replyRelease(page, {...release, selfUpdate:{taskId:'req-1', seq:1, status:'downloading', targetVersion, progress:24}}, first);
  await openMaintenance(page);
  const progress = page.getByRole('progressbar');
  assert.equal(await progress.getAttribute('aria-valuenow'), '24');
  await page.waitForFunction(() => __selfUpdateStatusArgs.length >= 1);
  const nextStatusId = await page.evaluate(() => __selfUpdateStatusArgs.at(-1)[0]);
  await page.evaluate(({nextStatusId, targetVersion}) =>
    __codexQuotaSelfUpdateStatusReply({taskId:'req-1', seq:2, status:'verifying', stage:'verifying', targetVersion, progress:82}, nextStatusId),
    {nextStatusId, targetVersion});
  assert.equal(await progress.getAttribute('aria-valuenow'), '82');
  assert.equal(await page.evaluate(() => __releaseRequests.length), 1, 'Passive status poll must not trigger release checks');
  assert.equal(await page.evaluate(() => __selfUpdateArgs.length), 0, 'Passive status poll must not trigger self-update');
 } finally { await close(page); }
});

test('completion waits for the animated More tab and stays dismissed across close and reload',async()=>{
 const {context,pages:[page]}=await sharedPages(1,{locale:'en-US',reducedMotion:'no-preference'});
 try{
  const success={status:'succeeded',targetVersion:'2.8.0',completedAt:new Date().toISOString()};
  const release=releasePayload({currentVersion:'2.8.0'});
  const inject=async()=>{
    await page.evaluate(({success,release})=>{
      __codexQuotaSelfUpdateStatus=success;__codexQuotaReleasePayload=release;
    },{success,release});
    await page.evaluate(source);await settle(page);
  };
  await inject();
  await openMaintenance(page);
  const progress=page.locator('.cq-self-update-progress');
  await page.waitForFunction(()=>localStorage.getItem('codex-usage-card.self-update-seen.v1')===__codexQuotaSelfUpdateStatus.completedAt);
  assert.equal(await progress.isVisible(),true);
  await page.locator('#cq-settings header button').click();
  await finishAnimations(page);
  await openMaintenance(page);
  assert.equal(await progress.isVisible(),false);
  await page.reload();await setup(page,null);await inject();await openMaintenance(page);
  assert.equal(await progress.isVisible(),false);
 }finally{await context.close();}
});

test('closing the popover clears a seen success before its timer expires',async()=>{
 const page=await pageFor();try{
  const data=releasePayload({currentVersion:'2.8.0'});
  const id=await releaseProbe(page);
  await replyRelease(page,{...data,selfUpdate:{status:'succeeded',targetVersion:'2.8.0',completedAt:new Date().toISOString()}},id);
  await openMaintenance(page);
  const progress=page.locator('.cq-self-update-progress');
  assert.equal(await progress.isVisible(),true);
  await page.evaluate(()=>document.getElementById('codex-quota-popover').hidePopover());
  await openMaintenance(page);
  assert.equal(await progress.isVisible(),false);
 }finally{await close(page);}
});

test('settings gear is concentric at the 16px tool center',async()=>{
 const page=await pageFor();try{
  await open(page);
  const center=await page.locator('.cq-settings-button svg').evaluate(svg=>{
    const box=svg.querySelector('path').getBBox(),hole=svg.querySelector('circle');
    return [box.x+box.width/2,box.y+box.height/2,hole.cx.baseVal.value,hole.cy.baseVal.value,hole.r.baseVal.value];
  });
  assert.ok(center.slice(0,4).every(n=>Math.abs(n-8)<.05));
  assert.equal(center[4],2.25);
 }finally{await close(page);}
});

test('download stage watchdog queries passive status before timing out and success clears after three seconds',async()=>{
 const page=await pageFor();try{
  await page.clock.install();
  await page.evaluate(()=>{
    const info=console.info;
    globalThis.__selfUpdateStatusArgs=[];
    console.info=(...args)=>{
      if(args[0]==='__codexQuotaSelfUpdateStatusRequest__')__selfUpdateStatusArgs.push(args.slice(1));
      info.apply(console,args);
    };
  });
  const data=releasePayload(),id=await releaseProbe(page);
  await replyRelease(page,data,id);
  await openMaintenance(page);
  const update=page.locator('.cq-self-update'),progress=page.locator('.cq-self-update-progress');
  const respond=reply=>page.evaluate(data=>__codexQuotaUpdateSelfUpdate(data,__selfUpdateArgs.at(-1)[0]),{...reply,targetVersion:data.latestVersion});
  await update.click();
  await respond({stage:'downloading',progress:12});
  await page.clock.fastForward(130000);
  await respond({stage:'downloading',progress:44,receivedBytes:1000});
  assert.equal(await progress.isVisible(),true);
  await page.clock.fastForward(6000);
  // At 136s page queries passive status instead of failing immediately.
  assert.equal(await progress.isVisible(),true);
  assert.ok(await page.evaluate(()=>__selfUpdateStatusArgs.length)>=1);
  // If Helper confirms no active update (null), then UI transitions to retryable timeout.
  const statusId=await page.evaluate(()=>__selfUpdateStatusArgs.at(-1)[0]);
  await page.evaluate(statusId=>__codexQuotaSelfUpdateStatusReply(null,statusId),statusId);
  assert.equal(await progress.isVisible(),false);
  assert.equal(await update.innerText(),'重试更新');
  await update.click();
  await respond({status:'succeeded',progress:100,completedAt:new Date().toISOString()});
  await page.clock.fastForward(2500);
  assert.equal(await progress.isVisible(),true);
  await page.clock.fastForward(600);
  assert.equal(await progress.isVisible(),false);
  assert.equal(await page.locator('.cq-release-link span').first().innerText(),'v2.8.0');
  assert.equal(await update.isVisible(),false);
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
      assert.equal((await geometry(page)).popup.width,Math.min(width,252));
      const update=page.locator('.cq-self-update');
      assert.equal(await update.innerText(),locale==='zh-CN'?'立即更新':'Update now');
      assert.ok(await update.evaluate(el=>el.parentElement.scrollWidth<=el.parentElement.clientWidth));
      await update.click();
      await page.evaluate(targetVersion=>__codexQuotaUpdateSelfUpdate({targetVersion,stage:'downloading',receivedBytes:184*1024,totalBytes:312*1024,progress:50},__selfUpdateArgs.at(-1)[0]),data.latestVersion);
      assert.equal(await page.locator('.cq-release-row').isVisible(),false);
      const progress=page.locator('.cq-self-update-progress');
      assert.equal(await progress.locator('.cq-self-update-label').innerText(),locale==='zh-CN'?'正在下载 v3.12.34':'Downloading v3.12.34');
      assert.ok(await progress.evaluate(el=>[el,el.parentElement,...el.querySelectorAll('div'),el.closest('.cq-settings-body')]
        .every(node=>node.scrollWidth<=node.clientWidth)),`${locale} ${width}px ${mode}`);
      const steps=page.locator('.cq-self-update-steps');
      assert.deepEqual(await steps.locator('span').allTextContents(),locale==='zh-CN'?['确认','下载','校验','安装']:['Check','Download','Verify','Install']);
      assert.ok(await steps.evaluate(el=>el.scrollWidth<=el.clientWidth && new Set([...el.children].map(step=>step.offsetTop)).size===1));
      const fill=page.locator('.cq-self-update-fill');
      assert.equal(await fill.evaluate(el=>getComputedStyle(el,'::after').animationName),'none');
      assert.equal(await fill.evaluate(el=>el.parentNode.getBoundingClientRect().height),5);
      if(locale==='en-US' && width===228 && mode==='light'){
        await page.emulateMedia({reducedMotion:'no-preference'});
        assert.equal(await progress.evaluate(el=>getComputedStyle(el).animationName),'cq-release-fade');
        assert.equal(await fill.evaluate(el=>getComputedStyle(el,'::after').animationName),'cq-update-sheen');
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



test('saved quota thresholds remain readable with the percent unit and invalid edits stay local',async()=>{
  for(const [width,locale,colorScheme] of [[276,'zh-CN','light'],[252,'en-US','dark']]){
    const {context,pages:[page]}=await sharedPages(1,{viewport:{width,height:540},locale,colorScheme});
    try {
      await update(page,officialPayload());await open(page);await page.locator('.cq-settings-button').click();
      await page.locator('[data-settings=alerts]').click();
      await page.locator('[name=alerts]').check();
      const input=page.locator('[name=thresholds]');
      const saved=()=>page.evaluate(()=>JSON.parse(localStorage.getItem('codex-usage-card.settings.v2')).thresholds);
      for(const [value,expected] of [['95,75,50,25','95,75,50,25'],['20,10','20,10'],[' 99 ， 77, 55 ,33 ','99,77,55,33']]){
        await input.fill(value);await input.press('Tab');
        await page.locator('[data-settings=display]').click();await page.locator('[data-settings=alerts]').click();
        assert.equal(await saved(),expected);
        assert.equal(await input.inputValue(),expected);
        assert.ok(await input.evaluate(fullyVisible));
        assert.ok(await input.evaluate(el=>{
          const box=el.getBoundingClientRect(),unit=el.nextElementSibling.getBoundingClientRect();
          const row=el.closest('label').getBoundingClientRect();
          return el.scrollWidth<=el.clientWidth+1 && box.right<=unit.left && unit.right<=row.right &&
            el.nextElementSibling.textContent==='%' && el.closest('label').scrollWidth<=el.closest('label').clientWidth+1;
        }),locale+' '+expected+' and % must fit without scrolling or overlap');
      }
      await input.fill('15,0,5');await input.press('Enter');
      assert.equal(await input.evaluate(el=>el===document.activeElement),true);
      assert.equal(await saved(),'99,77,55,33');
      assert.equal(await input.getAttribute('aria-invalid'),'true');
      assert.ok(await input.evaluate(el=>{
        const error=document.getElementById(el.getAttribute('aria-describedby'));
        return error?.checkVisibility() && /1–99/.test(error.textContent);
      }));
      await input.press('Tab');
      assert.equal(await input.getAttribute('aria-invalid'),'true');
      await input.fill('10,5');await input.press('Tab');
      assert.equal(await saved(),'10,5');
      assert.notEqual(await input.getAttribute('aria-invalid'),'true');
    } finally {await context.close();}
  }
});

test('budget distinguishes missing and zero limits from active limits at narrow widths',async()=>{
  const {context,pages:[page]}=await sharedPages(1,{viewport:{width:252,height:540}});
  try {
    await update(page,officialPayload());await open(page);await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=alerts]').click();
    const summary=page.locator('.cq-budget summary'),limit=page.locator('[name=budgetLimit]');
    assert.match(await summary.innerText(),/关闭/);
    await summary.click();await page.locator('[name=budgetPeriod]').selectOption('today');
    for(const value of ['','300000','0','1000000000000000']){
      if(value==='1000000000000000')await page.locator('[name=budgetUnit]').selectOption('api');
      await limit.fill(value);await limit.press('Tab');
      await summary.click();
      const caption=await summary.innerText();
      if(!Number(value)) {
        assert.match(caption,/未设上限/);
        assert.equal(await limit.getAttribute('placeholder'),'输入上限');
      } else if(value==='300000')assert.match(caption,/每日[\s\S]*300K tokens/);
      else assert.match(caption,/每日[\s\S]*1,000,000,000,000,000\.00/);
      assert.ok(await summary.evaluate(el=>el.scrollWidth<=el.clientWidth+1 && el.firstElementChild.offsetHeight<25));
      await summary.click();
      assert.equal(await limit.inputValue(),Number(value)?value:'');
      assert.ok(await limit.evaluate(el=>el.scrollWidth<=el.clientWidth+1));
      assert.equal(await page.locator('[name=system]').isVisible(),Boolean(Number(value)));
    }
    await page.evaluate(()=>Object.assign(document.body.style,{zoom:'1.5',width:innerWidth/1.5+'px',height:innerHeight/1.5+'px'}));
    await settle(page);
    assert.ok(await limit.evaluate(el=>el.scrollWidth<=el.clientWidth+1),'16 digits fit at 150% zoom');
    await summary.click();
    assert.ok(await summary.evaluate(el=>el.scrollWidth<=el.clientWidth+1 && el.offsetHeight<55),'long amount fits below the period');
    await summary.click();
    await limit.fill('-2');await limit.press('Enter');
    assert.equal(await limit.getAttribute('aria-invalid'),'true');
    assert.equal(await page.evaluate(()=>JSON.parse(localStorage.getItem('codex-usage-card.settings.v2')).budgetLimit),1e15);
    await limit.fill('10');await limit.press('Enter');
    assert.notEqual(await limit.getAttribute('aria-invalid'),'true');
    assert.equal(await page.evaluate(()=>JSON.parse(localStorage.getItem('codex-usage-card.settings.v2')).budgetLimit),10);
  } finally {await context.close();}
});

test('diagnostic copy reports failures at the button and ignores replies for obsolete reports',async()=>{
  const page=await pageFor(officialPayload(),{width:390,height:420});
  try {
    await page.evaluate(()=>{
      const debug=console.debug;
      console.debug=(event,id,...rest)=>{if(event==='__codexQuotaDoctorRequest__')globalThis.doctorId=id;debug(event,id,...rest);};
      globalThis.copies=[];
      Object.defineProperty(navigator,'clipboard',{configurable:true,value:{
        writeText:text=>new Promise((resolve,reject)=>copies.push({text,resolve,reject})),
      }});
    });
    await openMaintenance(page);
    const run=async()=>{
      await page.locator('.cq-doctor').click();
      await page.evaluate(()=>__codexQuotaUpdateDiagnosis({CardVisible:true,Calibration:[{Plan:'Pro',
        Models:Array.from({length:5},(_,i)=>({Model:'gpt-6.'+i,Recent:20,History:60,ModelDial:20,ValidDays:20,FitDays:17})),
        Rejections:{partial:4,unattributed:2}}]},doctorId));
      await settle(page);
    };
    const copy=page.locator('.cq-copy'),failure=page.getByText(/复制失败/);
    await run();
    assert.match(await page.locator('#cq-diagnosis').textContent(),/后台校准.*账号增量未匹配 2/s);
    await copy.evaluate(el=>el.scrollIntoView({block:'end'}));
    await copy.press('Enter');
    assert.equal(await page.evaluate(()=>copies[0].text),await page.locator('#cq-diagnosis').textContent());
    await page.evaluate(()=>copies[0].reject());await settle(page);
    assert.ok(await failure.evaluate(fullyVisible) && await copy.evaluate(fullyVisible),
      'failure and copy button must be visible together without manual scrolling');
    assert.equal(await failure.getAttribute('role'),'status');
    assert.ok(await copy.evaluate(el=>document.activeElement===el));
    await copy.press('Enter');await copy.press('Enter');
    await page.evaluate(()=>copies[2].resolve());await page.evaluate(()=>copies[1].reject());await settle(page);
    assert.ok(await page.getByText('已复制',{exact:true}).evaluate(fullyVisible));
    await copy.press('Enter');await run();
    await page.evaluate(()=>copies[3].resolve());await settle(page);
    assert.doesNotMatch(await page.locator('#cq-settings').innerText(),/已复制|复制失败/);
    await copy.press('Enter');await page.locator('[data-settings=display]').click();
    await page.evaluate(()=>copies[4].reject());await settle(page);
    assert.doesNotMatch(await page.locator('#cq-settings').innerText(),/已复制|复制失败/);
  } finally {await close(page);}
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
      const box=await current.boundingBox();assert.equal(box.width,28);assert.equal(box.height,16);
      assert.equal(await current.evaluate(el=>getComputedStyle(el,'::after').width),'12px');assert.equal(await current.evaluate(el=>getComputedStyle(el,'::after').height),'12px');
    }
    assert.notEqual(await track.evaluate(el=>getComputedStyle(el).backgroundColor),off);
    assert.equal(await track.evaluate(el=>new DOMMatrixReadOnly(getComputedStyle(el,'::after').transform).m41),12);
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
    assert.ok(await page.locator('label:has([name=thresholds])').evaluate(el=>getComputedStyle(el,'::before').height==='1px' && getComputedStyle(el,'::before').left==='10px'));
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
    await page.evaluate(()=>__codexQuotaUpdateDiagnosis({CardVisible:false,StageCodes:['CARD_NOT_VISIBLE'],SyncChecks:[['Attention','PEER_COVERAGE_STALE']]},testDiagnosisId));assert.match(await page.locator('#cq-diagnosis').innerText(),/CARD_NOT_VISIBLE[\s\S]*在线成员用量滞后/);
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

test('network, diagnosis and update changes animate the visible settings layout',async()=>{
 const page=await pageFor();try{
  const id=await releaseProbe(page);
  await replyRelease(page,releasePayload(),id);
  await page.evaluate(()=>{
    const debug=console.debug;
    console.debug=(event,id,...args)=>{
      if(event==='__codexQuotaNetworkRequest__')globalThis.networkId=id;
      if(event==='__codexQuotaDoctorRequest__')globalThis.doctorId=id;
      debug(event,id,...args);
    };
  });
  await openMaintenance(page);
  await page.emulateMedia({reducedMotion:'no-preference'});
  const animated=async()=>{
    assert.ok(await page.locator('#codex-quota-popover').evaluate(el=>el.getAnimations()
      .some(a=>a.effect.getKeyframes().some(frame=>frame.clipPath))));
    await finishAnimations(page);
  };
  await page.locator('.cq-doctor').click();
  await animated();
  await page.evaluate(()=>__codexQuotaUpdateDiagnosis({CardVisible:true},doctorId));
  await animated();
  assert.equal(await page.locator('.cq-copy').isVisible(),true);
  await page.locator('.cq-self-update').click();
  await animated();
  await page.evaluate(()=>__codexQuotaUpdateSelfUpdate({targetVersion:'2.8.0',status:'failed'},__selfUpdateArgs.at(-1)[0]));
  await animated();
  assert.equal(await page.locator('.cq-release-row').isVisible(),true);
 }finally{await close(page);}
});

test('more tab hides manual proxy controls and network changes retry local transport failures without bypassing the server',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install();
    await open(page);
    await page.locator('.cq-settings-button').click();
    await page.locator('[data-settings=tools]').click();
    assert.equal(await page.locator('[name=proxy-mode],[name=proxy-endpoint]').count(),0);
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

test('two same-day cycle resets notify once each for the priced portion of a mixed tier',async()=>{
  const {context,pages:[page]}=await sharedPages(1,{timezoneId:'Asia/Shanghai'});
  try {
    await page.clock.install({time:new Date('2026-11-05T14:00:00+08:00')});
    await page.evaluate(()=>{
      localStorage.setItem('codex-usage-card.settings.v2',JSON.stringify({system:true,budgetPeriod:'week',budgetLimit:7,budgetUnit:'api'}));
      globalThis.notifications=[];
      globalThis.Notification=class {
        static permission='granted';
        constructor(_,options){notifications.push(options.tag);}
      };
    });
    await page.evaluate(source);
    const resetAt=Date.parse('2026-11-10T05:00:00Z')/1000;
    await update(page,{...officialPayload(),windows:[{label:'Weekly',usedPercent:18,resetAt}]});
    await showLocalUsage(page);
    await page.locator('[data-period=week]').click();
    const {range,id}=await localUsageRequest(page);
    const input=n=>({inputTokens:n,cachedInputTokens:0,outputTokens:0,totalTokens:n,cacheWriteKnown:true});
    const mixed={model:'gpt-6.3-astra',...input(1000001),tiers:{default:input(1000000),unknown:input(1)}};
    for(const startAt of ['2026-11-05T01:00:00.000Z','2026-11-05T05:00:00.000Z']){
      const data=localUsagePayload({...range,start:'2026-11-05',intervalStart:startAt},
        {cycle:{startAt,resetAt,kind:'in_cycle'},models:[mixed],eventCount:2});
      await updateLocalUsage(page,data,id);
      await updateLocalUsage(page,data,id);
      assert.match(await page.locator('.cq-local-budget-status').innerText(),/已达到本周期预算/);
      assert.equal(await page.locator('.cq-local-cost').textContent(),'≈ $8.00（部分）');
    }
    await page.evaluate(()=>navigator.locks.request("codex-usage-card.local-budget",()=>{}));
    assert.deepEqual(await page.evaluate(()=>notifications),['codex-usage-card-budget','codex-usage-card-budget']);
  }finally{await context.close();}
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
    assert.equal(await page.locator('.cq-local-result-stamp').isVisible(),true);
    assert.equal((await localUsageRequest(page)).id,pending.id);
    assert.equal(await page.evaluate(()=>Boolean(globalThis.__codexQuotaOfficialRequestId)),false);
  }finally{await close(page);}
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

test('manual check distinguishes latest, offline and invalid responses',async()=>{
  const page=await pageFor();
  try {
    const id=await releaseProbe(page), data=releasePayload();
    await replyRelease(page,data,id);
    await openMaintenance(page);
    for(const [errorCode,message,cachedCheck] of [['UPDATE_OFFLINE','网络连接失败'],['UPDATE_CHECK_FAILED','检查失败，请重试'],[null,'刚刚已检查',true],[null,'已是最新版']]){
      await page.locator('.cq-check-release').click();
      const request=await page.evaluate(()=>__releaseRequests.at(-1));
      await replyRelease(page,{...data,errorCode,cachedCheck,latestVersion:data.currentVersion,releaseUrl:data.releaseUrl.replace('2.8.0','2.7.0')},request);
      assert.match(await page.locator('.cq-release-link').innerText(),new RegExp(message));
    }
  } finally { await close(page); }
});

test('retry keeps the failed minimum and waits for a fresh check after revocation',async()=>{
  const page=await pageFor();
  try {
    const id=await releaseProbe(page),data=releasePayload();
    const targetVersion='2.7.1';
    const previous={status:'failed',targetVersion,errorCode:'SELF_UPDATE_DOWNLOAD_FAILED',completedAt:new Date().toISOString()};
    await replyRelease(page,{...data,selfUpdate:previous},id);
    await openMaintenance(page);
    const button=page.locator('.cq-self-update');
    await button.click();
    const [request,target,flag]=await page.evaluate(()=>__selfUpdateArgs.at(-1));
    assert.deepEqual([target,flag],[targetVersion,'retry']);
    await page.evaluate(({request,targetVersion})=>__codexQuotaUpdateSelfUpdate({status:'failed',targetVersion,errorCode:'SELF_UPDATE_UNCONFIRMED_RELEASE'},request),{request,targetVersion});
    assert.equal(await button.isVisible(),false);
    await page.locator('.cq-check-release').click();
    await replyRelease(page,{...data,selfUpdate:previous},await page.evaluate(()=>__releaseRequests.at(-1)));
    assert.equal(await button.innerText(),'立即更新');
  } finally {await close(page);}
});

test('at 125% zoom narrow settings tabs, update captions and mirror names fit their rows',async()=>{
  const page=await pageFor(officialPayload(),{width:252,height:410},{locale:'en-US'});
  try {
    await page.evaluate(()=>Object.assign(document.body.style,{zoom:'1.25',width:innerWidth/1.25+'px',height:innerHeight/1.25+'px'}));
    await openMaintenance(page);
    const labels=page.locator('.cq-settings-tabs button, .cq-update-route label, .cq-update-route select, .cq-release-link span');
    assert.deepEqual(await labels.evaluateAll(els=>els.filter(el=>el.checkVisibility() && el.scrollWidth>el.clientWidth+1)
      .map(el=>el.name||el.innerText)),[]);
    await page.locator('[name=updateProxy]').click();
    const option=page.getByRole('option',{name:'gh-proxy.com',exact:true});
    assert.ok(await option.evaluate(el=>{
      const rect=el.getBoundingClientRect();
      return rect.width>0 && rect.left>=-1 && rect.right<=innerWidth+1 && el.scrollWidth<=el.clientWidth+1;
    }));
    await page.keyboard.press('Escape');
    assert.ok(await page.locator('[name=updateProxy]').evaluate(el=>el===document.activeElement));
    await page.locator('[data-settings=display]').click();
    assert.ok(await page.locator('[name=turnBadges]').evaluate(el=>{
      const row=el.closest('label').getBoundingClientRect();
      return el.getBoundingClientRect().right>=row.right-16;
    }),'wrapped labels keep switches aligned with other controls');
  }finally{await close(page);}
});

test('update download route and mirror proxy controls save, validate custom URLs and fit narrow popovers',async()=>{
  const page=await pageFor(officialPayload(),{width:252,height:720});
  try {
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.__updateSettingsArgs=[];
      console.info=(...args)=>{
        if(args[0]==='__codexQuotaUpdateSettingsRequest__')__updateSettingsArgs.push(args.slice(1));
        info.apply(console,args);
      };
    });
    await openMaintenance(page);
    const route=page.locator('[name=updateRoute]'), proxy=page.locator('[name=updateProxy]');
    const custom=page.locator('[name=updateCustomProxy]'), save=page.locator('.cq-update-custom-save');
    const status=page.locator('.cq-update-route-status');
    assert.equal(await route.inputValue(),'auto');
    assert.deepEqual(await route.locator('option').allTextContents(),['自动','仅 GitHub','加速代理']);
    assert.ok(await route.evaluate(el=>el.scrollWidth<=el.clientWidth+1));
    await route.click();
    assert.ok(await route.locator('option').evaluateAll(options=>options.every(el=>el.scrollWidth<=el.clientWidth+1)));
    await page.keyboard.press('Escape');
    const visibleControls = () => page.locator('.cq-update-route > :visible').evaluateAll(rows => rows.map(row => row.querySelector('select')?.name));
    assert.deepEqual(await visibleControls(),['updateRoute','updateProxy']);
    assert.equal(await proxy.isVisible(),true);
    assert.equal(await proxy.inputValue(),'gh-proxy.com');
    assert.equal(await custom.isVisible(),false);
    assert.ok(await page.locator('.cq-update-route').evaluate(el=>el.scrollWidth<=el.clientWidth));

    await route.selectOption('direct');
    let [reqId, raw]=await page.evaluate(()=>__updateSettingsArgs.at(-1));
    assert.deepEqual(JSON.parse(raw),{route:'direct'});
    await page.evaluate(({reqId})=>__codexQuotaUpdateSettingsReply({route:'direct',proxy:'gh-proxy.com',customProxy:null,revision:2},reqId),{reqId});
    assert.equal(await proxy.isVisible(),false);
    assert.deepEqual(await visibleControls(),['updateRoute']);

    await route.selectOption('proxy');
    [reqId, raw]=await page.evaluate(()=>__updateSettingsArgs.at(-1));
    assert.deepEqual(JSON.parse(raw),{route:'proxy'});
    await page.evaluate(({reqId})=>__codexQuotaUpdateSettingsReply({route:'proxy',proxy:'gh-proxy.com',customProxy:null,revision:3},reqId),{reqId});
    assert.equal(await proxy.isVisible(),true);
    assert.deepEqual(await visibleControls(),['updateRoute','updateProxy']);

    await proxy.selectOption('custom');
    assert.equal(await custom.isVisible(),true);
    await custom.fill('http://insecure.example');
    await save.click();
    assert.match(await status.innerText(),/https:\/\//);
    await custom.fill('https://[::1]:8443');
    await save.click();
    assert.match(await status.innerText(),/https:\/\//);

    await custom.fill('https://mirror.example.com/gh/');
    await custom.press('Enter');
    [reqId, raw]=await page.evaluate(()=>__updateSettingsArgs.at(-1));
    assert.deepEqual(JSON.parse(raw),{proxy:'custom',customProxy:'https://mirror.example.com/gh'});
    await page.evaluate(({reqId})=>__codexQuotaUpdateSettingsReply({route:'proxy',proxy:'custom',customProxy:'https://mirror.example.com/gh',revision:4},reqId),{reqId});
    assert.equal(await status.innerText(),'');
    assert.equal(await custom.inputValue(),'https://mirror.example.com/gh');

    await page.evaluate(()=>__codexQuotaUpdateSettingsChanged({route:'auto',proxy:'gh-proxy.org',customProxy:'https://mirror.example.com/gh',revision:5}));
    assert.equal(await route.inputValue(),'auto');
    assert.equal(await proxy.inputValue(),'gh-proxy.org');
    assert.equal(await custom.isVisible(),false);
  } finally {await close(page);}
});

test('update settings queue sequential patches, ignore stale revisions, preserve drafts during background checks and show fallback warnings',async()=>{
  const page=await pageFor(officialPayload(),{width:252,height:720});
  try {
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.__updateSettingsArgs=[];
      console.info=(...args)=>{
        if(args[0]==='__codexQuotaUpdateSettingsRequest__')__updateSettingsArgs.push(args.slice(1));
        info.apply(console,args);
      };
    });
    const relId=await releaseProbe(page);
    await replyRelease(page,{...releasePayload(),updateSettings:{route:'auto',proxy:'gh-proxy.com',customProxy:null,revision:1}},relId);
    await openMaintenance(page);
    const route=page.locator('[name=updateRoute]'), proxy=page.locator('[name=updateProxy]');
    const custom=page.locator('[name=updateCustomProxy]'), status=page.locator('.cq-update-route-status');

    // Select proxy, then before reply arrives select custom, type URL and press Enter.
    await route.selectOption('proxy');
    assert.equal(await page.evaluate(()=>__updateSettingsArgs.length),1);
    let [id1, raw1]=await page.evaluate(()=>__updateSettingsArgs[0]);
    assert.deepEqual(JSON.parse(raw1),{route:'proxy'});

    await proxy.selectOption('custom');
    await custom.fill('https://mirror.example.com/custom');
    // Background release check arrives while typing custom proxy draft -> MUST NOT clear draft!
    await page.evaluate(()=>__codexQuotaUpdateRelease({
      currentVersion:'2.7.0',latestVersion:'2.8.0',
      releaseUrl:'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v2.8.0',
      lastSuccessAt:new Date().toISOString(),lastAttemptAt:new Date().toISOString(),
      nextCheckAt:new Date(Date.now()+86400000).toISOString(),errorCode:null,
      updateSettings:{route:'auto',proxy:'gh-proxy.com',customProxy:null,revision:1}
    },globalThis.__releaseRequests.at(-1)));
    assert.equal(await custom.isVisible(),true);
    assert.equal(await custom.inputValue(),'https://mirror.example.com/custom');

    await custom.press('Enter');
    // Second patch waits sequentially until first reply finishes!
    assert.equal(await page.evaluate(()=>__updateSettingsArgs.length),1);
    await page.evaluate(({id1})=>__codexQuotaUpdateSettingsReply({route:'proxy',proxy:'gh-proxy.com',customProxy:null,revision:2},id1),{id1});
    assert.equal(await page.evaluate(()=>__updateSettingsArgs.length),2);
    let [id2, raw2]=await page.evaluate(()=>__updateSettingsArgs[1]);
    assert.deepEqual(JSON.parse(raw2),{proxy:'custom',customProxy:'https://mirror.example.com/custom'});
    await page.evaluate(({id2})=>__codexQuotaUpdateSettingsReply({route:'proxy',proxy:'custom',customProxy:'https://mirror.example.com/custom',revision:3},id2),{id2});

    // Save direct (rev 4), then receive late stale broadcast (rev 2, proxy) -> MUST stay direct!
    await route.selectOption('direct');
    let [id3, raw3]=await page.evaluate(()=>__updateSettingsArgs[2]);
    assert.deepEqual(JSON.parse(raw3),{route:'direct'});
    await page.evaluate(({id3})=>__codexQuotaUpdateSettingsReply({route:'direct',proxy:'custom',customProxy:'https://mirror.example.com/custom',revision:4},id3),{id3});
    await page.evaluate(()=>__codexQuotaUpdateSettingsChanged({route:'proxy',proxy:'gh-proxy.com',customProxy:null,revision:2}));
    assert.equal(await route.inputValue(),'direct');

    // Degraded fallbackDirect warning notice appears explicitly and clears on recovery save
    await page.evaluate(()=>__codexQuotaUpdateSettingsChanged({route:'direct',proxy:'gh-proxy.com',customProxy:null,revision:5,warningCode:'UPDATE_SETTINGS_INVALID',fallbackDirect:true}));
    assert.match(await status.innerText(),/GitHub/);
  } finally {await close(page);}
});

test('saved custom proxy edits survive blur and late replies while Escape restores the latest saved address',async()=>{
  const page=await pageFor();
  try {
    const saved={route:'proxy',proxy:'custom',customProxy:'https://mirror.example.com/a',revision:1};
    await replyRelease(page,{...releasePayload(),updateSettings:saved},await releaseProbe(page));
    await openMaintenance(page);
    const custom=page.locator('[name=updateCustomProxy]');
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.saves=[];
      console.info=(...args)=>{
        if (args[0]==='__codexQuotaUpdateSettingsRequest__') saves.push(args.slice(1));
        info.apply(console,args);
      };
    });
    await custom.fill('https://mirror.example.com/cancel');
    await custom.press('Escape');
    assert.equal(await custom.inputValue(),saved.customProxy);
    assert.equal(await page.evaluate(()=>saves.length),0);
    const b='https://mirror.example.com/b', c='https://mirror.example.com/c';
    await custom.fill(b);
    await custom.blur();
    await page.evaluate(s=>__codexQuotaUpdateSettingsChanged(s),{...saved,route:'auto',revision:2});
    assert.equal(await custom.inputValue(),b);
    await custom.press('Enter');
    await custom.fill(c);
    await custom.blur();
    await page.evaluate(s=>__codexQuotaUpdateSettingsReply(s,saves[0][0]),{...saved,route:'auto',customProxy:b,revision:3});
    assert.equal(await custom.inputValue(),c);
    await custom.press('Escape');
    assert.equal(await custom.inputValue(),b);
    assert.equal(await page.evaluate(()=>saves.length),1);
    await page.evaluate(()=>__codexQuotaUpdateSettingsChanged({route:'auto',proxy:'gh-proxy.com',customProxy:null,revision:4}));
    const proxy=page.locator('[name=updateProxy]');
    await proxy.selectOption('gh-proxy.org');
    await proxy.selectOption('custom');
    await page.evaluate(()=>__codexQuotaUpdateSettingsReply({route:'auto',proxy:'gh-proxy.org',customProxy:null,revision:5},saves[1][0]));
    assert.equal(await proxy.inputValue(),'custom');
    assert.equal(await custom.isVisible(),true);
    await custom.fill(c);
    await custom.blur();
    await page.evaluate(()=>__codexQuotaUpdateSettingsChanged({route:'direct',proxy:'gh-proxy.org',customProxy:null,revision:6}));
    assert.equal(await custom.isVisible(),false);
    await page.evaluate(()=>__codexQuotaUpdateSettingsChanged({route:'auto',proxy:'gh-proxy.org',customProxy:null,revision:7}));
    assert.equal(await custom.inputValue(),c);
    assert.equal(await page.evaluate(()=>saves.length),2);
  } finally {await close(page);}
});

test('self-update queries passive status past 135s without false failure, handles route-switch byte reset and ignores duplicate clicks',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install();
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.__selfUpdateStatusArgs=[];
      console.info=(...args)=>{
        if(args[0]==='__codexQuotaSelfUpdateStatusRequest__')__selfUpdateStatusArgs.push(args.slice(1));
        info.apply(console,args);
      };
    });
    const data=releasePayload(), id=await releaseProbe(page);
    await replyRelease(page,data,id);
    await openMaintenance(page);
    const updateBtn=page.locator('.cq-self-update'), progress=page.locator('.cq-self-update-progress');
    const releaseCountBefore=await page.evaluate(()=>__releaseRequests.length);
    await updateBtn.click();
    const [reqId]=await page.evaluate(()=>__selfUpdateArgs.at(-1));
    await page.evaluate(({reqId,target})=>__codexQuotaUpdateSelfUpdate({taskId:'task-1',seq:1,attempt:1,targetVersion:target,stage:'downloading',progress:50,receivedBytes:184*1024,totalBytes:312*1024},reqId),{reqId,target:data.latestVersion});
    assert.match(await progress.locator('.cq-self-update-bytes').innerText(),/184 KB/);

    // Route-switch retry (attempt 2) resets receivedBytes cleanly instead of freezing
    await page.evaluate(({reqId,target})=>__codexQuotaUpdateSelfUpdate({taskId:'task-1',seq:2,attempt:2,targetVersion:target,stage:'downloading',progress:18,receivedBytes:16*1024,totalBytes:312*1024},reqId),{reqId,target:data.latestVersion});
    assert.match(await progress.locator('.cq-self-update-bytes').innerText(),/16 KB/);

    // Advance past 135s -> page queries passive status instead of failing at 136s!
    await page.clock.fastForward(136000);
    assert.ok(await page.evaluate(()=>__selfUpdateStatusArgs.length)>=1,'Timeout must trigger passive status query');
    const [statusReqId]=await page.evaluate(()=>__selfUpdateStatusArgs.at(-1));
    await page.evaluate(({statusReqId,target})=>__codexQuotaSelfUpdateStatusReply({taskId:'task-1',seq:3,attempt:2,targetVersion:target,status:'downloading',stage:'downloading',progress:68,receivedBytes:240*1024,totalBytes:312*1024},statusReqId),{statusReqId,target:data.latestVersion});
    assert.equal(await progress.isVisible(),true,'Still downloading at 136s must not falsely show retry');
    assert.match(await progress.locator('.cq-self-update-bytes').innerText(),/240 KB/);
    assert.equal(await page.evaluate(()=>__releaseRequests.length),releaseCountBefore,'Status query must never trigger a release check');
    assert.equal(await page.evaluate(()=>__selfUpdateArgs.length),1,'Status query must never trigger a new install');

    // Complete via passive status reply
    await page.clock.fastForward(2500);
    const [statusReqId2]=await page.evaluate(()=>__selfUpdateStatusArgs.at(-1));
    await page.evaluate(({statusReqId2,target})=>__codexQuotaSelfUpdateStatusReply({taskId:'task-1',seq:4,targetVersion:target,status:'succeeded',progress:100,completedAt:new Date().toISOString()},statusReqId2),{statusReqId2,target:data.latestVersion});
    assert.equal(await progress.locator('.cq-self-update-percent').innerText(),'100%');
  } finally {await close(page);}
});

test('unchanged download status, delayed replies and lost status probes cannot declare the task failed',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install();
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.probes=[];
      console.info=(...args)=>{
        if(args[0]==='__codexQuotaSelfUpdateStatusRequest__') probes.push(args[1]);
        info.apply(console,args);
      };
    });
    const data=releasePayload(), id=await releaseProbe(page);
    await replyRelease(page,data,id);
    await openMaintenance(page);
    await page.locator('.cq-self-update').click();
    const progress=page.locator('.cq-self-update-progress');
    const snapshot={targetVersion:data.latestVersion,taskId:'current',seq:4,stage:'downloading',status:'downloading',progress:49};
    await page.evaluate(s=>__codexQuotaUpdateSelfUpdate(s,__selfUpdateArgs.at(-1)[0]),snapshot);
    await page.clock.fastForward(136000);
    assert.ok(await page.evaluate(()=>probes.length));
    await page.evaluate(s=>__codexQuotaSelfUpdateStatusReply(s,probes.at(-1)),snapshot);
    assert.equal(await progress.isVisible(),true,'No new bytes still means active');
    await page.clock.fastForward(2500);
    assert.ok(await page.evaluate(()=>probes.length>=2));
    await page.evaluate(s=>{
      __codexQuotaSelfUpdateStatusChanged({...s,seq:5,status:'verifying',stage:'verifying',progress:82});
      __codexQuotaSelfUpdateStatusReply(s,probes.at(-1));
    },snapshot);
    await page.clock.fastForward(46000);
    await page.clock.fastForward(11000);
    assert.match(await progress.innerText(),/校验/);
    await page.evaluate(s=>__codexQuotaSelfUpdateStatusChanged({targetVersion:s.targetVersion,taskId:s.taskId,seq:6,status:'failed',errorCode:'SELF_UPDATE_HASH_MISMATCH',completedAt:new Date().toISOString()}),snapshot);
    assert.equal(await progress.isVisible(),false);
    assert.equal(await page.evaluate(()=>__selfUpdateArgs.length),1);
  } finally {await close(page);}
});

test('a simultaneous click attaches to the other window even when the first status reply is lost',async()=>{
  const page=await pageFor();
  try {
    const data=releasePayload();
    await replyRelease(page,data,await releaseProbe(page));
    await openMaintenance(page);
    await page.clock.install();
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.probes=[];
      console.info=(...args)=>{
        if(args[0]==='__codexQuotaSelfUpdateStatusRequest__') probes.push(args[1]);
        info.apply(console,args);
      };
    });
    await page.locator('.cq-self-update').click();
    const progress=page.locator('.cq-self-update-progress');
    const task={targetVersion:data.latestVersion,taskId:'other-window'};
    await page.evaluate(t=>__codexQuotaUpdateSelfUpdate({...t,status:'failed',errorCode:'SELF_UPDATE_IN_PROGRESS',
      completedAt:new Date().toISOString()},__selfUpdateArgs.at(-1)[0]),task);
    await page.clock.fastForward(11000);
    assert.equal(await progress.isVisible(),true,'An active task must not show Retry');
    await page.clock.fastForward(2500);
    assert.ok(await page.evaluate(()=>probes.length>=2));
    await page.evaluate(t=>__codexQuotaSelfUpdateStatusReply({...t,status:'downloading',stage:'downloading',seq:8,progress:69},probes.at(-1)),task);
    assert.equal(await progress.locator('.cq-self-update-percent').innerText(),'69%');
    assert.equal(await page.evaluate(()=>__selfUpdateArgs.length),1);
  } finally {await close(page);}
});

test('window reopen resumes manual update via background status and shows legacy IPv6 notices',async()=>{
  const page=await pageFor();
  try {
    await page.evaluate(()=>{
      const info=console.info;
      globalThis.__selfUpdateStatusArgs=[];
      console.info=(...args)=>{
        if(args[0]==='__codexQuotaSelfUpdateStatusRequest__')__selfUpdateStatusArgs.push(args.slice(1));
        info.apply(console,args);
      };
      __codexQuotaSelfUpdateStatus={taskId:'task-reopen',seq:2,attempt:1,targetVersion:'2.8.0',status:'downloading',stage:'downloading',progress:42,receivedBytes:120*1024,totalBytes:300*1024};
      __codexQuotaReleasePayload={currentVersion:'2.7.0',latestVersion:'2.8.0',releaseUrl:'https://github.com/DrFanghaiz/codex-usage-card/releases/tag/v2.8.0',lastSuccessAt:new Date().toISOString(),lastAttemptAt:new Date().toISOString(),nextCheckAt:new Date(Date.now()+86400000).toISOString(),errorCode:null};
    });
    await page.evaluate(source);await settle(page);
    await openMaintenance(page);
    const progress=page.locator('.cq-self-update-progress');
    assert.equal(await progress.isVisible(),true);
    assert.equal(await progress.locator('.cq-self-update-percent').innerText(),'42%');

    // Legacy explicit IPv6 proxy diagnosis & retry banner prompt configure_network.ps1
    const retryAt=new Date(Date.now()+120000).toISOString();
    await update(page,{errorCode:'NETWORK_CONFIG_INVALID',retryReason:'network',networkGeneration:0,retryAt});
    assert.match(await page.locator('#cq-quota-retry').innerText(),/configure_network\.ps1/);

    // Legacy IPv6 sync relay shows clear incompatible warning and opens Leave Group controls
    await page.evaluate(()=>{
      const debug=console.debug;
      globalThis.__syncReqIds=[];
      console.debug=(...args)=>{
        if(args[0]==='__codexQuotaSyncRequest__')__syncReqIds.push(args[1]);
        debug.apply(console,args);
      };
    });
    await page.locator('[data-settings=sync]').click();
    await page.waitForFunction(()=>__syncReqIds.length>=1);
    const syncId=await page.evaluate(()=>__syncReqIds.at(-1));
    await page.evaluate(syncId=>__codexQuotaUpdateSync({
      ok:true,action:'status',configured:true,enabled:false,role:'member',
      relayUrl:'http://[::1]:8787',relayIncompatible:true,groupId:'g1',memberId:'m1',nickname:'Old',
      shareSamples:true,syncIntervalMinutes:5,lastSyncAt:null,lastError:null,syncDetail:null,
      historyError:null,billingOmitted:false,members:[{memberId:'m1',nickname:'Old',isLocal:true}]
    },syncId),syncId);
    await settle(page);
    assert.match(await page.locator('.cq-sync [data-cq-warning]').innerText(),/IPv6/);
    assert.equal(await page.locator('.cq-sync-leave').isVisible(),true);
  } finally {await close(page);}
});

test('sanitized update diagnostics stay concise when normal, expand cleanly on failure/read-only, and appear in copyable doctor report',async()=>{
  for (const locale of ['zh-CN', 'en-US']) {
    const page = await pageFor(officialPayload(), {width: 252, height: 720}, {locale});
    try {
      await page.evaluate(() => {
        const debug = console.debug;
        console.debug = (event, id, ...rest) => { if (event === '__codexQuotaDoctorRequest__') globalThis.doctorId = id; debug(event, id, ...rest); };
        globalThis.copiedTexts = [];
        Object.defineProperty(navigator, 'clipboard', {configurable: true, value: {
          writeText: async text => { globalThis.copiedTexts.push(text); }
        }});
      });
      const id = await releaseProbe(page);
      // 1. Healthy release check keeps update diagnostics hidden/concise
      await replyRelease(page, {
        ...releasePayload(),
        stateWritable: true,
        readOnly: false,
        diagnosis: {
          stage: 'github_api', route: 'direct_api', source: 'github-api', category: 'OK',
          httpStatus: 200, durationMs: 85, stateWritable: true, manifestTrustConfigured: false, attempts: []
        }
      }, id);
      await openMaintenance(page);
      assert.equal(await page.locator('.cq-update-diag').isVisible(), false, 'Normal state stays concise without clutter');
      assert.equal(await page.locator('.cq-self-update').isVisible(), true);

      // 2. Abnormal rate-limit + manifest rollback diagnosis shows expandable details without overflow and copies sanitized text
      await page.locator('.cq-check-release').click();
      const id2 = await page.evaluate(() => __releaseRequests.at(-1));
      await replyRelease(page, {
        ...releasePayload({errorCode: 'UPDATE_CHECK_FAILED'}),
        stateWritable: false,
        readOnly: true,
        storageWarning: 'UPDATE_STATE_UNWRITABLE',
        diagnosis: {
          stage: 'manifest_raw', route: 'direct_raw', source: 'none', category: 'MANIFEST_SIGNATURE_INVALID',
          detailCode: 'MANIFEST_ROLLBACK', httpStatus: 200, durationMs: 312,
          nextRetryAt: new Date(Date.now() + 300000).toISOString(),
          stateWritable: false, manifestTrustConfigured: true,
          attempts: [
            {stage: 'github_api', route: 'direct_api', category: 'RATE_LIMITED', httpStatus: 403, durationMs: 120},
            {stage: 'manifest_raw', route: 'direct_raw', category: 'MANIFEST_SIGNATURE_INVALID', detailCode: 'MANIFEST_ROLLBACK', httpStatus: 200, durationMs: 192}
          ]
        }
      }, id2);
      // Unwritable state forbids one-click install even when latestVersion > currentVersion
      assert.equal(await page.locator('.cq-self-update').isVisible(), false, 'Unwritable state hides one-click install button');
      const diagBox = page.locator('.cq-update-diag');
      assert.equal(await diagBox.isVisible(), true);
      assert.equal(await diagBox.evaluate(el => el.open), false, 'Collapsed by default');
      await diagBox.locator('summary').click();
      assert.equal(await diagBox.evaluate(el => el.open), true);
      const bodyText = await diagBox.locator('.cq-update-diag-body').innerText();
      assert.match(bodyText, /312 ms/);
      assert.match(bodyText, /HTTP.*200/);
      assert.ok(await diagBox.evaluate(el => el.scrollWidth <= el.clientWidth + 1), `${locale} expanded update diag fits narrow popover`);
      await diagBox.locator('.cq-update-diag-copy').click();
      await settle(page);
      assert.equal(await page.evaluate(() => globalThis.copiedTexts.at(-1)), await diagBox.locator('.cq-update-diag-body').textContent());

      // 3. Doctor report renders concise UpdateDiagnostics when OK, detailed trace when abnormal, and drops arbitrary untrusted fields
      await page.locator('.cq-doctor').click();
      await page.evaluate(() => __codexQuotaUpdateDiagnosis({
        CardVisible: true,
        UpdateDiagnostics: {
          CurrentVersion: '3.7.15', LatestVersion: '3.7.15', Source: 'github-api', Route: 'direct',
          StateWritable: true, Category: 'OK', DurationMs: 64,
          CustomProxy: 'https://secret-token@mirror.invalid/private-path'
        }
      }, doctorId));
      await settle(page);
      const okReport = await page.locator('#cq-diagnosis').innerText();
      assert.match(okReport, locale === 'zh-CN' ? /更新检查: 正常/ : /Update check: OK/);
      assert.doesNotMatch(okReport, /secret-token|private-path/);

      await page.locator('.cq-doctor').click();
      await page.evaluate(() => __codexQuotaUpdateDiagnosis({
        CardVisible: true,
        UpdateDiagnostics: {
          CurrentVersion: '3.7.15', LatestVersion: '3.8.0', MinimumRequiredVersion: '3.7.16',
          Source: 'none', Route: 'auto', StateWritable: false, ErrorCode: 'UPDATE_OFFLINE',
          Stage: 'github_api', Category: 'DNS_FAILED', DetailCode: 'UPDATE_STATE_UNWRITABLE',
          DurationMs: 420, NextCheckAt: new Date(Date.now() + 120000).toISOString(),
          Attempts: [{stage: 'github_api', route: 'direct_api', category: 'DNS_FAILED', durationMs: 420}]
        }
      }, doctorId));
      await settle(page);
      const errReport = await page.locator('#cq-diagnosis').innerText();
      assert.match(errReport, locale === 'zh-CN' ? /域名解析失败/ : /DNS lookup failed/);
      assert.match(errReport, /420 ms/);
      await page.locator('.cq-copy').click();
      await settle(page);
      assert.equal(await page.evaluate(() => globalThis.copiedTexts.at(-1)), await page.locator('#cq-diagnosis').textContent());
    } finally { await close(page); }
  }
});
