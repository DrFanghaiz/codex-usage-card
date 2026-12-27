const assert = require('node:assert/strict');
const {test} = require('node:test');
const {createRuntimeFixture} = require('./_fixture.cjs');

const {
  officialPayload, settle, update, open, collapse, close, localUsagePayload,
  localUsageRequest, showLocalUsage, updateLocalUsage, applyCustom, pageFor, sharedPages,
} = createRuntimeFixture();

const makeModel = (tokens, model = 'gpt-6.3-astra') => ({
  model, inputTokens: tokens, cachedInputTokens: tokens, outputTokens: 0, totalTokens: tokens,
});

test('usage details breakdown sums strictly to total tokens and member rows label credits, pending and mixed splits in both locales', async () => {
  for (const locale of ['zh-CN', 'en-US']) {
    for (const width of [228, 252]) {
      const page = await pageFor(officialPayload(), {width: width + 24, height: 850}, {locale});
      try {
        const zh = locale === 'zh-CN';
        await page.clock.install({time: new Date('2026-12-24T10:46:00Z')});
        await showLocalUsage(page);
        const {range, id} = await localUsageRequest(page);
        const end = Math.floor(Date.parse(range.intervalEnd) / 1000);

        // 1. Observed real-world Credits + Pending batch (total 7,015,951 = 5,491,238 credits + 1,524,713 pending, 0 plan, 0 exempt).
        const data = localUsagePayload(range, {models: [makeModel(7015951)]});
        data.reference.apiModels = {'gpt-6.3-astra': 40};
        const selfSplit = {included: [], credits: [makeModel(5491238)], unknown: [makeModel(1524713)]};
        const pureCreditsMember = {
          memberId: 'peer-credits', nickname: 'PeerCredits', isLocal: false, presence: 'online', eventCount: 2,
          models: [makeModel(2000000)], billing: {included: [], credits: [makeModel(2000000)], unknown: []},
        };
        const purePendingMember = {
          memberId: 'peer-pending', nickname: 'PeerPending', isLocal: false, presence: 'online', eventCount: 1,
          models: [makeModel(3000000)], billing: {included: [], credits: [], unknown: [makeModel(3000000)]},
        };
        const mixedMember = {
          memberId: 'peer-mixed', nickname: 'PeerMixed', isLocal: false, presence: 'active', eventCount: 4,
          boundaryIncludedTokens: 50000,
          models: [makeModel(2500000), makeModel(500000, 'codex-auto-review')],
          billing: {
            included: [makeModel(1000000), makeModel(500000, 'codex-auto-review')],
            credits: [makeModel(1000000)],
            unknown: [makeModel(500000)],
          },
        };
        const selfMember = {
          memberId: 'self', nickname: 'Self', isLocal: true, presence: 'active', eventCount: 3,
          models: data.models, billing: selfSplit,
        };
        data.interval.billing = {
          ...selfSplit, firstAt: end - 120, lastAt: end - 14, balanceDrop: 30, state: 'credits', stateAt: end - 4, partial: true,
        };
        data.interval.group = {
          enabled: true,
          members: [selfMember, pureCreditsMember, purePendingMember, mixedMember],
          combined: {models: [makeModel(14515951), makeModel(500000, 'codex-auto-review')], eventCount: 10},
        };
        await updateLocalUsage(page, data, id);

        // Card header shows Credits badge, token headline, Account Credits with Partial, and NO meaningless plan %.
        assert.equal(await page.locator('.cq-local-recent-account').innerText(), 'Credits');
        assert.match(await page.locator('.cq-local-primary-estimate').textContent(), /^7\.02M\s*tokens$/);
        assert.equal(await page.locator('.cq-local-billing .cq-billing-plan').count(), 0);
        assert.equal(await page.locator('.cq-weekly-basis').count(), 0);
        assert.equal(await page.locator('.cq-billing-paid').count(), 0);
        const balance = page.locator('.cq-billing-account');
        assert.equal(await balance.locator('strong').innerText(), '−30');
        assert.equal(await balance.locator('.cq-mini-tag').innerText(), zh ? '部分' : 'Partial');

        // Open Usage Details: verify breakdown rows (credits + pending only, zero rows omitted, no duplicates, strict raw sum).
        await page.locator('.cq-local-usage-details > summary').click();
        await settle(page);
        const rows = await page.locator('.cq-local-usage-details .cq-billing-breakdown .cq-billing-detail').evaluateAll(els =>
          els.map(el => ({phase: el.dataset.billingPhase, tokens: Number(el.dataset.tokens), text: el.innerText.trim()}))
        );
        assert.deepEqual(rows.map(r => r.phase), ['credits', 'pending']);
        assert.equal(rows.reduce((sum, r) => sum + r.tokens, 0), 7015951);
        assert.match(rows[0].text, /Credits\s*5\.49M tokens/);
        assert.match(rows[1].text, zh ? /待确认\s*1\.52M tokens/ : /Pending\s*1\.52M tokens/);
        assert.equal(await page.locator('.cq-local-usage-details .cq-billing-pending').count(), 1, 'no duplicate pending rows');

        // Open Members: verify explicit labels for pure Credits, pure Pending, Credits+Pending, and mixed Plan+Credits+Pending+Exempt.
        await page.locator('.cq-group-usage > summary').click();
        await settle(page);
        const memberByName = name => page.locator('.cq-group-member').filter({hasText: name});

        // Member rows keep phase amounts available on demand, without a second breakdown below the bar.
        const selfRow = memberByName('Self');
        assert.match(await selfRow.locator('.cq-member-billing').innerText(), zh ? /Credits.*待确认/ : /Credits.*Pending/);
        assert.doesNotMatch(await selfRow.innerText(), /5\.49M|1\.52M/);
        const selfBreakdown = await selfRow.locator('.cq-member-billing').getAttribute('title');
        assert.match(selfBreakdown, /Credits 5\.49M/);
        assert.match(selfBreakdown, zh ? /待确认 1\.52M/ : /Pending 1\.52M/);

        // Pure Credits member: explicitly labeled Credits (never blank, never .cq-billing-paid).
        const creditsRow = memberByName('PeerCredits');
        assert.equal(await creditsRow.locator('.cq-member-billing').innerText(), 'Credits');

        // Pure Pending member: explicitly labeled 待确认 / Pending (never bare '3M tokens').
        const pendingRow = memberByName('PeerPending');
        assert.equal(await pendingRow.locator('.cq-member-billing').innerText(), zh ? '待确认' : 'Pending');
        assert.doesNotMatch(await pendingRow.locator('.cq-member-billing').innerText(), /^3M tokens$/);

        // The estimate and interval warning remain visible. All four phases are described on hover.
        const mixedRow = memberByName('PeerMixed');
        const mixedAmount = mixedRow.locator('.cq-member-billing');
        assert.equal(await mixedAmount.innerText(), '1%');
        assert.equal(await mixedRow.locator('.cq-member-name .cq-mini-tag').innerText(), zh ? '部分' : 'Partial');
        assert.doesNotMatch(await mixedRow.innerText(), /套餐|免计费|待确认|Plan|Exempt|Pending|Credits|≈/);
        const description = await mixedAmount.getAttribute('title');
        assert.match(description, zh ? /套餐内 1M tokens · Credits 1M tokens · 待确认 500K tokens · 免计费 500K tokens/
          : /Plan 1M tokens · Credits 1M tokens · Pending 500K tokens · Exempt 500K tokens/);
        assert.equal(await mixedAmount.getAttribute('aria-description'), description);
        assert.equal(await page.locator('.cq-group-member .cq-member-breakdown').count(), 0);
        assert.equal(await page.locator('.cq-local-result').evaluate(el => el.scrollWidth <= el.clientWidth), true, `no horizontal overflow at width=${width}`);

        // 2. Balance arrives: entire 7,015,951 moves to Credits -> Details shows only Credits, Self member shows pure Credits!
        const fullCredits = {included: [], credits: [makeModel(7015951)], unknown: []};
        data.interval.billing = {...fullCredits, firstAt: end - 120, lastAt: end, balanceDrop: 50, state: 'credits', stateAt: end, partial: false};
        selfMember.billing = fullCredits;
        await updateLocalUsage(page, data, id);
        const rowsAfter = await page.locator('.cq-local-usage-details .cq-billing-breakdown .cq-billing-detail').evaluateAll(els =>
          els.map(el => ({phase: el.dataset.billingPhase, tokens: Number(el.dataset.tokens)}))
        );
        assert.deepEqual(rowsAfter, [{phase: 'credits', tokens: 7015951}]);
        assert.equal(await selfRow.locator('.cq-member-billing').innerText(), 'Credits');
        assert.doesNotMatch(await selfRow.locator('.cq-member-billing').getAttribute('title'), /待确认|Pending/);

        // 3. Mixed local day (Plan + Credits + Pending + Exempt): keeps Plan estimate on card + all 4 rows in Details!
        const mixedLocalModels = [makeModel(2500000), makeModel(500000, 'codex-auto-review')];
        const mixedLocalSplit = {
          included: [makeModel(1000000), makeModel(500000, 'codex-auto-review')],
          credits: [makeModel(1000000)],
          unknown: [makeModel(500000)],
        };
        const mixedData = localUsagePayload(range, {models: mixedLocalModels});
        mixedData.reference.apiModels = {'gpt-6.3-astra': 40};
        mixedData.interval.billing = {...mixedLocalSplit, firstAt: end - 60, lastAt: end, balanceDrop: 12, state: 'capped', stateAt: end};
        await updateLocalUsage(page, mixedData, id);
        assert.equal(await page.locator('.cq-local-recent-account').innerText(), zh ? '已达限额' : 'Limit reached');
        assert.equal(await page.locator('.cq-local-billing .cq-billing-plan strong').innerText(), '≈ 1%');
        const mixedDetails = await page.locator('.cq-local-usage-details .cq-billing-breakdown .cq-billing-detail').evaluateAll(els =>
          els.map(el => ({phase: el.dataset.billingPhase, tokens: Number(el.dataset.tokens)}))
        );
        assert.deepEqual(mixedDetails, [
          {phase: 'plan', tokens: 1000000},
          {phase: 'credits', tokens: 1000000},
          {phase: 'pending', tokens: 500000},
          {phase: 'exempt', tokens: 500000},
        ]);
        assert.equal(mixedDetails.reduce((s, r) => s + r.tokens, 0), 3000000);

        // 4. Legacy response without member.billing stays compatible!
        const legacyData = localUsagePayload(range, {models: [makeModel(1000000)]});
        legacyData.reference.apiModels = {'gpt-6.3-astra': 40};
        legacyData.interval.group = {
          enabled: true,
          members: [{memberId: 'legacy', nickname: 'Legacy', isLocal: false, presence: 'online', eventCount: 1, models: legacyData.models}],
          combined: {models: legacyData.models, eventCount: 1},
        };
        await updateLocalUsage(page, legacyData, id);
        await page.locator('.cq-group-usage > summary').click();
        await settle(page);
        assert.equal(await page.locator('.cq-group-member .cq-group-heading strong').innerText(), '1%');
      } finally { await close(page); }
    }
  }
});

