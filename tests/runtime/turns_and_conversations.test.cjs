const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const fixture = createRuntimeFixture();
const {
  shell, officialPayload, close, pageFor, showLocalUsage, setup, settle, unifiedSidebarShell, fullyVisible,
} = fixture;

test('conversation title stays live with reply badges off and container scrolling is safe',async()=>{
 const page=await pageFor();
 try{
  await showLocalUsage(page);
  await page.locator('.cq-settings-button').click();
  await page.locator('[name=turnBadges]').uncheck();
  await page.locator('#cq-settings header button').click();
  await page.evaluate(()=>{
   const info=console.info;
   globalThis.reads=[];
   console.info=(...args)=>{
    if(args[0]==='__codexQuotaTurnUsageRequest__') reads.push({id:args[1],query:structuredClone(__codexQuotaTurnUsageQuery)});
    info.apply(console,args);
   };
   document.querySelector('#chat').innerHTML='<div data-app-shell-header-toolbar="true"><button class="text-conversation-title">第一条</button></div>'+
     '<div data-thread-find-target><div data-content-search-turn-key="turn-a"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div></div>';
  });
  const trigger=page.locator('#cq-conversation-trigger');
  await trigger.waitFor({state:'visible',timeout:3000});
  await page.evaluate(()=>document.querySelector('#chat').dispatchEvent(new Event('scroll')));
  await trigger.click();
  await page.waitForFunction(()=>reads.length>0,null,{timeout:3000});
  assert.deepEqual(await page.evaluate(()=>reads.map(r=>r.query.conversationTurnIds)),[['turn-a']]);
  await page.evaluate(()=>document.querySelector('.text-conversation-title').firstChild.data='第二条');
  await page.waitForFunction(()=>!document.querySelector('#cq-conversation-total').matches(':popover-open'),null,{timeout:2000});
  assert.equal(await trigger.innerText(),'累计用量');
  assert.equal(await page.evaluate(()=>reads.length),1);
 } finally { await close(page); }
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
   document.querySelector('#chat').innerHTML=`<div data-app-shell-header-toolbar="true" class="flex items-center">
    <button type="button" class="text-conversation-title" style="min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">当前对话</button>
   </div><div data-content-search-turn-key="other-panel"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>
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
  assert.deepEqual(await output.locator('dt').allTextContents(),['部分周额度等值','Token','部分 API 等值']);
  assert.match(await output.locator('.cq-conversation-estimate').getAttribute('title'),/含 Credits 和待确认用量/);
  assert.deepEqual(await output.locator('dd').allTextContents(),['≈ 1.5%','≥ 110万','≈ $3.00']);
  assert.equal(await output.locator('dl').evaluate(el=>getComputedStyle(el).borderRadius),'10px');
  assert.equal(await output.locator('p').textContent(),'统计不完整');
  const details=await output.locator('dl > div:not(.cq-conversation-estimate) dd').evaluateAll(nodes=>nodes.map(node=>node.getBoundingClientRect().right));
  assert.ok(Math.abs(details[0]-details[1])<1,'detail values share a right edge');
  assert.equal(await trigger.innerText(),'≥ 110万 token');
  const anchor=await trigger.boundingBox(), popup=await output.boundingBox();
  assert.ok(Math.abs(popup.x-anchor.x)<1 && popup.y>=anchor.y+anchor.height);
  await page.setViewportSize({width:390,height:600});
  const narrow=await output.boundingBox();
  assert.ok(narrow.x>=11 && narrow.x+narrow.width<=379 && narrow.y+narrow.height<=600);
  assert.equal(await page.evaluate(()=>officialRequests),0);
  await page.keyboard.press('Escape');
  assert.equal(await output.isVisible(),false);
  assert.equal(await trigger.innerText(),'≥ 110万 token');
  assert.match(await trigger.getAttribute('aria-label'),/≥ 110万 token$/);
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
  assert.match(await trigger.innerText(),/周等值 ≈ 7\.5%/);
  assert.equal(await output.locator('p').count(),0,'the anchors identify the conversation; the helper supplies its total');
 }finally{await close(page);}
});

for(const [locale,fallback] of [['zh-CN',false],['en-US',true]]) {
 test('conversation totals fit zoomed viewports and keep long readings legible with '+(fallback?'fallback':'CSS')+' positioning',async()=>{
  const page=await fixture.browser.newPage({locale,reducedMotion:'reduce',viewport:{width:600,height:420}});
  page.errors=[];page.on('pageerror',e=>page.errors.push(e.message));
  try {
   await page.setContent(unifiedSidebarShell());
   await page.evaluate(fallback=>{
    document.querySelector('[data-app-shell-frame]').dataset.appShellSidebarOpen='false';
    if(fallback){
     const supports=CSS.supports.bind(CSS);
     CSS.supports=(...args)=>!args.join(' ').includes('anchor(')&&supports(...args);
     Object.defineProperty(HTMLElement.prototype,'currentCSSZoom',{value:undefined});
    }
    const info=console.info;
    globalThis.reads=[];
    console.info=(...args)=>{
     if(args[0]==='__codexQuotaTurnUsageRequest__'&&__codexQuotaTurnUsageQuery.conversationTurnIds)reads.push(args[1]);
     info(...args);
    };
    document.querySelector('#chat').innerHTML='<div data-app-shell-header-toolbar="true" style="padding:8px;display:flex;align-items:center;justify-content:space-between">'+
     '<button class="text-conversation-title" style="height:28px;min-width:0;overflow:hidden;white-space:nowrap">Current conversation</button><div>Tools</div></div>'+
     '<div data-thread-find-target><div data-content-search-turn-key="t1">History</div></div>';
   },fallback);
   await setup(page);
   const trigger=page.locator('#cq-conversation-trigger'), popup=page.locator('#cq-conversation-total');
   if(fallback)await popup.evaluate(node=>node.style.positionAnchor='--not-supported');
   for(const k of [13,503]){
    await trigger.press('Enter');
    await page.waitForFunction(n=>reads.length===n,k===13?1:2);
    await page.evaluate(k=>{
     const model={model:'gpt-6.3-astra',inputTokens:3e6*k,cachedInputTokens:1e6*k,cacheWriteInputTokens:1e6*k,cacheWriteKnown:true,outputTokens:1e6*k,totalTokens:4e6*k};
     const reference={planName:'plus',selectedPlan:'plus',status:'ok',models:{'gpt-6-astra':1e7,'gpt-6.1-sol':2e7},apiModels:{'gpt-6-astra':1000,'gpt-6.1-sol':200}};
     __codexQuotaUpdateTurnUsage({reference,conversation:{eventCount:k+3,partial:true,models:[model],issues:[]}},reads.at(-1));
    },k);
    assert.match(await popup.innerText(),/统计不完整|Incomplete usage data/);
    const readings=await popup.locator('dd').allTextContents();
    assert.equal(readings.length,3);
    assert.match(readings[0],/≈ .*–.*%$/);
    for(const [width,height,zoom] of [[600,420,1],[600,420,1.5],[410,260,1.5],[410,210,1.5],[252,310,1.25],[252,420,1]]){
     await page.setViewportSize({width,height});
     await page.evaluate(z=>Object.assign(document.body.style,{zoom:String(z),width:(innerWidth/z)+'px',height:(innerHeight/z)+'px'}),zoom);
     await settle(page);
     const b=await popup.boundingBox();
     assert.ok(b.x>=11&&b.y>=11&&b.x+b.width<=width-11&&b.y+b.height<=height-11,JSON.stringify({width,height,zoom,b}));
     assert.ok(await popup.evaluate(el=>[el,...el.querySelectorAll('dl,dt,dd')].every(n=>n.scrollWidth<=n.clientWidth+1)),'numbers and labels fit horizontally');
     assert.ok(await popup.locator('dt').evaluateAll(labels=>labels.every(n=>n.offsetHeight<=parseFloat(getComputedStyle(n).lineHeight)*2+1)),'labels do not collapse into vertical strips');
     assert.deepEqual(await popup.locator('dd').allTextContents(),readings);
     if(width===410&&height===260&&k===13&&locale==='zh-CN'){
      assert.ok(await popup.locator('p').last().evaluate(fullyVisible),'ordinary Chinese readings should fit the short window');
     }
     if(height===210){
      await page.keyboard.press('Tab');
      assert.ok(await popup.evaluate(node=>node===document.activeElement),'the scrolling region is reachable from the trigger');
      await page.keyboard.press('End');
      await page.waitForFunction(fullyVisible,await popup.locator('p').last().elementHandle(),{timeout:2000});
      await trigger.focus();
     }
    }
    await page.locator('[data-app-shell-header-toolbar]').evaluate(el=>{
     Object.assign(el.style,{position:'fixed',bottom:'0',left:'0',right:'0'});
     window.dispatchEvent(new Event('resize'));
    });
    await settle(page);
    const b=await popup.boundingBox(),t=await trigger.boundingBox();
    assert.ok(b.y>=11&&b.y+b.height<=t.y,'the popup opens above an anchor near the bottom');
    await page.keyboard.press('Escape');
    assert.ok(await trigger.evaluate(el=>el===document.activeElement));
    assert.equal(await popup.isVisible(),false);
    await page.locator('[data-app-shell-header-toolbar]').evaluate(el=>el.style.removeProperty('position'));
   }
   assert.equal(await page.evaluate(()=>reads.length),2,'resizing must not issue additional usage requests');
  } finally { await close(page); }
 });
}

test('conversation totals stay inline beside a block-wrapped title inside a horizontal toolbar row',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{
   const info=console.info;globalThis.conversationRequests=[];
   console.info=(...args)=>{
    if(args[0]==='__codexQuotaTurnUsageRequest__')conversationRequests.push({id:args[1],query:structuredClone(__codexQuotaTurnUsageQuery)});
    info.apply(console,args);
   };
   document.querySelector('#chat').innerHTML=`<div data-app-shell-header-toolbar="true" style="display:flex;width:640px;align-items:center;justify-content:space-between;pointer-events:none">
    <div style="min-width:0;flex:1">
     <div id="title-row" style="display:flex;width:fit-content;max-width:100%;min-width:0;align-items:center">
      <div id="title-wrapper" style="display:block;min-width:0;pointer-events:auto">
       <button type="button" class="text-conversation-title" style="display:flex;align-items:center;height:28px;white-space:nowrap">根据照片创建寝室3D模型</button>
      </div>
     </div>
    </div>
    <div style="display:flex;align-items:center;flex-shrink:0">右侧工具</div>
   </div><div data-thread-find-target><div data-content-search-turn-key="turn-inline">轮次</div></div>`;
  });
  await page.waitForSelector('#title-row > #cq-conversation-trigger');
  const geom=await page.evaluate(()=>{
   const title=document.querySelector('.text-conversation-title').getBoundingClientRect();
   const trigger=document.getElementById('cq-conversation-trigger').getBoundingClientRect();
   const row=document.getElementById('title-row').getBoundingClientRect();
   return {title,trigger,row,pe:getComputedStyle(document.getElementById('cq-conversation-trigger')).pointerEvents};
  });
  assert.equal(geom.pe,'auto');
  assert.ok(geom.trigger.left>=geom.title.right-1,`trigger should sit right of title: ${JSON.stringify(geom)}`);
  assert.ok(Math.abs((geom.trigger.top+geom.trigger.height/2)-(geom.title.top+geom.title.height/2))<=2,`trigger should stay on same horizontal row: ${JSON.stringify(geom)}`);
  assert.ok(geom.row.height<=34,`toolbar row must not wrap to a second line: ${geom.row.height}`);
  await page.locator('#cq-conversation-trigger').click();
  await page.waitForFunction(()=>conversationRequests.some(x=>x.query.conversationTurnIds));
 }finally{await close(page);}
});

test('previous-message summaries use the same single-turn quota lookup',async()=>{
 const page=await pageFor();try{
  await page.evaluate(()=>{
   const info=console.info;globalThis.turnRequests=[];
   console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')turnRequests.push({id:args[1],query:structuredClone(__codexQuotaTurnUsageQuery)});info.apply(console,args)};
   document.querySelector('#chat').innerHTML=`<div data-content-search-turn-key="turn-zh"><div class="text-size-chat text-secondary"><span><button data-turn-disclosure-button>上 1,089 条消息</button></span></div></div><div data-content-search-turn-key="turn-en"><div class="text-size-chat text-secondary"><button>1 previous message</button></div></div><div data-content-search-turn-key="turn-en-many"><div class="text-size-chat text-secondary"><button>23 previous messages</button></div></div><div data-content-search-turn-key="turn-worked"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div><div data-content-search-turn-key="unrelated"><div class="text-size-chat text-secondary"><button>上 89 条消息记录</button></div></div>`;
  });
  await page.waitForFunction(()=>turnRequests.length===1);const req=await page.evaluate(()=>turnRequests[0]);
  assert.deepEqual(req.query.turnIds,['turn-zh','turn-en','turn-en-many','turn-worked']);
  const reference={status:'ok',planName:'plus',selectedPlan:'plus',models:{'gpt-6-astra':10000000},apiModels:{'gpt-6-astra':100}};
  const row=id=>({turnId:id,models:[{model:'gpt-6-astra',inputTokens:100000,cachedInputTokens:50000,outputTokens:10000,totalTokens:110000}],eventCount:1,partial:false,issues:[],status:'complete'});
  await page.evaluate(({req,reference,rows})=>__codexQuotaUpdateTurnUsage({reference,turns:rows},req.id),{req,reference,rows:[row('turn-zh'),{...row('turn-en'),models:[],eventCount:0,status:'unavailable'},row('turn-en-many'),row('turn-worked')]});
  assert.match(await page.locator('[data-content-search-turn-key="turn-zh"] .cq-turn-usage').innerText(),/周等值.*%/);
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
   const turns=ids.map((turnId,i)=>({turnId,models:[],eventCount:statuses[i]==='complete'?1:0,partial:false,issues:[],status:statuses[i]}));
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
  await page.clock.runFor(31000);
  assert.equal(await page.evaluate(()=>observedTurns.length),5);
 }finally{await close(page);}
});

test('completed turns recover from a cold calibration and stop retrying a missing reference',async()=>{
 const page=await pageFor();try{
  await page.clock.install();
  await page.evaluate(()=>{
   const info=console.info;
   globalThis.coldRequests=[];
   console.info=(...args)=>{
    if(args[0]==='__codexQuotaTurnUsageRequest__')coldRequests.push({id:args[1],ids:JSON.parse(args[2]).turnIds});
    info(...args);
   };
   for(const id of ['cold','offline'])document.querySelector('#chat').insertAdjacentHTML('beforeend',
    `<div data-content-search-turn-key="${id}"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>`);
  });
  const reply=index=>page.evaluate(index=>{
   const {id,ids}=coldRequests[index];
   const turns=ids.map(turnId=>({turnId,status:'complete',eventCount:1,partial:false,issues:[],
    models:[{model:'gpt-6-astra',inputTokens:100000,cachedInputTokens:50000,outputTokens:10000,totalTokens:110000}],
    reference:turnId==='offline'?{status:'unavailable'}:{status:'ok',planName:'plus',selectedPlan:'plus',
     basis:index?'cycle':'unverified',models:{'gpt-6-astra':10000000},apiModels:{'gpt-6-astra':100}}}));
   __codexQuotaUpdateTurnUsage({turns},id);
   return ids;
  },index);
  await page.clock.runFor(300);
  assert.deepEqual(await reply(0),['cold','offline']);
  await page.clock.runFor(31000);
  assert.deepEqual(await reply(1),['cold','offline']);
  assert.match(await page.locator('[data-content-search-turn-key="cold"] .cq-turn-usage').innerText(),/%/);
  await page.clock.fastForward(301000);await page.clock.runFor(300);
  assert.deepEqual(await reply(2),['offline']);
  await page.clock.fastForward(600000);await page.clock.runFor(300);
  assert.equal(await page.evaluate(()=>coldRequests.length),3);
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
  await page.evaluate(({req,reference,row1,row2})=>__codexQuotaUpdateTurnUsage({reference,turns:[row1,row2]},req.id),{req,reference:{...reference,status:'unavailable'},row1:row('turn-1',{reference}),row2:row('turn-2',{partial:true,reference})});
  const badge=page.locator('[data-content-search-turn-key="turn-1"] .cq-turn-usage');
  assert.match(await badge.innerText(),/全量周等值/);
  assert.match(await badge.getAttribute('title'),/含 Credits 和待确认用量/);
  assert.match(await badge.getAttribute('title'),/11万 token · 缓存命中 50% · API 等值 ≈ \$/);
  await page.waitForTimeout(300);
  assert.match(await page.locator('[data-content-search-turn-key="turn-1"] .cq-turn-usage').innerText(),/周等值.*%/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-2"] .cq-turn-usage').innerText(),/部分周等值/);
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
  assert.match(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').innerText(),/间接周等值.*0\.1%/);
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').innerText(),/不完整/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').getAttribute('title'),/官方额度比例与 API 等值间接换算/);
  assert.match(await page.locator('[data-content-search-turn-key="turn-4"] .cq-turn-usage').getAttribute('title'),/审核不占周额度/);
  await page.evaluate(()=>{document.querySelector('[data-content-search-turn-key="turn-4"]').dataset.contentSearchTurnKey='turn-5'});
  await page.waitForFunction(()=>turnRequests.length===4);const exempt=await page.evaluate(()=>turnRequests[3]);
  await page.evaluate(({exempt,reference,row5})=>__codexQuotaUpdateTurnUsage({reference,turns:[row5]},exempt.id),{exempt,reference:proxyReference,row5:row('turn-5',{models:[{...sol,model:'codex-auto-review'}]})});
  assert.match(await page.locator('[data-content-search-turn-key="turn-5"] .cq-turn-usage').innerText(),/周等值.*0%/);
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-5"] .cq-turn-usage').innerText(),/不完整/);
  await page.evaluate(()=>{__codexQuotaSessionScope='another-account';__codexQuotaResetSession();});
  await page.waitForFunction(()=>turnRequests.length===5);const third=await page.evaluate(()=>turnRequests[4]);
  await page.evaluate(({next,reference,row2})=>__codexQuotaUpdateTurnUsage({reference,turns:[row2]},next.id),{next,reference,row2:row('turn-2')});
  assert.doesNotMatch(await page.locator('[data-content-search-turn-key="turn-2"] .cq-turn-usage').innerText(),/%/);
  await page.evaluate(id=>__codexQuotaUpdateTurnUsage({errorCode:'LOCAL_USAGE_UNAVAILABLE'},id),third.id);
  assert.match(await page.locator('[data-content-search-turn-key="turn-2"] .cq-turn-usage').innerText(),/暂不可用/);
 }finally{await close(page);}
});
