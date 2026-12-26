const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const fixture = createRuntimeFixture();
const {
  source, shell, officialPayload, setup, settle, open, collapse, update, close, geometry, fullyVisible,
  finishAnimations, assertMotionClean, localUsagePayload, localUsageRequest, showLocalUsage,
  updateLocalUsage, releasePayload, releaseProbe, replyRelease, unifiedSidebarShell, pageFor,
} = fixture;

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
    assert.equal(sample.radius,'17px');assert.doesNotMatch(sample.transform,/scale/);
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

test('DPR and CSS zoom preserve the native-sized popup gap, clipping and independent entry',async()=>{
  for(const dpr of [1,1.25,2])for(const zoom of [.8,1,1.25,2]) {
    const page=await pageFor(officialPayload(),{width:720,height:800},{deviceScaleFactor:dpr});
    try {
      await page.evaluate(zoom=>{document.body.style.zoom=String(zoom);document.body.style.height=(innerHeight/zoom)+'px';document.querySelector('.sidebar-navigation').style.width='.009px';},zoom);await settle(page);
      await showLocalUsage(page);const request=await localUsageRequest(page);await updateLocalUsage(page,localUsagePayload(request.range),request.id);
      const g=await geometry(page);
      assert.ok(g.popup.left>=12-1&&g.popup.right<=720-12+1&&g.popup.top>=12-1&&g.popup.bottom<=800-12+1,JSON.stringify({dpr,zoom,g}));
      assert.ok(Math.abs(g.popup.left-g.trigger.right-4*zoom)<1,`native gap drifted at DPR ${dpr}, zoom ${zoom}: ${JSON.stringify(g)}`);
      assert.ok(Math.abs(g.popup.width-252*zoom)<1);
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

test('popup uses a 252px minimum across host zoom and follows wider avatar menus',async()=>{
 for(const zoom of [1,1.25,1.5]){const page=await pageFor(officialPayload(),{width:720,height:800});try{
  await page.evaluate(zoom=>{document.body.style.zoom=String(zoom);document.body.style.height=(innerHeight/zoom)+'px';},zoom);await settle(page);
  await page.locator('#native-menu').evaluate(el=>el.style.width='320px');
  await page.locator('#help').click();await settle(page);
  await page.locator('#codex-quota-trigger').click();await settle(page);
  assert.ok(Math.abs((await geometry(page)).popup.width-252*zoom)<1,'the quota menu does not supply the width');
  await collapse(page);
  for(const width of [228,300]){
   await page.locator('#profile-menu').evaluate((el,width)=>el.style.width=width+'px',width);
   await page.locator('#profile').click();await settle(page);
   const nativeWidth=(await page.locator('#profile-menu').boundingBox()).width;
   await page.locator('#codex-quota-trigger').click();await settle(page);
   assert.equal(await page.locator('#profile-menu').evaluate(el=>el.matches(':popover-open')),false);
   const popup=(await geometry(page)).popup;
   assert.ok(Math.abs(popup.width-Math.max(252*zoom,nativeWidth))<1,JSON.stringify({zoom,width,nativeWidth,popup}));
   assert.ok(popup.left>=11&&popup.right<=709);
   await collapse(page);
  }
 }finally{await close(page);}}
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

test('unified sidebar footer mounts circular trigger beside native usage ring, opens upward, and tracks collapse',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'no-preference',locale:'zh-CN',viewport:{width:1280,height:760}});
 const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
 try {
  await page.setContent(unifiedSidebarShell({includeOfficial:true,dark:false}));
  await setup(page,officialPayload());
  const state=await page.evaluate(()=>{
   const trigger=document.getElementById('codex-quota-trigger'), ring=document.getElementById('official-ring');
   const tRect=trigger.getBoundingClientRect(), rRect=ring.getBoundingClientRect();
   return {
    placement:trigger.dataset.cqPlacement,
    nextId:trigger.nextElementSibling?.id,
    sameRow:Math.abs(tRect.top-rRect.top)<1 && tRect.right<=rRect.left+1,
    width:Math.round(tRect.width), height:Math.round(tRect.height),
    radius:getComputedStyle(trigger).borderRadius,
    hidden:trigger.hidden,
   };
  });
  assert.deepEqual(state,{placement:'footer',nextId:'official-ring',sameRow:true,width:36,height:36,radius:'9999px',hidden:false});
  await page.evaluate(()=>{
   globalThis.layoutScans=0;
   const item=document.createElement('div');item.textContent='项目 B';
   document.getElementById('project-list').append(item);item.className='selected';
   document.getElementById('chat').insertAdjacentHTML('beforeend','<div class="markdown">streaming</div>');
   document.querySelector('.markdown').style.color='green';
   document.querySelector('#official-ring path').style.strokeDashoffset='83';
  });
  await settle(page);
  assert.equal(await page.evaluate(()=>globalThis.layoutScans),0,'nav, chat and native ring animation do not rescan placement');
  const ghost = selector => page.locator(selector).evaluate(node=>{
   const style=getComputedStyle(node);
   return [style.color,style.backgroundColor];
  });
  assert.deepEqual(await ghost('#codex-quota-trigger'),await ghost('#official-ring'));
  await page.locator('#official-ring').hover();const ringHover=await ghost('#official-ring');
  await page.locator('#codex-quota-trigger').hover();
  await page.waitForFunction(color=>getComputedStyle(document.getElementById('codex-quota-trigger')).backgroundColor===color,ringHover[1]);
  assert.deepEqual(await ghost('#codex-quota-trigger'),ringHover);
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(range),id);
  await finishAnimations(page);await assertMotionClean(page);
  const openBox=await page.evaluate(()=>{
   const t=document.getElementById('codex-quota-trigger').getBoundingClientRect();
   const p=document.getElementById('codex-quota-popover').getBoundingClientRect();
   const r=document.getElementById('official-ring').getBoundingClientRect();
   return {t,p,r};
  });
  assert.ok(openBox.p.bottom<=openBox.t.top-4,'popover opens strictly above the sidebar footer');
  assert.ok(openBox.p.bottom<=openBox.r.top-4,'popover does not cover the native usage ring');
  assert.ok(openBox.p.left>=10 && openBox.p.width>=252 && openBox.p.top>=10,JSON.stringify(openBox));
  await page.locator('.cq-settings-button').click();
  await finishAnimations(page);await assertMotionClean(page);
  await page.evaluate(()=>document.querySelector('[data-app-shell-frame]').setAttribute('data-app-shell-sidebar-open','false'));
  await settle(page);
  assert.equal(await page.locator('#codex-quota-trigger').evaluate(el=>el.hidden),true,'collapsing sidebar hides footer trigger');
  assert.equal(await page.locator('#codex-quota-popover').evaluate(el=>el.matches(':popover-open')),false,'collapsing sidebar closes popover');
  await page.evaluate(()=>document.querySelector('[data-app-shell-frame]').setAttribute('data-app-shell-sidebar-open','true'));
  await settle(page);
  const trigger=page.locator('#codex-quota-trigger');
  assert.equal(await trigger.evaluate(el=>el.hidden),false,'expanding sidebar restores footer trigger');
  await page.locator('#app-shell-sidebar').evaluate(el=>el.style.width='0');
  await page.waitForFunction(()=>document.getElementById('codex-quota-trigger').hidden);
  await page.locator('#app-shell-sidebar').evaluate(el=>el.style.removeProperty('width'));
  await trigger.waitFor({state:'visible'});
 } finally {await close(page);}
});

test('240px footer keeps local usage separate from the native usage and Skydive actions after redraw',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'zh-CN'});
 page.errors=[];page.on('pageerror',e=>page.errors.push(e.message));
 try {
  await page.setContent(unifiedSidebarShell({includeOfficial:true,dark:false}));
  await page.evaluate(()=>{
   document.querySelector('#app-shell-sidebar').style.width='240px';
   document.querySelector('[data-sidebar-navigation-root]').style.minWidth='0';
   const usage=document.querySelector('#official-ring');
   usage.querySelector('path').removeAttribute('pathLength');
   const wrapper=document.createElement('div');
   wrapper.className='contents';
   usage.replaceWith(wrapper);
   wrapper.append(usage);
   wrapper.insertAdjacentHTML('afterend','<div class="contents"><button id="skydive" data-uniform data-size="xl" data-color="secondary" data-variant="ghost" data-pill style="width:36px;height:36px" aria-label="打开 Skydive"></button></div>');
  });
  await setup(page,officialPayload());
  const trigger=page.locator('#codex-quota-trigger');
  for (let pass=0;pass<2;pass++) {
   if (pass) await trigger.evaluate(t=>t.remove());
   await trigger.waitFor({state:'visible',timeout:3000});
   assert.equal(await trigger.evaluate(t=>t.parentElement.matches('.footer-trailing') && !t.previousElementSibling),true);
   assert.equal(await page.evaluate(()=>{
    const buttons=[...document.querySelectorAll('.footer-row button')];
    let edge=0;
    return buttons.length===4 && buttons.every(button=>{
     const r=button.getBoundingClientRect();
     if(r.left<edge || r.right>240 || !button.contains(document.elementFromPoint(r.left+r.width/2,r.top+r.height/2)))return false;
     edge=r.right;
     return true;
    });
   }),true);
  }
 } finally {await close(page);}
});