test('collapsed-members 60s lightweight refresh rolls auto intervals, keeps custom fixed, preserves fold/focus and handles races', async () => {
  const page = await pageFor(officialPayload(), {width: 420, height: 850}, {timezoneId: 'Asia/Shanghai'});
  try {
    await page.clock.install({time: new Date('2026-12-24T10:46:00Z')});
    await page.evaluate(() => {
      globalThis.__usageReqs = [];
      globalThis.__officialReqs = 0;
      const info = console.info;
      console.info = (...args) => {
        if (args[0] === '__codexQuotaLocalUsageRequest__') globalThis.__usageReqs.push({id: args[1], range: JSON.parse(args[2])});
        if (args[0] === '__codexQuotaOfficialRequest__') globalThis.__officialReqs++;
        info.apply(console, args);
      };
    });

    await showLocalUsage(page);
    // Switch to Last 10 minutes ('hour'), single-user (no group) so members are absent/collapsed.
    await page.locator('[data-period=hour]').click();
    const initial = await localUsageRequest(page);
    await updateLocalUsage(page, localUsagePayload(initial.range), initial.id);

    // Open Usage Details and focus its summary to verify fold + focus preservation across refresh!
    const detailsSummary = page.locator('.cq-local-usage-details > summary');
    await detailsSummary.click();
    await detailsSummary.focus();
    await settle(page);

    // 1. After 60s with NO members open, lightweight check fires with cacheOnly=true, membersOpen=false and ZERO official requests!
    await page.clock.fastForward(60001);
    const reqs1 = await page.evaluate(() => globalThis.__usageReqs);
    const check1 = reqs1.at(-1);
    assert.equal(check1.range.cacheOnly, true);
    assert.equal(check1.range.membersOpen, false);
    assert.equal(await page.evaluate(() => globalThis.__officialReqs), 0, 'lightweight check must not issue official quota requests');

    // 2. Unchanged reply -> NO full recompute, fold & focus preserved!
    const countBeforeUnchanged = reqs1.length;
    await updateLocalUsage(page, {unchanged: true}, check1.id);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), countBeforeUnchanged);
    assert.equal(await page.locator('.cq-local-usage-details').evaluate(el => el.open), true);
    assert.equal(await detailsSummary.evaluate(el => el === document.activeElement), true);

    // 3. Next 60s tick returns refreshInterval:true -> auto 'hour' rolls BOTH intervalStart and intervalEnd forward!
    await page.clock.fastForward(60001);
    const check2 = await page.evaluate(() => globalThis.__usageReqs.at(-1));
    assert.equal(check2.range.cacheOnly, true);
    await updateLocalUsage(page, {refreshInterval: true}, check2.id);
    const rolled = await page.evaluate(() => globalThis.__usageReqs.at(-1));
    assert.equal(rolled.range.skipSync, true);
    assert.equal(rolled.range.cacheOnly, undefined);
    assert.ok(Date.parse(rolled.range.intervalEnd) > Date.parse(initial.range.intervalEnd), 'auto hour intervalEnd rolled forward');
    assert.ok(Date.parse(rolled.range.intervalStart) > Date.parse(initial.range.intervalStart), 'auto hour intervalStart rolled forward');
    assert.equal(Date.parse(rolled.range.intervalEnd) - Date.parse(rolled.range.intervalStart), 600000);

    // Complete rolled reply -> Usage Details stays open and summary retains focus!
    await updateLocalUsage(page, localUsagePayload(rolled.range), rolled.id);
    assert.equal(await page.locator('.cq-local-usage-details').evaluate(el => el.open), true, 'details fold preserved across refresh');
    assert.equal(await page.locator('.cq-local-usage-details > summary').evaluate(el => el === document.activeElement), true, 'summary focus preserved across refresh');

    // 4. Stale async check reply arriving after a newer manual refresh is discarded!
    await page.clock.fastForward(60001);
    const staleCheck = await page.evaluate(() => globalThis.__usageReqs.at(-1));
    await page.locator('.cq-local-refresh').click();
    const manual = await page.evaluate(() => globalThis.__usageReqs.at(-1));
    await updateLocalUsage(page, {refreshInterval: true}, staleCheck.id);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.at(-1).id), manual.id, 'stale cacheOnly reply ignored');
    await updateLocalUsage(page, localUsagePayload(manual.range), manual.id);

    // 5. Custom fixed interval: 60s check runs, refreshInterval:true MUST keep EXACT fixed start/end without drifting!
    const custom = await applyCustom(page, '2026-12-20 08:00:00', '2026-12-20 09:00:00');
    assert.equal(custom.range.period, 'custom', 'Helper must not expire a historical selection by wall clock');
    await updateLocalUsage(page, localUsagePayload(custom.range), custom.id);
    await page.clock.fastForward(60001);
    const customCheck = await page.evaluate(() => globalThis.__usageReqs.at(-1));
    assert.equal(customCheck.range.cacheOnly, true);
    assert.equal(customCheck.range.membersOpen, false);
    await updateLocalUsage(page, {refreshInterval: true}, customCheck.id);
    const customRecomputed = await page.evaluate(() => globalThis.__usageReqs.at(-1));
    assert.equal(customRecomputed.range.period, 'custom');
    assert.equal(customRecomputed.range.skipSync, true);
    assert.equal(customRecomputed.range.intervalStart, custom.range.intervalStart, 'custom start must not drift');
    assert.equal(customRecomputed.range.intervalEnd, custom.range.intervalEnd, 'custom end must not drift');
    await updateLocalUsage(page, localUsagePayload(customRecomputed.range), customRecomputed.id);

    // 6. Close popover -> NO polling while closed; reopen -> resumes cleanly.
    await collapse(page);
    const countClosed = await page.evaluate(() => globalThis.__usageReqs.length);
    await page.clock.fastForward(125000);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), countClosed, 'no lightweight checks while popover closed');
    await open(page);
    await page.clock.fastForward(60001);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), countClosed + 1, 'lightweight check resumes after reopen');

    // 6b. Entering Settings pauses lightweight checks; returning resumes cleanly.
    await page.locator('.cq-settings-button').click();
    await settle(page);
    const countSettings = await page.evaluate(() => globalThis.__usageReqs.length);
    await page.clock.fastForward(125000);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), countSettings, 'no lightweight checks while Settings pane is active');
    await page.locator('#cq-settings header button').click();
    await settle(page);
    await page.clock.fastForward(60001);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), countSettings + 1, 'lightweight check resumes after returning from Settings');

    // 6c. Same-deadline official weekly progress drop triggers immediate refresh on auto period (custom stays unaffected).
    await page.locator('[data-period=hour]').click();
    const hourReq = await localUsageRequest(page);
    await updateLocalUsage(page, localUsagePayload(hourReq.range), hourReq.id);
    const cappedOfficial = officialPayload();
    cappedOfficial.windows.find(w => w.label === 'Weekly').usedPercent = 80;
    await update(page, cappedOfficial);
    const after80 = await localUsageRequest(page);
    await updateLocalUsage(page, localUsagePayload(after80.range), after80.id);
    const beforeDrop = await page.evaluate(() => globalThis.__usageReqs.length);
    const droppedOfficial = officialPayload();
    droppedOfficial.windows.find(w => w.label === 'Weekly').usedPercent = 10; // same resetAt, progress dropped!
    await update(page, droppedOfficial);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), beforeDrop + 1, 'same-deadline weekly progress drop refreshes open auto panel');
    const afterDrop = await localUsageRequest(page);
    await updateLocalUsage(page, localUsagePayload(afterDrop.range), afterDrop.id);

    // 7. Account switch (__codexQuotaResetSession) cancels timer and ignores late replies!
    const beforeReset = await page.evaluate(() => globalThis.__usageReqs.length);
    await page.evaluate(() => __codexQuotaResetSession());
    await page.clock.fastForward(125000);
    assert.equal(await page.evaluate(() => globalThis.__usageReqs.length), beforeReset, 'no checks after account reset');
  } finally { await close(page); }
});

