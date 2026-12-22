using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

internal static partial class CodexNativeQuotaPatch
{
    private static class ModelDialReferences
    {
        private const string SourceUrl = "https://modeldial.com/subscriptions?period=week&view=insights";
        private const string NetworkFailure = "REFERENCE_NETWORK";
        private const string SourceFailure = "REFERENCE_SOURCE";
        private const string InvalidReference = "REFERENCE_INVALID";
        private const int MaximumResponse = 524288;
        // Bound retained references independently of the total page and bundle sizes.
        private const int MaximumPageEvidence = 1048576;
        private const int MaximumScriptEvidence = 4 * 1024 * 1024;
        private const string Migration = "replace(/^openai-pro-20x-(gpt-(?:6(?:\\.1-sol|-astra|-sol)|5\\.6-sol))$/,\"openai-pro-200-$1\")";
        private const string MigrationPlan = @"""OpenAI:Pro 20x""\s*===\s*\w+\s*\?\s*""OpenAI:Pro 200""";
        private const int MaximumAssets = 16;
        private const string ChunkPath = @"/_next/static/chunks/[A-Za-z0-9_-]+\.js";
        private const string ModelSuffix = @"gpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol)(?:-[0-9]{8})?";
        private static readonly int[] CheckIntervalsHours = { 24, 1, 3, 6 };
        private static readonly string[] CatalogTiers = { "plus", "100", "200", "500" };
        private static readonly string[] LegacyAnchors = { "gpt-6-astra", "gpt-6.1-sol" };
        private static readonly string[] Gpt62Models = { "gpt-6.2-astra", "gpt-6.2-sol" };
        private static readonly object Gate = new object();
        private static volatile Dictionary<string, object> Current = Empty();
        private static long revision;
        private static CancellationTokenSource wakeSignal;
        public static Action OnFirstSuccess { get; set; }
        public static long Revision { get { return Interlocked.Read(ref revision); } }
        public static bool HasPlans { get { return Current["plans"] != null; } }

        private static Dictionary<string, object> Empty()
        {
            return new Dictionary<string, object> { { "plans", null }, { "apiPlans", null }, { "catalogSourceUrl", null }, { "legacy", null }, { "legacyErrorCode", null }, { "lastAttemptAt", null }, { "lastSuccessAt", null }, { "errorCode", null }, { "failureCount", 0 }, { "parserVersion", null } };
        }

        private static DateTimeOffset? Stamp(object raw, DateTimeOffset now)
        {
            DateTimeOffset stamp;
            return raw is string && DateTimeOffset.TryParseExact((string)raw, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out stamp) && stamp <= now.AddMinutes(5)
                ? (DateTimeOffset?)stamp : null;
        }

        private static bool HasCatalogModels(Dictionary<string, object> models)
        {
            return models.Keys.Any(model => Regex.IsMatch(model, @"\Agpt-6(?:\.[0-9]+)?-astra\z")) &&
                models.Keys.Any(model => Regex.IsMatch(model, @"\Agpt-6(?:\.[0-9]+)?-sol\z"));
        }

        public static Dictionary<string, object> Parse(string html, bool api = false)
        {
            if (html == null || html.Length > MaximumPageEvidence || !Regex.IsMatch(html, @"Token\s*(?:单位\s*)?[：:]\s*亿"))
                throw new InvalidDataException("ModelDial token unit missing");
            var plans = new Dictionary<string, object>();
            foreach (var tier in CatalogTiers) plans[tier] = new Dictionary<string, object>();
            foreach (Match anchor in Regex.Matches(html, @"<a\b(?<attrs>[^>]*\bhref\s*=\s*""[^""]*calc_row=[^""]*""[^>]*)>(?<body>[\s\S]*?)</a>", RegexOptions.IgnoreCase))
            {
                var quota = Regex.Match(anchor.Groups["body"].Value, @"<span\b[^>]*class\s*=\s*""[^""]*" + (api ? "apiValue" : "quotaNumber") + @"[^""]*""[^>]*>(?<value>[\s\S]*?)</span>", RegexOptions.IgnoreCase);
                if (!quota.Success) continue;
                var attrs = WebUtility.HtmlDecode(anchor.Groups["attrs"].Value);
                if (!Regex.IsMatch(attrs, @"(?:[?&])period=week(?:&|""|\s)")) continue;
                var id = Regex.Match(attrs, @"(?:[?&])calc_row=(?<id>[^&""\s]+)").Groups["id"].Value;
                var row = Regex.Match(id, @"\Aopenai-(?<tier>plus|pro-5x|pro-100|pro-200|pro-500)-(?<model>gpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol))(?:-[0-9]{8})?\z");
                if (!row.Success) continue;
                var tier = row.Groups["tier"].Value;
                tier = tier == "plus" ? "plus" : tier == "pro-5x" ? "100" : tier.Substring(4);
                var models = (Dictionary<string, object>)plans[tier];
                var model = row.Groups["model"].Value;
                var text = WebUtility.HtmlDecode(Regex.Replace(quota.Groups["value"].Value, "<[^>]*>", "")).Trim();
                decimal tokens;
                var number = api ? Regex.Match(text, @"\AAPI\s*等值\s*≈?\s*\$(?<number>(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?)\z").Groups["number"].Value : text.TrimStart('≈').Trim();
                if (!(api ? number.Length > 0 : Regex.IsMatch(text, @"\A≈?\s*[0-9]+(?:\.[0-9]+)?\z")) ||
                    !Decimal.TryParse(number, NumberStyles.AllowThousands | NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out tokens) || tokens <= 0 || tokens > 100000 || models.ContainsKey(model))
                    throw new InvalidDataException("Invalid or ambiguous ModelDial row");
                models[model] = (double)(api ? tokens : tokens * 100000000m);
            }
            foreach (Dictionary<string, object> models in plans.Values)
                if (!api && !HasCatalogModels(models)) throw new InvalidDataException("Incomplete ModelDial plans");
            return plans;
        }