test('unified sidebar recovers its single trigger when an empty footer fills in without a resize',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'zh-CN',viewport:{width:1280,height:760}});
 page.errors=[];page.on('pageerror',e=>page.errors.push(e.message));
 try {
  await page.setContent(unifiedSidebarShell());
  await page.evaluate(()=>{
   globalThis.ring=document.querySelector('#official-ring');
   ring.remove();
   document.querySelector('#profile').style.display='none';
  });
  await setup(page);
  const trigger=page.locator('#codex-quota-trigger');
  assert.equal(await trigger.isVisible(),false);
  const scans=await page.evaluate(()=>layoutScans);
  await page.evaluate(()=>document.querySelector('#chat').append(document.createElement('p')));
  await settle(page);
  assert.equal(await page.evaluate(()=>layoutScans),scans,'chat activity must not cause anchor searches');
  await page.evaluate(()=>document.querySelector('.footer-trailing').append(ring));
  await settle(page);
  assert.equal(await trigger.isVisible(),true,'late native ring');
  assert.equal(await trigger.count(),1);
  await page.evaluate(()=>ring.remove());
  await settle(page);
  assert.equal(await trigger.isVisible(),false);
  await page.evaluate(()=>document.querySelector('#profile').style.removeProperty('display'));
  await settle(page);
  assert.equal(await trigger.isVisible(),true,'late profile visibility');
  assert.equal(await trigger.count(),1);
 }finally{await close(page)}
});

