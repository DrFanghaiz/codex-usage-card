export const releaseDate = value => typeof value === "string" && value.length<=40 && /^\d{4}-\d\d-\d\dT/.test(value) && Number.isFinite(Date.parse(value));

export const formatPercent = (value) => String(Number(value.toFixed(2)));

const decimalFormats = [0, 1, 2].map(maximumFractionDigits =>
  new Intl.NumberFormat(navigator.language, {maximumFractionDigits}).format);
export const numberText = decimalFormats[0];
export const decimalText = decimalFormats[2];
export const compactLocalTokens = (value, localUnits = false) => {
  const units = localUnits ? [[1e8,"亿"],[1e4,"万"]] : [[1e9,"B"],[1e6,"M"],[1e3,"K"]];
  const [scale,unit] = units.find(([scale]) => value >= scale) || [1,""];
  const number = decimalFormats[scale === 1 ? 0 : value / scale >= 100 ? 1 : 2](value / scale);
  return {number,unit,text:number + unit};
};
export const localDayIndex = key => Date.parse(`${key}T00:00:00Z`) / 86400000;
export const localDayKey = index => new Date(index * 86400000).toISOString().slice(0,10);

const validTierKeys = new Set(["default", "fast", "ultrafast", "unknown"]);
const validLocalCounts = row => Boolean(row && typeof row === "object" && !Array.isArray(row)) &&
  ["inputTokens","cachedInputTokens","outputTokens","totalTokens"].every(key => Number.isSafeInteger(row[key]) && row[key] >= 0) &&
  (row.cacheWriteInputTokens == null || Number.isSafeInteger(row.cacheWriteInputTokens) && row.cacheWriteInputTokens >= 0) &&
  (row.cacheWriteKnown == null || typeof row.cacheWriteKnown === "boolean") &&
  row.cachedInputTokens + (row.cacheWriteInputTokens || 0) <= row.inputTokens && row.totalTokens === row.inputTokens + row.outputTokens;
const validLocalTiers = row => {
  if (row.tiers == null) return true;
  if (typeof row.tiers !== "object" || Array.isArray(row.tiers)) return false;
  const entries = Object.entries(row.tiers);
  if (!entries.length) return false;
  let input = 0, cached = 0, written = 0, output = 0, total = 0, known = true;
  for (const [tier, slice] of entries) {
    if (!validTierKeys.has(tier) || !validLocalCounts(slice)) return false;
    input += slice.inputTokens;
    cached += slice.cachedInputTokens;
    written += slice.cacheWriteInputTokens || 0;
    output += slice.outputTokens;
    total += slice.totalTokens;
    known &&= slice.cacheWriteKnown !== false;
  }
  return input === row.inputTokens && cached === row.cachedInputTokens &&
    written === (row.cacheWriteInputTokens || 0) && output === row.outputTokens && total === row.totalTokens &&
    (row.cacheWriteKnown == null || row.cacheWriteKnown === known);
};

export const validLocalModels = models => Array.isArray(models) && models.every(row =>
  typeof row?.model === "string" && validLocalCounts(row) && validLocalTiers(row));

