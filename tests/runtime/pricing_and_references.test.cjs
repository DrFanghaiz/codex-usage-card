const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const {
  source, shell, officialPayload, settle, open, close, geometry, finishAnimations,
  assertMotionClean, localUsagePayload, localUsageRequest, showLocalUsage, updateLocalUsage,
  openReferences, sparkbarModel, pageFor, applyCustom, update,
} = createRuntimeFixture();

test('weekly estimates honor the account cycle, quarantine suspect models and preserve token totals without per-device charges', async()=>{
 for (const locale of ['zh-CN','en-US']) {
  const page=await pageFor(officialPayload(),{width:252,height:850},{locale});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page), zh=locale==='zh-CN';
    const model='gpt-6.3-astra', included=sparkbarModel(1e6,model);
    const data=localUsagePayload(range,{models:[sparkbarModel(2e6,model)]});
    const split={included:[included],credits:[included],unknown:[]};
    data.interval.billing=split;
    const member={nickname:'Peer',memberId:'peer',eventCount:2,models:data.models,billing:split};
    data.interval.group={enabled:true,members:[member],combined:{models:data.models}};
    const reference=data.reference={planName:'plus',selectedPlan:'plus',basis:'cycle',status:'ok',
      models:{[model]:5e6},apiModels:{[model]:800,'gpt-6.2-astra':50}};
    const local=page.locator('.cq-local-billing'), peer=page.locator('.cq-member-billing'), note=page.locator('.cq-weekly-basis');
    const render=()=>updateLocalUsage(page,data,id);
    await render();
    await page.locator('.cq-group-usage > summary').click();
    const checkSplit = async (plan, memberValue) => {
      assert.ok((await local.locator('.cq-billing-plan').innerText()).endsWith(plan));
      assert.equal(await peer.locator('.cq-billing-plan').innerText(),memberValue);
      assert.equal(await page.locator('.cq-billing-paid').count(),0);
    };
    await checkSplit('≈ 1%', '1%');
    assert.match(await note.innerText(),zh ? /初始参考/ : /Initial reference/);
    reference.estimateMode='modeldial';
    await render();
    await checkSplit('≈ 1%', '1%');
    assert.equal(await note.innerText(),'ModelDial');
    reference.suspect=[model];
    reference.trialApiModels={[model]:1600};
    await render();
    await checkSplit('1M tokens', '1M tokens');
    const trial=page.locator('.cq-billing-trial');
    assert.equal(await trial.isHidden(),true);
    assert.match(await trial.textContent(),/≈ 0.5%/);
    reference.trialApiModels={'gpt-6.2-astra':1600};
    await render();
    assert.equal(await trial.count(),0);
    reference.trialApiModels={[model]:1600};
    assert.match(await note.innerText(), zh ? /暂停估算/ : /Estimate paused/);
    assert.equal(await page.locator('.cq-local-estimate-methods').isHidden(),true);
    const onlyPaid={included:[],credits:data.models,unknown:[]};
    data.interval.billing=member.billing=onlyPaid;
    await render();
    assert.equal(await note.count(),0);
    assert.equal(await trial.count(),0);
    data.interval.billing=member.billing=split;
    reference.basis='unverified';
    delete reference.suspect;
    await render();
    assert.doesNotMatch(await local.innerText(),/%/);
    assert.match(await note.innerText(),zh ? /缺少周期基准/ : /Cycle reference unavailable/);
    Object.assign(reference,{basis:'account',suspect:[model],calibrated:[model],evidence:{[model]:{points:18,windows:3}}});
    reference.apiModels[model]=1600;
    await render();
    await checkSplit('≈ 0.5%', '0.5%');
    assert.match(await note.innerText(),zh ? /账号校准.*偏差/ : /Account calibrated.*mismatch/);
    assert.equal(await page.locator('.cq-local-result').evaluate(el=>el.scrollWidth<=el.clientWidth),true);
    await openReferences(page);
    const row=page.locator('.cq-local-baselines dt').filter({hasText:'6.3'});
    assert.match(await row.getAttribute('title'),/3.*18/);
    assert.match(await row.innerText(),zh ? /校准/ : /Account/);
    assert.doesNotMatch(await page.locator('.cq-local-baselines').innerText(),/5M/);
  } finally { await close(page); }
 }
});

test('self-check explains the selected interval without copying its usage or retaining a resolved warning',async()=>{
  const page=await pageFor(officialPayload(),{width:320,height:720},{offline:true});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page), models=[sparkbarModel(997000)];
    const ref={planName:'plus',selectedPlan:'plus',status:'ok',basis:'cycle',apiModels:{'gpt-6.2-sol':52.80}};
    const data=localUsagePayload(range,{models,reference:{...ref,basis:'unverified'}});
    const billing=data.interval.billing={included:models,credits:[],unknown:[],planSlices:[],estimateReason:'cycle_pending'};
    await updateLocalUsage(page,data,id);
    await openReferences(page);
    await page.evaluate(()=>{
      const debug=console.debug;
      console.debug=(event,key,...rest)=>{if(event==='__codexQuotaDoctorRequest__')globalThis.diag=key;debug(event,key,...rest);};
    });
    const diagnose=async()=>{
      await page.locator('.cq-doctor').click();
      await page.evaluate(()=>__codexQuotaUpdateDiagnosis({CardVisible:true},globalThis.diag));
      return page.locator('#cq-diagnosis').textContent();
    };
    const warning=await diagnose();
    assert.match(warning,/周期待确认/);
    assert.doesNotMatch(warning,/997000|997K/);
    billing.planSlices=[{models,reference:ref}];
    await updateLocalUsage(page,data,id);
    assert.doesNotMatch(await diagnose(),/周期待确认/);
  } finally {await close(page);}
});

test('standalone Plus keeps its high-cache estimate separate from account movement',async()=>{
  const page=await pageFor({...officialPayload(),planName:'plus'},{width:252,height:800},{offline:true});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const model='gpt-6.2-sol';
    const models=[{model,inputTokens:26100000,cachedInputTokens:25500000,outputTokens:124000,totalTokens:26224000}];
    const reference={planName:'plus',selectedPlan:'plus',status:'ok',basis:'cycle',estimateMode:'modeldial',
      standalone:true,referenceSnapshotAt:'2026-12-28',apiModels:{[model]:52.8}};
    const data=localUsagePayload(range,{models,reference,eventCount:120});
    data.interval.billing={included:models,credits:[],unknown:[],planSlices:[{models,reference}]};
    data.interval.account={status:'partial',sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd,usedPercent:22};
    await updateLocalUsage(page,data,id);
    assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 9.45%');
    assert.equal(await page.locator('.cq-weekly-basis').innerText(),'ModelDial');
    const account=page.locator('.cq-local-recent-account');
    assert.match(await account.innerText(),/\+22 pp/);
    assert.match(await account.getAttribute('title'),/账号.*其他客户端/);
    assert.match(await page.locator('.cq-local-weekly-reference dt span').getAttribute('title'),/2026-12-28/);
  } finally {await close(page);}
});

