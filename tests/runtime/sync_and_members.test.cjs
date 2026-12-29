const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const fixture = createRuntimeFixture();
const {
  source, officialPayload, settle, update, open, collapse, close, geometry, fullyVisible, localUsagePayload,
  localUsageRequest, showLocalUsage, updateLocalUsage, pageFor, sharedPages,
} = fixture;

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

test('one account balance covers both machines, independent of stale usage', async () => {
  for (const width of [252, 320]) {
    const page = await pageFor(officialPayload(),{width,height:850});
    try {
      await showLocalUsage(page);
      const {range,id}=await localUsageRequest(page);
      const model=n=>({model:'gpt-6.3-astra',inputTokens:n,cachedInputTokens:n,outputTokens:0,totalTokens:n});
      const members=['Lab-Desktop','Office'].map((nickname,i)=>({
        memberId:String(i),nickname,isLocal:!i,presence:'online',stale:!!i,eventCount:2,
        models:[model(825625000)],billing:{included:[],credits:[model(781275000)],unknown:[model(44350000)]}
      }));
      const data=localUsagePayload(range,{models:members[0].models});
      const end=Math.floor(Date.parse(range.intervalEnd)/1000);
      data.interval.billing={...members[0].billing,firstAt:end-60,lastAt:end,balanceDrop:3000};
      data.interval.group={enabled:true,members,combined:{models:[model(1651250000)],staleMembers:1}};
      await updateLocalUsage(page,data,id);
      await page.locator('.cq-group-usage > summary').click();
      const drawer=page.locator('.cq-group-drawer');
      assert.equal(await page.locator('.cq-billing-paid').count(),0);
      assert.doesNotMatch(await drawer.innerText(),/3,000|1,500|−|\$/);
      assert.match(await drawer.locator('.cq-group-member .cq-member-billing').first().innerText(),/Credits.*待确认/);
      assert.equal(await page.locator('.cq-billing-account strong').innerText(),'−3,000');
      assert.equal(await drawer.locator('.cq-group-member').count(),2);
      const online = drawer.locator('.cq-group-meta [data-presence=online]');
      assert.deepEqual(await online.allInnerTexts(),['在线','在线']);
      assert.equal(await online.evaluateAll(els=>new Set(els.map(el=>getComputedStyle(el).color)).size),1);
      assert.equal(await drawer.getByRole('img',{name:'用量未更新'}).count(),1);
      assert.match(await drawer.locator('.cq-group-reconciliation').innerText(),/1 台用量未更新/);
      assert.ok(await drawer.evaluate(el=>el.scrollWidth<=el.clientWidth));
    } finally {await close(page);}
  }
});

test('billing keeps sampled account changes separate from plan, paid and unassigned member tokens', async () => {
  for (const locale of ['zh-CN','en-US']) {
    const page = await pageFor(officialPayload(), {width:252,height:850}, {locale});
    try {
      await page.clock.install({time:new Date('2026-12-18T15:01:20Z')});
      await showLocalUsage(page);
      const {range,id} = await localUsageRequest(page);
      const model = (n, fast=false) => {
        const counts = {inputTokens:n,cachedInputTokens:n,outputTokens:0,totalTokens:n};
        return {model:'gpt-6.3-astra',...counts,...(fast ? {tiers:{fast:counts}} : {})};
      };
      const data = localUsagePayload(range,{models:[model(3e6)]});
      data.reference.apiModels = {'gpt-6.3-astra':40};
      const split = {included:[model(1e6)],credits:[model(1e6,true)],unknown:[model(1e6)]};
      const end = Math.floor(Date.parse(range.intervalEnd)/1000);
      const billing = data.interval.billing = {...split,previousCredits:[model(1e6)],firstAt:end-30,lastAt:end,balanceDrop:711.32,
        state:'credits',stateAt:end,partial:true};
      data.interval.account = {status:'ok',usedPercent:20,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd};
      const member = {nickname:'Workstation',memberId:'self',eventCount:3,isLocal:true,models:data.models,billing:split};
      data.interval.group = {enabled:true,members:[member],combined:{models:data.models}};
      await updateLocalUsage(page,data,id);
      const zh = locale === 'zh-CN';
      assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^3M\s*tokens$/);
      const badge = page.locator('.cq-local-recent-account');
      assert.equal(await badge.innerText(),'Credits');
      assert.doesNotMatch(await page.locator('.cq-local-recent').innerText(),/\+20 pp/);
      assert.ok(await badge.evaluate(el=>el.getBoundingClientRect().left >= document.querySelector('.cq-range-dates').getBoundingClientRect().right));
      assert.match(await badge.getAttribute('title'),zh ? /账号周额度变化 \+20 pp/ : /Weekly change \+20 pp/);
      assert.equal(await page.locator('.cq-local-recent details, .cq-local-recent .cq-local-cost').count(),0);
      await page.locator('.cq-local-usage-details > summary').click();
      assert.match(await page.locator('.cq-local-usage-details .cq-local-cost').innerText(),/API\s+.*\$/);
      const pending = page.locator('.cq-local-usage-details .cq-billing-pending');
      assert.match(await pending.innerText(),zh ? /待确认\s*1M tokens/ : /Pending\s*1M tokens/);
      assert.match(await pending.getAttribute('title'),zh ? /已计入总量/ : /Included in total/);
      assert.equal(await page.locator('.cq-billing-coverage,.cq-billing-previous').count(),0);
      await page.locator('.cq-local-usage-details > summary').click();
      const details = page.locator('.cq-local-billing');
      assert.equal(await details.locator('.cq-billing-plan strong').innerText(),'≈ 1%');
      assert.equal(await details.locator('.cq-billing-paid').count(),0);
      assert.equal(await details.evaluate(el=>new Set([...el.querySelectorAll('strong')].map(n=>n.getBoundingClientRect().right)).size),1);
      await page.locator('.cq-group-usage > summary').click();
      assert.match(await page.locator('.cq-group-total').innerText(),/3M tokens/);
      const memberBilling = page.locator('.cq-member-billing');
      assert.equal(await memberBilling.locator('.cq-billing-plan').innerText(),'1%');
      assert.doesNotMatch(await memberBilling.innerText(),/Credits/);
      assert.equal(await page.locator('.cq-local-recent .cq-billing-pending,.cq-group-member .cq-billing-pending').count(),0);
      assert.match(await memberBilling.getAttribute('title'),/1M tokens/);
      assert.ok(await pending.isHidden());
      const balance = page.locator('.cq-billing-account');
      assert.equal(await balance.locator('strong').innerText(),'−711.32');
      assert.equal(await balance.locator('strong').evaluate(el=>el.getBoundingClientRect().right),
        await details.locator('.cq-billing-plan strong').evaluate(el=>el.getBoundingClientRect().right));
      assert.equal(await page.locator('.cq-local-result').evaluate(el=>el.scrollWidth<=el.clientWidth),true);
      billing.balanceDrop = 12711.32;
      await updateLocalUsage(page,data,id);
      assert.ok(await balance.evaluate(el=>el.scrollWidth<=el.clientWidth && el.clientHeight<32));
      billing.balanceDrop = -50;
      member.billing = {...split,credits:[{...model(1e6),model:'unknown'}]};
      await updateLocalUsage(page,data,id);
      assert.equal(await balance.locator('strong').innerText(),'+50');
      assert.doesNotMatch(await memberBilling.innerText(),/Credits/);
      billing.state='included';
      await updateLocalUsage(page,data,id);
      assert.match(await badge.innerText(),/\+20 pp/);
      assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈\s*1%/);
      assert.equal(await page.locator('.cq-local-primary-estimate .cq-mini-tag').count(),1);
      assert.doesNotMatch(await page.locator('.cq-local-recent').innerText(),/Credits/);
      assert.equal(await page.locator('.cq-billing-paid').count(),0);
      assert.equal(await page.locator('.cq-local-usage-details .cq-billing-account').count(),1);
      split.currentPlan=true;
      member.billing.currentPlan=true;
      billing.planReference={...data.reference,planName:'plus',selectedPlan:'plus',basis:'cycle'};
      data.reference={...billing.planReference,basis:'unverified'};
      data.interval.group.members.push({...member,isLocal:false,memberId:'second',nickname:'Other'});
      await updateLocalUsage(page,data,id);
      assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈\s*1%/);
      assert.match(await page.locator('.cq-group-member[data-self] .cq-billing-plan').textContent(),/1%/);
      const peerPlan=page.locator('.cq-group-member:not([data-self]) .cq-billing-plan');
      assert.match(await peerPlan.textContent(),/1%/);
      data.interval.group.members[1].billing={...split,currentPlan:false};
      await updateLocalUsage(page,data,id);
      assert.doesNotMatch(await peerPlan.textContent(),/%/);
      billing.groupPlanReference=billing.planReference;
      delete billing.planReference;
      member.billing.currentPlan=false;
      data.interval.group.members[1].billing.currentPlan=true;
      await updateLocalUsage(page,data,id);
      assert.match(await peerPlan.textContent(),/1%/);
      assert.doesNotMatch(await page.locator('.cq-group-member[data-self] .cq-billing-plan').textContent(),/%/);
      const day = (amount,rate)=>({models:[model(amount)],reference:{...billing.groupPlanReference,apiModels:{'gpt-6.3-astra':rate}}});
      const slices=[day(500000,40),day(500000,20)];
      const peer=data.interval.group.members[1];
      billing.planSlices=member.billing.planSlices=peer.billing.planSlices=slices;
      await updateLocalUsage(page,data,id);
      assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/^≈\s*1\.5%/);
      assert.match(await peerPlan.textContent(),/1\.5%/);
      assert.match(await page.locator('.cq-group-member[data-self] .cq-billing-plan').textContent(),/1\.5%/);
      const memberTotal=page.locator('.cq-member-estimate-total');
      assert.equal(await memberTotal.locator('.cq-member-total-icon').count(),1);
      assert.equal(await memberTotal.locator('.cq-member-total-value').innerText(),'3%');
      assert.equal(await memberTotal.getAttribute('aria-label'),zh ? '成员合计 ≈ 3%（部分）' : 'Members ≈ 3% (partial)');
      const box=await badge.boundingBox(), sumBox=await memberTotal.boundingBox(), heroBox=await page.locator('.cq-local-primary-estimate').boundingBox();
      assert.ok(sumBox.y>=box.y+box.height && Math.abs(sumBox.x+sumBox.width-box.x-box.width)<1);
      assert.ok(heroBox.x+heroBox.width<=sumBox.x && sumBox.y<heroBox.y+heroBox.height && sumBox.y+sumBox.height>heroBox.y);
      assert.equal(await memberTotal.evaluate(el=>el.scrollWidth<=el.clientWidth),true);
      peer.billing.planSlices=[slices[1]];
      await updateLocalUsage(page,data,id);
      assert.match(await memberTotal.innerText(),/2\.5%/);
      assert.equal(await peerPlan.textContent(),'1%');
      const barWidths = () => page.locator('.cq-group-track > i').evaluateAll(bars => bars.map(bar => bar.style.width));
      assert.deepEqual(await barWidths(), ['60%', '40%']);
      const marker = page.locator('.cq-group-member:not([data-self]) .cq-member-billing small');
      assert.equal(await marker.innerText(),zh ? '部分' : 'Partial');
      assert.ok(await marker.evaluate(el => parseFloat(getComputedStyle(el).fontSize) < parseFloat(getComputedStyle(el.parentElement).fontSize)));
      const headers = await page.locator('.cq-group-heading').evaluateAll(rows => rows.map(row => {
        const name = row.querySelector('.cq-member-name').getBoundingClientRect();
        const value = row.querySelector('.cq-billing-plan').getBoundingClientRect();
        return {right:value.right, sameLine:name.bottom > value.top && value.bottom > name.top};
      }));
      assert.ok(headers.every(h => h.sameLine && Math.abs(headers[0].right - h.right) < 1));
      peer.billing={included:[],credits:[],unknown:peer.models,planSlices:[]};
      await updateLocalUsage(page,data,id);
      assert.equal(await page.locator('.cq-group-member:not([data-self]) .cq-member-billing').textContent(),zh ? '待确认' : 'Pending');
      assert.deepEqual(await barWidths(), ['100%', '0%']);
      billing.lastAt = end+1;
      await updateLocalUsage(page,data,id);
      assert.equal(await balance.count(),0);
    } finally { await close(page); }
  }
});
test('cross-cycle estimates use both pinned tiers through a member refresh and the Today preview', async () => {
  const page = await pageFor(officialPayload(), {width:252,height:850}, {timezoneId:'Asia/Shanghai'});
  try {
    await page.clock.install({time:new Date('2026-12-29T10:18:00+08:00')});
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const model='gpt-6.3-astra', rows=n=>[fixture.sparkbarModel(n,model)];
    const old={planName:'pro',selectedPlan:'pro100',basis:'cycle',status:'snapshot',apiModels:{[model]:400}};
    const current={planName:'plus',selectedPlan:'plus',basis:'cycle',status:'ok',apiModels:{[model]:800}};
    const data=localUsagePayload(range,{models:rows(2e6),reference:{...current,basis:'unverified'}});
    const first={window:0,plan:old.selectedPlan,reference:old,models:rows(1e6)};
    const second={window:2,plan:current.selectedPlan,reference:current,models:rows(1e6)};
    const split=data.interval.billing={included:data.models,credits:[],unknown:[],planSlices:[first,second]};
    const self={memberId:'self',nickname:'Local',isLocal:true,eventCount:2,models:data.models,billing:split};
    const peer={memberId:'peer',nickname:'Peer',isLocal:false,eventCount:1,models:rows(1e6),
      billing:{included:rows(1e6),credits:[],unknown:[],planSlices:[],unpricedTokens:1e6}};
    const group=data.interval.group={enabled:true,members:[self,peer],combined:{models:rows(3e6)}};
    const {start,end}=data.interval;
    data.interval.account={status:'partial',usedPercent:8,sampledStartAt:start,sampledEndAt:end,crossReset:true,earlyReset:true,
      segments:[{startAt:start,endAt:'2026-12-29T07:18:00+08:00',usedPercent:3},
        {startAt:'2026-12-29T09:04:00+08:00',endAt:end,usedPercent:5}]};
    const primary=page.locator('.cq-local-primary-estimate'), total=page.locator('.cq-member-estimate-total');
    // An old Pro price must be bound to this window, independently of the currently selected tier.
    for (const plan of [undefined,'pro200']) {
      split.planSlices=[{...first,plan},second];
      await updateLocalUsage(page,data,id);
      assert.equal(await primary.textContent(),'≈ 1%部分');
      assert.match(await primary.getAttribute('title'),/1M tokens 未计入估算/);
    }
    split.planSlices=[first,second];
    await updateLocalUsage(page,data,id);
    assert.equal(await primary.textContent(),'≈ 3%');
    assert.equal(await page.locator('.cq-local-recent-account').innerText(),'部分实测 +8 pp');
    assert.equal(await total.innerText(),'3%');
    assert.match(await total.getAttribute('title'),/未计入估算/);
    await page.locator('.cq-group-usage > summary').click();
    assert.equal(await page.locator('[data-self] .cq-billing-plan').innerText(),'3%');
    assert.match(await page.locator('.cq-group-member:not([data-self]) .cq-member-billing').getAttribute('title'),/未计入估算/);
    await page.clock.fastForward(60001);
    const refresh=await localUsageRequest(page);
    peer.billing.planSlices=[first];
    delete peer.billing.unpricedTokens;
    await updateLocalUsage(page,{interval:{start,end,group}},refresh.id);
    assert.equal(await total.innerText(),'5%');
    assert.equal(await total.getAttribute('data-partial'),null);
    assert.equal(await primary.textContent(),'≈ 3%');
    assert.deepEqual(await page.locator('.cq-group-track > i').evaluateAll(bars=>bars.map(b=>b.style.width)),['60%','40%']);
    await page.keyboard.press('Escape');
    await settle(page);
    await page.locator('#codex-quota-trigger').hover();
    assert.match(await page.locator('#cq-refresh-message[data-cq-summary]').innerText(),/今日 2M · 周额度等值 ≈ 3%/);
  } finally { await close(page); }
});