        private static string RowLiteral(string script, int start)
        {
            int depth = 0;
            bool quoted = false, escaped = false;
            for (var index = start; index < script.Length; index++)
            {
                var value = script[index];
                if (quoted) { if (escaped) escaped = false; else if (value == '\\') escaped = true; else if (value == '"') quoted = false; }
                else if (value == '"') quoted = true;
                else if (value == '{') depth++;
                else if (value == '}' && --depth == 0) return script.Substring(start, index + 1 - start);
            }
            throw new InvalidDataException("Incomplete ModelDial row");
        }

        private static void ReadWeeklyAmounts(Dictionary<string, object> row, out double tokens, out double usd)
        {
            if (!NumberValue(row, "weekly_tokens", out tokens) || tokens <= 0 || tokens > 10000000000000 ||
                !NumberValue(row, "weekly_api_equivalent_usd", out usd) || usd <= 0 || usd > 10000000)
                throw new InvalidDataException("Invalid ModelDial weekly amounts");
        }

        private static void ParseWeeklyCatalog(string script, Dictionary<string, object> result)
        {
            var plans = CatalogTiers.ToDictionary(tier => tier, tier => (object)new Dictionary<string, object>());
            var apiPlans = CatalogTiers.ToDictionary(tier => tier, tier => (object)new Dictionary<string, object>());
            var rows = new Dictionary<string, string>();
            foreach (Match match in Regex.Matches(script, @"\{\s*""id""\s*:\s*""(?<id>openai-(?<tier>plus|pro-100|pro-200|pro-500)-(?<model>gpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol))(?:-[0-9]{8})?)"""))
            {
                var id = match.Groups["id"].Value;
                var literal = RowLiteral(script, match.Index);
                string existing;
                if (rows.TryGetValue(id, out existing))
                {
                    if (existing != literal) throw new InvalidDataException("Conflicting ModelDial catalog row");
                    continue;
                }
                rows.Add(id, literal);
                var row = Json.DeserializeObject(literal) as Dictionary<string, object>;
                if (row == null) throw new InvalidDataException("Invalid ModelDial catalog identity");
                var status = StringValue(row, "record_status");
                if (status == "historical" || Object.Equals(row.ContainsKey("archive") ? row["archive"] : null, true)) continue;
                var key = match.Groups["tier"].Value;
                var tier = key == "plus" ? "plus" : key.Substring(4);
                double price, tokens, usd;
                if (StringValue(row, "provider") != "openai" || StringValue(row, "currency") != "USD" ||
                    StringValue(row, "plan") != (tier == "plus" ? "Plus" : "Pro " + tier) || status != "current" ||
                    !Object.Equals(row.ContainsKey("archive") ? row["archive"] : null, false) || !Object.Equals(row.ContainsKey("conflict") ? row["conflict"] : null, false) ||
                    !NumberValue(row, "monthly_price", out price) || price != (tier == "plus" ? 20 : Int32.Parse(tier, CultureInfo.InvariantCulture)))
                    throw new InvalidDataException("Invalid ModelDial catalog identity");
                if (!NumberValue(row, "weekly_tokens", out tokens) || tokens <= 0 || tokens > 10000000000000)
                    throw new InvalidDataException("Invalid ModelDial weekly tokens");
                var model = match.Groups["model"].Value;
                var tierModels = (Dictionary<string, object>)plans[tier];
                if (tierModels.ContainsKey(model)) throw new InvalidDataException("Conflicting current ModelDial catalog row");
                tierModels[model] = tokens;
                if (NumberValue(row, "weekly_api_equivalent_usd", out usd) && usd > 0 && usd <= 10000000)
                    ((Dictionary<string, object>)apiPlans[tier])[model] = usd;
            }
            if (!plans.Values.Cast<Dictionary<string, object>>().All(HasCatalogModels))
                throw new InvalidDataException("Incomplete ModelDial weekly catalog");
            result["plans"] = plans; result["apiPlans"] = apiPlans;
        }

