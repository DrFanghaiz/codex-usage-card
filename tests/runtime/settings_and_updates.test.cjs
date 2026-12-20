const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const {
  source, shell, officialPayload, setup, settle, open, update, close, geometry, finishAnimations,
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

test('publisher-required update progress arrives through the release check without a click', async () => {
 const page = await pageFor();
 try {
  const first = await releaseProbe(page);
  const release = releasePayload();
  const targetVersion = release.latestVersion;
  await replyRelease(page, {...release, selfUpdate:{status:'downloading', targetVersion, progress:24}}, first);
  await openMaintenance(page);
  const progress = page.getByRole('progressbar');
  assert.equal(await progress.getAttribute('aria-valuenow'), '24');
  await page.waitForFunction(() => __releaseRequests.length > 1);
  const next = await page.evaluate(() => __releaseRequests.at(-1));
  assert.deepEqual(await page.evaluate(() => __releaseArgs.at(-1)), [next]);
  await replyRelease(page, {...release, selfUpdate:{status:'verifying', targetVersion, progress:82}}, next);
  assert.equal(await progress.getAttribute('aria-valuenow'), '82');
  assert.equal(await page.evaluate(() => __selfUpdateArgs.length), 0);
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

test('download reports do not extend the stage deadline and success clears after three seconds',async()=>{
 const page=await pageFor();try{
  await page.clock.install();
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
    assert.equal(await page.locator('.cq-local-result-stamp').isVisible(),false);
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