test('cross-cycle slices cannot duplicate a window or replace another model or tier with equal tokens', async () => {
  const page=await pageFor();
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const model='gpt-6.3-astra', row=fixture.sparkbarModel(1e6,model);
    const counts={inputTokens:1e6,cachedInputTokens:0,outputTokens:0,totalTokens:1e6};
    const fast={...row,tiers:{fast:counts}};
    const models=[{...fixture.sparkbarModel(2e6,model),tiers:{default:counts,fast:counts}}];
    const reference={planName:'plus',selectedPlan:'plus',basis:'cycle',status:'ok',apiModels:{[model]:800,'gpt-6.2-sol':200}};
    const data=localUsagePayload(range,{models,reference});
    const first={window:0,models:[row],reference},second={window:1,models:[fast],reference};
    const split=data.interval.billing={included:models,credits:[],unknown:[],planSlices:[first,second]};
    data.interval.group={enabled:true,members:[{isLocal:true,memberId:'self',nickname:'Local',models,eventCount:2,billing:split}],combined:{models}};
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-group-usage > summary').click();
    const primary=page.locator('.cq-local-primary-estimate'),total=page.locator('.cq-member-estimate-total');
    assert.equal(await primary.textContent(),'≈ 3%');
    const half={...fixture.sparkbarModel(5e5,model),tiers:{fast:{...counts,inputTokens:5e5,totalTokens:5e5}}};
    for (const invalid of [{...second,window:0},{...second,models:[row]},{...second,models:[half,half]},
        {...second,models:[fixture.sparkbarModel(1e6,'gpt-6.2-sol')]}]) {
      split.planSlices=[first,invalid];
      await updateLocalUsage(page,data,id);
      assert.doesNotMatch(await primary.textContent(),/%/);
      assert.equal(await total.innerText(),'—');
      assert.equal(await page.locator('.cq-group-seg').count(),0);
      assert.ok(await page.locator('.cq-local-estimate-methods').isHidden());
    }
    Object.assign(split,{planSlices:[second],unpricedTokens:1e6,boundaryTokens:1e6});
    await updateLocalUsage(page,data,id);
    assert.match(await primary.textContent(),/^≈ 2%/);
    assert.match(await primary.getAttribute('title'),/跨界/);
    assert.match(await total.getAttribute('title'),/跨界/);
    assert.equal(await page.locator('.cq-member-partial').innerText(),'部分');
    Object.assign(split,{planSlices:[],unpricedTokens:2e6,boundaryTokens:0});
    await updateLocalUsage(page,data,id);
    assert.doesNotMatch(await primary.textContent(),/%/);
    assert.equal(await total.innerText(),'—');
    assert.match(await page.locator('.cq-billing-split-plan').getAttribute('title'),/2M tokens 未计入估算/);
    assert.equal(await page.locator('.cq-group-seg').count(),0);
  } finally { await close(page); }
});

test('billing transitions during an outstanding query coalesce and discard stale replies',async()=>{
  for (const initial of [100,99]) {
    const official=officialPayload(),week=official.windows.find(w=>w.label==='Weekly');
    week.usedPercent=initial;
    const page=await pageFor(official);
    try {
      await showLocalUsage(page);
      const {range,id}=await localUsageRequest(page);
      week.usedPercent=initial===100?1:100;
      await update(page,official);
      assert.equal((await localUsageRequest(page)).id,id);
      const old=localUsagePayload(range);
      old.interval.billing={included:[],credits:old.models,unknown:[],state:'credits',stateAt:Math.floor(Date.parse(range.intervalEnd)/1000)};
      await updateLocalUsage(page,old,id);
      const next=await localUsageRequest(page);
      assert.notEqual(next.id,id);
      await updateLocalUsage(page,localUsagePayload(next.range),next.id);
      await updateLocalUsage(page,old,id);
      await update(page,official);
      assert.equal((await localUsageRequest(page)).id,next.id);
      assert.doesNotMatch(await page.locator('.cq-local-recent').innerText(),/Credits/);
    } finally {await close(page);}
  }
});


test('an open capped interval picks up changed account balance with no per-device price',async()=>{
  const official=officialPayload();
  official.windows.find(w=>w.label==='Weekly').usedPercent=100;
  const page=await pageFor(official);
  try {
    await page.clock.install({time:new Date('2026-12-18T15:01:20Z')});
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    await updateLocalUsage(page,localUsagePayload(range),id);
    await update(page,official);
    assert.equal((await localUsageRequest(page)).id,id);
    await page.clock.fastForward(61000);
    const probe=await localUsageRequest(page);
    assert.match(probe.id,/^members-/);
    await updateLocalUsage(page,{unchanged:true},probe.id);
    await update(page,official);
    assert.equal((await localUsageRequest(page)).id,probe.id,'an identical official cap must not rerun an unchanged query');
    await page.clock.fastForward(61000);
    const changed=await localUsageRequest(page);
    await updateLocalUsage(page,{refreshInterval:true},changed.id);
    const next=await localUsageRequest(page);
    assert.notEqual(next.id,changed.id);
    assert.equal(next.range.skipSync,true);
    const data=localUsagePayload(next.range);
    const end=Math.floor(Date.parse(next.range.intervalEnd)/1000);
    data.interval.billing={included:[],credits:data.models,unknown:[],state:'credits',stateAt:end,firstAt:end-60,lastAt:end,balanceDrop:17};
    await updateLocalUsage(page,data,next.id);
    assert.equal(await page.locator('.cq-billing-account strong').innerText(),'−17');
    assert.equal(await page.locator('.cq-billing-paid').count(),0);
  } finally {await close(page);}
});

test('an open Today view rechecks the billing split on weekly recovery without changing plans',async()=>{
  const official=officialPayload();
  const week=official.windows.find(w=>w.label==='Weekly');
  week.usedPercent=100;
  const page=await pageFor(official);
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const data=localUsagePayload(range);
    data.interval.billing={included:[],credits:data.models,unknown:[],state:'credits',stateAt:Math.floor(Date.parse(range.intervalEnd)/1000)};
    await updateLocalUsage(page,data,id);
    assert.equal(await page.locator('.cq-local-recent-account').innerText(),'Credits');
    week.usedPercent=1;
    await update(page,official);
    const next=await localUsageRequest(page);
    assert.notEqual(next.id,id);
    const fresh=localUsagePayload(next.range);
    fresh.interval.billing={included:fresh.models,credits:[],unknown:[],state:'included',stateAt:Math.floor(Date.parse(next.range.intervalEnd)/1000)};
    await updateLocalUsage(page,fresh,next.id);
    assert.match(await page.locator('.cq-local-primary-estimate').textContent(),/%/);
    assert.doesNotMatch(await page.locator('.cq-local-recent').innerText(),/Credits/);
  } finally {await close(page);}
});

test('peer-only Credits never become local charges or survive paused sync',async()=>{
  const page=await pageFor();
  try {
    await page.clock.install({time:new Date('2026-12-18T15:01:20Z')});
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const data=localUsagePayload(range,{models:[],eventCount:0});
    const row=data.interval;
    row.account={status:'ok',usedPercent:20,sampledStartAt:row.start,sampledEndAt:row.end};
    row.billing={included:[],credits:[],unknown:[]};
    const {models}=localUsagePayload(range);
    const peer={nickname:'Peer',memberId:'other',isLocal:false,eventCount:3,models,
      billing:{included:[],credits:models,unknown:[]}};
    row.group={enabled:true,members:[peer],combined:{models}};
    await updateLocalUsage(page,data,id);
    const account=page.locator('.cq-local-recent-account');
    assert.equal(await account.innerText(),'周实测 +20 pp');
    assert.equal(await page.locator('.cq-local-billing .cq-billing-paid').count(),0);
    assert.equal(await page.locator('.cq-local-recent .cq-account-sampling').count(),1);
    await page.locator('.cq-group-usage > summary').click();
    await settle(page);
    await page.clock.fastForward(61000);
    assert.match(await page.locator('.cq-member-estimate-total .cq-member-total-value').innerText(),/—/);
    row.group.enabled=false;
    await updateLocalUsage(page,{interval:row},(await localUsageRequest(page)).id);
    assert.equal(await account.innerText(),'周实测 +20 pp');
    assert.equal(await page.locator('.cq-member-estimate-total').isVisible(),false);
    assert.equal(await page.locator('.cq-group-usage').count(),0);
  } finally {await close(page);}
});