        public static Dictionary<string, object> ParseLegacy(string script)
        {
            // Read literal row objects only; downloaded JavaScript is never executed.
            if (script == null || script.Length > MaximumScriptEvidence) throw new InvalidDataException("ModelDial script too large");
            var models = new Dictionary<string, object>(); var apiModels = new Dictionary<string, object>();
            var migrated = script.Contains(Migration) &&
                Regex.IsMatch(script, MigrationPlan);
            foreach (var model in LegacyAnchors.Concat(Gpt62Models))
            {
                var matches = Regex.Matches(script, "\\{\\s*\"id\"\\s*:\\s*\"openai-pro-20x-" + Regex.Escape(model) + "\"");
                var canonical = matches.Count == 0;
                // A current Pro 200 row is not evidence of a legacy 6.2 allowance.
                if (canonical && Gpt62Models.Contains(model)) continue;
                if (canonical && migrated) matches = Regex.Matches(script, "\\{\\s*\"id\"\\s*:\\s*\"openai-pro-200-" + Regex.Escape(model) + "\"");
                if (matches.Count == 0 || !canonical && matches.Count != 1) throw new InvalidDataException("Missing or ambiguous legacy reference");
                string literal = null;
                foreach (Match match in matches)
                {
                    var candidate = RowLiteral(script, match.Index);
                    if (literal != null && candidate != literal) throw new InvalidDataException("Conflicting canonical reference");
                    literal = candidate;
                }
                var row = Json.DeserializeObject(literal) as Dictionary<string, object>;
                double tokens, usd, price;
                if (row == null || StringValue(row, "provider") != "openai" || StringValue(row, "currency") != "USD" ||
                    StringValue(row, "plan") != (canonical ? "Pro 200" : "Pro 20x") || StringValue(row, "record_status") != (canonical ? "current" : "historical") ||
                    !NumberValue(row, "monthly_price", out price) || price != 200)
                    throw new InvalidDataException("Invalid legacy weekly reference");
                ReadWeeklyAmounts(row, out tokens, out usd);
                if (canonical)
                {
                    object raw; var calculation = row.TryGetValue("calculation", out raw) ? raw as Dictionary<string, object> : null;
                    double multiplier, previousTokens, previousUsd;
                    if (!row.ContainsKey("archive") || !(row["archive"] is bool) || (bool)row["archive"] ||
                        !row.ContainsKey("conflict") || !(row["conflict"] is bool) || (bool)row["conflict"] || calculation == null ||
                        StringValue(calculation, "previous_record_id") != "openai-pro-200-" + model + "-20261005" ||
                        !NumberValue(calculation, "allowance_multiplier", out multiplier) || multiplier != 2 ||
                        !NumberValue(calculation, "previous_weekly_tokens", out previousTokens) || previousTokens <= 0 ||
                        !NumberValue(calculation, "previous_weekly_api_equivalent_usd", out previousUsd) || previousUsd <= 0 ||
                        // Source JSON rounds the explicit weekly fields independently of the previous-record fields.
                        Math.Abs(tokens - previousTokens * multiplier) > tokens * 1e-14 || Math.Abs(usd - previousUsd * multiplier) > usd * 1e-14)
                        throw new InvalidDataException("Unproven legacy allowance migration");
                }
                models[model] = tokens; apiModels[model] = usd;
            }
            return new Dictionary<string, object> { { "models", models }, { "apiModels", apiModels } };
        }

        public static Tuple<string, string> ReadWeeklyAsset(string html, Func<string, string> fetchAsset)
        {
            if (html == null || html.Length > MaximumPageEvidence) throw new InvalidDataException("ModelDial HTML too large");
            if (fetchAsset == null) throw new InvalidDataException("ModelDial asset fetch unavailable");
            const string pathPattern = @"""(?<path>" + ChunkPath + @")""";
            var references = Regex.Matches(html.Replace("\\\"", "\""), @"\[(?<assets>[^\[\]]+)\],""SubscriptionPage""");
            var manifest = references.Cast<Match>().SelectMany(reference => Regex.Matches(reference.Groups["assets"].Value, pathPattern).Cast<Match>());
            var scripts = Regex.Matches(html, @"<script\b[^>]*\bsrc\s*=\s*" + pathPattern, RegexOptions.IgnoreCase).Cast<Match>();
            var paths = manifest.Reverse().Concat(scripts.Reverse()).Select(match => match.Groups["path"].Value).Distinct(StringComparer.Ordinal).Take(MaximumAssets);
            Exception assetFailure = null;
            var timer = Stopwatch.StartNew();
            foreach (var path in paths)
            {
                if (timer.ElapsedMilliseconds >= 2 * IoDeadlineMilliseconds) break;
                var url = "https://modeldial.com" + path;
                string script;
                try { script = fetchAsset(url); }
                catch (Exception error) when (error is WebException || error is IOException || error is InvalidDataException)
                {
                    assetFailure = error;
                    continue;
                }
                if (script == null || script.Length > MaximumScriptEvidence) continue;
                if (script.Contains("\"weekly_tokens\"") && script.Contains("\"weekly_api_equivalent_usd\"") &&
                    (script.Contains("openai-pro-20x-") || script.Contains("openai-pro-200-")))
                    return Tuple.Create(url, script);
            }
            throw new InvalidDataException("ModelDial weekly data asset unavailable", assetFailure);
        }

        public static Dictionary<string, object> CollectWeekly(string html, Func<string, string> fetchAsset, DateTimeOffset now)
        {
            string failure;
            return CollectWeeklyCore(html, fetchAsset, now, out failure);
        }