test('unified sidebar footer mounts square circular trigger in local-only mode without native ring and adopts ring later',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'zh-CN',viewport:{width:1280,height:760}});
 const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
 try {
  await page.setContent(unifiedSidebarShell({includeOfficial:false,dark:true}));
  await page.evaluate(()=>{
   globalThis.__codexQuotaMode='local';
   document.getElementById('profile').style.height='48px';
  });
  await setup(page,null);
  const localState=await page.evaluate(()=>{
   const trigger=document.getElementById('codex-quota-trigger'), profile=document.getElementById('profile');
   const tRect=trigger.getBoundingClientRect(), pRect=profile.getBoundingClientRect();
   return {
    placement:trigger.dataset.cqPlacement,
    dark:trigger.hasAttribute('data-cq-dark'),
    width:Math.round(tRect.width), height:Math.round(tRect.height),
    profileWidth:Math.round(pRect.width),
    toRightOfProfile:tRect.left>=pRect.right-1,
    radius:getComputedStyle(trigger).borderRadius,
   };
  });
  assert.equal(localState.placement,'footer');
  assert.equal(localState.dark,true);
  assert.equal(localState.width,36,'stays square rather than copying full profile button width');
  assert.equal(localState.height,36);
  assert.ok(localState.profileWidth>100 && localState.toRightOfProfile,JSON.stringify(localState));
  assert.equal(localState.radius,'9999px');
  await page.evaluate(()=>{
   const ring=document.createElement('button');
   ring.id='official-ring';ring.type='button';
   for(const [name,value] of Object.entries({'aria-haspopup':'menu','data-color':'secondary','data-variant':'ghost','data-pill':'','data-size':'xl','data-uniform':''}))ring.setAttribute(name,value);
   ring.innerHTML='<svg width="28" height="28" viewBox="0 0 28 28"><path d="M14 2h2" stroke="currentColor"></path></svg>';
   document.querySelector('.footer-trailing').append(ring);
  });
  await settle(page);
  assert.equal(await page.evaluate(()=>document.getElementById('codex-quota-trigger').nextElementSibling?.id),'official-ring','adopts a native pill showing an alternate glyph');
  assert.equal(await page.locator('#codex-quota-trigger').evaluate(node=>getComputedStyle(node).color),'rgb(170, 170, 176)');
  await open(page);
  assert.equal(await page.locator('#codex-quota-popover').evaluate(node=>getComputedStyle(node).colorScheme),'dark');
 } finally {await close(page);}
});