test('Credits, weekly allowance and uncertain intervals only surface verified billing evidence', async () => {
  for (const locale of ['zh-CN','en-US']) {
    const page = await pageFor(officialPayload(), {width:252,height:850}, {locale});
    try {
      const zh=locale==='zh-CN';
      if (!zh) await page.addStyleTag({content:':root{color-scheme:dark;--color-surface-elevated-secondary:#262724;--color-text:#eeeeec}'});
      await page.clock.install({time:new Date('2026-12-18T15:01:20Z')});
      await showLocalUsage(page);
      const {range,id}=await localUsageRequest(page);
      const data=localUsagePayload(range), row=data.interval;
      const end=Math.floor(Date.parse(row.end)/1000);
      const badge=page.locator('.cq-local-recent-account');
      const recent=page.locator('.cq-local-recent');
      const paid={included:[],credits:data.models,unknown:[]};
      const pending={included:[],credits:[],unknown:data.models};
      row.logQuota={firstAt:row.start,lastAt:row.end,latestUsedPercent:100};
      row.account={status:'ok',usedPercent:0,sampledStartAt:row.start,sampledEndAt:row.end};
      row.billing={...paid,state:'credits',stateAt:end};
      await updateLocalUsage(page,data,id);
      assert.equal(await badge.innerText(),'Credits');
      assert.doesNotMatch(await recent.innerText(),/ pp/);
      assert.equal(await page.locator('.cq-local-log-quota').count(),0);
      row.account.usedPercent=20;
      row.billing={...paid,state:'included',stateAt:end};
      await updateLocalUsage(page,data,id);
      assert.match(await badge.innerText(),/\+20 pp/);
      assert.doesNotMatch(await recent.innerText(),/Credits/);
      assert.equal(await page.locator('.cq-local-usage-details .cq-billing-paid').count(),0);
      assert.equal(await recent.locator('.cq-local-total').count(),0);
      row.billing={...pending,state:'capped',stateAt:end,balanceDrop:20,firstAt:end-30,lastAt:end};
      await updateLocalUsage(page,data,id);
      assert.equal(await badge.innerText(),zh?'已达限额':'Limit reached');
      assert.equal(await recent.locator('.cq-billing-paid').count(),0);
      row.billing={...pending,state:'credits',stateAt:end+1};
      await updateLocalUsage(page,data,id);
      assert.match(await badge.innerText(),/\+20 pp/);
      row.billing={included:data.models,credits:[],unknown:[],state:'included',stateAt:end};
      await updateLocalUsage(page,data,id);
      assert.match(await badge.innerText(),/\+20 pp/);
      row.account={status:'insufficient_history',usedPercent:null};
      row.billing={...pending,state:'unknown',stateAt:end};
      await updateLocalUsage(page,data,id);
      assert.equal(await badge.count(),0);
      row.billing={...pending,state:'credits',stateAt:end};
      await updateLocalUsage(page,data,id);
      assert.equal(await badge.innerText(),'Credits');
      assert.equal(await recent.locator('details, .cq-billing-account').count(),0);
      assert.equal(await recent.evaluate(el=>el.scrollWidth<=el.clientWidth),true);
    } finally {await close(page);}
  }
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
      assert.match(await fold.locator('summary').innerText(), zh ? /合计 ≈ 8%/ : /Total ≈ 8%/);
      assert.equal(await fold.locator('summary small').innerText(), zh ? '部分' : 'Partial');
      const entries = fold.locator('.cq-local-detail-body > .cq-group-drawer > .cq-group-member');
      assert.deepEqual(await entries.locator('strong').allTextContents(), ['4%', '2%', '2%', zh ? '待同步' : 'Pending sync']);
      assert.ok(await entries.first().evaluate(row => {
        const name = row.querySelector('.cq-member-nickname').getBoundingClientRect();
        const value = row.querySelector('strong').getBoundingClientRect();
        return name.right <= value.left && value.bottom <= name.bottom + 1;
      }), 'a long nickname wraps beside its value');
      assert.equal(await entries.nth(1).locator('.cq-mini-tag').innerText(), zh ? '本机' : 'You');
      assert.deepEqual(await entries.nth(2).locator('.cq-group-meta > span').allTextContents(),
        zh ? ['25% · 1M','6分钟前'] : ['25% · 1M','6 min ago']);
      assert.equal(await entries.nth(2).locator('.cq-group-meta [title]').first().getAttribute('title'),
        zh ? 'Token 占比 25% · 1,000,000 tokens' : 'Token share 25% · 1,000,000 tokens');
      assert.equal(await entries.nth(2).locator('.cq-group-meta [title]').nth(1).getAttribute('title'), other.updatedAt);
      assert.equal(await entries.nth(2).locator('[data-cq-warning]').count(), 1);
      assert.equal(await entries.last().locator('strong').getAttribute('title'), zh ? '无记录' : 'No records');
      assert.deepEqual(await entries.locator('i').evaluateAll(bars => bars.map(bar =>
        Math.round(100 * bar.getBoundingClientRect().width / bar.parentElement.getBoundingClientRect().width))), [50, 25, 25]);
      assert.match(await fold.locator('p').getAttribute('title'), /5/);
      assert.match(await page.locator('.cq-account-sampling > summary').innerText(), /\+2.75%/);
      assert.equal(await entries.locator('.cq-usage-stale').count(),2);
      assert.equal(await fold.locator('p').innerText(), zh ? '2 台用量未更新' : 'Usage pending on 2 devices');
      await page.locator('.cq-account-sampling > summary').click();
      assert.match(await page.locator('.cq-account-coverage').innerText(), zh ? /含成员采样/ : /Includes member samples/);
      for (const disclosure of ['.cq-account-sampling','.cq-local-usage-details']) {
        assert.ok(await page.locator(disclosure).evaluate(el => el.scrollWidth <= el.clientWidth));
      }
      assert.equal(await fold.evaluate(el => [el, ...el.querySelectorAll('*')].filter(n => n.clientWidth).every(n => n.scrollWidth <= n.clientWidth)), true);
      Object.assign(data.interval.group.members.at(-1), {partial:true, presence:'online', boundaryExcludedTokens:1e6});
      Object.assign(other, {partial:true, boundaryIncludedTokens:250000});
      await updateLocalUsage(page, data, id);
      const boundary = entries.last().locator('strong');
      assert.equal(await boundary.innerText(), zh ? '区间不完整' : 'Partial interval');
      assert.match(await boundary.getAttribute('title'), zh ? /未计入 1,000,000 tokens · 在线/ : /excluded · 1,000,000 tokens · Online/);
      assert.match(await entries.nth(2).locator('.cq-mini-tag').getAttribute('title'), zh ? /已计入 250,000/ : /included · 250,000/);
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

test('quota ranking keeps the largest consumer and self visible and falls back to tokens when unpriced',async()=>{
  const page=await pageFor();
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page), data=localUsagePayload(range);
    const models=n=>[{model:'gpt-6-astra',inputTokens:n,cachedInputTokens:0,outputTokens:0,totalTokens:n}];
    const members=[12,11,10,9,8,7].map((n,i)=>({
      nickname:'Device'+i, memberId:String(i),isLocal:i===5,eventCount:2,models:models(n*1e6),
      billing:{included:models(i===4?8e6:1e6),credits:i===4?[]:models((n-1)*1e6),unknown:[]}
    }));
    data.interval.group={enabled:true,members,combined:{models:models(57e6)}};
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-group-usage > summary').click();
    const order=()=>page.locator('.cq-group-member:visible .cq-member-nickname').allTextContents();
    assert.deepEqual(await order(),['Device4','Device0','Device1','Device5']);
    for(const member of members)member.billing={included:[],credits:member.models,unknown:[]};
    await updateLocalUsage(page,data,id);
    assert.deepEqual(await order(),['Device0','Device1','Device2','Device5']);
  }finally{await close(page);}
});

test('member estimate survives missing samples and marks pending coverage independently of local usage', async()=>{
  const page=await pageFor(officialPayload(),{width:252,height:720});
  try {
    await showLocalUsage(page);
    const {range,id}=await localUsageRequest(page);
    const models=n=>[{model:'gpt-6-astra',inputTokens:n,cachedInputTokens:0,outputTokens:0,totalTokens:n}];
    const data=localUsagePayload(range,{models:models(1e6)}), row=data.interval;
    data.reference.models={'gpt-6-astra':1e8};
    row.billing={included:data.models,credits:[],unknown:[]};
    const peer={memberId:'b',nickname:'Peer',isLocal:false,eventCount:2,models:models(4e6),
      billing:{included:models(1e6),credits:[],unknown:models(3e6)}};
    row.group={enabled:true,combined:{models:models(5e6)},members:[
      {memberId:'a',nickname:'Local',isLocal:true,eventCount:1,models:data.models,billing:row.billing},peer]};
    await updateLocalUsage(page,data,id);
    const total=page.locator('.cq-member-estimate-total');
    assert.ok(await total.isVisible());
    assert.match(await total.innerText(),/2%/);
    assert.match(await total.getAttribute('title'),/待确认/);
    const mark=()=>total.locator('.cq-member-total-unit').evaluate(n=>getComputedStyle(n,'::after').content);
    assert.match(await mark(),/\*/);
    assert.equal(await page.locator('.cq-local-primary-estimate .cq-mini-tag,.cq-account-sampling').count(),0);
    peer.billing={included:peer.models,credits:[],unknown:[]};
    await updateLocalUsage(page,data,id);
    assert.match(await total.innerText(),/5%/);
    assert.doesNotMatch(await mark(),/\*/);
    assert.ok(await page.locator('.cq-local-hero-row').evaluate(n=>n.scrollWidth<=n.clientWidth));
  }finally{await close(page);}
});

test('member bars use estimated group quota even when token shares rank the members differently', async () => {
  const page = await pageFor(officialPayload(),{width:252,height:850},{locale:'zh-CN'});
  try {
    await showLocalUsage(page);
    const {range,id} = await localUsageRequest(page), data = localUsagePayload(range);
    const model = 'gpt-6.3-astra';
    const row = (n,fast=false) => {
      const counts = {inputTokens:n,cachedInputTokens:0,outputTokens:0,totalTokens:n};
      return {model,...counts,...(fast ? {tiers:{fast:counts}} : {})};
    };
    const member = (name,total,included,fast=false) => ({
      memberId:name,nickname:name,eventCount:2,models:[row(total)],
      billing:{included:[row(included,fast)],credits:[row(total-included)],unknown:[]},
    });
    data.reference.models = {[model]:2e9};
    const members = [member('A',1035300000,303600000),member('B',292700000,119000000),
      member('C',197600000,112100000,true),member('D',111900000,42800000)];
    data.interval.group = {enabled:true,members,combined:{models:[row(1637500000)]}};
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-group-usage > summary').click();
    const drawer = page.locator('.cq-group-drawer');
    assert.deepEqual(await drawer.locator('.cq-billing-plan').allTextContents(),['15.18%','11.21%','5.95%','2.14%']);
    const widths = await drawer.locator('.cq-group-track > i').evaluateAll(bars => bars.map(bar => parseFloat(bar.style.width)));
    assert.match(await drawer.locator('.cq-member-billing').nth(1).getAttribute('title'),/占全组估算额度 32\.51%/);
    for (const [i,amount] of [15.18,11.21,5.95,2.14].entries())
      assert.ok(Math.abs(widths[i]-amount/34.48*100)<0.001, JSON.stringify(widths));
    assert.equal(await drawer.locator('.cq-group-meta > span:first-child').nth(1).textContent(),'12.07% · 197.6M');
    assert.ok(await drawer.evaluate(el => el.scrollWidth <= el.clientWidth));
    for (const m of members) m.billing = {included:[],credits:m.models,unknown:[]};
    await updateLocalUsage(page,data,id);
    assert.equal(await drawer.locator('.cq-group-seg,.cq-group-legend').count(),0);
    assert.equal(await drawer.locator('.cq-group-track[tabindex]').count(),0);
    assert.equal(await drawer.locator('.cq-member-billing').nth(2).textContent(),'Credits');
    assert.equal(await drawer.locator('.cq-group-meta > span:first-child').nth(2).textContent(),'12.07% · 197.6M');
  } finally { await close(page); }
});