        private static Dictionary<string, object> CollectWeeklyCore(string html, Func<string, string> fetchAsset, DateTimeOffset now, out string failure)
        {
            failure = InvalidReference;
            var collected = new Dictionary<string, object> { { "schemaVersion", 1 }, { "period", "week" }, { "source", "modeldial" } };
            var checkedAt = now.ToString("o", CultureInfo.InvariantCulture);
            Tuple<string, string> asset = null;
            try { asset = ReadWeeklyAsset(html, fetchAsset); }
            catch (InvalidDataException error)
            {
                if (error.InnerException is WebException || error.InnerException is IOException) failure = NetworkFailure;
                else if (error.InnerException == null && (html == null || !html.Contains("calc_row=openai-"))) failure = SourceFailure;
            }
            if (asset != null)
            {
                try
                {
                    ParseWeeklyCatalog(asset.Item2, collected);
                    collected["catalogSourceUrl"] = asset.Item1;
                    collected["lastSuccessAt"] = checkedAt;
                }
                catch (Exception error) when (error is InvalidDataException || error is ArgumentException || error is InvalidOperationException) { }
                try
                {
                    var legacy = ParseLegacy(asset.Item2);
                    legacy["sourceUrl"] = asset.Item1; legacy["checkedAt"] = checkedAt;
                    collected["legacy"] = legacy;
                }
                catch (Exception error) when (error is InvalidDataException || error is ArgumentException || error is InvalidOperationException) { }
            }
            if (!collected.ContainsKey("plans"))
            {
                try
                {
                    collected["plans"] = Parse(html);
                    collected["catalogSourceUrl"] = SourceUrl;
                    collected["lastSuccessAt"] = checkedAt;
                }
                catch (InvalidDataException) { }
            }
            if (collected.ContainsKey("plans") && !collected.ContainsKey("apiPlans"))
            {
                try { collected["apiPlans"] = Parse(html, true); }
                catch (InvalidDataException) { }
            }
            if (!collected.ContainsKey("plans") && !collected.ContainsKey("legacy")) throw new InvalidDataException("No verified ModelDial weekly references");
            return collected;
        }

        private static Dictionary<string, object> Load(string path, DateTimeOffset now, out bool hadFailureCount)
        {
            hadFailureCount = false;
            if (!File.Exists(path) || new FileInfo(path).Length > MaximumResponse) return Empty();
            Dictionary<string, object> saved;
            try { saved = Json.DeserializeObject(File.ReadAllText(path, Encoding.UTF8)) as Dictionary<string, object>; }
            catch (ArgumentException) { return Empty(); }
            catch (InvalidOperationException) { return Empty(); }
            if (saved != null) hadFailureCount = saved.ContainsKey("failureCount");
            return ValidateState(saved, now);
        }

        private static bool IsSourceAsset(string url)
        {
            return Regex.IsMatch(url ?? "", @"\Ahttps://modeldial\.com/_next/static/chunks/[A-Za-z0-9_-]+\.js\z");
        }

        private static Dictionary<string, object> ValidateState(Dictionary<string, object> saved, DateTimeOffset now)
        {
            var state = Empty();
            if (saved == null) return state;
            foreach (var key in new[] { "lastAttemptAt", "lastSuccessAt" })
            {
                object raw;
                var stamp = saved.TryGetValue(key, out raw) ? Stamp(raw, now) : null;
                if (stamp.HasValue) state[key] = stamp.Value.ToString("o", CultureInfo.InvariantCulture);
            }
            object rawPlans;
            var plans = saved.TryGetValue("plans", out rawPlans) ? rawPlans as Dictionary<string, object> : null;
            if (plans != null && state["lastSuccessAt"] != null)
            {
                var validated = new Dictionary<string, object>();
                foreach (var tier in CatalogTiers)
                {
                    object rawModels;
                    var models = plans.TryGetValue(tier, out rawModels) ? rawModels as Dictionary<string, object> : null;
                    if (models == null || !HasCatalogModels(models)) { validated.Clear(); break; }
                    var values = new Dictionary<string, object>();
                    foreach (var item in models)
                    {
                        double value;
                        if (!Regex.IsMatch(item.Key, @"\Agpt-[0-9]+(?:\.[0-9]+)?-(?:astra|sol)\z") || !NumberValue(models, item.Key, out value) || value <= 0 || value > 10000000000000)
                        { values.Clear(); break; }
                        values[item.Key] = value;
                    }
                    if (values.Count != models.Count || values.Count == 0) { validated.Clear(); break; }
                    validated[tier] = values;
                }
                if (validated.Count == 4) state["plans"] = validated;
            }
            if (state["plans"] == null) state["lastSuccessAt"] = null;
            var catalogSource = StringValue(saved, "catalogSourceUrl");
            if (state["plans"] != null && (catalogSource == SourceUrl || IsSourceAsset(catalogSource))) state["catalogSourceUrl"] = catalogSource;
            object rawApiPlans;
            var apiPlans = saved.TryGetValue("apiPlans", out rawApiPlans) ? rawApiPlans as Dictionary<string, object> : null;
            var tokenPlans = state["plans"] as Dictionary<string, object>;
            if (apiPlans != null && tokenPlans != null)
            {
                var validated = new Dictionary<string, object>();
                foreach (var tier in CatalogTiers)
                {
                    object rawModels; var models = apiPlans.TryGetValue(tier, out rawModels) ? rawModels as Dictionary<string, object> : null;
                    if (models == null) { validated.Clear(); break; }
                    var values = new Dictionary<string, object>();
                    foreach (var item in models)
                    {
                        double value;
                        if (!((Dictionary<string, object>)tokenPlans[tier]).ContainsKey(item.Key) || !NumberValue(models, item.Key, out value) || value <= 0 || value > 10000000) { values.Clear(); break; }
                        values[item.Key] = value;
                    }
                    if (values.Count != models.Count) { validated.Clear(); break; }
                    validated[tier] = values;
                }
                if (validated.Count == 4) state["apiPlans"] = validated;
            }
            object rawLegacy;
            var legacy = saved.TryGetValue("legacy", out rawLegacy) ? rawLegacy as Dictionary<string, object> : null;
            if (legacy != null && legacy.ContainsKey("checkedAt") && Stamp(legacy["checkedAt"], now).HasValue &&
                IsSourceAsset(StringValue(legacy, "sourceUrl")))
            {
                bool valid = true; var validated = new Dictionary<string, object>();
                foreach (var key in new[] { "models", "apiModels" })
                {
                    object rawModels; var models = legacy.TryGetValue(key, out rawModels) ? rawModels as Dictionary<string, object> : null;
                    if (models == null || !LegacyAnchors.All(models.ContainsKey)) { valid = false; break; }
                    var values = new Dictionary<string, object>();
                    foreach (var model in models.Keys)
                    {
                        double value;
                        if ((!LegacyAnchors.Contains(model) && !Gpt62Models.Contains(model)) || !NumberValue(models, model, out value) ||
                            value <= 0 || value > (key == "models" ? 10000000000000 : 10000000)) { valid = false; break; }
                        values[model] = value;
                    }
                    if (!valid) break;
                    validated[key] = values;
                }
                if (valid && new HashSet<string>(((Dictionary<string, object>)validated["models"]).Keys)
                    .SetEquals(((Dictionary<string, object>)validated["apiModels"]).Keys))
                {
                    validated["sourceUrl"] = legacy["sourceUrl"]; validated["checkedAt"] = legacy["checkedAt"]; state["legacy"] = validated;
                }
            }
            foreach (var key in new[] { "errorCode", "legacyErrorCode" })
            {
                var code = StringValue(saved, key);
                if (code == "REFERENCE_CHECK_FAILED" || code == NetworkFailure || code == SourceFailure || code == InvalidReference)
                    state[key] = code;
            }
            var parserVersion = StringValue(saved, "parserVersion");
            if (!String.IsNullOrEmpty(parserVersion) && parserVersion.Length <= 32) state["parserVersion"] = parserVersion;
            object failures;
            state["failureCount"] = saved.TryGetValue("failureCount", out failures) && failures is int && (int)failures >= 0 && (int)failures <= 3
                ? (int)failures : state["errorCode"] != null || state["legacyErrorCode"] != null ? 1 : 0;
            return state;
        }