test('Plus distinguishes unavailable windows from unsupported and paused models without losing recorded tokens',async()=>{
 for (const locale of ['zh-CN','en-US']) {
  const page=await pageFor(officialPayload(),{width:252,height:850},{locale,offline:true});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page), zh=locale==='zh-CN';
    const model='gpt-6.3-astra', models=[sparkbarModel(1e6,model)];
    const quote={planName:'plus',selectedPlan:'plus',status:'ok',basis:'cycle',apiModels:{[model]:800}};
    const data=localUsagePayload(range,{models,reference:{...quote,basis:'unverified'}});
    const billing=data.interval.billing={included:models,credits:[],unknown:[],planSlices:[],unpricedTokens:1e6};
    const primary=page.locator('.cq-local-primary-estimate'), basis=page.locator('.cq-weekly-basis');
    const status=page.locator('.cq-local-reference-status'), detail=page.locator('.cq-billing-split-plan');
    const render=()=>updateLocalUsage(page,data,id);
    for (const [estimateReason,reason] of [
      ['cycle_pending', zh ? /周期待确认/ : /Cycle pending/],
      ['history_unavailable', zh ? /官方历史不可用/ : /Official history unavailable/],
      ['quote_missing', zh ? /缺少适用报价/ : /No applicable quote/],
      ['boundary', zh ? /跨界用量待确认/ : /Unconfirmed boundary/],
    ]) {
      Object.assign(billing,{estimateReason,boundaryTokens:estimateReason==='boundary'?1e6:0});
      await render();
      assert.match(await primary.textContent(),/^1M\s*tokens/);
      assert.match(await primary.getAttribute('title'),reason);
      assert.match(await primary.locator('.cq-reading-amount').getAttribute('title'),reason);
      assert.match(await detail.getAttribute('aria-description'),reason);
      assert.match(await basis.innerText(),reason);
      assert.match(await status.textContent(),reason);
    }
    const slice={models,reference:{...quote,apiModels:{'gpt-6.2-sol':200}}};
    Object.assign(billing,{planSlices:[slice],unpricedTokens:0,boundaryTokens:0});
    await render();
    assert.match(await basis.innerText(),zh ? /模型.*参考/ : /model.*reference/i);
    assert.match(await primary.getAttribute('title'),zh ? /模型.*参考/ : /model.*reference/i);
    assert.doesNotMatch(await status.textContent(),/跨界|boundary/i);
    delete billing.estimateReason;
    slice.reference={...quote,suspect:[model]};
    await render();
    assert.match(await basis.innerText(),zh ? /偏差大.*暂停估算/ : /Reference mismatch.*Estimate paused/);
    assert.match(await status.textContent(),zh ? /偏差/ : /mismatch/);
    slice.reference=quote;
    await render();
    assert.equal(await primary.textContent(),'≈ 1%');
    assert.equal(await basis.innerText(),zh ? '初始参考' : 'Initial reference');
    await openReferences(page);
    assert.doesNotMatch(await status.textContent(),/暂停|缺少|不可用|paused|unavailable/i);
    assert.equal(await page.locator('.cq-local-estimate-methods').isVisible(),true);
  } finally {await close(page);}
 }
});

test('Pro keeps usable rolling quotes and reports only each member’s own missing windows',async()=>{
 const page=await pageFor({...officialPayload(),planName:'pro'},{width:252,height:850},{offline:true});
 try {
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const model='gpt-6.3-astra', rows=n=>[sparkbarModel(n,model)];
  const quote={planName:'pro',selectedPlan:'pro200',referenceKind:'current',status:'ok',basis:'account',
    calibrated:[model],apiModels:{[model]:800},rollingEvidence:{[model]:{weekly:800,weights:{recent:1,history:0,modeldial:0}}}};
  const data=localUsagePayload(range,{models:rows(2e6),persistedReferencePlan:'pro200',reference:{...quote,basis:'unverified'}});
  const slice={window:0,plan:'pro200',models:rows(1e6),reference:quote};
  const billing=data.interval.billing={included:data.models,credits:[],unknown:[],planSlices:[slice],unpricedTokens:1e6,estimateReason:'quote_missing'};
  const primary=page.locator('.cq-local-primary-estimate'), status=page.locator('.cq-local-reference-status');
  const render=()=>updateLocalUsage(page,data,id);
  await render();
  assert.equal(await primary.textContent(),'≈ 1%部分');
  assert.equal(await page.locator('.cq-weekly-basis').innerText(),'滑动校准');
  assert.match(await primary.getAttribute('title'),/1M tokens 未计入估算.*缺少适用报价/);
  assert.match(await status.textContent(),/缺少适用报价/);
  assert.doesNotMatch(await status.textContent(),/暂停|缺少周期基准/);
  assert.equal(await page.locator('.cq-local-method-values dd').first().textContent(),'≈ 1%');
  const self={memberId:'self',nickname:'Local',isLocal:true,eventCount:2,models:data.models,billing};
  const peer={memberId:'peer',nickname:'Peer',isLocal:false,eventCount:1,models:rows(1e6),
    billing:{included:rows(1e6),credits:[],unknown:[],planSlices:[],unpricedTokens:1e6,estimateReason:'history_unavailable'}};
  data.interval.group={enabled:true,members:[self,peer],combined:{models:rows(3e6)}};
  await render();
  await page.locator('.cq-group-usage > summary').click();
  const total=page.locator('.cq-member-estimate-total'), peerValue=page.locator('.cq-group-member:not([data-self]) .cq-member-billing');
  assert.equal(await total.innerText(),'1%');
  const totalTitle=await total.getAttribute('title');
  assert.match(totalTitle,/2M tokens 未计入估算/);
  assert.match(totalTitle,/缺少适用报价/);
  assert.match(totalTitle,/官方历史不可用/);
  assert.match(await peerValue.getAttribute('title'),/1M tokens 未计入估算.*官方历史不可用/);
  assert.doesNotMatch(await peerValue.getAttribute('title'),/缺少适用报价/);
  assert.doesNotMatch(await primary.getAttribute('title'),/官方历史不可用/);
  Object.assign(peer.billing,{planSlices:[slice],unpricedTokens:0});
  await render();
  assert.equal(await total.innerText(),'2%');
  assert.doesNotMatch(await total.getAttribute('title'),/官方历史不可用/);
  delete data.interval.group;
  data.interval.billing={included:rows(1e6),credits:rows(1e6),unknown:[],planReference:quote};
  await render();
  assert.equal(await page.locator('.cq-local-billing .cq-billing-plan strong').textContent(),'≈ 1%');
  assert.equal(await page.locator('.cq-weekly-basis').innerText(),'滑动校准');
  assert.doesNotMatch(await status.textContent(),/暂停|缺少周期基准/);
  delete data.interval.billing.planReference;
  data.interval.billing.estimateReason='history_unavailable';
  await render();
  assert.equal(await page.locator('.cq-weekly-basis').innerText(),'官方历史不可用');
  delete data.interval.billing.estimateReason;
  await render();
  assert.equal(await page.locator('.cq-weekly-basis').innerText(),'缺少周期基准');
 } finally {await close(page);}
});