test('quota bars keep ranges intact, include folded members and discard rejected daily estimates', async () => {
  const page = await pageFor(officialPayload(),{width:252,height:850},{locale:'zh-CN'});
  try {
    await showLocalUsage(page);
    const {range,id} = await localUsageRequest(page), data = localUsagePayload(range);
    const model = 'gpt-6.3-astra';
    const row = {model,inputTokens:1e6,cachedInputTokens:0,outputTokens:0,totalTokens:1e6};
    const reference = {...data.reference,planName:'plus',selectedPlan:'plus',apiModels:{[model]:1000}};
    const members = Array.from('ABCDE', (name,i) => {
      const models = [{...row,cacheWriteInputTokens:i ? 0 : 1e6,cacheWriteKnown:true}];
      return {memberId:name,nickname:name,eventCount:1,models,
        billing:{included:models,credits:[],unknown:[],planSlices:[{models,reference}]}};
    });
    data.interval.group = {enabled:true,members,combined:{models:[{...row,inputTokens:5e6,totalTokens:5e6,cacheWriteInputTokens:1e6}]}};
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-group-usage > summary').click();
    const bars = page.locator('.cq-group-track > i');
    assert.equal(await page.locator('.cq-group-member:visible').count(),4);
    assert.equal(await page.locator('.cq-member-billing').first().textContent(),'1–2%');
    const width = () => bars.first().evaluate(bar => parseFloat(bar.style.width));
    assert.ok(Math.abs(await width() - 100*1.5/4.7)<0.001);
    await page.locator('.cq-group-more').click();
    assert.ok(Math.abs(await width() - 100*1.5/4.7)<0.001);
    members[0].billing.planSlices.push(members[0].billing.planSlices[0]);
    await updateLocalUsage(page,data,id);
    assert.deepEqual(await bars.evaluateAll(nodes => nodes.map(n => n.style.width)),['25%','25%','25%','25%','0%']);
    assert.equal(await bars.last().locator('.cq-group-seg').count(),0);
  } finally { await close(page); }
});

async function showSegmentedMembers(page) {
  await showLocalUsage(page);
  const {range, id} = await localUsageRequest(page), data = localUsagePayload(range);
  const row = (model, millions) => ({model, inputTokens:millions*1e6, cachedInputTokens:0, outputTokens:0, totalTokens:millions*1e6});
  const astra = 'gpt-6.3-astra', sol = 'gpt-6.2-sol';
  const other = [row('gpt-6.2-terra',1.5), row('gpt-6.2-astra',.5), row('gpt-6.1-terra',1.5), row('gpt-6-luna',1.5)];
  data.reference.models = {[astra]:1e9, [sol]:2e9, ...Object.fromEntries(other.map(r => [r.model,1.25e9]))};
  data.interval.group = {enabled:true, members:[
    {memberId:'a',nickname:'Ada',presence:'active',eventCount:2,models:[row(sol,6),row(astra,4)]},
    {memberId:'b',nickname:'Ben',presence:'online',eventCount:1,models:[row(astra,5)]},
    {memberId:'c',nickname:'Cam',presence:'offline',eventCount:4,models:other},
    {memberId:'d',nickname:'Dan',eventCount:0,models:[row('gpt-6-luna',0)]},
  ], combined:{models:[...other,row(sol,6),row(astra,9)]}};
  await updateLocalUsage(page, data, id);
  await page.locator('.cq-group-usage > summary').click();
  await settle(page);
  return {data,id};
}

test('group model segments keep member shares and use one ordered palette at compact widths', async () => {
  const featured = ['gpt-6.3-astra','gpt-6.2-sol','gpt-6-luna','gpt-6.1-terra'];
  for (const locale of ['zh-CN','en-US']) for (const width of [228,252]) {
    const page = await pageFor(officialPayload(), {width:width+24,height:850}, {locale});
    try {
      await showSegmentedMembers(page);
      const drawer = page.locator('.cq-group-drawer'), bars = drawer.locator('.cq-group-member i');
      const legend = drawer.locator('.cq-group-legend'), more = legend.locator('.cq-group-legend-more');
      assert.equal((await geometry(page)).popup.width, width);
      assert.ok((await legend.boundingBox()).height <= 28, `collapsed legend stays 1 line at ${width}px`);
      assert.equal(await more.isVisible(), true);
      assert.match(await more.textContent(), /^\+\d+$/);
      assert.deepEqual(await bars.evaluateAll(nodes => nodes.map(n => [n.dataset.member,n.style.width,
        [...n.children].map(s => s.dataset.model)])), [
        ['a','43.75%',featured.slice(0,2)], ['b','31.25%',featured.slice(0,1)], ['c','25%',[...featured.slice(2),'__other__']]]);
      assert.equal(await drawer.locator('.cq-group-track[tabindex="0"]').count(),3);
      assert.equal(await drawer.locator('.cq-group-track[title],.cq-group-track [title]').count(),0);
      assert.match(await drawer.locator('.cq-group-meta > span').first().getAttribute('title'),/6\.2-sol · 6,000,000\n6\.3-astra · 4,000,000/);
      assert.deepEqual(await bars.evaluateAll(nodes => nodes.map(n => getComputedStyle(n).opacity)),['1','1','0.72']);
      assert.deepEqual(await bars.first().evaluate(bar => [...bar.children].map(s =>
        Math.round(s.getBoundingClientRect().width / (bar.getBoundingClientRect().width-1)*100)
      )), [57,43]);
      await more.click();
      await settle(page);
      assert.deepEqual(await legend.locator('button:not([hidden])').allTextContents(),
        ['6.3-astra','6.2-sol','6-luna','6.1-terra',locale==='zh-CN'?'其他 +2':'Other +2',locale==='zh-CN'?'收起':'Less']);
      let light;
      for (const mode of ['light','dark','forced']) {
        if (mode==='dark') await page.evaluate(() => document.documentElement.style.colorScheme='dark');
        if (mode==='forced') await page.emulateMedia({forcedColors:'active'});
        await settle(page);
        const state = await drawer.evaluate(el => {
          const keys = [...el.querySelectorAll('.cq-group-legend button[data-model]')];
          const swatches = keys.map(k => getComputedStyle(k,'::before').backgroundColor);
          const track = el.querySelector('.cq-group-track');
          const overflow = [el.closest('.cq-local-body'),el,...el.querySelectorAll('*')]
            .filter(n => n.clientWidth && n.scrollWidth > n.clientWidth).map(n => n.className);
          return {swatches,overflow,height:getComputedStyle(track).height,
            matches:[...el.querySelectorAll('.cq-group-seg')].every(s =>
              getComputedStyle(s).backgroundColor === swatches[keys.findIndex(k => k.dataset.model===s.dataset.model)]),
            separator:getComputedStyle(track).backgroundColor, gap:getComputedStyle(track.firstChild).gap};
        });
        assert.deepEqual(state.overflow,[],`${locale} ${width}px ${mode}`);
        assert.equal(state.height,'6px');
        assert.equal(state.gap,'1px');
        assert.ok(state.matches);
        assert.equal(new Set(state.swatches).size,mode==='forced'?1:5);
        if (mode==='light') light=state.swatches;
        if (mode==='dark') assert.ok(state.swatches.every((c,i) => c!==light[i]));
        if (mode==='forced') assert.notEqual(state.separator,state.swatches[0]);
      }
    } finally { await close(page); }
  }
});

test('group legend highlights across members and bar hints follow pointer, keyboard and panel lifetime', async () => {
  const page = await pageFor(officialPayload(),{width:720,height:660},{locale:'en-US'});
  try {
    const {data,id} = await showSegmentedMembers(page);
    const drawer = page.locator('.cq-group-drawer'), key = drawer.locator('.cq-group-legend button').first();
    const more = drawer.locator('.cq-group-legend-more');
    const tracks = drawer.locator('.cq-group-track'), track = tracks.first();
    const hint = page.locator('#cq-refresh-message[role=tooltip]');
    const tipRows = () => hint.locator('.cq-tip-row').evaluateAll(rows => rows.map(r => [r.querySelector('.cq-tip-name').textContent, r.querySelector('.cq-tip-val').textContent]));
    await key.hover();
    assert.equal(await drawer.getAttribute('data-highlight-model'),'gpt-6.3-astra');
    assert.deepEqual(await drawer.locator('.cq-group-seg').evaluateAll(nodes => nodes.map(n => Number(getComputedStyle(n).opacity)<1)),
      [false,true,false,true,true,true]);
    await page.mouse.move(0,0);
    assert.equal(await drawer.getAttribute('data-highlight-model'),null);
    await more.hover();
    assert.ok((await tipRows()).some(([label,value]) => label === '6.2-terra' && value === '7.5% of group estimate'));
    assert.ok((await tipRows()).some(([label]) => label === '6.2-astra'));
    await page.mouse.move(0,0);
    assert.equal(await hint.count(),0);
    await key.focus();
    assert.equal(await drawer.getAttribute('data-highlight-model'),'gpt-6.3-astra');
    await key.blur();
    assert.equal(await drawer.getAttribute('data-highlight-model'),null);
    const breakdown = '6.3-astra 57.14% · 6.2-sol 42.86%';
    const memberRows = [['6.3-astra','57.14% of member estimate'],['6.2-sol','42.86% of member estimate']];
    await track.locator('.cq-group-seg').first().hover();
    assert.equal(await hint.getAttribute('data-cq-breakdown'),'single');
    assert.deepEqual(await tipRows(),memberRows.slice(0,1));
    const hintBox = await hint.boundingBox(), popBox = await page.locator('#codex-quota-popover').boundingBox(), trackBox = await track.boundingBox();
    assert.ok(hintBox.x >= popBox.x - 1 && hintBox.x + hintBox.width <= popBox.x + popBox.width + 1 && hintBox.y >= trackBox.y + trackBox.height && hintBox.height <= 26, JSON.stringify({hintBox,popBox,trackBox}));
    await track.hover({position:{x:150,y:2}});
    assert.equal(await hint.getAttribute('data-cq-breakdown'),'list');
    assert.deepEqual(await tipRows(),memberRows);
    await page.mouse.move(0,0);
    assert.equal(await hint.count(),0);
    await tracks.nth(2).locator('.cq-group-seg[data-model=__other__]').hover();
    assert.equal(await hint.getAttribute('data-cq-breakdown'),'list');
    assert.deepEqual(await tipRows(),[['6.2-terra','30% of member estimate'],['6.2-astra','10% of member estimate']]);
    await page.mouse.move(0,0);
    await tracks.nth(1).locator('.cq-group-seg').hover();
    assert.equal(await hint.getAttribute('data-cq-breakdown'),'single');
    assert.deepEqual(await tipRows(),[['6.3-astra','100% of member estimate']]);
    await page.mouse.move(0,0);
    await more.focus();
    await page.keyboard.press('Tab');
    assert.equal(await track.getAttribute('aria-label'),'43.75% of estimated group quota used · Ada · 2 models · '+breakdown);
    assert.deepEqual(await tipRows(),memberRows);
    await track.blur();
    assert.equal(await hint.count(),0);
    await track.focus();
    await page.locator('.cq-local-body').evaluate(el => el.dispatchEvent(new Event('scroll')));
    assert.equal(await hint.count(),0);
    await tracks.nth(1).focus();
    assert.equal(await hint.count(),1);
    await page.locator('#codex-quota-popover').evaluate(el => el.hidePopover());
    assert.equal(await track.getAttribute('aria-describedby'),null);
    // Native focus restoration may already have opened the trigger's own summary.
    assert.equal(await page.locator('#cq-refresh-message[data-cq-breakdown]').count(),0);
    await open(page);
    data.interval.group.members = data.interval.group.members.slice(-1);
    data.interval.group.members[0].presence = 'online';
    delete data.interval.group.members[0].nickname;
    data.interval.group.combined.models = [];
    await updateLocalUsage(page,data,id);
    assert.equal(await drawer.locator('.cq-group-legend,.cq-group-seg').count(),0);
    assert.equal(await drawer.locator('.cq-group-track,.cq-group-meta').count(),0);
    assert.equal(await drawer.locator('.cq-group-heading strong').innerText(),'Online');
    assert.equal(await drawer.locator('.cq-group-heading > span').first().innerText(),'Member');
  } finally { await close(page); }
});

test('group hints close on refresh and cleanup, with no quota guessed for unknown models', async () => {
  const page = await pageFor();
  try {
    const {data,id} = await showSegmentedMembers(page);
    const track = page.locator('.cq-group-track').first(), hint = page.locator('#cq-refresh-message[data-cq-breakdown]');
    await track.focus();
    assert.deepEqual(await hint.locator('.cq-tip-row').evaluateAll(rows => rows.map(r => [r.querySelector('.cq-tip-name').textContent, r.querySelector('.cq-tip-val').textContent])),
      [['6.3-astra','占个人估算 57.14%'],['6.2-sol','占个人估算 42.86%']]);
    const tiny = {model:'unknown',inputTokens:1,cachedInputTokens:0,outputTokens:0,totalTokens:1};
    data.interval.group.members[0].models.push(tiny,{...tiny,model:'codex-auto-review'},{...tiny,model:'gpt-6-luna'});
    data.interval.group.combined.models.push(tiny,{...tiny,model:'codex-auto-review'});
    const luna = data.interval.group.combined.models.find(row => row.model==='gpt-6-luna');
    luna.inputTokens++;
    luna.totalTokens++;
    await updateLocalUsage(page,data,id);
    assert.equal(await hint.count(),0);
    assert.equal(await page.locator('.cq-group-drawer :is([data-model=unknown],[data-model=codex-auto-review])').count(),0);
    const segment = track.locator('.cq-group-seg[data-model=gpt-6-luna]');
    assert.equal((await segment.boundingBox()).width,2);
    await segment.hover();
    assert.deepEqual(await hint.locator('.cq-tip-row').evaluateAll(rows => rows.map(r => [r.querySelector('.cq-tip-name').textContent, r.querySelector('.cq-tip-val').textContent])),
      [['6-luna','占个人估算 <0.01%']]);
    await page.evaluate(() => __codexQuotaLocalUsageCleanup());
    assert.equal(await hint.count(),0);
  } finally { await close(page); }
});