        private static void Save(string path, Dictionary<string, object> state)
        {
            var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temporary, Json.Serialize(state), new UTF8Encoding(false));
                if (File.Exists(path)) File.Replace(temporary, path, null); else File.Move(temporary, path);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }

        public static Dictionary<string, object> ReadPublishedSnapshot(string json, DateTimeOffset now)
        {
            if (String.IsNullOrEmpty(json) || json.Length > MaximumResponse) throw new InvalidDataException("ModelDial snapshot too large or empty");
            var saved = Json.DeserializeObject(json) as Dictionary<string, object>;
            object version;
            if (saved == null || !saved.TryGetValue("schemaVersion", out version) || !Object.Equals(version, 1) ||
                StringValue(saved, "period") != "week" || StringValue(saved, "source") != "modeldial")
                throw new InvalidDataException("Invalid ModelDial snapshot contract");
            var clean = ValidateState(saved, now);
            if (clean["catalogSourceUrl"] == null)
            {
                clean["plans"] = null; clean["apiPlans"] = null; clean["lastSuccessAt"] = null;
            }
            return clean;
        }

        private static void ApplyWeekly(Dictionary<string, object> state, Dictionary<string, object> incoming, DateTimeOffset now)
        {
            var oldest = now.AddDays(-2);
            var verified = Stamp(incoming["lastSuccessAt"], now);
            if (state["errorCode"] != null && incoming["plans"] != null && verified.HasValue && verified.Value >= oldest &&
                verified.Value >= (Stamp(state["lastSuccessAt"], now) ?? DateTimeOffset.MinValue))
            {
                foreach (var key in new[] { "plans", "apiPlans", "catalogSourceUrl", "lastSuccessAt" }) state[key] = incoming[key];
                state["errorCode"] = null;
            }
            var previous = state["legacy"] as Dictionary<string, object>;
            var legacy = incoming["legacy"] as Dictionary<string, object>;
            if (state["legacyErrorCode"] != null && legacy != null)
            {
                verified = Stamp(legacy["checkedAt"], now);
                if (verified.HasValue && verified.Value >= oldest && (previous == null || verified.Value >= Stamp(previous["checkedAt"], now)))
                {
                    state["legacy"] = legacy; state["legacyErrorCode"] = null;
                }
            }
        }

        public static Dictionary<string, object> Warm(string root)
        {
            return Warm(root, DateTimeOffset.UtcNow);
        }

        public static Dictionary<string, object> Warm(string root, DateTimeOffset now)
        {
            lock (Gate)
            {
                var path = Path.Combine(root, "modeldial-state.json");
                var state = Empty();
                try
                {
                    bool hadFailureCount;
                    state = Load(path, now, out hadFailureCount);
                }
                catch (Exception error) when (error is IOException || error is UnauthorizedAccessException ||
                    error is System.Security.SecurityException || error is ArgumentException ||
                    error is FormatException || error is InvalidOperationException)
                {
                    state = Empty();
                }
                var attempt = Stamp(state["lastAttemptAt"], now);
                if (attempt.HasValue)
                    state["nextCheckAt"] = attempt.Value.AddHours(CheckIntervalsHours[(int)state["failureCount"]]).ToString("o", CultureInfo.InvariantCulture);
                Current = state;
                Interlocked.Increment(ref revision);
                return new Dictionary<string, object>(state);
            }
        }