test('one paused model leaves the calibrated share visible for the local device and peers',async()=>{
 for(const locale of ['zh-CN','en-US']) {
  const page=await pageFor(officialPayload(),{width:252,height:850},{locale});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page), zh=locale==='zh-CN';
    const good=sparkbarModel(1e6,'gpt-6.3-astra'), paused=sparkbarModel(1);
    const reference={planName:'plus',selectedPlan:'plus',status:'ok',basis:'account',
      models:{},apiModels:{[good.model]:2000,[paused.model]:800},calibrated:[good.model],suspect:[paused.model]};
    const data=localUsagePayload(range,{models:[paused,good],reference});
    const split={included:data.models,credits:[],unknown:[]};
    const peer={nickname:'Peer',memberId:'peer',eventCount:2,models:data.models,billing:split};
    data.interval.billing=split;
    data.interval.group={enabled:true,members:[peer],combined:{models:data.models}};
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-group-usage > summary').click();
    const headline=page.locator('.cq-local-primary-estimate');
    assert.match(await headline.textContent(),/^≈ 0\.4%/);
    assert.equal(await headline.locator('.cq-mini-tag').innerText(),zh?'部分':'Partial');
    const plan=page.locator('.cq-member-billing .cq-billing-plan');
    assert.equal(await plan.innerText(),'0.4%');
    assert.equal(await page.locator('.cq-member-billing small').innerText(),zh ? '部分' : 'Partial');
    const note=page.locator('.cq-weekly-basis');
    assert.match(await note.innerText(),zh ? /账号校准.*部分模型暂停/ : /Account calibrated.*Some models paused/);
    assert.match(await page.locator('.cq-local-estimate-methods > summary').textContent(),zh ? /部分周额度/ : /Partial weekly/);
    data.reference={...reference,apiModels:{[good.model]:2000},suspect:[]};
    await updateLocalUsage(page,data,id);
    assert.match(await page.locator('.cq-local-estimate-methods > summary').textContent(),zh ? /部分周额度/ : /Partial weekly/);
    data.reference={...reference,basis:'cycle',apiModels:{},calibrated:[],suspect:[]};
    await updateLocalUsage(page,data,id);
    assert.match(await note.innerText(),zh ? /暂无可用基准/ : /Reference unavailable/);
  } finally { await close(page); }
 }
});

test('rolling calibration prices the matching model, keeps weights in settings and stays off paid-only summaries',async()=>{
 for(const locale of ['zh-CN','en-US']) {
  const page=await pageFor(officialPayload(),{width:252,height:850},{locale});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page), zh=locale==='zh-CN';
    const model='gpt-6.3-astra', row=sparkbarModel(1e6,model);
    const signal={weekly:2000,weights:{recent:.65,history:.35,modeldial:0},days:3,points:78,asOf:'2026-12-18'};
    const reference={planName:'plus',selectedPlan:'plus',status:'ok',basis:'account',
      models:{[model]:5e6},apiModels:{[model]:2000,'gpt-6.2-astra':800},
      calibrated:[model],suspect:[model],rollingEvidence:{[model]:signal}};
    const data=localUsagePayload(range,{models:[row],reference});
    const note=page.locator('.cq-weekly-basis');
    const render=()=>updateLocalUsage(page,data,id);
    data.interval.billing={included:[],credits:[row],unknown:[]};
    await render();
    assert.equal(await note.count(),0);
    assert.equal(await page.locator('.cq-billing-paid,.cq-billing-account').count(),0);
    data.interval.billing={included:[row],credits:[],unknown:[]};
    await render();
    assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/≈\s*0\.4%/);
    assert.equal(await note.innerText(),zh?'滑动校准':'Rolling calibration');
    assert.equal(await note.getAttribute('data-cq-warning'),null);
    await openReferences(page);
    const settings=page.locator('.cq-local-baselines');
    const weights=settings.locator('dt small');
    assert.equal(await settings.locator('dt').filter({hasText:'GPT-6.3-astra'}).getAttribute('title'),zh?'3 天 · 加权 78 个百分点':'3 days · 78 weighted pp');
    assert.equal(await weights.innerText(),zh?'近期 65% · 历史 35% · ModelDial 0%':'Recent 65% · History 35% · ModelDial 0%');
    assert.equal(await settings.evaluate(el=>el.scrollWidth<=el.clientWidth),true);
    signal.weights={recent:.6,history:.35,modeldial:.05};
    reference.suspect=[];
    await render();
    assert.match(await weights.innerText(),/60%.*35%.*ModelDial 5%/);
    signal.carried=true;
    await render();
    assert.equal(await note.innerText(),zh?'沿用上次校准':'Previous calibration');
    assert.equal(await settings.locator('dt span').filter({hasText:'2026-12-18'}).count(),1);
    assert.equal(await settings.evaluate(el=>el.scrollWidth<=el.clientWidth),true);
    signal.weekly=2400;
    await render();
    assert.equal(await weights.count(),0);
  } finally {await close(page);}
 }
});

test('weighted API estimates take precedence while retaining Token references, partial coverage and actual zero',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',lastSuccessAt:null,referenceSnapshotAt:'2026-10-30',models:{'gpt-6-astra':849560154},apiModels:{'gpt-6-astra':1313.419998084}};
  const astra={model:'gpt-6-astra',inputTokens:1000000,cachedInputTokens:1000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const set=async(models,ref=reference)=>updateLocalUsage(page,localUsagePayload(range,{models,eventCount:1,reference:ref}),id);
  await set([astra]);
  assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 0.08%');
  assert.deepEqual(await page.locator('.cq-local-method-values dd').allTextContents(),['≈ 0.08%','≈ 0.12%']);
  await set([{...astra,cachedInputTokens:0}]);
  assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 0.76%');
  assert.deepEqual(await page.locator('.cq-local-method-values dd').allTextContents(),['≈ 0.76%','≈ 0.12%']);
  await set([astra,{...astra,model:'unknown-model'}]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈ 0\.08%/);assert.match(await page.locator('.cq-local-primary-estimate').getAttribute('title'),/1 \/ 2 个模型可估算/);assert.equal(await page.locator('.cq-local-primary-estimate .cq-local-partial').allTextContents().then(a=>a.some(x=>x.includes('部分统计'))),false);
  await set([{...astra,inputTokens:0,cachedInputTokens:0,totalTokens:0}]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/0/);
  await set([{...astra,model:'unknown-model'}]);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);
 }finally{await close(page);}
});