test('group legend stays single-line and caps expanded chips and tooltips with 12 models', async () => {
  const page = await pageFor(officialPayload(),{width:300,height:760},{locale:'zh-CN'});
  try {
    await showLocalUsage(page);
    const {range, id} = await localUsageRequest(page), data = localUsagePayload(range);
    const row = (model, millions) => ({model, inputTokens:millions*1e6, cachedInputTokens:0, outputTokens:0, totalTokens:millions*1e6});
    const twelve = [
      row('gpt-6.3-astra', 30), row('gpt-6.2-sol', 22), row('gpt-6.2-astra', 15), row('gpt-6.1-terra', 10),
      row('gpt-6.1-sol', 6), row('gpt-6-luna', 5), row('gpt-6-sol', 4), row('gpt-5.6-terra', 3),
      row('gpt-5.6-luna', 2), row('gpt-5.5-codex', 1.5), row('gpt-5.4-mini', 1), row('gpt-5.3-codex', 0.5),
    ];
    data.reference.models = Object.fromEntries(twelve.map(r => [r.model,1e9]));
    data.interval.group = {enabled:true, members:[
      {memberId:'a',nickname:'Alice',presence:'active',eventCount:6,models:twelve.slice(0,6)},
      {memberId:'b',nickname:'Bob',presence:'online',eventCount:8,models:[twelve[0],...twelve.slice(4)]},
    ], combined:{models:twelve}};
    await updateLocalUsage(page, data, id);
    await page.locator('.cq-group-usage > summary').click();
    await settle(page);
    const legend = page.locator('.cq-group-legend'), more = legend.locator('.cq-group-legend-more');
    const hint = page.locator('#cq-refresh-message[data-cq-breakdown]');
    assert.ok((await legend.boundingBox()).height <= 28);
    assert.equal(await more.isVisible(), true);
    assert.match(await more.textContent(), /^\+(?:9|10)$/);
    await more.hover();
    const moreRows = await hint.locator('.cq-tip-row').count();
    assert.equal(moreRows, 8);
    assert.match(await hint.locator('.cq-tip-row').last().textContent(), /其余 \d+ 个模型/);
    await more.click();
    await settle(page);
    assert.deepEqual(await legend.locator('button:not([hidden])').allTextContents(),
      ['6.3-astra','6.2-sol','6.2-astra','6.1-sol','其他 +8','收起']);
    await legend.locator('.cq-group-legend-other').hover();
    assert.equal(await hint.locator('.cq-tip-row').count(), 8);
    await page.locator('.cq-group-member').nth(1).locator('.cq-group-seg[data-model=__other__]').hover();
    assert.equal(await hint.locator('.cq-tip-row').count(), 7);
    await more.click();
    await settle(page);
    assert.ok((await legend.boundingBox()).height <= 28);
  } finally { await close(page); }
});

test('group legend handles ultra-long names, keeps keyboard focus, survives focus-scroll and avoids narrow bar clipping', async () => {
  const row = (model, millions) => ({model, inputTokens:millions*1e6, cachedInputTokens:0, outputTokens:0, totalTokens:millions*1e6});
  const longModel = 'gpt-6.3-astra-super-long-enterprise-preview-snapshot-2026-12';
  // 1. Single ultra-long model and multi-model ultra-long first name stay single-line at 228px.
  const narrow = await pageFor(officialPayload(),{width:252,height:760},{locale:'zh-CN'});
  try {
    await showLocalUsage(narrow);
    const {range, id} = await localUsageRequest(narrow), data = localUsagePayload(range);
    data.reference.models = {[longModel]:1e9,'gpt-6.2-sol':1e9,'gpt-6.1-terra':1e9};
    data.interval.group = {enabled:true, members:[
      {memberId:'a',nickname:'Alice',presence:'active',eventCount:1,models:[row(longModel,10)]},
    ], combined:{models:[row(longModel,10)]}};
    await updateLocalUsage(narrow, data, id);
    await narrow.locator('.cq-group-usage > summary').click();
    await settle(narrow);
    const legend = narrow.locator('.cq-group-legend'), more = legend.locator('.cq-group-legend-more');
    assert.ok((await legend.boundingBox()).height <= 28, 'single ultra-long model stays 1 line');
    assert.equal(await more.isVisible(), false, 'single ultra-long model does not collapse into +1');
    assert.equal(await legend.locator('button[data-model]:not([hidden])').count(), 1);
    const multi = [row(longModel, 10), row('gpt-6.2-sol', 5), row('gpt-6.1-terra', 3)];
    data.interval.group = {enabled:true, members:[
      {memberId:'a',nickname:'Alice',presence:'active',eventCount:3,models:multi},
    ], combined:{models:multi}};
    await updateLocalUsage(narrow, data, id);
    await settle(narrow);
    assert.ok((await legend.boundingBox()).height <= 28, 'ultra-long first model + +2 stays 1 line');
    assert.equal(await more.isVisible(), true);
    assert.equal(await more.textContent(), '+2');
    const firstBox = await legend.locator('button[data-model]:not([hidden])').first().boundingBox();
    const moreBox = await more.boundingBox();
    assert.ok(Math.abs(firstBox.y - moreBox.y) <= 2, JSON.stringify({firstBox,moreBox}));
    assert.equal(await legend.evaluate(el => el.scrollWidth <= el.clientWidth + 1), true);
  } finally { await close(narrow); }

  // 2. Keyboard expand/collapse and resize preserve focus; short-window Tab auto-scroll preserves tooltip; 1% 5-model bar avoids clipping.
  const page = await pageFor(officialPayload(),{width:300,height:365},{locale:'zh-CN'});
  try {
    await page.evaluate(() => { document.body.style.zoom = '1.25'; document.body.style.height = (innerHeight / 1.25) + 'px'; });
    await showLocalUsage(page);
    const {range, id} = await localUsageRequest(page), data = localUsagePayload(range);
    const five = [row('gpt-6.3-astra',0.2),row('gpt-6.2-sol',0.2),row('gpt-6.2-astra',0.2),row('gpt-6.1-terra',0.2),row('gpt-6-luna',0.2)];
    data.reference.models = Object.fromEntries(five.map(r => [r.model,1e9]));
    const heavy = [row('gpt-6.3-astra',99)];
    data.interval.group = {enabled:true, members:[
      {memberId:'a',nickname:'Heavy',presence:'active',eventCount:1,models:heavy},
      {memberId:'b',nickname:'Light',presence:'online',eventCount:5,models:five},
      {memberId:'c',nickname:'Other',presence:'online',eventCount:1,models:[row('gpt-6.2-sol',1)]},
    ], combined:{models:[row('gpt-6.3-astra',99.2),row('gpt-6.2-sol',1.2),...five.slice(2)]}};
    await updateLocalUsage(page, data, id);
    await page.locator('.cq-group-usage > summary').click();
    await settle(page);
    const more = page.locator('.cq-group-legend-more');
    const hint = page.locator('#cq-refresh-message[data-cq-breakdown]');
    await more.focus();
    assert.equal(await more.evaluate(el => document.activeElement === el), true);
    await page.keyboard.press('Enter');
    await settle(page);
    assert.equal(await more.getAttribute('aria-expanded'), 'true');
    assert.equal(await more.evaluate(el => document.activeElement === el), true, 'focus stays on toggle after Enter expand');
    await page.keyboard.press('Enter');
    await settle(page);
    assert.equal(await more.getAttribute('aria-expanded'), 'false');
    assert.equal(await more.evaluate(el => document.activeElement === el), true, 'focus stays on toggle after Enter collapse');
    await page.setViewportSize({width:270,height:365});
    await settle(page);
    assert.equal(await more.evaluate(el => document.activeElement === el), true, 'focus survives viewport resize');
    // Check low-share 1% member with 5 models has zero clipped segments.
    const lightSegState = await page.locator('.cq-group-member').nth(1).locator('.cq-group-track > i').evaluate(fill => {
      const f = fill.getBoundingClientRect();
      const segs = [...fill.children].map(s => { const r = s.getBoundingClientRect(); return {w:r.width, inside:r.left >= f.left - 0.5 && r.right <= f.right + 0.5}; });
      return {density:fill.dataset.density, gap:getComputedStyle(fill).gap, fillW:f.width, count:segs.length, allPositive:segs.every(s => s.w > 0), allInside:segs.every(s => s.inside)};
    });
    assert.equal(lightSegState.density, 'compact', JSON.stringify(lightSegState));
    assert.equal(lightSegState.gap, '0px');
    assert.equal(lightSegState.count, 5);
    assert.equal(lightSegState.allPositive, true, JSON.stringify(lightSegState));
    assert.equal(lightSegState.allInside, true, JSON.stringify(lightSegState));
    // Check Tab-focusing an off-screen track scrolls container without killing tooltip, while later user scroll dismisses it.
    await page.locator('.cq-local-body').evaluate(el => { el.scrollTop = 0; el.dispatchEvent(new Event('scroll')); });
    await more.focus();
    await page.keyboard.press('Tab');
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))));
    assert.ok(await page.locator('.cq-local-body').evaluate(el => el.scrollTop > 0), 'Tab focus auto-scrolled body');
    assert.equal(await hint.count(), 1, 'tooltip survives focus-induced auto-scroll');
    assert.ok(await page.locator('.cq-group-track').first().getAttribute('aria-describedby'));
    await page.locator('.cq-local-body').evaluate(el => { el.scrollTop += 10; el.dispatchEvent(new Event('scroll')); });
    assert.equal(await hint.count(), 0, 'manual user scroll still dismisses tooltip');
  } finally { await close(page); }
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

async function inSettingsView(locator) {
  assert.ok(await locator.evaluate(fullyVisible), locator + ' must be fully visible before any manual scrolling');
}

test('removal keeps the full target, safe default and member identity across similar names and refresh', async () => {
  for (const compact of [false,true]) {
    const page = await pageFor(officialPayload(), compact ? {width:410,height:260} : {width:1100,height:760});
    try {
      if (compact) await page.evaluate(() => Object.assign(document.body.style,
        {zoom:'1.5',width:(innerWidth/1.5)+'px',height:(innerHeight/1.5)+'px'}));
      await openSync(page);
      const peers = [1,2].map(i=>({memberId:'peer-'+i, presence:'online',
        nickname:'上海办公室研发团队跨部门共享测试组二〇二六年十二月第'+i+'台客户端'}));
      const group = {...syncOn, provider:'relay',groupId:'group',members:[syncSelf,...peers]};
      const scope = {provider:'relay',groupId:'group',selfMemberId:'self'};
      await syncReply(page,{action:'status'},group);
      await page.locator('.cq-sync-admin-fold > summary').click();
      for (const peer of peers) {
        const row=page.locator('.cq-sync-member').filter({hasText:peer.nickname});
        const remove=row.locator(':scope > button');
        await remove.press('Enter');
        const name=row.locator(':scope > span'), cancel=row.getByRole('button',{name:'取消'});
        assert.equal(await name.evaluate(n=>n.scrollWidth<=n.clientWidth+1),true);
        await inSettingsView(name);
        await inSettingsView(cancel);
        assert.equal(await cancel.evaluate(el=>el===document.activeElement),true);
        const accept=row.getByRole('button',{name:new RegExp('确认移出.*'+peer.nickname)});
        assert.equal(await accept.count(),1);
        await inSettingsView(accept);
        await cancel.press('Enter');
        assert.equal(await remove.evaluate(el=>el===document.activeElement),true);
        assert.equal(await page.evaluate(()=>syncCalls.length),0);
      }
      const buttons = page.locator('.cq-sync-member > button');
      await buttons.first().press('Enter');
      await page.evaluate(()=>window.oldConfirm=document.querySelector('.cq-sync-confirm [data-confirm]'));
      await page.locator('[data-action=list_members]').click();
      await syncReply(page,{action:'list_members',...scope},{...group,members:[syncSelf,peers[1]]});
      await page.evaluate(()=>oldConfirm.click());
      assert.equal(await page.evaluate(()=>syncCalls.length),0);
      assert.equal(await page.locator('.cq-sync-confirm').count(),0);
      await buttons.first().press('Enter');
      await page.locator('.cq-sync-confirm [data-confirm]').press('Enter');
      await syncReply(page,{action:'revoke_member',memberId:peers[1].memberId,...scope},{ok:false,errorCode:'SYNC_NETWORK_ERROR'});
      await inSettingsView(page.locator('.cq-sync').getByRole('status'));
      assert.equal(await buttons.first().evaluate(n=>n===document.activeElement),true);
    } finally {await close(page);}
  }
});