test('short footer popups let the complete reading, status and controls scroll into view across zoom',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'zh-CN',viewport:{width:410,height:260}});
 page.errors=[];page.on('pageerror',e=>page.errors.push(e.message));
 try {
  await page.setContent(unifiedSidebarShell());
  await setup(page);
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(range),id);
  const zoomTo=async zoom=>{
   await page.evaluate(z=>Object.assign(document.body.style,{zoom:String(z),width:(innerWidth/z)+'px',height:(innerHeight/z)+'px'}),zoom);
   await settle(page);
  };
  const show=async selector=>{
   const node=page.locator(selector);
   await node.evaluate(el=>el.scrollIntoView({block:'center',behavior:'instant'}));
   await settle(page);
   assert.ok(await node.evaluate(fullyVisible),selector+' should fit in the scrollport');
  };
  const selected=page.locator('[data-period=today]');
  for(const zoom of [1.25,1.5]){
   await selected.focus();
   await zoomTo(zoom);
   assert.ok(await selected.evaluate(el=>document.activeElement===el),'resize preserves keyboard focus');
   assert.ok(await page.locator('.cq-local-primary-estimate').evaluate(fullyVisible),'today should fit before scrolling');
   await show('.cq-local-primary-estimate');
   await show('.cq-local-footer');
   await show('.cq-settings-button');
  }
  await page.locator('.cq-settings-button').press('Enter');
  await show('[data-settings=display]');
  await show('[name=hour12] + .cq-switch-track');
  await page.keyboard.press('Escape');
  await settle(page);
  assert.ok(await page.locator('.cq-settings-button').evaluate(fullyVisible));
  await page.setViewportSize({width:600,height:640});
  await zoomTo(1);
  await page.locator('.cq-local-body').evaluate(el=>el.scrollTop=el.scrollHeight);
  for(const target of ['#cq-local-usage header','.cq-local-periods','.cq-local-footer']){
   assert.ok(await page.locator(target).evaluate(fullyVisible),target+' stays visible at regular height');
  }
 } finally { await close(page); }
});

