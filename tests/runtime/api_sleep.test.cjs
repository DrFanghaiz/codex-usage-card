const assert = require('node:assert/strict');
const {test} = require('node:test');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const {createRuntimeFixture} = require('./_fixture.cjs');
const {sharedPages, officialPayload, source, settle} = createRuntimeFixture();

test('switching to API removes the UI in existing windows until official login resumes', async () => {
  const helper = readFileSync(join(__dirname, '../../native-patch/helper/PageSessions.cs'), 'utf8');
  const suspend = helper.match(/void ResetPageSession\([^)]*\)\s*\{\s*Evaluate\(socket, @"([\s\S]*?)"\);/)[1];
  const {context, pages} = await sharedPages(2);
  try {
    for (const page of pages) {
      await page.evaluate(payload => {
        __codexQuotaUpdateOfficial(payload);
        window.lateReply = __codexQuotaUpdateOfficial;
        document.querySelector('#chat').innerHTML =
          '<div data-app-shell-header-toolbar="true"><button class="text-conversation-title">Chat</button></div>' +
          '<div data-content-search-turn-key="before"><button data-turn-disclosure-button>View</button></div>';
      }, officialPayload());
      await page.waitForSelector('#cq-conversation-trigger', {state:'attached', timeout:5000});
      assert.equal(await page.locator('#codex-quota-trigger').count(), 1);
      await page.evaluate(suspend);
      await page.evaluate(suspend);
    }
    for (const page of pages) {
      const requests = [];
      page.on('console', entry => { if (/__codexQuota\w+Request__/.test(entry.text())) requests.push(entry.text()); });
      await page.evaluate(payload => {
        lateReply(payload, 'old-request');
        document.querySelector('[data-content-search-turn-key]').dataset.contentSearchTurnKey = 'after';
        dispatchEvent(new Event('focus'));
        document.dispatchEvent(new Event('visibilitychange'));
        dispatchEvent(new Event('resize'));
      }, officialPayload());
      await settle(page);
      assert.equal(await page.locator('#codex-quota-trigger, #codex-quota-popover, #cq-conversation-trigger, #cq-conversation-total, .cq-turn-usage, #cq-settings').count(), 0);
      assert.equal(await page.locator('#help').isVisible(), true);
      assert.deepEqual(requests, []);
      await page.evaluate(() => { globalThis.__codexQuotaMode = 'account'; globalThis.__codexQuotaSessionScope = 'restored'; });
      await page.evaluate(source);
      await page.evaluate(payload => __codexQuotaUpdateOfficial(payload), {...officialPayload(), planName:'pro'});
      await page.waitForSelector('#cq-conversation-trigger', {state:'attached', timeout:5000});
      assert.equal(await page.locator('#codex-quota-trigger').count(), 1);
    }
  } finally {
    await context.close();
  }
});