export function createConfig() {
  const compactClass = "codex-native-compact-usage";
  const styleId = "codex-native-compact-usage-style";
  const staleAfterMs = 5 * 60 * 1000;
  const failureRetryMs = 60 * 1000;
  const isChinese = /^zh\b/i.test(navigator.language || "");
  const settingsKey = "codex-usage-card.settings.v2";
  const usageTimeZones = new Map([
    ["", ["跟随系统", "Follow system"]],
    ["UTC", ["协调世界时", "UTC"]],
    ["Asia/Shanghai", ["北京时间", "Beijing"]],
    ["Asia/Tokyo", ["日本", "Japan"]],
    ["Asia/Singapore", ["新加坡", "Singapore"]],
    ["Asia/Kolkata", ["印度", "India"]],
    ["Europe/London", ["英国", "United Kingdom"]],
    ["Europe/Paris", ["欧洲中部", "Central Europe"]],
    ["America/New_York", ["美东", "US Eastern"]],
    ["America/Chicago", ["美中", "US Central"]],
    ["America/Denver", ["美国山地", "US Mountain"]],
    ["America/Phoenix", ["亚利桑那", "Arizona"]],
    ["America/Los_Angeles", ["美西", "US Pacific"]],
    ["Australia/Sydney", ["澳东（悉尼）", "Sydney"]],
    ["Pacific/Auckland", ["新西兰", "New Zealand"]],
  ]);
  const defaults = {compact:false, alerts:false, thresholds:"20,10", recovery:false, system:false, hour12:false, timeZone:"", transparency:"blur",
    turnBadges:true, turnUnit:"weekly", budgetPeriod:"off", budgetUnit:"tokens", budgetLimit:0,
    accentMode:"codex", accentColor:"#2563eb", dataPalette:"semantic"};
  const readSettings = () => {
    try {
      const value = JSON.parse(localStorage.getItem(settingsKey) || "{}");
      const saved = Object.fromEntries(Object.entries(defaults).map(([key, fallback]) => [key,
        typeof value?.[key] === typeof fallback ? value[key] : fallback]));
      if (!["weekly","tokens","api"].includes(saved.turnUnit)) saved.turnUnit = defaults.turnUnit;
      if (!usageTimeZones.has(saved.timeZone)) saved.timeZone = defaults.timeZone;
      if (!["off","today","week"].includes(saved.budgetPeriod)) saved.budgetPeriod = defaults.budgetPeriod;
      if (!["tokens","api"].includes(saved.budgetUnit)) saved.budgetUnit = defaults.budgetUnit;
      if (!["codex","system","neutral","custom"].includes(saved.accentMode)) saved.accentMode = defaults.accentMode;
      saved.accentColor = /^#[0-9a-f]{6}$/i.test(saved.accentColor) ? saved.accentColor.toLowerCase() : defaults.accentColor;
      if (!["semantic","monochrome","colorblind"].includes(saved.dataPalette)) saved.dataPalette = defaults.dataPalette;
      return saved;
    } catch { return {...defaults}; }
  };
  let preferences = readSettings();
  const words = (zh, en) => isChinese ? zh : en;

  const localIssueLabels = {
    SOURCE_UNCONFIRMED: words("来源未确认", "Unconfirmed source"),
    ACCOUNT_UNCONFIRMED: words("账号归属未确认", "Account ownership unconfirmed"),
    BASELINE_MISSING: words("历史起点缺失", "Missing history baseline"),
    INVALID_TOKEN_EVENT: words("计数记录损坏", "Invalid token record"),
    INVALID_TIMESTAMP: words("记录日期无效", "Invalid timestamp"),
    FILE_UNREADABLE: words("日志无法读取", "Unreadable log"),
    CACHE_WRITE_UNRECORDED: words("写缓存计数缺失", "Cache-write count missing"),
  };

  let wallFormatter, wallFormatterZone;
  const localWallStamp = date => {
    const timeZone = preferences.timeZone;
    if (!timeZone) {
      const pad = value => String(value).padStart(2, "0");
      return `${date.getFullYear()}-${pad(date.getMonth()+1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
    }
    if (wallFormatterZone !== timeZone) {
      wallFormatter = new Intl.DateTimeFormat("en-GB", {timeZone, year:"numeric", month:"2-digit", day:"2-digit",
        hour:"2-digit", minute:"2-digit", second:"2-digit", hourCycle:"h23"});
      wallFormatterZone = timeZone;
    }
    const {year,month,day,hour,minute,second} = Object.fromEntries(
      wallFormatter.formatToParts(date).map(({type,value}) => [type,value]));
    return `${year}-${month}-${day}T${hour}:${minute}:${second}`;
  };
  const localDate = date => localWallStamp(date).slice(0,10);
  const usageZoneId = () => preferences.timeZone || Intl.DateTimeFormat().resolvedOptions().timeZone;
  const localWallTime = stamp => {
    if (!preferences.timeZone) return new Date(stamp);
    const utc = Date.parse(stamp + "Z");
    if (!Number.isFinite(utc)) return null;
    // Test the offsets on both sides of a DST transition, earlier occurrence first.
    for (const shift of [-86400000, 86400000]) {
      const probe = utc + shift;
      const offset = Date.parse(localWallStamp(new Date(probe)) + "Z") - probe;
      const date = new Date(utc - offset);
      if (localWallStamp(date) === stamp) return date;
    }
    return null;
  };

  const localDayStart = index => localWallTime(localDayKey(index) + "T00:00:00");
  const validLocalIssues = issues => issues == null || Array.isArray(issues) && issues.every(issue => Object.hasOwn(localIssueLabels,issue?.code) &&
    Number.isSafeInteger(issue.count) && issue.count >= 0 && typeof issue.affectsTotals === "boolean" && typeof issue.dateUnknown === "boolean" &&
    (issue.missingTokens === null || Number.isSafeInteger(issue.missingTokens) && issue.missingTokens >= 0));
  const validLocalDaily = data => {
    if (data.daily == null) return true;
    if (!Array.isArray(data.daily)) return false;
    const dates = new Set();
    for (const day of data.daily) {
      if (typeof day?.date !== "string" || !/^\d{4}-\d\d-\d\d$/.test(day.date) || !Number.isFinite(localDayIndex(day.date)) ||
          localDayKey(localDayIndex(day.date)) !== day.date || day.date < data.start || day.date > data.end || dates.has(day.date) ||
          !validLocalModels(day.models) || !Number.isSafeInteger(day.eventCount) || day.eventCount < 0 || typeof day.partial !== "boolean" || !validLocalIssues(day.issues)) return false;
      dates.add(day.date);
    }
    const aggregate = models => {
      const totals = new Map();
      const add = (key, slice) => {
        const sum = totals.get(key) || [0,0,0,0];
        [slice.inputTokens,slice.cachedInputTokens,slice.cacheWriteInputTokens || 0,slice.outputTokens].forEach((value,index)=>sum[index]+=value);
        totals.set(key,sum);
      };
      for (const row of models) {
        if (row.tiers) {
          for (const [tier, slice] of Object.entries(row.tiers)) add(`${row.model}\0${tier}`, slice);
        } else add(`${row.model}\0default`, row);
      }
      return totals;
    };
    const expected=aggregate(data.models), actual=aggregate(data.daily.flatMap(day=>day.models));
    return actual.size === expected.size && [...expected].every(([model,values])=>actual.has(model) &&
      values.every((value,index)=>Number.isSafeInteger(value) && value === actual.get(model)[index])) &&
      data.daily.reduce((sum,day)=>sum+day.eventCount,0) === data.eventCount;
  };

  return {
    compactClass, styleId, staleAfterMs, failureRetryMs, isChinese, settingsKey, usageTimeZones, words,
    localIssueLabels, localWallStamp, localDate, usageZoneId, localWallTime, localDayStart,
    validLocalIssues, validLocalDaily,
    get preferences() { return preferences; },
    reloadSettings() { preferences = readSettings(); },
  };
}