test('resizing an open panel past the footer trigger keeps readings and date controls inside the viewport',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'en-US',viewport:{width:950,height:800}});
 page.errors=[];page.on('pageerror',e=>page.errors.push(e.message));
 try {
  await page.clock.setFixedTime(new Date('2026-12-26T09:18:42Z'));
  await page.setContent(unifiedSidebarShell());
  await page.evaluate(()=>Object.assign(document.body.style,{zoom:'1.5',width:'calc(100vw / 1.5)',height:'calc(100vh / 1.5)'}));
  await setup(page);
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const data=localUsagePayload(range);
  data.interval.account={status:'partial',usedPercent:99.99,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
  await updateLocalUsage(page,data,id);
  await page.locator('.cq-settings-button').press('Enter');
  await page.locator('[data-settings=display]').press('Enter');
  await page.locator('input[name=hour12]').setChecked(true);
  await page.keyboard.press('Escape');
  const fits=async selector=>{
    const clipped=await page.locator(selector).evaluateAll(nodes=>nodes.filter(n=>n.scrollWidth>n.clientWidth+1).map(n=>n.name || n.textContent));
    assert.deepEqual(clipped,[],selector);
  };
  for(const width of [288,252]) {
    await page.setViewportSize({width,height:310});
    await settle(page);
    const popup=await page.locator('#codex-quota-popover').boundingBox();
    assert.ok(popup && popup.x>=11 && popup.x+popup.width<=width-11 && popup.y>=11 && popup.y+popup.height<=299,
      JSON.stringify({width,popup}));
    assert.equal(await page.locator('.cq-range-dates').evaluate(n=>{
      const a=n.getBoundingClientRect(),b=document.querySelector('.cq-local-recent-account').getBoundingClientRect();
      return a.bottom<=b.top+1 || a.right<=b.left+1;
    }),true,'measurement must not cover the time');
    await fits('[data-period],.cq-local-highlight-metrics,.cq-local-result-stamp');
  }
  await page.locator('.cq-local-usage-details > summary').press('Enter');
  await fits('.cq-local-composition-values,.cq-local-model-name,.cq-local-model-value');
  await page.locator('[data-period=custom]').press('Enter');
  await fits('.cq-interval-controls,.cq-interval-controls input,.cq-interval-presets button,.cq-interval-actions');
  await page.locator('[data-date-field=intervalStart]').press('Enter');
  await fits('.cq-calendar-heading,.cq-calendar-grid');
  await page.keyboard.press('Escape');
  await fixture.fillInterval(page.locator('.cq-interval-controls'),'2025-12-29 11:02:21','2026-01-12 22:19:00');
  const apply=page.locator('.cq-interval-actions [type=submit]');
  await apply.focus();
  assert.ok(await apply.evaluate(fullyVisible));
  await apply.press('Enter');
  const custom=await localUsageRequest(page);
  assert.equal(custom.range.period,'custom');
  await updateLocalUsage(page,localUsagePayload(custom.range),custom.id);
  const lines=await page.locator('.cq-range-dates').evaluate(button=>{
    const walker=document.createTreeWalker(button,NodeFilter.SHOW_TEXT);
    const parts=[];
    for(let n; (n=walker.nextNode());) for(const match of n.data.matchAll(/\d{4}-\d\d-\d\d|\d+:\d\d\s*[AP]M/g)){
      const range=document.createRange();
      range.setStart(n,match.index);range.setEnd(n,match.index+match[0].length);
      parts.push([match[0].replace(/\s+/g,' '),range.getClientRects().length]);
    }
    return parts;
  });
  assert.deepEqual(lines,[['2025-12-29',1],['11:02 AM',1],['10:19 PM',1]]);
  await fits('.cq-range-dates,.cq-range-caption,.cq-range-value');
  await page.setViewportSize({width:950,height:800});
  await page.evaluate(()=>Object.assign(document.body.style,{zoom:'1',width:'100%',height:'100vh'}));
  await settle(page);
  assert.equal(Math.round((await page.locator('#codex-quota-popover').boundingBox()).width),252);
  assert.equal(await page.locator('[data-period=custom]').getAttribute('aria-pressed'),'true');
 } finally {await close(page);}
});