test('sync keeps estimate feedback by the choice and preserves drafts and keyboard focus with ten members', async () => {
  const page = await pageFor(officialPayload(),{width:276,height:704});
  try {
    await openSync(page);
    const group={...syncOn,groupId:'group',estimateMode:'rolling',members:[syncSelf,
      ...Array.from({length:9},(_,i)=>({memberId:'peer-'+i,nickname:'Device '+i,presence:'online'}))]};
    await syncReply(page,{action:'status'},group);
    await page.locator('.cq-sync-admin-fold > summary').click();
    const draft=page.locator('[name=sync-new-member]');
    await draft.fill('Planned name');
    const choice=page.locator('[data-estimate=modeldial]');
    const query={action:'set_estimate_mode',estimateMode:'modeldial',groupId:'group',memberId:'self'};
    for (const expanded of [false,true]) {
      if (expanded) {
        await page.locator('.cq-sync-members-toggle').press('Enter');
        assert.equal(await draft.inputValue(),'Planned name');
        assert.equal(await page.locator('.cq-sync-admin-card :focus').count(),1);
      }
      await page.locator('.cq-settings-body').evaluate(n=>n.scrollTop=0);
      await choice.press('Enter');
      await syncReply(page,query,{ok:false,errorCode:'SYNC_NETWORK_ERROR'});
      assert.equal(await page.locator('[data-estimate=rolling]').getAttribute('aria-pressed'),'true');
      const status=page.locator('.cq-sync').getByRole('status');
      assert.match(await status.innerText(),/连接失败/);
      await inSettingsView(status);
      assert.equal(await choice.evaluate(n=>n===document.activeElement),true);
    }
    await choice.press('Enter');
    await syncReply(page,query,{...group,estimateMode:'modeldial'});
    assert.equal(await choice.evaluate(n=>n===document.activeElement),true);
    assert.equal(await choice.getAttribute('aria-pressed'),'true');
    assert.equal(await draft.inputValue(),'Planned name');
    assert.doesNotMatch(await page.locator('.cq-sync').innerText(),/连接失败/);
    await draft.press('Enter');
    await syncReply(page,{action:'create_invite',label:'Planned name'},{ok:false,errorCode:'SYNC_MEMBER_LIMIT'});
    await inSettingsView(page.locator('.cq-sync').getByRole('status'));
    assert.match(await page.locator('.cq-sync').getByRole('status').innerText(),/人数|成员数/);
    assert.equal(await draft.inputValue(),'Planned name');
    await page.locator('.cq-sync-members-toggle').press('Enter');
    assert.equal(await page.locator('.cq-sync-members-toggle:focus').count(),1);
    await page.locator('[data-action=sync_now]').press('Enter');
    await syncReply(page,{action:'sync_now'},{ok:false,errorCode:'SYNC_NETWORK_ERROR'});
    await inSettingsView(page.locator('.cq-sync').getByRole('status'));
    assert.doesNotMatch(await page.locator('.cq-sync').innerText(),/成员数/);
  } finally {await close(page);}
});

test('prior calibration displays separate consecutive runs and exposes every date and the change timing by keyboard', async () => {
  const page=await pageFor(officialPayload(),{width:252,height:720});
  try {
    await openSync(page);
    const dates=['2026-12-28','2026-12-29','2026-12-30','2027-01-01'];
    await syncReply(page,{action:'status'},{...syncOn,estimateMode:'rolling',carriedDates:dates,
      estimateAccuracy:{sampleCount:3,rollingMaePp:.3,modelDialMaePp:.92}});
    const box=page.locator('.cq-sync-estimate');
    assert.match(await box.innerText(),/越小越准/);
    assert.match(await box.innerText(),/2026-12-28.*30[\s\S]*2027-01-01/);
    assert.doesNotMatch(await box.innerText(),/12-29/);
    await box.locator('summary').press('Enter');
    assert.match(await box.innerText(),/今天起生效/);
    for(const date of dates) assert.ok((await box.innerText()).includes(date));
    assert.equal(await box.evaluate(n=>n.scrollWidth<=n.clientWidth+1),true);
  } finally {await close(page);}
});

test('narrow English sync keeps the method name, invite field and member versions readable at 150% zoom', async()=>{
  const page=await fixture.browser.newPage({reducedMotion:'reduce',locale:'en-US',viewport:{width:950,height:800}});
  page.errors=[];page.on('pageerror',e=>page.errors.push(e.message));
  try {
    await page.setContent(fixture.unifiedSidebarShell());
    await page.evaluate(()=>Object.assign(document.body.style,{zoom:'1.5',width:'calc(100vw / 1.5)',height:'calc(100vh / 1.5)'}));
    await fixture.setup(page);
    await openSync(page);
    const nickname='综合设计组办公室测试客户端2026年12月长时间运行台一号';
    const members=[{...syncSelf,clientVersion:'3.7.12',presence:'active'},
      {memberId:'other',nickname,clientVersion:'3.7.12',presence:'online'}];
    await syncReply(page,{action:'status'},{...syncOn,groupId:'g',members,estimateMode:'rolling',
      estimateAccuracy:{sampleCount:3,rollingMaePp:1.07,modelDialMaePp:3.88}});
    await page.locator('.cq-sync-admin-fold > summary').press('Enter');
    for (const width of [288,252]) {
      await page.setViewportSize({width,height:310});
      await settle(page);
      const issues=await page.locator('.cq-sync').evaluate(el=>{
        const bad=[];
        const label=document.createRange();
        label.selectNodeContents(el.querySelector('[data-estimate=modeldial]').firstChild);
        if (label.getClientRects().length!==1) bad.push('ModelDial wraps');
        for(const span of el.querySelectorAll('.cq-sync-member > span')){
          if(span.scrollWidth>span.clientWidth+1) bad.push('member text overflows');
        }
        const input=el.querySelector('[name=sync-new-member]'), style=getComputedStyle(input);
        const ctx=document.createElement('canvas').getContext('2d');ctx.font=style.font;
        if(ctx.measureText(input.placeholder).width+parseFloat(style.paddingLeft)+parseFloat(style.paddingRight)>input.clientWidth+1)
          bad.push('nickname prompt cut off');
        return bad;
      });
      assert.deepEqual(issues,[],String(width));
    }
    const row=page.locator('.cq-sync-member').filter({hasText:nickname});
    await row.getByRole('button',{name:'Remove'}).press('Enter');
    await settle(page);
    await inSettingsView(row.locator(':scope > span'));
    await inSettingsView(row.locator('[data-confirm]'));
    await inSettingsView(row.getByRole('button',{name:'Cancel'}));
    assert.equal(await row.locator('button:focus').innerText(),'Cancel');
  } finally {await close(page);}
});

test('invite clipboard errors reveal the selected code and late failures cannot overwrite a successful retry', async () => {
  const page=await pageFor(officialPayload(),{width:410,height:260});
  try {
    await page.evaluate(()=>{
      Object.assign(document.body.style,{zoom:'1.5',width:(innerWidth/1.5)+'px',height:(innerHeight/1.5)+'px'});
      let copies=0;
      Object.defineProperty(navigator,'clipboard',{value:{writeText:async()=>{
        if (++copies===1) throw new Error('denied');
        if (copies===2) await new Promise((_,reject)=>window.rejectCopy=reject);
      }}});
    });
    await openSync(page);
    await syncReply(page,{action:'status'},syncOn);
    await page.locator('.cq-sync-admin-fold > summary').click();
    await page.locator('[name=sync-new-member]').fill('Peer');
    await page.locator('[name=sync-new-member]').press('Enter');
    const inviteCode='n'.repeat(250);
    await syncReply(page,{action:'create_invite',label:'Peer'},{...syncOn,inviteCode});
    const bar=page.locator('.cq-sync-invite-bar'), status=bar.getByRole('status');
    await inSettingsView(bar);
    assert.match(await status.innerText(),/手动复制/);
    assert.deepEqual(await bar.locator('input').evaluate(n=>[n.selectionStart,n.selectionEnd]),[0,inviteCode.length]);
    await bar.locator('button').press('Enter');
    await bar.locator('button').press('Enter');
    await page.evaluate(()=>rejectCopy(new Error('late')));
    assert.match(await status.innerText(),/已复制/);
  } finally {await close(page);}
});

test('a stale sync window drops its invite and reloads membership without replaying an action', async () => {
  const page = await pageFor(officialPayload(), {width:260,height:720}, {locale:'en-US'});
  try {
    await page.evaluate(() => Object.defineProperty(navigator,'clipboard',{value:{writeText:async()=>{}}}));
    await openSync(page);
    const section = page.locator('.cq-sync');
    const current = {...syncOn,provider:'relay',groupId:'first'};
    const scope = {provider:'relay',groupId:'first',selfMemberId:'self'};
    await syncReply(page,{action:'status'},current);
    await section.locator('.cq-sync-admin-fold > summary').click();
    await section.locator('[name=sync-new-member]').fill('Other');
    await section.getByRole('button',{name:'Invite',exact:true}).click();
    await syncReply(page,{action:'create_invite',label:'Other',...scope},{...current,inviteCode:'old-invite'});
    assert.equal(await section.locator('[name=sync-created-invite]').inputValue(),'old-invite');
    await section.locator('[data-action=sync_now]').click();
    await syncReply(page,{action:'sync_now',...scope},{ok:false,errorCode:'SYNC_ACCOUNT_MISMATCH'});
    assert.equal(await section.locator('[name=sync-created-invite]').count(),0);
    await syncReply(page,{action:'status'},{...current,groupId:'second'});
    assert.equal(await page.evaluate(()=>syncCalls.length),0);
    await section.locator('[data-action=sync_now]').click();
    await syncReply(page,{action:'sync_now',...scope,groupId:'second'},{ok:false,errorCode:'SYNC_PROVIDER_UNSUPPORTED'});
    await syncReply(page,{action:'status'},{ok:false,errorCode:'SYNC_PROVIDER_UNSUPPORTED'});
    assert.match(await section.innerText(), /does not support this sync method/);
    assert.equal(await section.locator('.cq-sync-admin').count(),0);
    assert.equal(await page.evaluate(()=>syncCalls.length),0);
  } finally {await close(page);}
});