test('priced models prefer calibrated siblings and only unruled models use both fallback anchors',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',models:{'gpt-6-astra':10000000,'gpt-6.1-sol':20000000},apiModels:{'gpt-6-astra':100,'gpt-6.1-sol':200}};
  const terra={model:'gpt-6.1-terra',inputTokens:1000000,cachedInputTokens:0,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const astra={...terra,model:'gpt-6-astra',cachedInputTokens:1000000};
  const set=async(models,ref=reference)=>updateLocalUsage(page,localUsagePayload(range,{models,eventCount:1,reference:ref}),id);
  await set([terra]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈ 0\.5%$/);
  assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').innerText(),/间接估算/);
  assert.match(await page.locator('.cq-local-method-note').textContent(),/官方额度比例与 API 等值间接换算/);
  await set([astra,terra]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈ 1\.5%$/);
  const hero=page.locator('.cq-local-primary-estimate');
  for(const [model,anchor,value] of [['gpt-6-luna','gpt-6-sol','0.1'],['gpt-5.6-terra','gpt-5.6-sol','2'],['gpt-5.6-luna','gpt-5.6-sol','0.2']]) {
    await set([{...terra,model}],{...reference,apiModels:{...reference.apiModels,[anchor]:100}});
    assert.equal(await hero.textContent(),'≈ '+value+'%');
  }
  await set([{...terra,model:'gpt-6-luna'}]);assert.equal(await hero.textContent(),'≈ 0.05%');
  await set([{...terra,model:'gpt-6-sol'}]);assert.equal(await hero.textContent(),'≈ 1–2%');
  await set([{...terra,model:'gpt-5.6-luna'}]);assert.equal(await hero.textContent(),'—部分');
  const review={...terra,model:'codex-auto-review'};
  await set([terra,review]);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈ 0\.5%$/);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').innerText(),/个模型可估算/);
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
  assert.match(await page.locator('.cq-local-method-note').textContent(),/官方额度比例与 API 等值间接换算/);
  await set([sol],{...reference,apiModels:{'gpt-6.1-sol':200}});
  assert.equal(await estimate.textContent(),'≈ 1%','a matching reference is enough');
  await set([astra],{...reference,apiModels:{'gpt-6.1-sol':200}});
  assert.equal(await estimate.textContent(),'—部分','the Sol reference cannot replace the Astra reference');
  await set([astra],{...reference,models:{...reference.models,[astra.model]:20000000},apiModels:{...reference.apiModels,[astra.model]:500}});
  assert.equal(await estimate.textContent(),'≈ 11.68–13.68%');
  assert.equal(await page.locator('.cq-local-method-note').count(),0);
 }finally{await close(page);}
});