        public static Dictionary<string, object> Check(string root, DateTimeOffset now, Func<string> fetch, Func<string, string> fetchAsset = null, Func<string> fetchSnapshot = null, bool force = false)
        {
            lock (Gate)
            {
                var previous = Current;
                var path = Path.Combine(root, "modeldial-state.json");
                var state = Empty();
                bool due = false;
                try
                {
                    bool hadFailureCount;
                    state = Load(path, now, out hadFailureCount);
                    var attempt = Stamp(state["lastAttemptAt"], now);
                    var savedParser = StringValue(state, "parserVersion");
                    var upgradedFailure = (state["errorCode"] != null || state["legacyErrorCode"] != null) &&
                        (!String.IsNullOrEmpty(savedParser) ? savedParser != ProductVersion : hadFailureCount);
                    due = !attempt.HasValue || upgradedFailure ||
                        (force ? now >= attempt.Value.AddSeconds(10) : now >= attempt.Value.AddHours(CheckIntervalsHours[(int)state["failureCount"]]));
                    if (due)
                    {
                        state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                        state["errorCode"] = "REFERENCE_CHECK_FAILED";
                        state["legacyErrorCode"] = "REFERENCE_CHECK_FAILED";
                        state["parserVersion"] = ProductVersion;
                        state["failureCount"] = Math.Min(3, (upgradedFailure ? 0 : (int)state["failureCount"]) + 1);
                        Save(path, state);
                        if (fetchSnapshot != null)
                        {
                            try { ApplyWeekly(state, ReadPublishedSnapshot(fetchSnapshot(), now), now); }
                            catch (Exception error) when (error is WebException || error is IOException || error is InvalidDataException || error is ArgumentException || error is InvalidOperationException) { }
                        }
                        if (state["errorCode"] != null || state["legacyErrorCode"] != null)
                        {
                            var failure = InvalidReference;
                            try
                            {
                                var snapshot = CollectWeeklyCore(fetch(), fetchAsset, now, out failure);
                                ApplyWeekly(state, ReadPublishedSnapshot(Json.Serialize(snapshot), now), now);
                            }
                            catch (Exception error) when (error is WebException || error is IOException || error is InvalidDataException || error is ArgumentException || error is FormatException || error is InvalidOperationException ||
                                error is CryptographicException || error is System.Security.SecurityException || error is NetworkConfigurationException)
                            {
                                if (error is WebException || error is IOException || error is NetworkConfigurationException || error is CryptographicException)
                                    failure = NetworkFailure;
                            }
                            if (state["errorCode"] != null) state["errorCode"] = failure;
                            if (state["legacyErrorCode"] != null) state["legacyErrorCode"] = failure;
                        }
                        if (state["errorCode"] == null) state["failureCount"] = 0;
                        Save(path, state);
                    }
                }
                catch (Exception error)
                {
                    if (!(error is WebException || error is IOException || error is InvalidDataException || error is UnauthorizedAccessException || error is ArgumentException ||
                        error is FormatException || error is InvalidOperationException || error is CryptographicException ||
                        error is System.Security.SecurityException || error is NetworkConfigurationException)) throw;
                    state["errorCode"] = "REFERENCE_CHECK_FAILED";
                    state["legacyErrorCode"] = "REFERENCE_CHECK_FAILED";
                    if ((int)state["failureCount"] == 0) state["failureCount"] = 1;
                    if (state["lastAttemptAt"] == null) state["lastAttemptAt"] = now.ToString("o", CultureInfo.InvariantCulture);
                }
                state["nextCheckAt"] = (Stamp(state["lastAttemptAt"], now) ?? now).AddHours(CheckIntervalsHours[(int)state["failureCount"]]).ToString("o", CultureInfo.InvariantCulture);
                Current = state;
                if (due || !Object.Equals(previous["lastAttemptAt"], state["lastAttemptAt"]) ||
                    (previous["plans"] == null) != (state["plans"] == null) ||
                    !Object.Equals(previous["errorCode"], state["errorCode"]) ||
                    !Object.Equals(previous["legacyErrorCode"], state["legacyErrorCode"]))
                    Interlocked.Increment(ref revision);
                return new Dictionary<string, object>(state);
            }
        }

        public static Dictionary<string, object> RefreshIfDue(string root)
        {
            return Check(root, DateTimeOffset.UtcNow, Fetch, FetchPublic, force: false);
        }

        public static Dictionary<string, object> RefreshNow(string root)
        {
            return Check(root, DateTimeOffset.UtcNow, Fetch, FetchPublic, force: true);
        }

        public static void Wake()
        {
            CancellationTokenSource signal;
            lock (Gate) signal = wakeSignal;
            if (signal != null) { try { signal.Cancel(); } catch (ObjectDisposedException) { } }
        }