test('group estimate choice compares two errors, respects save failures and is owner-only',async()=>{
  for (const locale of ['zh-CN','en-US']) {
    const page=await pageFor(officialPayload(),{width:228,height:720},{locale});
    try {
      await openSync(page);
      const data={...syncOn,groupId:'owner-group',estimateMode:'rolling',
        estimateAccuracy:{sampleCount:3,rollingMaePp:0.125,modelDialMaePp:1.02}};
      await syncReply(page,{action:'status'},data);
      const box=page.locator('.cq-sync-estimate');
      const choice=mode=>box.locator(`button[data-estimate="${mode}"]`);
      assert.equal(await box.locator('button').count(),2);
      assert.equal(await choice('rolling').getAttribute('aria-pressed'),'true');
      assert.match(await choice('rolling').innerText(),/0\.13/);
      assert.match(await choice('modeldial').innerText(),/1\.02/);
      assert.match(await box.innerText(),locale==='zh-CN'?/3 个样本/:/3 samples/);
      assert.equal(await box.getAttribute('data-accuracy-state'),'current');
      assert.equal(await box.evaluate(el=>[el,...el.querySelectorAll('*')].every(n=>n.scrollWidth<=n.clientWidth+1)),true);
      const query={action:'set_estimate_mode',groupId:data.groupId,memberId:data.memberId,estimateMode:'modeldial'};
      await choice('modeldial').click();
      await syncReply(page,query,{ok:false,errorCode:'SYNC_ACCOUNT_MISMATCH'});
      assert.equal(await choice('rolling').getAttribute('aria-pressed'),'true');
      await choice('modeldial').click();
      await syncReply(page,query,{...data,estimateMode:'modeldial',
        estimateAccuracy:{status:'historical',asOf:'2026-12-21',sampleCount:4,rollingMaePp:0.42,modelDialMaePp:1.85}});
      assert.equal(await choice('modeldial').getAttribute('aria-pressed'),'true');
      assert.equal(await box.getAttribute('data-accuracy-state'),'historical');
      assert.match(await choice('rolling').innerText(),/0\.42/);
      assert.match(await choice('modeldial').innerText(),/1\.85/);
      assert.match(await box.innerText(),/2026-12-21/);
      assert.match(await box.innerText(),locale==='zh-CN'?/上次可信.*4 个样本/:/Last valid.*4 samples/);
      assert.equal(await box.evaluate(el=>[el,...el.querySelectorAll('*')].every(n=>n.scrollWidth<=n.clientWidth+1)),true);
      await choice('rolling').click();
      const gaps={carriedDates:["2026-12-22"],members:[syncSelf,{memberId:'peer',nickname:'Peer',
        gapBefore:'2026-12-22T11:20:00Z',gapTraining:29,gapValidation:4}]};
      await syncReply(page,{...query,estimateMode:'rolling'},{...data,...gaps,estimateMode:'rolling',estimateAccuracy:null});
      assert.equal(await choice('rolling').getAttribute('aria-pressed'),'true');
      assert.equal(await box.getAttribute('data-accuracy-state'),'none');
      assert.match(await box.innerText(),/2026-12-22/);
      const rows=page.locator('.cq-sync-member');
      assert.match(await rows.last().textContent(),locale==='zh-CN'?/起点未知.*:20.*训练 29 段、验证 4 段/:/Unknown gap start.*:20.*29 training \/ 4 validation/);
      await page.locator('.cq-sync-admin-fold > summary').click();
      assert.equal(await rows.last().evaluate(el=>el.scrollWidth<=el.clientWidth+1),true);
      await page.locator('.cq-sync [data-action=sync_now]').click();
      await syncReply(page,{action:'sync_now'},{...data,
        estimateAccuracy:{status:'historical',sampleCount:4,rollingMaePp:0.42,modelDialMaePp:1.85}});
      assert.equal(await box.getAttribute('data-accuracy-state'),'none');
      assert.match(await box.innerText(),locale==='zh-CN'?/暂无可比样本/:/No comparable samples/);
      assert.doesNotMatch(await box.innerText(),/0\.00|1\.02|1\.85|2026-12-21/);
      assert.doesNotMatch(await box.innerText(),/2026-12-22/);
      assert.equal(await rows.count(),1);
      await page.locator('.cq-sync [data-action=sync_now]').click();
      await syncReply(page,{action:'sync_now'},{...data,...gaps,role:'member',estimateMode:'modeldial'});
      assert.doesNotMatch(await rows.last().textContent(),/起点未知|Unknown gap|训练|training/);
      assert.equal(await box.locator('button').count(),0);
      assert.match(await box.innerText(),/ModelDial/);
      assert.doesNotMatch(await box.innerText(),/1\.02|1\.85/);
    } finally {await close(page);}
  }
});

test('member estimates use interval coverage and disappear on revocation even if the next read fails', async () => {
  const page = await pageFor();
  try {
    await page.clock.install({time:new Date('2026-12-18T15:01:20Z')});
    await showLocalUsage(page);
    const {range,id} = await localUsageRequest(page);
    const data = localUsagePayload(range,{models:[],eventCount:0});
    const row = data.interval;
    row.account = {status:'ok', usedPercent:8, sampledStartAt:row.start, sampledEndAt:row.end, mergedFromSync:true};
    row.billing = {included:[],credits:[],unknown:[]};
    const models = localUsagePayload(range).models.slice(0,1);
    const peer = {memberId:'peer',nickname:'Peer',isLocal:false,models,eventCount:1,stale:false,
      syncError:'NETWORK',billing:{included:models,credits:[],unknown:[]}};
    row.group = {enabled:true,members:[peer],combined:{models,partial:false,staleMembers:0}};
    await updateLocalUsage(page,data,id);
    const total = page.locator('.cq-member-estimate-total');
    assert.equal(await total.getAttribute('aria-label'),'成员合计 ≈ 1%');
    assert.equal(await page.getByRole('img',{name:'成员合计 ≈ 1%',exact:true}).count(),1);
    models[0].model = 'codex-auto-review';
    await updateLocalUsage(page,data,id);
    assert.equal(await total.innerText(),'≈ 0%');
    const local = await page.locator('.cq-local-primary-estimate').innerText();
    await collapse(page);
    await openSync(page);
    await syncReply(page,{action:'status'},{...syncOn,lastError:'SYNC_AUTH_FAILED'});
    await page.locator('#cq-settings header button').click();
    const fresh = await localUsageRequest(page);
    assert.notEqual(fresh.id,id);
    await updateLocalUsage(page,{errorCode:'TIMEOUT'},fresh.id);
    assert.equal(await page.locator('.cq-group-usage,.cq-account-sampling,.cq-member-estimate-total:visible').count(),0);
    assert.equal(await page.locator('.cq-local-primary-estimate').innerText(),local);
  } finally { await close(page); }
});

test('lost credentials take precedence over a previous incomplete local scan',async()=>{
  const page=await pageFor(officialPayload());
  try {
    await openSync(page);
    await syncReply(page,{action:'status'},{...syncOn,lastError:'SYNC_AUTH_FAILED',syncDetail:'HISTORY'});
    assert.match(await page.locator('.cq-sync [data-cq-warning]').first().innerText(),/密钥无效或已移出/);
  } finally {await close(page);}
});