test('6.3 Astra prefers direct then 3x weekly references, with an older Astra USD bracket',async()=>{
 const page=await pageFor(officialPayload(),{width:252,height:760});try{
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const astra={model:'gpt-6.3-astra',inputTokens:3000000,cachedInputTokens:1000000,cacheWriteInputTokens:1000000,cacheWriteKnown:true,outputTokens:1000000,totalTokens:4000000};
  const sol=sparkbarModel(1000000);
  const reference={planName:'plus',selectedPlan:'plus',status:'ok',
    models:{'gpt-6-astra':10000000,'gpt-6.1-sol':20000000,[sol.model]:50000000},
    apiModels:{'gpt-6-astra':1000,'gpt-6.1-sol':200,[sol.model]:100}};
  const render=async(models,ref=reference)=>{
    const data=localUsagePayload(range,{models,eventCount:models.length,reference:ref});
    data.interval.account={status:'ok',usedPercent:2.75,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
    data.interval.group={enabled:true,members:[{nickname:'Peer',memberId:'peer',models,eventCount:models.length}],combined:{models,partial:false,staleMembers:0}};
    await updateLocalUsage(page,data,id);
  };
  const hero=page.locator('.cq-local-primary-estimate'),badge=hero.locator('.cq-mini-tag');
  const group=page.locator('.cq-group-usage > summary .cq-mini-tag');
  for(const [models,expected,total,cost] of [
    [[astra],'≈ 2.03–3.2%','4,000,000','≈ $58.40 – $68.40'],
    [[astra,sol],'≈ 4.03–5.2%','5,000,000','≈ $60.40 – $70.40'],
  ]){
    await render(models);
    assert.equal(await hero.textContent(),expected);
    assert.equal(await badge.count(),0);
    assert.equal(await group.count(),0);
    assert.equal(await page.locator('.cq-local-weekly-reference .cq-local-excluded').count(),0);
    assert.equal(await page.locator('.cq-local-total strong').getAttribute('title'),total+' token');
    assert.equal(await page.locator('.cq-local-cost').textContent(),cost);
    assert.doesNotMatch(await page.locator('.cq-local-credit-row a').textContent(),/Credits/);
  }
  const calibrated={...reference,models:{...reference.models,'gpt-6.2-astra':100000000},apiModels:{...reference.apiModels,'gpt-6.2-astra':500}};
  await render([astra],calibrated);
  assert.equal(await hero.textContent(),'≈ 3.89–4.56%');
  assert.deepEqual(await page.locator('.cq-local-method-values dd').allTextContents(),['≈ 3.89–4.56%','≈ 1.33%']);
  await render([astra],{...calibrated,apiModels:reference.apiModels});
  assert.equal(await hero.textContent(),'≈ 1.33%');
  await render([astra],{...calibrated,models:{}});
  assert.equal(await hero.textContent(),'≈ 3.89–4.56%');
  await render([{...astra,cacheWriteKnown:false}],calibrated);
  assert.equal(await badge.innerText(),'部分');
  await render([astra,{...sol,model:'unknown-model'}],calibrated);
  assert.equal(await badge.getAttribute('title'),'1 / 2 个模型可估算');
  assert.equal(await group.innerText(),'部分');
  await render([astra],{...calibrated,models:{...calibrated.models,[astra.model]:400000000}});
  assert.equal(await page.locator('.cq-local-method-note').count(),0);
  assert.equal(await hero.textContent(),'≈ 1%');
  assert.equal(await badge.count(),0);
  assert.equal(await group.count(),0);
  await render([astra],null);
  assert.equal(await hero.textContent(),'—');
  assert.equal(await group.count(),0);
 }finally{await close(page);}
});

test('6.3 Astra with a chosen Pro tier never prompts again and partial conversation totals use tokens',async()=>{
 const page=await pageFor({...officialPayload(),planName:'pro'});try{
  await page.evaluate(()=>{
    __codexQuotaReferencePlan='pro100';
    const info=console.info; globalThis.requests=[];
    console.info=(...args)=>{if(args[0]==='__codexQuotaTurnUsageRequest__')requests.push(args[1]);info(...args);};
    document.querySelector('#chat').innerHTML=`<div data-app-shell-header-toolbar="true"><button class="text-conversation-title">当前对话</button></div>
      <div data-thread-find-target><div data-content-search-turn-key="astra"><div class="text-size-chat text-secondary"><button>用时 1m</button></div></div>
      <div data-content-search-turn-key="mixed"><div class="text-size-chat text-secondary"><button>用时 2m</button></div></div>
      <div data-content-search-turn-key="running"><div class="text-size-chat text-secondary"><button>用时 3m</button></div></div></div>`;
  });
  await page.evaluate(source);
  await page.waitForFunction(()=>requests.length===1);
  const reference={status:'ok',planName:'pro',selectedPlan:'pro100',models:{'gpt-6.2-sol':100000000}};
  const astra=sparkbarModel(1000000,'gpt-6.3-astra');
  const mixed={reference:{...reference,basis:'cycle',suspect:[astra.model]},
    models:[sparkbarModel(1000000),astra],eventCount:2,partial:false,issues:[]};
  assert.equal(await page.evaluate(()=>__codexQuotaTurnUsageQuery.referencePlan),'pro100');
  await page.evaluate(data=>__codexQuotaUpdateTurnUsage(data,requests[0]),
    {reference,turns:[{turnId:'astra',models:[astra],eventCount:1,partial:false,issues:[],status:'complete'},
      {...mixed,turnId:'mixed',status:'complete'},{...mixed,reference,turnId:'running',status:'running'}]});
  assert.deepEqual(await page.locator('span.cq-turn-usage').allInnerTexts(),['周等值缺少基准','部分周等值 ≈ 1%','部分周等值 ≈ 1% · 进行中']);
  const trigger=page.locator('#cq-conversation-trigger');
  await trigger.click();
  await page.waitForFunction(()=>requests.length===2);
  await page.evaluate(data=>__codexQuotaUpdateTurnUsage(data,requests[1]),
    {reference,conversation:{eventCount:2,models:[astra,sparkbarModel(1000000)],partial:false,issues:[]}});
  assert.match(await trigger.innerText(),/200万 token/);
  assert.equal(await page.locator('#cq-conversation-total .cq-conversation-estimate dt').innerText(),'部分周额度等值');
  assert.equal(await page.locator('#cq-conversation-total .cq-conversation-estimate dd').innerText(),'≈ 1%');
  assert.equal(await page.locator('#cq-conversation-total p').innerText(),'估算不完整');
  await page.keyboard.press('Escape');
  await trigger.click();
  await page.waitForFunction(()=>requests.length===3);
  await page.evaluate(data=>__codexQuotaUpdateTurnUsage(data,requests[2]),{
    reference:{...reference,models:{'gpt-6.2-astra':100000000},apiModels:{'gpt-6.2-astra':1000}},
    conversation:{eventCount:1,models:[astra],partial:false,issues:[]}
  });
  assert.match(await trigger.innerText(),/≈ 0\.27%/);
  assert.equal(await page.locator('#cq-conversation-total .cq-conversation-estimate dt').innerText(),'间接周额度等值');
  assert.equal(await page.locator('#cq-conversation-total p').count(),0);
  await page.keyboard.press('Escape');
  await trigger.click();
  await page.waitForFunction(()=>requests.length===4);
  await page.evaluate(data=>__codexQuotaUpdateTurnUsage(data,requests[3]),{reference:mixed.reference,conversation:mixed});
  assert.equal(await page.locator('#cq-conversation-total .cq-conversation-estimate dt').innerText(),'部分周额度等值');
  assert.equal(await page.locator('#cq-conversation-total .cq-conversation-estimate dd').innerText(),'≈ 1%');
  assert.match(await page.locator('#cq-conversation-total p').innerText(),/部分模型暂停/);
 }finally{await close(page);}
});

test('long estimate ranges stay aligned when the viewport narrows the popup',async()=>{
 const page=await pageFor(officialPayload(),{width:252,height:800});try{
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const model={model:'gpt-6-astra',inputTokens:1000000,cachedInputTokens:0,cacheWriteInputTokens:1000000,cacheWriteKnown:true,outputTokens:0,totalTokens:1000000};
  const data=localUsagePayload(range,{models:[model],eventCount:1,reference:{planName:'pro',selectedPlan:'pro200',referenceKind:'legacy20x',status:'snapshot',models:{'gpt-6-astra':1000000/1.0614},apiModels:{'gpt-6-astra':12.5/1.0614}}});
  await updateLocalUsage(page,data,id);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/106\.14.*212\.28/);
  assert.equal(await page.locator('.cq-local-primary-estimate').evaluate(el=>getComputedStyle(el).fontSize),'26px');
  assert.ok(Math.abs((await geometry(page)).popup.width-228)<1);

  const primary=await page.locator('.cq-local-primary-estimate, .cq-local-highlight-metrics strong').evaluateAll(nodes=>nodes.map(node=>{const r=node.getBoundingClientRect(),p=node.parentElement.getBoundingClientRect();return {text:node.textContent,width:node.clientWidth,scrollWidth:node.scrollWidth,left:r.left,right:r.right,parentLeft:p.left,parentRight:p.right}}));
  for(const metric of primary)assert.ok(metric.scrollWidth<=metric.width+1&&metric.left>=metric.parentLeft-1&&metric.right<=metric.parentRight+1,JSON.stringify(metric));
  data.reference={...data.reference,models:{'gpt-6-astra':1000000/11.844},apiModels:{'gpt-6-astra':12.5/11.844}};
  await updateLocalUsage(page,data,id);assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/1,184\.4.*2,368\.8/);
  assert.equal(await page.locator('.cq-local-primary-estimate').evaluate(node=>node.scrollWidth<=node.clientWidth+1),true,'four-digit ranges wrap at the bound without horizontal overflow');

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
  assert.deepEqual(await plan.locator('option').allTextContents(),['请选择','Pro $100','Pro $200','Pro $500']);
  assert.deepEqual(await plan.locator('option[value=""]').evaluate(el=>({disabled:el.disabled,hidden:el.hidden})),{disabled:true,hidden:true});
  assert.deepEqual(await plan.locator('option:not([hidden]):not([disabled])').allTextContents(),['Pro $100','Pro $200','Pro $500']);
  await plan.selectOption('pro200');
  const catalog=await localUsageRequest(page);
  assert.equal(catalog.range.referencePlan,'pro200');
  assert.equal(catalog.range.saveReferencePlan,true);
  const model='gpt-6.2-astra';
  const sample={model,inputTokens:1000000,cachedInputTokens:1000000,outputTokens:0,totalTokens:1000000,cacheWriteKnown:true};
  const directReference={...ref,selectedPlan:'pro200',referenceKind:'current',status:'ok',models:{[model]:100000000},apiModels:{[model]:100}};
  await updateLocalUsage(page,localUsagePayload(catalog.range,{models:[sample],eventCount:1,reference:directReference}),catalog.id);
  assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 0.4%');
  assert.equal(await page.locator('.cq-local-method-note').count(),0);
  const next=catalog;assert.equal(next.range.intervalStart,range.intervalStart);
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
  await updateLocalUsage(page,localUsagePayload(range,{models:[{...row,cacheWriteInputTokens:1500000}]}),id);assert.match(await page.locator('.cq-local-read-error').innerText(),/读取失败/);
  await updateLocalUsage(page,localUsagePayload(range,{models:[{...row,model:'unknown-model'}]}),id);assert.match(await page.locator('.cq-local-cost').innerText(),/未计价/);assert.equal(await page.locator('.cq-local-models .cq-local-excluded').count(),0);
  await openReferences(page);assert.match(await page.locator('.cq-local-weekly-reference .cq-local-excluded').textContent(),/无周参考/);assert.match(await page.locator('.cq-local-api-reference .cq-local-excluded').textContent(),/未计价/);
 }finally{await close(page);}
});