        public static Dictionary<string, object> Snapshot(string planName, string selectedProTier)
        {
            var state = Current;
            if (selectedProTier == "200-current") selectedProTier = "200";
            var tier = String.Equals(planName, "plus", StringComparison.OrdinalIgnoreCase) ? "plus" :
                String.Equals(planName, "pro", StringComparison.OrdinalIgnoreCase) &&
                    (selectedProTier == "100" || selectedProTier == "200" || selectedProTier == "500") ? selectedProTier : null;
            var plans = state["plans"] as Dictionary<string, object>;
            if (tier == "200" && plans == null)
            {
                // ModelDial's explicit weekly fields, not the insights chart's monthly totals.
                var legacy = state["legacy"] as Dictionary<string, object>;
                return new Dictionary<string, object> { { "planName", planName }, { "selectedPlan", "pro200" },
                    { "models", legacy != null ? legacy["models"] : new Dictionary<string, object> { { "gpt-6-astra", 849560154d }, { "gpt-6.1-sol", 4782528501.084447d } } },
                    { "apiModels", legacy != null ? legacy["apiModels"] : new Dictionary<string, object> { { "gpt-6-astra", 1313.419998084d }, { "gpt-6.1-sol", 942.1581147136362d } } },
                    { "referenceKind", "legacy20x" }, { "referenceSnapshotAt", legacy != null ? ((string)legacy["checkedAt"]).Substring(0, 10) : "2026-10-30" },
                    { "referenceSourceUrl", legacy != null ? legacy["sourceUrl"] : "https://modeldial.com/_next/static/chunks/0yf-t1ygnk8ho.js" },
                    { "status", "snapshot" }, { "referenceCheckFailed", state["legacyErrorCode"] != null }, { "referenceErrorCode", state["legacyErrorCode"] }, { "lastSuccessAt", legacy != null ? legacy["checkedAt"] : null },
                    { "lastAttemptAt", state["lastAttemptAt"] }, { "nextCheckAt", state.ContainsKey("nextCheckAt") ? state["nextCheckAt"] : null }, { "sourceUrl", SourceUrl } };
            }
            var apiPlans = state["apiPlans"] as Dictionary<string, object>;
            return new Dictionary<string, object> { { "planName", planName }, { "selectedPlan", tier == null ? null : tier == "plus" ? "plus" : "pro" + tier }, { "models", tier != null && plans != null ? plans[tier] : null },
                { "apiModels", tier != null && apiPlans != null ? apiPlans[tier] : null }, { "referenceKind", "current" }, { "referenceSnapshotAt", state["lastSuccessAt"] != null ? ((string)state["lastSuccessAt"]).Substring(0, 10) : null }, { "referenceSourceUrl", state["catalogSourceUrl"] ?? SourceUrl },
                { "status", tier == null ? String.Equals(planName, "pro", StringComparison.OrdinalIgnoreCase) ? "needs_plan" : "unavailable" : plans == null ? "unavailable" : state["errorCode"] != null ? "stale" : "ok" },
                { "referenceErrorCode", tier == null ? null : state["errorCode"] },
                { "lastSuccessAt", state["lastSuccessAt"] }, { "lastAttemptAt", state["lastAttemptAt"] },
                { "nextCheckAt", state.ContainsKey("nextCheckAt") ? state["nextCheckAt"] : null }, { "sourceUrl", SourceUrl } };
        }

        public static string Fetch()
        {
            return FetchPublic(SourceUrl);
        }

        private static string FetchPublic(string url)
        {
            return FetchReference(url, SettingsProxy(ReadNetworkSettings(), null));
        }

        // Discovery visits the last distinct paths first. Only those can be requested.
        private static void RememberAsset(List<string> paths, string path)
        {
            paths.Remove(path);
            paths.Add(path);
            if (paths.Count > MaximumAssets) paths.RemoveAt(0);
        }

