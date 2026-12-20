// Read only the small, public marker already uploaded by require_update.ps1.
// No request headers, group data, or member tokens leave the relay.
const marker = 'https://github.com/DrFanghaiz/codex-usage-card/releases/latest/download/codex-usage-card.required-update.txt';

const minimum = 'https://github.com/DrFanghaiz/codex-usage-card/releases/download/required-policy/codex-usage-card.required-update.txt';

export function createUpdateHint({ fetchMarker = fetch, now = Date.now, timeoutMs = 2000 } = {}) {
  async function readMarker() {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      let response = await fetchMarker(marker, { signal: controller.signal });
      // A newer optional release has no marker. Both lookups share one deadline.
      if (response.status === 404) {
        await response.body?.cancel();
        response = await fetchMarker(minimum, { signal: controller.signal });
      }
      if (response.status !== 200 || !response.body || Number(response.headers.get('content-length')) > 36) {
        await response.body?.cancel();
        return null;
      }
      const reader = response.body.getReader();
      let text = '';
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (text.length + value.length > 36) {
          await reader.cancel();
          return null;
        }
        text += String.fromCharCode(...value);
      }
      const value = text.trim();
      return /^v(?:0|[1-9]\d{0,9})(?:\.(?:0|[1-9]\d{0,9})){2}$/.test(value) ? value.slice(1) : null;
    } catch {
      // GitHub downtime must not turn a presence check into a sync failure.
      return null;
    } finally {
      clearTimeout(timer);
    }
  }
  // Share only the decoded version, never a response stream. Concurrent members
  // receive the same hint even when their very first heartbeats arrive together.
  let next = 0, lookup;
  return () => {
    const time = now();
    if (time >= next) {
      next = time + 60_000;
      lookup = readMarker();
    }
    return lookup;
  };
}