test('account usage link never estimates Credits from local requests',async()=>{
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
  for(const [models,partial] of [
    [[astra,sol,review],false], [[astra,unpriced],false],
    [[astra],true], [[review],false], [[unpriced],false],
  ]){
    await render(models,partial);
    const details=page.locator('.cq-local-highlights');
    if (!await rows.first().isVisible()) await details.click();
    assert.equal(await rows.locator('a').innerText(),'查看账号用量');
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
  for(const [referenceErrorCode, label] of [['REFERENCE_NETWORK','网络异常'],['REFERENCE_SOURCE','未找到数据源'],['REFERENCE_INVALID','校验失败']]){
    await updateLocalUsage(page,localUsagePayload(range,{reference:{...reference,referenceErrorCode}}),id);
    assert.ok((await stamp.innerText()).startsWith(label+' · 上次核对'));
  }
  assert.equal(await link.getAttribute('href'),'https://modeldial.com/subscriptions?period=week&view=insights');
  await updateLocalUsage(page,localUsagePayload(range,{reference:{...reference,status:'ok'}}),id);assert.match(await stamp.innerText(),/已核对/);
  for(const ref of [{...reference,models:{'gpt-6-astra':0}},undefined]){await updateLocalUsage(page,localUsagePayload(range,{reference:ref}),id);assert.equal(await page.locator('.cq-local-estimate-methods').evaluate(el=>el.hidden),true);assert.doesNotMatch(await page.locator('.cq-local-primary-estimate').textContent(),/0%/);}
 }finally{await close(page);}
});

test('reference retries leave local results available and timeouts release retry',async()=>{
 const page=await pageFor();try{
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro100',status:'stale',referenceErrorCode:'REFERENCE_NETWORK',models:{'gpt-6-astra':438000000}};
  await updateLocalUsage(page,localUsagePayload(range,{reference}),id);
  await openReferences(page);
  const result=page.locator('.cq-local-result'), retry=page.locator('.cq-reference-retry');
  const before=await result.textContent();
  await retry.click();
  const pending=await localUsageRequest(page);
  assert.equal(pending.range.refreshReference,true);
  assert.equal(await result.getAttribute('aria-busy'),'false');
  assert.equal(await result.textContent(),before);
  await updateLocalUsage(page,{errorCode:'TIMEOUT'},pending.id);
  assert.equal(await retry.isEnabled(),true);
  assert.equal(await page.locator('.cq-local-reference-status').textContent(),'核对超时');
  await updateLocalUsage(page,localUsagePayload(pending.range,{reference:{...reference,status:'ok',referenceErrorCode:null}}),pending.id);
  assert.equal(await result.textContent(),before);
  assert.equal(await retry.isVisible(),true);
  await retry.click();
  const older=await localUsageRequest(page);
  await page.locator('[data-settings=display]').click();
  await page.locator('.cq-local-reference-plan').selectOption('pro500');
  const current=await localUsageRequest(page);
  assert.equal(current.range.referencePlan,'pro500');
  assert.equal(current.range.refreshReference,undefined);
  await updateLocalUsage(page,localUsagePayload(current.range,{reference:{...reference,selectedPlan:'pro500',status:'ok',referenceErrorCode:null}}),current.id);
  await updateLocalUsage(page,localUsagePayload(older.range,{reference}),older.id);
  assert.equal(await page.locator('.cq-local-reference-plan').inputValue(),'pro500');
  await page.locator('[data-settings=tools]').click();
  assert.equal(await retry.isVisible(),false);
  assert.doesNotMatch(await page.locator('.cq-modeldial-status').innerText(),/网络异常/);
 }finally{await close(page);}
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
 const page=await pageFor({...officialPayload(),planName:'pro'});try{
  await page.evaluate(()=>{__codexQuotaSessionScope='account-a-first';__codexQuotaReferencePlan='pro200-current'});
  await page.evaluate(source);await settle(page);await showLocalUsage(page);
  let {range,id}=await localUsageRequest(page);assert.equal(range.referencePlan,'pro200');
  await updateLocalUsage(page,localUsagePayload(range),id);
  await page.locator('.cq-settings-button').click();
  assert.equal(await page.locator('[data-settings=display]').getAttribute('aria-pressed'),'true');
  assert.equal(await page.locator('.cq-local-reference-plan').inputValue(),'pro200');
  await page.locator('.cq-local-reference-plan').selectOption('pro100');
  ({range,id}=await localUsageRequest(page));assert.equal(range.referencePlan,'pro100');assert.equal(range.saveReferencePlan,true);
  await updateLocalUsage(page,{...localUsagePayload(range),referencePlanSaveError:true},id);
  const warning=page.locator('.cq-plan-save-status');
  assert.equal(await warning.isVisible(),true);
  assert.match(await warning.innerText(),/保存失败/);
  const select=page.locator('.cq-local-reference-plan');
  assert.equal(await select.inputValue(),'pro200');
  assert.equal(await page.evaluate(()=>__codexQuotaReferencePlan),'pro200');
  await page.locator('#cq-settings header button').click();
  await page.locator('[data-period=today]').click();
  ({range,id}=await localUsageRequest(page));
  assert.equal(range.referencePlan,'pro200');
  await updateLocalUsage(page,localUsagePayload(range),id);
  await page.locator('.cq-settings-button').click();
  await select.selectOption('pro100');
  assert.equal(await warning.isVisible(),false);
  const retry=await localUsageRequest(page);
  assert.equal(retry.range.saveReferencePlan,true);
  await select.selectOption('pro500');
  const latest=await localUsageRequest(page);
  await updateLocalUsage(page,{...localUsagePayload(retry.range),referencePlanSaveError:true,persistedReferencePlan:'pro200'},retry.id);
  assert.equal(await select.inputValue(),'pro500');
  const model='gpt-6.2-astra';
  const ref100={planName:'pro',selectedPlan:'pro100',referenceKind:'current',status:'ok',models:{[model]:50000000},apiModels:{[model]:50}};
  const sample={model,inputTokens:1000000,cachedInputTokens:1000000,outputTokens:0,totalTokens:1000000,cacheWriteKnown:true};
  await updateLocalUsage(page,localUsagePayload(latest.range,{reference:ref100,models:[sample],eventCount:1,referencePlanSaveError:true,persistedReferencePlan:'pro100'}),latest.id);
  assert.equal(await select.inputValue(),'pro100');
  assert.equal(await page.evaluate(()=>__codexQuotaReferencePlan),'pro100');
  assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 0.8%');
  await select.selectOption('pro500');
  const missed=await localUsageRequest(page);
  await updateLocalUsage(page,{errorCode:'TIMEOUT'},missed.id);
  assert.equal(await select.inputValue(),'pro100');
  assert.match(await warning.innerText(),/状态未知/);
  await select.selectOption('pro200');
  const superseded=await localUsageRequest(page);
  await page.locator('#cq-settings header button').click();
  await page.locator('[data-period=today]').click();
  const next=await localUsageRequest(page);
  assert.notEqual(next.id,superseded.id);
  assert.equal(next.range.saveReferencePlan,undefined);
  assert.equal(next.range.referencePlan,'pro100');
  await updateLocalUsage(page,localUsagePayload(next.range,{persistedReferencePlan:'pro200'}),next.id);
  await updateLocalUsage(page,{referencePlanSaveError:true,persistedReferencePlan:'pro100'},superseded.id);
  assert.equal(await page.evaluate(()=>__codexQuotaReferencePlan),'pro200');
  await page.evaluate(()=>{__codexQuotaSessionScope='account-a-restarted';__codexQuotaReferencePlan='pro100'});
  await page.evaluate(source);await settle(page);await showLocalUsage(page);
  ({range}=await localUsageRequest(page));assert.equal(range.referencePlan,'pro100');
  await page.evaluate(()=>{__codexQuotaSessionScope='account-b';__codexQuotaReferencePlan=''});
  await page.evaluate(source);await settle(page);await showLocalUsage(page);
  ({range}=await localUsageRequest(page));assert.equal(range.referencePlan,'');
 }finally{await close(page)}
});