test('footer spring and pane layout stay above the native ring across zoom and short windows',async()=>{
 for(const [zoom,width,height] of [[1,1000,700],[1.25,365,310],[1.5,410,260]]){
  const page=await fixture.browser.newPage({reducedMotion:'no-preference',viewport:{width,height},deviceScaleFactor:1.25});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
  try {
   await page.setContent(unifiedSidebarShell());
   await page.evaluate(zoom=>{
    Object.assign(document.body.style,{zoom:String(zoom),width:(innerWidth/zoom)+'px',height:(innerHeight/zoom)+'px'});
    const info=console.info;
    console.info=(...args)=>{if(args[0]==='__codexQuotaLocalUsageRequest__')globalThis.__codexQuotaLocalUsageTestRequestId=args[1];info.apply(console,args);};
   },zoom);
   await setup(page);
   await page.locator('#codex-quota-trigger').click();
   await page.waitForFunction(()=>document.querySelector('#codex-quota-popover[data-cq-rail-motion]'));
   const {range,id}=await localUsageRequest(page);
   const frames=await page.evaluate(({id,payload})=>{
    const popup=document.querySelector('#codex-quota-popover');
    const ring=document.querySelector('#official-ring');
    const sample=()=>{
     const r=popup.getBoundingClientRect(),css=getComputedStyle(popup),scale=popup.currentCSSZoom;
     const clip=/^inset\(([^)]*?)(?: round|\))/.exec(css.clipPath)?.[1].split(' ').map(parseFloat);
     return {top:r.top+(clip?.[0]||0)*scale,bottom:r.bottom-(clip?.[2]??clip?.[0]??0)*scale,
      left:r.left,right:r.right,width:r.width,ringTop:ring.getBoundingClientRect().top,
      x:new DOMMatrixReadOnly(css.transform).m41,y:new DOMMatrixReadOnly(css.transform).m42};
    };
    const hold=(animations,time)=>{for(const a of animations){a.pause();a.currentTime=time;}};
    const opening=popup.getAnimations();hold(opening,0);const start=sample();
    hold(opening,45);const openMidpoint=sample();
    __codexQuotaUpdateLocalUsage(payload,id);
    const layout=popup.getAnimations().filter(a=>a.effect.getKeyframes()[0].clipPath);
    hold(layout,0);const layoutStart=sample();
    hold(layout,75);const layoutMidpoint=sample();
    document.querySelector('.cq-settings-button').click();
    const pane=popup.getAnimations();
    hold(pane,0);const paneStart=sample();
    hold(pane,120);const paneMidpoint=sample();
    popup.hidePopover();
    const closing=popup.getAnimations();
    hold(closing,0);const closeStart=sample();
    hold(closing,120);const closeMidpoint=sample();
    return {start,openMidpoint,layoutStart,layoutMidpoint,paneStart,paneMidpoint,closeStart,closeMidpoint,layout:layout.length};
   },{id,payload:localUsagePayload(range)});
   assert.ok(frames.start.y>frames.openMidpoint.y && frames.start.x===0);
   assert.ok(frames.closeMidpoint.y>frames.closeStart.y && frames.closeMidpoint.x===0);
   assert.equal(frames.layout,1);
   for(const [before,after] of [[frames.openMidpoint,frames.layoutStart],[frames.layoutMidpoint,frames.paneStart],[frames.paneMidpoint,frames.closeStart]]){
    for(const edge of ['top','bottom','left','right'])assert.ok(Math.abs(before[edge]-after[edge])<1,JSON.stringify({zoom,edge,before,after}));
   }
   for(const box of [frames.start,frames.openMidpoint,frames.layoutStart,frames.layoutMidpoint,frames.paneStart,frames.paneMidpoint,frames.closeStart,frames.closeMidpoint]){
    assert.ok(box.left>=11&&box.right<=width-11&&box.top>=11&&box.bottom<=box.ringTop-1,JSON.stringify({zoom,box}));
    assert.ok(Math.abs(box.width-Math.min(252*zoom,width-24))<1,JSON.stringify({zoom,box}));
   }
   await finishAnimations(page);await assertMotionClean(page);
   if(height<400){
    await open(page);await finishAnimations(page);
    await page.locator('[data-period=custom]').click();
    await page.locator('[data-date-field=intervalEnd]').click();
    await finishAnimations(page);
    assert.ok(await page.locator('.cq-local-body').evaluate(node=>node.scrollHeight>node.clientHeight));
    await page.locator('.cq-local-calendar [data-close]').click();
    await page.locator('.cq-interval-actions [type=submit]').click();
   }
  } finally {await close(page);}
 }
});

test('footer update and low-quota badges fit the pill and alert tooltip stays above at 150% zoom',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'zh-CN',viewport:{width:410,height:260}});
 const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
 try {
  await page.route('https://quota.test/**',route=>route.fulfill({contentType:'text/html; charset=utf-8',body:unifiedSidebarShell({dark:true})}));
  await page.goto('https://quota.test/');
  await page.evaluate(()=>{
   Object.assign(document.body.style,{zoom:'1.5',width:(innerWidth/1.5)+'px',height:(innerHeight/1.5)+'px'});
  });
  await setup(page,null);
  await showLocalUsage(page);
  let request=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(request.range),request.id);
  await page.locator('.cq-settings-button').click();
  await page.locator('[data-settings=alerts]').click();
  await page.locator('label').filter({has:page.locator('input[name=alerts]')}).click();
  await page.locator('#cq-settings header button').click();await collapse(page);
  const releaseId=await releaseProbe(page);await replyRelease(page,releasePayload(),releaseId);
  await showLocalUsage(page);
  request=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(request.range),request.id);
  await collapse(page);
  const trigger=page.locator('#codex-quota-trigger'),badge=trigger.locator('.cq-trigger-update');
  const pill=await trigger.boundingBox(),mark=await badge.boundingBox();
  assert.ok(mark);
  assert.ok(Math.hypot(mark.x+mark.width/2-pill.x-pill.width/2,mark.y+mark.height/2-pill.y-pill.height/2)+mark.width/2+2.25<=pill.width/2);
  const payload=officialPayload();payload.windows.find(item=>item.label==='Weekly').usedPercent=94;
  await update(page,payload);await page.locator('#codex-quota-trigger[data-cq-alert-visible]').waitFor();
  assert.equal(await badge.isVisible(),false);
  assert.equal(await trigger.locator('.cq-spark-bar').count(),5);
  assert.equal(await trigger.locator('.cq-spark-bar').last().evaluate(node=>getComputedStyle(node).fill),
    await trigger.evaluate(node=>getComputedStyle(node).color));
  assert.deepEqual(await trigger.evaluate(node=>{
   const s=getComputedStyle(node,'::after');return [s.content,s.top,s.right];
  }),['"!"','5px','5px']);
  await trigger.hover();
  const hint=page.locator('#cq-refresh-message[role=tooltip]');
  assert.match(await hint.innerText(),/本周剩余 6%/);
  assert.equal(await hint.getAttribute('data-cq-summary'),null);
  const tooltip=await hint.boundingBox();
  const ring=await page.locator('#official-ring').boundingBox();
  assert.ok(tooltip.x>=7&&tooltip.x+tooltip.width<=403&&tooltip.y>=7&&tooltip.y+tooltip.height<=ring.y-11,JSON.stringify({tooltip,ring}));
  await page.mouse.move(406,150);
  assert.equal(await hint.count(),0);
  await page.keyboard.press('Tab');await trigger.focus();
  assert.match(await hint.innerText(),/本周剩余 6%/);
  await trigger.press('Escape');assert.equal(await hint.count(),0);
 } finally {await close(page);}
});