test('four settings segments fit in both locales and an invited teammate can retry and join', async () => {
  for (const locale of ['zh-CN', 'en-US']) for (const width of [228, 260]) {
    const page = await pageFor(officialPayload(), {width:width+24, height:720}, {locale});
    try {
      await openSync(page);
      assert.equal(await page.locator('.cq-sync-skeleton i').count(), 2);
      await syncReply(page, {action:'status'}, syncOff);
      assert.equal((await geometry(page)).popup.width, Math.min(width, 252));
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
        assert.match(await section.innerText(),locale==='zh-CN'?/额度采样.*在线状态.*登录凭据/:/quota samples.*online status.*login credentials/i);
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
      await syncReply(page, {action:'join_invite',inviteCode:invite}, {...syncOn,role:'member',nickname:'Teammate',billingOmitted:true});
      const warning = locale === 'zh-CN' ? /计费时段同步不完整/ : /Billing periods partially synced/;
      assert.match(await section.innerText(), warning);
      assert.equal(await section.locator('.cq-sync-composer,[name=sync-invite],[data-action=list_members]').count(),0);
      assert.equal(await section.locator('.cq-sync-admin-fold').evaluate(el => el.open), false);
      assert.equal(await section.locator('.cq-sync-more').evaluate(el => el.open), false);
      assert.equal(await section.locator('.cq-sync-member').count(),1);
      const card = section.locator('.cq-sync-card');
      assert.deepEqual(await card.locator(':scope > *').evaluateAll(rows => rows.map(row => row.offsetHeight)), [31,31]);
      assert.equal(await card.locator('[role=switch]').boundingBox().then(box => box.width), 28);
      await section.locator('.cq-sync-more > summary').click();
      assert.equal(await section.locator('[name=sync-nickname]').inputValue(), 'Teammate');
      const nickname = section.locator('[name=sync-nickname]');
      await nickname.fill(' Teammate ');
      await nickname.press('Enter');
      assert.equal(await page.evaluate(() => syncCalls.length),0);
      await section.locator('.cq-sync-more > summary').click();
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
      assert.doesNotMatch(await section.innerText(), warning);
      await section.locator('.cq-sync-admin-fold > summary').click();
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
    assert.equal(await section.getByRole('switch',{name:'Merge official samples'}).count(), 0);
    const saved = {...syncOn,syncIntervalMinutes:5};
    assert.equal(await section.locator('[name=sync-interval]').inputValue(), '5');
    await section.locator('[name=sync-interval]').selectOption('15');
    saved.syncIntervalMinutes = 15;
    await syncReply(page, {action:'update_settings',enabled:true,nickname:'Owner',syncIntervalMinutes:15}, saved);
    assert.equal(await section.locator('[name=sync-interval]').inputValue(), '15');
    await section.locator('[name=sync-nickname]').fill('Host');
    await section.locator('[name=sync-nickname]').press('Enter');
    saved.nickname = 'Host';
    await syncReply(page, {action:'update_settings',enabled:true,nickname:'Host',syncIntervalMinutes:15}, saved);
    await click('Sync');
    await syncReply(page, {action:'sync_now'}, {...saved,lastError:'SYNC_DISABLED'});
    assert.match(await section.innerText(), /Sync is off/);
    await click('Sync');
    await syncReply(page, {action:'sync_now'}, {ok:false,errorCode:'LOCAL_USAGE_UNAVAILABLE'});
    assert.match(await section.innerText(), /Local logs unavailable\. Previous usage retained\./);
    await click('Sync');
    await syncReply(page, {action:'sync_now'}, {...saved,historyError:'HISTORY_READ_FAILED'});
    assert.match(await section.innerText(), /Official quota history unavailable\. Usage can still sync\./);
    assert.equal(await section.locator('.cq-sync-dot[data-state=on]').count(),1);
    await click('Sync');
    await syncReply(page, {action:'sync_now'}, {...saved,lastError:'private server detail'});
    assert.match(await section.innerText(), /Sync failed/);
    assert.doesNotMatch(await section.innerText(), /private server detail/);
    await section.locator('[name=sync-nickname]').fill('Host Two');
    await section.locator('[name=sync-nickname]').blur();
    saved.nickname = 'Host Two';
    await syncReply(page, {action:'update_settings',enabled:true,nickname:'Host Two',syncIntervalMinutes:15}, saved);
    const fold=section.locator('.cq-sync-admin-fold');
    assert.equal(await fold.evaluate(el=>el.open),false);
    await fold.locator('summary').click();
    assert.equal(await fold.evaluate(el=>el.open),true);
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
    assert.equal(await fold.locator('summary > span').innerText(), 'Members (2)');
    assert.equal(await section.locator('.cq-sync-admin-card .cq-mini-tag').innerText(), 'You');
    assert.equal(await section.evaluate(el => [el,...el.querySelectorAll('*')].filter(n => n.clientWidth && n.tagName !== 'INPUT')
      .every(n => n.scrollWidth <= n.clientWidth)), true);
    await fold.locator('summary').click();
    assert.equal(await section.locator('.cq-sync-admin-card').isVisible(),false);
    await click('Refresh members');
    assert.equal(await fold.evaluate(el=>el.open),false);
    await syncReply(page, {action:'list_members'}, members);
    assert.equal(await fold.evaluate(el=>el.open),false);
    await fold.locator('summary').click();
    await section.getByRole('button',{name:'Remove',exact:true}).dblclick();
    assert.equal(await page.evaluate(()=>syncCalls.length),0);
    if(await section.locator('.cq-sync-confirm').count())await click('Cancel');
    await click('Remove');
    assert.equal(await page.evaluate(() => syncCalls.length), 0);
    await click('Cancel');
    await click('Remove');
    assert.match(await section.locator('.cq-sync-confirm').innerText(), /Includes verified prior IDs/);
    await click('Confirm removal of Peer');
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
    assert.match(await more.innerText(),/new invite code/);
    await click('Cancel');
    await click('Leave group');
    await click('Leave group');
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
      {memberId:'peer-online',nickname:'Peer Online',clientVersion:'3.4.1',syncError:'HISTORY',isLocal:false,updatedAt:new Date().toISOString(),presence:'online'},
      {memberId:'peer-offline',nickname:'Peer Offline',isLocal:false,updatedAt:new Date(Date.now()-3600000).toISOString(),presence:'offline'},
      {memberId:'peer-unknown',nickname:'Peer Unknown',isLocal:false,updatedAt:new Date().toISOString(),presence:'unknown'}
    ]});
    assert.equal(await page.locator('.cq-sync-member .cq-presence-dot[data-presence=active]').count(),1);
    assert.equal(await page.locator('.cq-sync-member .cq-presence-dot[data-presence=online]').count(),1);
    assert.equal(await page.locator('.cq-sync-member .cq-presence-dot[data-presence=offline]').count(),1);
    const fault = page.locator('.cq-sync-member').filter({hasText:'Peer Online'});
    assert.match(await fault.textContent(),/v3\.4\.1/);
    assert.equal(await fault.locator('small[data-cq-warning]').textContent(),'Sync error');
    assert.match(await fault.locator('small').getAttribute('title'),/History mismatch/);
    assert.equal(await page.locator('.cq-sync-member small').last().textContent(),'Unknown');
    assert.ok(await page.locator('.cq-sync').evaluate(el => el.scrollWidth <= el.clientWidth));
    const section = page.locator('.cq-sync'), more = section.locator('.cq-sync-more');
    await more.locator('summary').click();
    assert.equal(await more.locator(':scope > .cq-local-detail-body').isVisible(), true);
    await section.locator('.cq-sync-admin-fold > summary').click();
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
    await syncReply(page,{action:'list_members'},{ok:false,errorCode:'SYNC_AUTH_FAILED'});
    assert.equal(await section.locator('.cq-sync-admin').count(),0);
    assert.match(await section.innerText(),/Invalid key or removed/);
    assert.equal(await section.locator('.cq-sync-leave').count(),1);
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
    assert.equal(await page.locator('.cq-sync-admin-fold').evaluate(el => el.open), false);
    await page.locator('.cq-sync-admin-fold > summary').click();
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
    await page.locator('.cq-sync-more > summary').click();
    const cadence = page.locator('[name=sync-interval]');
    assert.equal(await cadence.inputValue(), '5');
    await cadence.selectOption('30');
    const cadenceTimedOut = await page.evaluate(() => syncCalls.shift());
    assert.deepEqual(cadenceTimedOut.query, {action:'update_settings', enabled:true, nickname:'Owner', syncIntervalMinutes:30});
    await page.clock.fastForward(20001);
    assert.equal(await cadence.inputValue(), '5');
    await enabled.click();
    assert.equal(await enabled.isChecked(),true);
    assert.equal(await page.evaluate(()=>syncCalls.length),0);
    const warning=page.locator('.cq-sync-card .cq-sync-confirm');
    assert.match(await warning.innerText(),/Pausing stops uploads/);
    await warning.getByText('Cancel').click();
    assert.equal(await warning.count(),0);
    assert.equal(await page.evaluate(()=>syncCalls.length),0);
    await enabled.click();
    await warning.getByText('Turn off').click();
    const timedOut = await page.evaluate(() => syncCalls.shift());
    assert.deepEqual(timedOut.query, {action:'update_settings', enabled:false, nickname:'Owner', syncIntervalMinutes:5});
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
test('open members refresh cached presence without changing applied dates or polling while collapsed', async () => {
  const page = await pageFor(officialPayload(), undefined, {timezoneId:'Asia/Shanghai'});
  try {
    // Several refresh ticks must stay on the same day, even when the suite runs near midnight.
    const now = Date.parse('2026-12-24T12:00:00+08:00');
    await page.clock.install({time:new Date(now)});
    await showLocalUsage(page);
    const {range, id} = await localUsageRequest(page), data = localUsagePayload(range);
    const peer = {nickname:'Peer', memberId:'other', models:data.models, eventCount:3, presence:'offline',
      lastSeenAt:new Date(now-1200000).toISOString(), updatedAt:new Date(now-3600000).toISOString()};
    data.interval.account = {status:'ok', usedPercent:2.75, sampledStartAt:range.intervalStart, sampledEndAt:range.intervalEnd};
    data.interval.group = {enabled:true, members:[peer], combined:{models:data.models, eventCount:3}};
    await updateLocalUsage(page, data, id);
    const fold = page.locator('.cq-group-usage');
    await fold.locator('summary').click();
    await settle(page);
    assert.match(await fold.locator('.cq-group-meta > span').last().getAttribute('title'), /最后在线 20分钟前 · 用量更新 1小时前/);
    await page.evaluate(() => {
      const info = console.info;
      globalThis.cacheQueries = [];
      console.info = (...args) => {
        if (args[0] === '__codexQuotaLocalUsageRequest__') cacheQueries.push(JSON.parse(args[2]));
        info(...args);
      };
    });
    await page.clock.fastForward(60001);
    const refreshed = await localUsageRequest(page);
    assert.deepEqual(await page.evaluate(()=>cacheQueries), [{...range,cacheOnly:true,membersOpen:true}]);
    assert.deepEqual(refreshed.range,range);
    const key = fold.locator('.cq-group-legend button[data-model]:visible').first();
    await key.focus();
    const model = await key.getAttribute('data-model');
    peer.presence = 'active';
    peer.usageThrough = new Date(await page.evaluate(()=>Date.now())).toISOString();
    const {start,end,group} = data.interval;
    group.historyError = 'HISTORY_CORRUPT';
    await updateLocalUsage(page, {interval:{start,end,group}}, refreshed.id);
    assert.match(await fold.innerText(),/官方额度历史暂不可用，用量仍可同步/);
    delete group.historyError;
    assert.match(await fold.innerText(),/运行中/);
    assert.match(await fold.locator('.cq-group-meta > span').last().getAttribute('title'), /用量核对至 刚刚/);
    delete peer.usageThrough;
    assert.equal(await page.evaluate(() => document.activeElement.dataset.model), model);
    await fold.locator('summary').click();
    await settle(page);
    await page.clock.fastForward(61000);
    assert.equal(await page.evaluate(()=>cacheQueries.length),2);
    assert.equal(await page.evaluate(()=>cacheQueries.at(-1).membersOpen),false);
    await fold.locator('summary').click();
    await settle(page);
    await page.clock.fastForward(61000);
    assert.equal(await page.evaluate(()=>cacheQueries.length),3);
    assert.equal(await page.evaluate(()=>cacheQueries.at(-1).membersOpen),true);
    await page.locator('[data-period=custom]').click();
    await settle(page);
    await page.clock.fastForward(61000);
    assert.equal(await page.evaluate(()=>cacheQueries.length),3);
    await page.locator('[data-period=custom]').click();
    await settle(page);
    await page.clock.fastForward(61000);
    assert.equal(await page.evaluate(()=>cacheQueries.length),4);
    await fold.locator('.cq-group-track').focus();
    peer.presence = 'unknown';
    group.lastError = 'SYNC_NETWORK_ERROR';
    await updateLocalUsage(page, {interval:{start,end,group}}, (await localUsageRequest(page)).id);
    assert.equal(await page.evaluate(() => document.activeElement.querySelector('i')?.dataset.member), 'other');
    assert.match(await fold.locator('summary').getAttribute('title'), /1 台状态未知/);
    const status = fold.locator('.cq-group-meta > span').last();
    assert.equal(await status.innerText(),'状态未知');
    assert.match(await status.getAttribute('title'), /状态未知 · 最后在线 .* · 用量更新/);
    assert.match(await fold.innerText(),/同步失败，显示缓存/);
    assert.doesNotMatch(await fold.innerText(),/官方额度历史暂不可用/);
    await page.clock.fastForward(61000);
    group.lastError = 'UPLOAD_PENDING';
    await updateLocalUsage(page, {interval:{start,end,group}}, (await localUsageRequest(page)).id);
    assert.match(await fold.innerText(),/本机用量待上传/);
    assert.doesNotMatch(await fold.innerText(),/同步失败，显示缓存/);
    await page.clock.fastForward(61000);
    group.lastError = 'LOCAL_USAGE_UNAVAILABLE';
    peer.presence = 'active';
    await updateLocalUsage(page, {interval:{start,end,group}}, (await localUsageRequest(page)).id);
    assert.match(await fold.innerText(),/本机日志暂时无法读取/);
    assert.doesNotMatch(await fold.innerText(),/同步失败，显示缓存/);
    assert.equal(await status.innerText(),'运行中');
    await page.clock.fastForward(61000);
    const memberId=(await localUsageRequest(page)).id;
    await updateLocalUsage(page, {refreshInterval:true}, memberId);
    const rolledQuery = await page.evaluate(()=>cacheQueries.at(-1));
    assert.equal(rolledQuery.skipSync, true);
    assert.equal(rolledQuery.intervalStart, range.intervalStart);
    assert.ok(Date.parse(rolledQuery.intervalEnd) > Date.parse(range.intervalEnd));
    const rebuiltReq = await localUsageRequest(page);
    const rebuilt = rebuiltReq.id;
    assert.notEqual(rebuilt,memberId);
    await updateLocalUsage(page, {refreshInterval:true}, memberId);
    assert.equal((await localUsageRequest(page)).id,rebuilt);
    const rolledData = localUsagePayload(rebuiltReq.range, {models:data.models});
    rolledData.interval.account = {status:'ok',usedPercent:2.75,sampledStartAt:rebuiltReq.range.intervalStart,sampledEndAt:rebuiltReq.range.intervalEnd};
    rolledData.interval.billing = peer.billing = {included:[],credits:data.models,unknown:[]};
    rolledData.interval.group = group;
    await updateLocalUsage(page,rolledData,rebuilt);
    assert.equal(await fold.locator('.cq-group-member .cq-member-billing').innerText(),'Credits');
    assert.equal(await page.locator('.cq-billing-account,.cq-billing-paid').count(),0);
    await page.clock.fastForward(61000);
    await updateLocalUsage(page, {interval:{start:rebuiltReq.range.intervalStart,end:rebuiltReq.range.intervalEnd}}, (await localUsageRequest(page)).id);
    assert.equal(await fold.count(),0);
    assert.equal(await page.locator('.cq-account-sampling').count(),1);
    assert.equal(await page.locator('.cq-local-refresh:focus').count(),1);
    assert.equal(await page.locator('.cq-local-usage-details').count(),1);
    const beforeIdle = await page.evaluate(()=>cacheQueries.length);
    assert.equal(beforeIdle,9);
    await page.clock.fastForward(61000);
    assert.equal(await page.evaluate(()=>cacheQueries.length),beforeIdle + 1);
    assert.equal(await page.evaluate(()=>cacheQueries.at(-1).membersOpen),false);
  } finally { await close(page); }
});

test('an open member list rolls Today to local midnight when the interval is refreshed overnight', async () => {
  const page = await pageFor(officialPayload(), undefined, {timezoneId:'Asia/Shanghai'});
  try {
    await page.clock.install({time:new Date('2026-12-24T23:59:30+08:00')});
    await showLocalUsage(page);
    const {range,id} = await localUsageRequest(page), data = localUsagePayload(range);
    const peer = {nickname:'Peer',memberId:'other',models:data.models,eventCount:3,presence:'online'};
    data.interval.group = {enabled:true,members:[peer],combined:{models:data.models,eventCount:3}};
    await updateLocalUsage(page,data,id);
    await page.locator('.cq-group-usage > summary').click();
    await page.clock.fastForward(60001);
    const check = await localUsageRequest(page);
    assert.deepEqual(check.range,range);
    await updateLocalUsage(page,{refreshInterval:true},check.id);
    const rolled = await localUsageRequest(page);
    assert.equal(rolled.range.intervalStart,'2026-12-24T16:00:00.000Z');
    assert.deepEqual([rolled.range.start,rolled.range.end],['2026-12-25','2026-12-25']);
  } finally { await close(page); }
});

test('paused or revoked sync removes cached members even when a stale member list is attached', async () => {
  const page = await pageFor();
  try {
    await page.clock.install();
    await showLocalUsage(page);
    for (const change of [{enabled:false},{lastError:'SYNC_AUTH_FAILED'}]) {
      const {range,id} = await localUsageRequest(page), data = localUsagePayload(range);
      data.interval.account = {status:'ok',usedPercent:2.75,sampledStartAt:range.intervalStart,sampledEndAt:range.intervalEnd,mergedFromSync:true};
      const peer = {nickname:'Peer',memberId:'other',models:data.models,eventCount:3,presence:'active'};
      data.interval.group = {enabled:true,members:[peer],combined:{models:data.models,eventCount:3}};
      await updateLocalUsage(page,data,id);
      assert.equal(await page.locator('.cq-account-sampling').count(),1);
      await page.locator('.cq-group-usage summary').click();
      await settle(page);
      await page.clock.fastForward(61000);
      Object.assign(data.interval.group,change);
      await updateLocalUsage(page,{interval:data.interval},(await localUsageRequest(page)).id);
      assert.equal(await page.locator('.cq-group-usage').count(),0);
      assert.equal(await page.locator('.cq-account-sampling').count(),0);
      await page.locator('.cq-local-refresh').click();
    }
  } finally { await close(page); }
});