test('Ultrafast promo metadata never creates local or peer charges',async()=>{
 const page=await pageFor(officialPayload(),{width:460,height:870},{timezoneId:'UTC'});try{
  await page.clock.install({time:new Date('2027-03-02T13:00:00Z')});
  await showLocalUsage(page);
  const {range,id}=await applyCustom(page,'2027-03-01 07:55:00','2027-03-01 08:05:00');
  const row=sparkbarModel(2000000,'gpt-6.2-astra');
  row.tiers={ultrafast:{...row}};
  const data=localUsagePayload(range,{models:[row]});
  const billing=data.interval.billing={included:[],credits:[row],unknown:[]};
  const peer={memberId:'other',nickname:'Peer',models:data.models,eventCount:2,billing};
  data.interval.group={enabled:true,members:[peer],combined:{models:data.models}};
  await updateLocalUsage(page,data,id);
  await page.locator('.cq-group-usage > summary').click();
  for(const amount of [undefined,1e6,0,3e6]){
    if(amount!==undefined) row.promoUltrafast={inputTokens:amount,cachedInputTokens:0,outputTokens:0};
    await updateLocalUsage(page,data,id);
    assert.equal(await page.locator('.cq-billing-paid,.cq-billing-account,.cq-group-columns').count(),0);
    assert.equal(await page.locator('.cq-group-member .cq-member-billing').innerText(),'Credits');
    assert.doesNotMatch(await page.locator('.cq-group-usage').innerText(),/\$|≈|−/);
  }
 }finally{await close(page);}
});

test('speed tiers apply quota and API multipliers and validate tier breakdowns strictly',async()=>{
 const page=await pageFor();try{
  await page.clock.install({time:new Date('2026-12-18T12:30:00Z')});
  await showLocalUsage(page);const {range,id}=await localUsageRequest(page);
  const reference={planName:'pro',selectedPlan:'pro200',referenceKind:'current',status:'ok',
    models:{'gpt-6.2-sol':5000000000,'gpt-6.3-astra':2500000000},
    apiModels:{'gpt-6.2-sol':1000,'gpt-6.3-astra':2000}};
  // 10M cached gpt-6.2-sol: 5M default ($0.50 -> 0.05%, 12.5 cr) + 3M fast ($0.30*2=$0.60 -> 0.06%, 15 cr) + 2M ultrafast ($0.20*6=$1.20 -> 0.12%, promo 3x=15 cr).
  // Total: quota = 0.23%, API = $2.30.
  const solMixed={
    model:'gpt-6.2-sol',inputTokens:10000000,cachedInputTokens:10000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:10000000,
    tiers:{
      default:{inputTokens:5000000,cachedInputTokens:5000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:5000000},
      fast:{inputTokens:3000000,cachedInputTokens:3000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:3000000},
      ultrafast:{inputTokens:2000000,cachedInputTokens:2000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:2000000},
    }
  };
  await updateLocalUsage(page,localUsagePayload(range,{models:[solMixed],eventCount:3,reference}),id);
  await page.clock.setSystemTime(new Date('2027-03-15T12:00:00Z'));
  await updateLocalUsage(page,localUsagePayload(range,{models:[solMixed],eventCount:3,reference}),id);
  assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 0.23%');
  assert.equal(await page.locator('.cq-local-cost > span:first-child').textContent(),'≈ $2.30');
  assert.match(await page.locator('.cq-local-method-note').textContent(),/Ultrafast 20%.*Fast 30%/);
  await page.locator('.cq-local-highlights').click();
  assert.doesNotMatch(await page.locator('.cq-local-credit-row a').innerText(),/Credits/);
  assert.match(await page.locator('.cq-local-model').getAttribute('title'),/加速档 Ultrafast 20% \/ Fast 30%/);

  // Unsupported and unknown speeds have no verified execution rate.
  const astraUltra={
    model:'gpt-6.3-astra',inputTokens:10000000,cachedInputTokens:10000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:10000000,
    tiers:{ultrafast:{inputTokens:10000000,cachedInputTokens:10000000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:10000000}}
  };
  await updateLocalUsage(page,localUsagePayload(range,{models:[astraUltra],eventCount:1,reference}),id);
  assert.equal(await page.locator('.cq-local-primary-estimate > span').count(),0);
  assert.equal(await page.locator('.cq-local-cost > span:first-child').textContent(),'未计价');
  const mixed={...solMixed,tiers:{...solMixed.tiers,unknown:solMixed.tiers.ultrafast}};
  delete mixed.tiers.ultrafast;
  await updateLocalUsage(page,localUsagePayload(range,{models:[mixed],eventCount:3,reference}),id);
  assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),'≈ 0.11%部分');
  assert.equal(await page.locator('.cq-local-cost').textContent(),'≈ $1.10（部分）');
  assert.match(await page.locator('.cq-local-model').getAttribute('title'),/API 等值 .*1.10（部分）/);
  assert.equal(await page.locator('.cq-local-method-values dd').last().textContent(),'≈ 0.22%');
  const partial=localUsagePayload(range,{models:[mixed],eventCount:3,reference});
  partial.interval.billing={included:[],credits:[mixed],unknown:[]};
  await updateLocalUsage(page,partial,id);
  assert.equal(await page.locator('.cq-billing-paid,.cq-billing-unpriced').count(),0);

  // Earlier Ultrafast tiers use 8x for the weekly allowance.
  for(const [model,weekly] of [['gpt-6-astra','≈ 8%'],['gpt-6.1-sol','≈ 0.8%']]){
    const old={...astraUltra,model};
    const plan={planName:'pro',selectedPlan:'pro500',status:'ok',apiModels:{[model]:1000}};
    await updateLocalUsage(page,localUsagePayload(range,{models:[old],eventCount:1,reference:plan}),id);
    assert.equal(await page.locator('.cq-local-primary-estimate').textContent(),weekly);
  }

  // Mismatched tier totals must be rejected by validLocalModels.
  const tampered={...solMixed,tiers:{ultrafast:{inputTokens:1000,cachedInputTokens:1000,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:0,totalTokens:1000}}};
  await updateLocalUsage(page,localUsagePayload(range,{models:[tampered],eventCount:1,reference}),id);
  assert.match(await page.locator('.cq-local-read-error').innerText(),/读取失败/);
 }finally{await close(page);}
});