test('switching between cycle and today preserves rigid-body anchor physics without row teleporting',async()=>{
 const page=await fixture.browser.newPage({reducedMotion:'no-preference',locale:'zh-CN',viewport:{width:900,height:760}});
 const errors=[];page.on('pageerror',e=>errors.push(e.message));page.errors=errors;
 try {
  await page.setContent(unifiedSidebarShell());
  await setup(page);
  await showLocalUsage(page);
  let req=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(req.range),req.id);
  await finishAnimations(page);
  await page.locator('[data-period=week]').click();
  req=await localUsageRequest(page);
  await updateLocalUsage(page,localUsagePayload(req.range),req.id);
  await finishAnimations(page);
  assert.equal(await page.locator('.cq-local-daily').count(),1);

  await page.locator('[data-period=today]').click();
  const todayReq=await localUsageRequest(page);
  await finishAnimations(page);
  const frames=await page.evaluate(({payload,id})=>{
   const popup=document.getElementById('codex-quota-popover');
   const snap=()=>({
    recentTop:popup.querySelector('.cq-local-recent').getBoundingClientRect().top,
    recentOpacity:Number(getComputedStyle(popup.querySelector('.cq-local-recent')).opacity),
    rowsTop:popup.querySelector('.rows').getBoundingClientRect().top,
    footerTop:popup.querySelector('.cq-local-footer').getBoundingClientRect().top,
    ghostCount:popup.querySelectorAll('.cq-local-daily[aria-hidden="true"]').length,
   });
   const before=snap();
   __codexQuotaUpdateLocalUsage(payload,id);
   const hold=time=>{for(const a of popup.getAnimations({subtree:true})){a.pause();a.currentTime=time;}};
   hold(0);const at0=snap();
   hold(100);const atMid=snap();
   return {before,at0,atMid};
  },{payload:localUsagePayload(todayReq.range),id:todayReq.id});

  assert.ok(Math.abs(frames.at0.rowsTop-frames.before.rowsTop)<1.5,JSON.stringify(frames));
  assert.ok(Math.abs(frames.atMid.rowsTop-frames.before.rowsTop)<1.5,JSON.stringify(frames));
  assert.ok(Math.abs(frames.at0.footerTop-frames.before.footerTop)<1.5,JSON.stringify(frames));
  assert.ok(Math.abs(frames.at0.recentTop-frames.before.recentTop)<1.5,JSON.stringify(frames));
  assert.equal(frames.at0.recentOpacity,1,'summary block transitions continuously without opacity blink');
  assert.equal(frames.at0.ghostCount,1,'outgoing daily chart dissolves cleanly instead of popping out');
  assert.ok(frames.atMid.recentTop>frames.at0.recentTop,'top summary glides downward as chart collapses');
  await finishAnimations(page);
  await assertMotionClean(page);
 } finally {await close(page);}
});