test('multi-window panels refresh independently (auto rolling vs fixed custom)', async () => {
  const {context, pages: [pageA, pageB]} = await sharedPages(2);
  try {
    for (const p of [pageA, pageB]) {
      await p.clock.install({time: new Date('2026-12-24T10:46:00Z')});
      await update(p, officialPayload());
      await p.evaluate(() => {
        globalThis.__usageReqs = [];
        const info = console.info;
        console.info = (...args) => {
          if (args[0] === '__codexQuotaLocalUsageRequest__') globalThis.__usageReqs.push({id: args[1], range: JSON.parse(args[2])});
          info.apply(console, args);
        };
      });
    }
    await showLocalUsage(pageA);
    await pageA.locator('[data-period=hour]').click();
    const reqA = await localUsageRequest(pageA);
    await updateLocalUsage(pageA, localUsagePayload(reqA.range), reqA.id);

    await showLocalUsage(pageB);
    const reqB = await applyCustom(pageB, '2026-12-20 08:00:00', '2026-12-20 09:00:00');
    await updateLocalUsage(pageB, localUsagePayload(reqB.range), reqB.id);

    await pageA.clock.fastForward(60001);
    await pageB.clock.fastForward(60001);
    const chkA = await pageA.evaluate(() => globalThis.__usageReqs.at(-1));
    const chkB = await pageB.evaluate(() => globalThis.__usageReqs.at(-1));
    assert.equal(chkA.range.cacheOnly, true);
    assert.equal(chkB.range.cacheOnly, true);
    await updateLocalUsage(pageA, {refreshInterval: true}, chkA.id);
    await updateLocalUsage(pageB, {refreshInterval: true}, chkB.id);

    const nextA = await pageA.evaluate(() => globalThis.__usageReqs.at(-1));
    const nextB = await pageB.evaluate(() => globalThis.__usageReqs.at(-1));
    assert.ok(Date.parse(nextA.range.intervalEnd) > Date.parse(reqA.range.intervalEnd), 'Window A auto interval rolls');
    assert.equal(nextB.range.intervalStart, reqB.range.intervalStart, 'Window B custom start stays fixed');
    assert.equal(nextB.range.intervalEnd, reqB.range.intervalEnd, 'Window B custom end stays fixed');
  } finally {
    await context.close();
  }
});