        // One block of lookahead covers split markers and rows. Read through EOF
        // so conflicting records at the end still reach the existing validators.
        public static string ReadEvidence(TextReader reader, bool page)
        {
            const int block = 64 * 1024;
            var buffer = new char[2 * block];
            var kept = new StringBuilder();
            var limit = page ? MaximumPageEvidence : MaximumScriptEvidence;
            var manifest = new List<string>();
            var scripts = new List<string>();
            var pending = new List<string>();
            bool inList = false;
            var marker = page
                ? new Regex(@"Token\s*(?:单位\s*)?[：:]\s*亿|(?i:<script\b[^>]*\bsrc\s*=\s*""(?<src>" + ChunkPath + @")""[^>]*>|" +
                    @"<a\b[^>]*\bhref\s*=\s*""[^""]*calc_row=openai-(?:plus|pro-(?:5x|100|200|500))-" + ModelSuffix + @"(?=[&""\s])[^""]*""[^>]*>)|" +
                    @"\[|\](?<subscription>,\\?""SubscriptionPage\\?"")?|\\?""(?<chunk>" + ChunkPath + @")\\?""")
                : new Regex(@"\{\s*""id""\s*:\s*""openai-(?:plus|pro-(?:20x|100|200|500))-" + ModelSuffix + @"""|" + Regex.Escape(Migration) + "|" + MigrationPlan);
            int count = reader.ReadBlock(buffer, 0, buffer.Length);
            int skip = 0;
            while (count > 0)
            {
                var window = new string(buffer, 0, count);
                int end = count == buffer.Length ? block : count;
                int position = skip;
                while (position < end)
                {
                    var match = marker.Match(window, position);
                    if (!match.Success || match.Index >= end) break;
                    var fragment = match.Value;
                    // The list may span arbitrarily many blocks. Commit its paths only
                    // when the closing bracket identifies the subscription module.
                    if (page && (fragment[0] == '[' || fragment[0] == ']' || match.Groups["chunk"].Success || match.Groups["src"].Success))
                    {
                        if (fragment[0] == '[') { pending.Clear(); inList = true; }
                        else if (fragment[0] == ']')
                        {
                            if (inList && match.Groups["subscription"].Success)
                                foreach (var path in pending) RememberAsset(manifest, path);
                            inList = false;
                        }
                        else if (match.Groups["src"].Success) RememberAsset(scripts, match.Groups["src"].Value);
                        else if (inList) RememberAsset(pending, match.Groups["chunk"].Value);
                        position = match.Index + match.Length;
                        continue;
                    }
                    if (!page && window[match.Index] == '{')
                        fragment = RowLiteral(window, match.Index);
                    else if (page && fragment.StartsWith("<a", StringComparison.OrdinalIgnoreCase))
                    {
                        int close = window.IndexOf("</a>", match.Index + match.Length, StringComparison.OrdinalIgnoreCase);
                        if (close < 0) throw new InvalidDataException("Incomplete ModelDial link");
                        fragment = window.Substring(match.Index, close + 4 - match.Index);
                    }
                    if (fragment.Length > block || kept.Length + fragment.Length + 1 > limit)
                        throw new InvalidDataException("Too much ModelDial reference data");
                    kept.Append(fragment).Append('\n');
                    position = match.Index + fragment.Length;
                }
                if (end == count) break;
                skip = Math.Max(0, position - block);
                Array.Copy(buffer, block, buffer, 0, block);
                count = block + reader.ReadBlock(buffer, block, block);
            }
            if (manifest.Count > 0) kept.Append("[\"").Append(String.Join("\",\"", manifest)).Append("\"],\"SubscriptionPage\"\n");
            foreach (var path in scripts) kept.Append("<script src=\"").Append(path).Append("\"></script>\n");
            return kept.ToString();
        }

        public static string FetchReference(string url, IWebProxy proxy)
        {
            var origin = new Uri(url);
            if (origin.UserInfo.Length != 0 || origin.Scheme != "https" && !(origin.IsLoopback && origin.Scheme == "http"))
                throw new InvalidDataException("Invalid ModelDial origin");
            var current = origin;
            using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
            {
                for (var hop = 0; hop <= 3; hop++)
                {
                    var request = (HttpWebRequest)WebRequest.Create(current);
                    request.Method = "GET"; request.AllowAutoRedirect = false;
                    request.Proxy = proxy;
                    request.Timeout = 10000; request.ReadWriteTimeout = 10000;
                    request.UserAgent = "Mozilla/5.0 (compatible; CodexUsageCard/" + ProductVersion + ")";
                    request.Accept = IsSourceAsset(url) ? "*/*" : "text/html";
                    request.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
                    using (deadline.Token.Register(request.Abort))
                    using (var response = (HttpWebResponse)request.GetResponse())
                    {
                        var code = (int)response.StatusCode;
                        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308)
                        {
                            Uri next;
                            if (hop == 3 || !Uri.TryCreate(current, response.Headers[HttpResponseHeader.Location], out next) ||
                                next.Scheme != origin.Scheme || next.IdnHost != origin.IdnHost || next.Port != origin.Port || next.UserInfo.Length != 0)
                                throw new InvalidDataException("ModelDial redirect outside the verified origin or limit");
                            current = next;
                            continue;
                        }
                        if (response.StatusCode != HttpStatusCode.OK) throw new InvalidDataException("ModelDial request failed");
                        using (var reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                        {
                            if (url == SourceUrl || IsSourceAsset(url)) return ReadEvidence(reader, url == SourceUrl);
                            var buffer = new char[4096]; var text = new StringBuilder(); int count;
                            while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                            {
                                if (text.Length + count > MaximumResponse) throw new InvalidDataException("ModelDial response too large");
                                text.Append(buffer, 0, count);
                            }
                            return text.ToString();
                        }
                    }
                }
            }
            throw new InvalidDataException("ModelDial redirect limit exceeded");
        }

        public static volatile bool Paused = true;
        public static async Task RunAsync(string root)
        {
            if (Revision == 0) Warm(root);
            var forceNext = false;
            while (true)
            {
                try
                {
                    if (Paused)
                    {
                        using (var idle = new CancellationTokenSource())
                        {
                            lock (Gate) wakeSignal = idle;
                            try { if (Paused) await Task.Delay(Timeout.Infinite, idle.Token); }
                            catch (TaskCanceledException) { }
                            finally { lock (Gate) if (ReferenceEquals(wakeSignal, idle)) wakeSignal = null; }
                        }
                        continue;
                    }
                    var hadPlans = HasPlans;
                    var state = Check(root, DateTimeOffset.UtcNow, Fetch, FetchPublic, force: forceNext);
                    forceNext = false;
                    if (!hadPlans && state["plans"] != null)
                    {
                        var notify = OnFirstSuccess;
                        if (notify != null)
                        {
                            try { notify(); }
                            catch (Exception error) { LogStartup("reference-followup-failed", 0, error); }
                        }
                    }
                    var next = DateTimeOffset.Parse((string)state["nextCheckAt"], CultureInfo.InvariantCulture);
                    var delay = next - DateTimeOffset.UtcNow;
                    using (var signal = new CancellationTokenSource())
                    {
                        lock (Gate) wakeSignal = signal;
                        try { await Task.Delay(delay > TimeSpan.Zero ? delay : TimeSpan.FromSeconds(1), signal.Token); }
                        catch (TaskCanceledException) { forceNext = Current["errorCode"] != null || Current["legacyErrorCode"] != null; }
                        finally { lock (Gate) if (ReferenceEquals(wakeSignal, signal)) wakeSignal = null; }
                    }
                }
                catch (Exception error)
                {
                    forceNext = false;
                    LogStartup("reference-refresh-failed", 0, error);
                    await Task.Delay(TimeSpan.FromMinutes(1));
                }
            }
        }
    }
}