test('single-KPI tokenHeadline planView spans full grid width with KPI cell markup',async()=>{
 const page=await pageFor(officialPayload(),{width:390,height:800});try{
  await showLocalUsage(page);
  const {range,id}=await localUsageRequest(page);
  const model={model:'gpt-6.2-sol',inputTokens:1000000,cachedInputTokens:0,cacheWriteInputTokens:0,cacheWriteKnown:true,outputTokens:100000,totalTokens:1100000};
  const payload=localUsagePayload(range,{models:[model],eventCount:1,reference:{planName:'plus',selectedPlan:'plus',basis:'unverified',status:'unavailable',models:null,apiModels:null}});
  payload.interval.billing={state:'included',stateAt:Math.floor(Date.parse(range.intervalEnd)/1000),included:[model],credits:[],unknown:[]};
  await updateLocalUsage(page,payload,id);
  const metrics=page.locator('.cq-local-highlight-metrics');
  assert.equal(await metrics.locator('.cq-kpi-cell').count(),1);
  assert.equal(await metrics.locator('.cq-kpi-label').textContent(),'API 等值');
  assert.match(await metrics.locator('.cq-local-cost').textContent(),/≈ \$3\.00/);
  const boxes=await metrics.evaluate(el=>{
    const cell=el.querySelector('.cq-kpi-cell');
    const style=getComputedStyle(el);
    return {
      innerWidth:el.clientWidth,
      cellWidth:cell.getBoundingClientRect().width,
      padLeft:parseFloat(getComputedStyle(cell).paddingLeft),
      gridCol:getComputedStyle(cell).gridColumnEnd,
    };
  });
  assert.ok(Math.abs(boxes.cellWidth-boxes.innerWidth)<=1,`single KPI cell spans full width (${boxes.cellWidth} vs ${boxes.innerWidth})`);
  assert.ok(boxes.padLeft>=8,'single KPI cell retains KPI padding');
 }finally{await close(page);}
});

test('late official plan arrival, plan switch with non-empty baselines, reopen and custom interval refresh via sparkbarPlanKey',async()=>{
 const page=await pageFor(null,{width:460,height:800});try{
  await page.evaluate(()=>{
    globalThis.__localUsageCount=0;
    const info=console.info;
    console.info=(...args)=>{if(args[0]==='__codexQuotaLocalUsageRequest__')globalThis.__localUsageCount++;info.apply(console,args);};
  });
  // 1. Late official plan arrives while initial local usage request is in flight: old reply triggers one automatic refresh.
  await showLocalUsage(page);
  const first=await localUsageRequest(page);
  await update(page,officialPayload());
  assert.equal(await page.evaluate(()=>globalThis.__localUsageCount),1,'does not cancel in-flight request');
  await updateLocalUsage(page,localUsagePayload(first.range,{reference:{planName:'',selectedPlan:null,status:'unavailable',models:null,apiModels:null}}),first.id);
  const second=await localUsageRequest(page);
  assert.notEqual(second.id,first.id,'stale-plan reply triggers one automatic refresh');
  const plusRef={planName:'plus',selectedPlan:'plus',basis:'cycle',status:'ok',models:{'gpt-6-astra':438000000},apiModels:{'gpt-6-astra':669}};
  await updateLocalUsage(page,localUsagePayload(second.range,{reference:plusRef}),second.id);
  assert.equal(await page.evaluate(()=>globalThis.__localUsageCount),2,'fresh reply does not loop');
  assert.equal(await page.locator('.cq-local-baselines dt').count(),1,'Plus baselines loaded and non-empty');

  // 2. Plan switch while panel is open refreshes even when baselines table is non-empty.
  await update(page,{...officialPayload(),planName:'pro'});
  const third=await localUsageRequest(page);
  assert.notEqual(third.id,second.id,'plan switch refreshes even with non-empty baselines');
  const proRef={planName:'pro',selectedPlan:'pro200',basis:'cycle',status:'ok',models:{'gpt-6-astra':876000000},apiModels:{'gpt-6-astra':1338}};
  await updateLocalUsage(page,localUsagePayload(third.range,{reference:proRef}),third.id);

  // 3. Custom interval closed when plan switches: no background request while closed, refreshes on reopen preserving custom bounds.
  const customReq=await applyCustom(page,'2026-10-30 01:00:00','2026-10-30 02:00:00');
  await updateLocalUsage(page,localUsagePayload(customReq.range,{reference:proRef}),customReq.id);
  const countBeforeClose=await page.evaluate(()=>globalThis.__localUsageCount);
  await page.evaluate(()=>document.getElementById('codex-quota-popover').hidePopover());
  await update(page,{...officialPayload(),planName:'plus'});
  assert.equal(await page.evaluate(()=>globalThis.__localUsageCount),countBeforeClose,'no hidden panel request while closed');
  await open(page);
  const reopened=await localUsageRequest(page);
  assert.notEqual(reopened.id,customReq.id,'reopening after plan switch refreshes custom interval');
  assert.equal(reopened.range.intervalStart,customReq.range.intervalStart,'custom interval start preserved');
  assert.equal(reopened.range.intervalEnd,customReq.range.intervalEnd,'custom interval end preserved');
  await updateLocalUsage(page,localUsagePayload(reopened.range,{reference:plusRef}),reopened.id);

  // 4. Background reference update notification refreshes open panel and marks closed panel dirty.
  await page.evaluate(()=>globalThis.__codexQuotaReferenceUpdated?.());
  const notified=await localUsageRequest(page);
  assert.notEqual(notified.id,reopened.id,'reference update refreshes open panel');
  await updateLocalUsage(page,localUsagePayload(notified.range,{reference:plusRef}),notified.id);
  const countBeforeClosedNotify=await page.evaluate(()=>globalThis.__localUsageCount);
  await page.evaluate(()=>{document.getElementById('codex-quota-popover').hidePopover();globalThis.__codexQuotaReferenceUpdated?.();});
  assert.equal(await page.evaluate(()=>globalThis.__localUsageCount),countBeforeClosedNotify,'closed panel defers refresh until reopen');
  await open(page);
  const afterClosedNotify=await localUsageRequest(page);
  assert.notEqual(afterClosedNotify.id,notified.id,'reopening after background reference update refreshes');
 }finally{await close(page);}
});
