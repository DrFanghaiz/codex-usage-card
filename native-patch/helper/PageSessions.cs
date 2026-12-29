using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    #region Page sessions
    private sealed class PageSessions : IDisposable
    {
        private readonly object gate = new object();
        private readonly Dictionary<string, CdpSocket> sockets = new Dictionary<string, CdpSocket>();
        private bool closed;
        private int notifiedNetworkGeneration;
        public readonly TaskCompletionSource<bool> Ready = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource<bool> Completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        public void Start(CdpTarget target, bool retryOnFailure = true)
        {
            lock (gate)
            {
                if (closed || sockets.ContainsKey(target.WebSocketDebuggerUrl)) return;
                var socket = new CdpSocket(target.WebSocketDebuggerUrl);
                sockets.Add(target.WebSocketDebuggerUrl, socket);
                socket.OnEvent = message => {
                    var created = TargetFromEvent(message, target.WebSocketDebuggerUrl);
                    if (created != null) Start(created);
                };
                Task.Run(async () => {
                    try
                    {
                        using (socket)
                        {
                            socket.Connect();
                            lock (gate) { if (closed || CurrentLogin != socket.Login || socket.Login.Dormant) return; }
                            ResetPageSession(socket);
                            SendCommand(socket, "Target.setDiscoverTargets", new Dictionary<string, object> { { "discover", true } });
                            InstallForCurrentAndFuturePages(socket);
                            string requestId;
                            if (CurrentLogin == socket.Login && !socket.Login.Dormant && PageDataRequested(socket, out requestId))
                                QueuePageReply(socket, reply => PublishOfficialPayload(reply, requestId));
                            Ready.TrySetResult(true);
                            KeepSessionOpen(socket);
                        }
                        return;
                    }
                    catch
                    {
                        lock (gate)
                        {
                            if (closed) return;
                            sockets.Remove(target.WebSocketDebuggerUrl);
                            if (sockets.Count == 0) { Close(); return; }
                        }
                    }
                    if (!retryOnFailure) return;
                    await Task.Delay(1000);
                    lock (gate) { if (closed || CurrentLogin != socket.Login || socket.Login.Dormant) return; }
                    try
                    {
                        foreach (var candidate in await FindTargetsAsync())
                            if (candidate.WebSocketDebuggerUrl == target.WebSocketDebuggerUrl) Start(candidate, false);
                    }
                    catch (Exception error) { LogStartup("page-rediscovery-failed", 0, error); }
                });
            }
        }

        public void NetworkChanged(int generation)
        {
            lock (gate)
            {
                if (closed || generation <= notifiedNetworkGeneration) return;
                notifiedNetworkGeneration = generation;
                foreach (var socket in sockets.Values)
                    QueuePageReply(socket, reply => Evaluate(reply,
                        "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                        ")globalThis.__codexQuotaNetworkChanged?.(" + generation.ToString(CultureInfo.InvariantCulture) + ")"));
            }
        }

        public void UpdateSettingsChanged(Dictionary<string, object> settings)
        {
            lock (gate)
            {
                if (closed) return;
                var json = Json.Serialize(settings);
                foreach (var socket in sockets.Values)
                    QueuePageReply(socket, reply => Evaluate(reply,
                        "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                        ")globalThis.__codexQuotaUpdateSettingsChanged?.(" + json + ")"));
            }
        }

        public void SelfUpdateStatusChanged(Dictionary<string, object> status)
        {
            if (status == null) return;
            lock (gate)
            {
                if (closed) return;
                var json = Json.Serialize(status);
                foreach (var socket in sockets.Values)
                    QueuePageReply(socket, reply => Evaluate(reply,
                        "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                        ")globalThis.__codexQuotaSelfUpdateStatusChanged?.(" + json + ")"));
            }
        }

        public void ReferenceUpdated(string scope, CdpSocket exclude = null)
        {
            lock (gate)
            {
                if (closed) return;
                foreach (var socket in sockets.Values)
                {
                    if (socket == exclude || socket.Scope != scope) continue;
                    QueuePageReply(socket, reply => Evaluate(reply,
                        "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                        ")globalThis.__codexQuotaReferenceUpdated?.()"));
                }
            }
        }

        public void ReferenceUpdatedSocket(CdpSocket target)
        {
            if (target == null) return;
            lock (gate)
            {
                if (closed || !sockets.ContainsValue(target)) return;
                var scope = target.Scope;
                QueuePageReply(target, reply => Evaluate(reply,
                    "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                    ")globalThis.__codexQuotaReferenceUpdated?.()"));
            }
        }

        public void Close()
        {
            lock (gate)
            {
                if (closed) return;
                closed = true;
                foreach (var socket in sockets.Values) socket.Close();
                // Restart discovery when all renderers are gone or the login changes.
                Ready.TrySetResult(false);
                Completion.TrySetException(new IOException("Codex page session ended"));
            }
        }

        public void Dispose() { Close(); }
    }
    #endregion

    private static void InstallForCurrentAndFuturePages(CdpSocket socket)
    {
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        // Renderer caches survive Helper upgrades; only the installed version changes here.
        var initialization = "globalThis.__codexQuotaSessionScope=" + Json.Serialize(socket.Scope) +
            ";globalThis.__codexQuotaReferencePlan=" + Json.Serialize(ReferencePlans.Read(AppDomain.CurrentDomain.BaseDirectory, socket.Login.AccountKey)) +
            ";globalThis.__codexQuotaMode=" + Json.Serialize(socket.Login.AccountKey == null ? "local" : "account") +
            ";globalThis.__codexQuotaNetworkGeneration=" + Volatile.Read(ref NetworkGeneration).ToString(CultureInfo.InvariantCulture) +
            ";globalThis.__codexQuotaInstalledVersion=" + Json.Serialize(ProductVersion) +
            ";globalThis.__codexQuotaSelfUpdateStatus=" + Json.Serialize(SelfUpdates.ReadStatus(AppDomain.CurrentDomain.BaseDirectory)) +
            ";globalThis.__codexQuotaUpdateSettings=" + Json.Serialize(ReleaseUpdates.ReadSettings(AppDomain.CurrentDomain.BaseDirectory)) +
            ";if(globalThis.__codexQuotaReleasePayload&&typeof globalThis.__codexQuotaReleasePayload==='object')" +
            "globalThis.__codexQuotaReleasePayload.currentVersion=" + Json.Serialize(ProductVersion) + ";";
        SendCommand(socket, "Page.enable", new Dictionary<string, object>());
        SendCommand(socket, "Runtime.enable", new Dictionary<string, object>());
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        // Chromium removes these registrations when the owning CDP session detaches.
        SendCommand(socket, "Page.addScriptToEvaluateOnNewDocument", new Dictionary<string, object>
        {
            { "source", initialization }
        });
        SendCommand(socket, "Page.addScriptToEvaluateOnNewDocument", new Dictionary<string, object>
        {
            { "source", NativeScript }
        });
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        Evaluate(socket, initialization);
        Evaluate(socket, NativeScript);
    }

    private static void ResetPageSession(CdpSocket socket)
    {
        Evaluate(socket, @"(() => {
            if (typeof globalThis.__codexQuotaDomReadyHandler === 'function') {
                document.removeEventListener('DOMContentLoaded', globalThis.__codexQuotaDomReadyHandler);
            }
            if (typeof globalThis.__codexQuotaResetSession === 'function') {
                globalThis.__codexQuotaResetSession();
            }
            globalThis.__codexQuotaOfficialCardObserver?.disconnect?.();
            globalThis.__codexQuotaReleaseCleanup?.();
            globalThis.__codexQuotaMotionCleanup?.();
            globalThis.__codexQuotaNoticeCleanup?.();
            globalThis.__codexQuotaLocalUsageCleanup?.();
            globalThis.__codexQuotaTurnUsageCleanup?.();
            globalThis.__codexQuotaGeometryCleanup?.();
            globalThis.__codexQuotaThemeCleanup?.();
            globalThis.__codexQuotaSettingsCleanup?.();
            if (typeof globalThis.__codexQuotaAutoRefreshHandler === 'function') {
                window.removeEventListener('focus', globalThis.__codexQuotaAutoRefreshHandler);
                document.removeEventListener('visibilitychange', globalThis.__codexQuotaAutoRefreshHandler);
            }
            clearTimeout(globalThis.__codexQuotaAutoRefreshTimer);
            clearTimeout(globalThis.__codexQuotaDiagnosisTimer);
            for (const id of [
                'codex-quota-trigger', 'codex-quota-footer', 'codex-quota-popover',
                'codex-official-usage-host', 'codex-api-usage-host',
                'cq-inline-announcement', 'cq-refresh-message',
                'cq-local-usage', 'cq-settings',
                'cq-conversation-trigger', 'cq-conversation-total',
                'codex-native-compact-usage-style'
            ]) {
                const node = document.getElementById(id);
                if (node) {
                    try { if (node.matches?.(':popover-open')) node.hidePopover?.(); } catch {}
                    node.remove();
                }
            }
            for (const node of document.querySelectorAll('.cq-turn-usage')) node.remove();
            for (const node of document.querySelectorAll('[data-codex-quota-source]')) node.removeAttribute('data-codex-quota-source');
            const preserve = new Set([
                '__codexQuotaUiRevision',
                '__codexQuotaReleaseSeen',
                '__codexQuotaSelfUpdateSeen'
            ]);
            for (const key of Object.keys(globalThis)) {
                if (key.startsWith('__codexQuota') && !preserve.has(key)) {
                    try { delete globalThis[key]; } catch {}
                }
            }
        })();");
    }

    private static void KeepSessionOpen(CdpSocket socket)
    {
        while (true)
        {
            // Page events are consumed so they cannot build up in the local socket buffer.
            ConsoleRequest request;
            if (socket.PendingEvents.Count > 0) request = socket.PendingEvents.Dequeue();
            else
            {
                var message = socket.ReceiveText();
                if (socket.OnEvent != null) socket.OnEvent(message);
                if (message.IndexOf("__codexQuota", StringComparison.Ordinal) < 0) continue;
                request = ReadConsoleRequest(Json.DeserializeObject(message) as Dictionary<string, object>);
            }
            if (request == null) continue;
            switch (request.Name)
            {
                case "__codexQuotaDoctorRequest__":
                    QueuePageReply(socket, reply => PublishDiagnosis(reply, request.Id)); break;
                case "__codexQuotaOfficialRequest__":
                    QueuePageReply(socket, reply => PublishOfficialPayload(reply, request.Id)); break;
                case "__codexQuotaLocalUsageRequest__":
                    PublishLocalUsage(socket, request.Id, request.Query); break;
                case "__codexQuotaSparkbarRequest__":
                    PublishLocalUsage(socket, request.Id, request.Query, sparkbar: true); break;
                case "__codexQuotaTurnUsageRequest__":
                    PublishTurnUsage(socket, request.Id, request.Query); break;
                case "__codexQuotaReleaseRequest__":
                    PublishRelease(socket, request.Id, request.Argument == "force"); break;
                case "__codexQuotaSelfUpdateRequest__":
                    if (IsRequestFromMainPage(socket, request.ContextId))
                        PublishSelfUpdate(socket, request.Id, request.Argument, request.Retry);
                    break;
                case "__codexQuotaSelfUpdateStatusRequest__":
                    if (IsRequestFromMainPage(socket, request.ContextId))
                        QueuePageReply(socket, reply => PublishSelfUpdateStatus(reply, request.Id));
                    break;
                case "__codexQuotaNetworkRequest__":
                    QueuePageReply(socket, reply => PublishNetworkSettings(reply, request.Id, request.Query)); break;
                case "__codexQuotaUpdateSettingsRequest__":
                    if (IsRequestFromMainPage(socket, request.ContextId))
                        PublishUpdateSettings(socket, request.Id, request.Query);
                    break;
                case "__codexQuotaSyncRequest__":
                    if (ReadSyncQuery(socket, request))
                        QueuePageReply(socket, reply => PublishSyncSettings(reply, request));
                    break;
            }
        }
    }

    #region Reply queue
    private static void QueuePageReply(CdpSocket socket, Action<CdpSocket> send)
    {
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        Task.Run(() => {
            using (var reply = new CdpSocket(socket.Endpoint))
            {
                if (reply.Login != socket.Login || CurrentLogin != socket.Login || socket.Login.Dormant) return;
                try { reply.Connect(); send(reply); }
                catch (Exception error) { LogStartup("page-reply-failed", 0, error); }
            }
        });
    }
    #endregion

    #region Console requests
    private sealed class ConsoleRequest
    {
        public string Name, Id, Argument;
        public bool Retry;
        public int ContextId;
        public Dictionary<string, object> Query;
    }

    private static bool ValidRequestId(string value)
    {
        return value != null && value.Length <= 80 && Regex.IsMatch(value, "\\A[A-Za-z0-9-]+\\z");
    }

    private static ConsoleRequest ReadConsoleRequest(Dictionary<string, object> root)
    {
        if (root == null || StringValue(root, "method") != "Runtime.consoleAPICalled") return null;
        var parameters = root.ContainsKey("params") ? root["params"] as Dictionary<string, object> : null;
        var args = parameters != null && parameters.ContainsKey("args") ? parameters["args"] as object[] : null;
        var argument = args != null && args.Length >= 1 && args.Length <= 4 ? args[0] as Dictionary<string, object> : null;
        if (argument == null || StringValue(argument, "type") != "string") return null;
        var name = StringValue(argument, "value");
        var usageQuery = name == "__codexQuotaLocalUsageRequest__" || name == "__codexQuotaSparkbarRequest__" ||
            name == "__codexQuotaTurnUsageRequest__" || name == "__codexQuotaNetworkRequest__" ||
            name == "__codexQuotaUpdateSettingsRequest__";
        var legacy = name == "__codexQuotaOfficialRequest__" || name == "__codexQuotaDoctorRequest__";
        var release = name == "__codexQuotaReleaseRequest__";
        var selfUpdate = name == "__codexQuotaSelfUpdateRequest__";
        var selfUpdateStatus = name == "__codexQuotaSelfUpdateStatusRequest__";
        if (!usageQuery && !legacy && !release && !selfUpdate && !selfUpdateStatus && name != "__codexQuotaSyncRequest__") return null;
        if (args.Length == 4 && !selfUpdate) return null;
        if (args.Length == 1) return legacy ? new ConsoleRequest { Name = name } : null;
        if (args.Length == 2 ? usageQuery || selfUpdate : !(usageQuery || selfUpdate || release)) return null;
        var id = args[1] as Dictionary<string, object>;
        var requestId = id == null ? null : StringValue(id, "value");
        if (id == null || StringValue(id, "type") != "string" || !ValidRequestId(requestId)) return null;
        var request = new ConsoleRequest { Name = name, Id = requestId };
        if (args.Length == 4)
        {
            var flag = args[3] as Dictionary<string, object>;
            if (flag == null || StringValue(flag, "type") != "string" || StringValue(flag, "value") != "retry") return null;
            request.Retry = true;
        }
        if (selfUpdate || release && args.Length == 3)
        {
            var option = args[2] as Dictionary<string, object>;
            if (option == null || StringValue(option, "type") != "string") return null;
            request.Argument = StringValue(option, "value");
            if (release && request.Argument != "force" && request.Argument != "") return null;
        }
        if (selfUpdate || selfUpdateStatus || name == "__codexQuotaSyncRequest__" || name == "__codexQuotaUpdateSettingsRequest__")
        {
            object context;
            if (!parameters.TryGetValue("executionContextId", out context) || !(context is int) || (int)context <= 0) return null;
            request.ContextId = (int)context;
        }
        if (usageQuery)
        {
            var query = args[2] as Dictionary<string, object>;
            var text = query == null ? null : StringValue(query, "value");
            if (query == null || StringValue(query, "type") != "string" || text == null || text.Length > 512 * 1024) return null;
            try { request.Query = Json.DeserializeObject(text) as Dictionary<string, object>; }
            catch (ArgumentException) { return null; }
            if (request.Query == null) return null;
        }
        return request;
    }
    #endregion

    #region Quota and network replies
    private static bool PageDataRequested(CdpSocket socket, out string requestId)
    {
        requestId = null;
        const string prefix = "__codexQuotaOfficial";
        var result = Evaluate(socket, "({needsData:globalThis[" + Json.Serialize(prefix + "NeedsData") + "]===true,id:globalThis[" +
            Json.Serialize(prefix + "RequestId") + "]??null})");
        var remote = result.ContainsKey("result") ? result["result"] as Dictionary<string, object> : null;
        var value = remote != null && remote.ContainsKey("value") ? remote["value"] as Dictionary<string, object> : null;
        if (value == null || !value.ContainsKey("needsData") || !(value["needsData"] is bool) || !(bool)value["needsData"]) return false;
        object id;
        if (value.TryGetValue("id", out id) && id != null)
        {
            if (!(id is string) || !ValidRequestId((string)id)) return false;
            requestId = (string)id;
        }
        return true;
    }

    private static void PublishOfficialPayload(CdpSocket socket, string requestId = null)
    {
        if (socket.Login.AccountKey == null || socket.Login.Dormant || CurrentLogin != socket.Login) return;
        var payload = SharedPayload(socket.Scope, socket.Generation);
        if (CurrentLogin != socket.Login) return;
        Evaluate(socket, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
            "&&typeof globalThis.__codexQuotaUpdateOfficial==='function')globalThis.__codexQuotaUpdateOfficial(" +
            Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
    }

    private static void PublishNetworkSettings(CdpSocket socket, string requestId, Dictionary<string, object> query)
    {
        Dictionary<string, object> result;
        lock (PayloadGate)
        {
            if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
            try { result = ChangeNetworkSettings(query); }
            catch (Exception error)
            {
                if (!(error is NetworkConfigurationException || error is ArgumentException || error is FormatException ||
                    error is InvalidOperationException || error is CryptographicException || error is IOException ||
                    error is UnauthorizedAccessException || error is System.Security.SecurityException)) throw;
                result = new Dictionary<string, object> { { "errorCode", "NETWORK_CONFIG_UNAVAILABLE" } };
            }
        }
        if (CurrentLogin == socket.Login && !socket.Login.Dormant)
            Evaluate(socket, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                ")globalThis.__codexQuotaUpdateNetwork?.(" + Json.Serialize(result) + "," + Json.Serialize(requestId) + ")");
    }
    #endregion

    internal static string LocalEvidenceRevision(string root, string logs, string accountKey,
        DateTimeOffset histFrom, DateTimeOffset histToLimit, DateTimeOffset now)
    {
        return LocalUsage.LedgerRevision(logs) + "|" +
            RecentUsage.HistoryRevision(root, accountKey, histFrom, histToLimit, now);
    }

    internal static Map CheckCachedInterval(string root, string logs, string accountKey, Map saved, bool membersOpen, Func<bool> active)
    {
        if (accountKey == null || saved == null || !active()) return null;
        UsageSync.RefreshMembersCache(root, logs, accountKey, active);
        if (!active()) return null;
        var now = DateTimeOffset.UtcNow;
        var current = new UsageSync.PeerView(root, accountKey);
        var histFrom = (DateTimeOffset)saved["histFrom"];
        var histToLimit = (DateTimeOffset)saved["histToLimit"];
        var localRevision = LocalEvidenceRevision(root, logs, accountKey, histFrom, histToLimit, now);
        object rawExpires;
        bool stateExpired = saved.TryGetValue("stateExpiresTicks", out rawExpires) && rawExpires is long &&
            (long)rawExpires > 0 && now.UtcTicks > (long)rawExpires;
        bool unchanged = !stateExpired &&
            current.Revision == (string)saved["revision"] &&
            ReferenceRevision() == (string)saved["refRevision"] &&
            localRevision == (string)saved["localRevision"];
        if (!unchanged) return new Map { { "refreshInterval", true } };
        if (!membersOpen) return new Map { { "unchanged", true } };
        // Render presence from the same snapshot that passed the revision check. Do not
        // serialize any of the Helper's private cache keys or rebuild a superseded group.
        var view = new Map { { "start", saved["start"] }, { "end", saved["end"] }, { "local", saved["local"] } };
        UsageSync.AttachInterval(root, logs, accountKey, view,
            DateTimeOffset.Parse((string)view["start"], CultureInfo.InvariantCulture),
            DateTimeOffset.Parse((string)view["end"], CultureInfo.InvariantCulture), active,
            refresh: false, membersOnly: true, billing: (LocalUsage.Billing)saved["timeline"], view: current);
        view.Remove("local");
        return active() ? new Map { { "interval", view } } : null;
    }

    private static void PublishLocalUsage(CdpSocket socket, string requestId, Dictionary<string, object> range, bool sparkbar = false)
    {
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        var start = range == null ? null : StringValue(range, "start");
        var end = range == null ? null : StringValue(range, "end");
        if (sparkbar)
        {
            DateTime first, last;
            if (!DateTime.TryParseExact(start, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out first) ||
                !DateTime.TryParseExact(end, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out last) ||
                (last - first).Days != 4) return;
        }
        var intervalStart = !sparkbar && range != null && range.ContainsKey("intervalStart") ? StringValue(range, "intervalStart") : null;
        var intervalEnd = !sparkbar && range != null && range.ContainsKey("intervalEnd") ? StringValue(range, "intervalEnd") : null;
        var timeZone = range != null && range.ContainsKey("timeZone") ? StringValue(range, "timeZone") : null;
        var period = !sparkbar && range != null && range.ContainsKey("period") ? StringValue(range, "period") : null;
        double cycleResetValue;
        double? cycleResetAt = !sparkbar && range != null && NumberValue(range, "cycleResetAt", out cycleResetValue) && cycleResetValue > 0 ? (double?)cycleResetValue : null;
        var referencePlan = range == null ? "" : StringValue(range, "referencePlan");
        var target = socket.Endpoint;
        var scope = socket.Scope;
        var accountKey = socket.Login.AccountKey;
        object saveFlag, refreshFlag, cacheFlag;
        var cacheOnly = range != null && range.TryGetValue("cacheOnly", out cacheFlag) && object.Equals(cacheFlag, true);
        object skipFlag;
        var skipSync = range != null && range.TryGetValue("skipSync",out skipFlag) && object.Equals(skipFlag,true);
        if (cacheOnly)
        {
            // Keep the panel's selected period and local totals. A presence tick must not reopen history.
            var saved = socket.MemberInterval;
            if (accountKey == null || saved == null) return;
            object openFlag;
            var membersOpen = !(range != null && range.TryGetValue("membersOpen", out openFlag) && object.Equals(openFlag, false));
            QueuePageReply(socket, reply => {
                if (CurrentLogin != socket.Login || saved != socket.MemberInterval) return;
                var response = CheckCachedInterval(AppDomain.CurrentDomain.BaseDirectory, ConfigurationRoot(), accountKey,
                    saved, membersOpen, () => CurrentLogin == socket.Login && saved == socket.MemberInterval);
                if (response == null || CurrentLogin != socket.Login || saved != socket.MemberInterval) return;
                Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                    ") globalThis.__codexQuotaUpdateLocalUsage?.(" + Json.Serialize(response) + "," + Json.Serialize(requestId) + ")");
            });
            return;
        }
        if (!sparkbar) socket.LatestUsageRequest = requestId;
        var savePlan = !sparkbar && range != null && range.TryGetValue("saveReferencePlan", out saveFlag) && saveFlag is bool && (bool)saveFlag;
        var refreshRef = !sparkbar && range != null && range.TryGetValue("refreshReference", out refreshFlag) && refreshFlag is bool && (bool)refreshFlag;
        var saveFailed = false;
        if (savePlan)
        {
            try
            {
                if (CurrentLogin != socket.Login || accountKey == null) throw new IOException("Login session changed");
                UsageSync.SaveReferencePlan(AppDomain.CurrentDomain.BaseDirectory, accountKey, referencePlan, () => CurrentLogin == socket.Login);
            }
            catch { saveFailed = true; }
            if (!saveFailed) InvalidatePreviewForTierChange(socket.Login, cycleResetAt, alreadyInvalidated: true);
        }
        Task.Run(async () => {
            if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
            var root = AppDomain.CurrentDomain.BaseDirectory;
            // A new range can supersede a pending save reply. Price and acknowledge the
            // same persisted selection even on that next read or after a rejected write.
            var persistedPlan = sparkbar || accountKey == null ? null : ReferencePlans.Read(root, accountKey);
            var proTier = ReferencePlans.Tier(persistedPlan ?? referencePlan);
            UsageSync.PeerView previous = null;
            string previousRefRevision = null;
            string previousLocalRevision = null;
            DateTimeOffset previousHistFrom = default(DateTimeOffset);
            DateTimeOffset previousHistToLimit = default(DateTimeOffset);
            string initialPlanName = "";
            Map payload = null;
            Task syncPending = null;
            bool initialReady = false;

            bool SendPayload(Map data, bool requireLatest)
            {
                if (savePlan) data["referencePlanSaved"] = !saveFailed;
                if (saveFailed) data["referencePlanSaveError"] = true;
                if (persistedPlan != null) data["persistedReferencePlan"] = persistedPlan;
                if (CurrentLogin != socket.Login || (requireLatest && socket.LatestUsageRequest != requestId)) return false;
                try
                {
                    // Send cached data immediately. The page rejects replies for superseded requests.
                    using (var reply = new CdpSocket(target))
                    {
                        reply.Connect();
                        if (CurrentLogin != socket.Login || (requireLatest && socket.LatestUsageRequest != requestId)) return false;
                        Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                            " && typeof globalThis.__codexQuotaUpdateLocalUsage==='function') globalThis.__codexQuotaUpdateLocalUsage(" +
                            Json.Serialize(data) + "," + Json.Serialize(requestId) + ")");
                    }
                    return true;
                }
                catch { return false; } // The requesting page may have closed.
            }

            bool BuildPayload(bool allowSyncRefresh, UsageSync.PeerView existingPeers, out Task pendingSync, out string planOut)
            {
                pendingSync = null;
                planOut = "";
                try
                {
                    var now = DateTimeOffset.UtcNow;
                    var peers = existingPeers ?? (accountKey == null ? null : new UsageSync.PeerView(root, accountKey));
                    Dictionary<string, object> cycle = null;
                    var resolvedStart = start;
                    var resolvedIntervalStart = intervalStart;
                    if (period == "cycle" && accountKey != null && !String.IsNullOrEmpty(intervalEnd))
                    {
                        DateTimeOffset endInstant;
                        var endAt = DateTimeOffset.TryParse(intervalEnd, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out endInstant) ? endInstant : now;
                        if (endAt > now) endAt = now;
                        cycle = peers.History(root, accountKey, endAt, now).Current(cycleResetAt);
                        if (cycle != null)
                        {
                            var cycleStart = DateTimeOffset.Parse((string)cycle["startAt"], CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal);
                            if (cycleStart < endAt)
                            {
                                resolvedIntervalStart = (string)cycle["startAt"];
                                resolvedStart = LocalUsage.LocalDateString(cycleStart, timeZone);
                            }
                            else cycle = null;
                        }
                    }
                    var histFrom = now.AddDays(-1);
                    var histToLimit = DateTimeOffset.MaxValue;
                    DateTimeOffset parsedStart, parsedEnd;
                    if (!sparkbar && accountKey != null &&
                        !String.IsNullOrEmpty(resolvedIntervalStart) && !String.IsNullOrEmpty(intervalEnd) &&
                        DateTimeOffset.TryParse(resolvedIntervalStart, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out parsedStart) &&
                        DateTimeOffset.TryParse(intervalEnd, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out parsedEnd))
                    {
                        // QuoteCycles uses adjacent readings to confirm resets, including
                        // a delayed first observation after a historical selection.
                        histFrom = parsedStart.AddDays(-14);
                        histToLimit = period == "custom" ? parsedEnd.AddDays(14) : DateTimeOffset.MaxValue;
                        previousHistFrom = histFrom;
                        previousHistToLimit = histToLimit;
                        previousLocalRevision = LocalEvidenceRevision(root, ConfigurationRoot(), accountKey, histFrom, histToLimit, now);
                    }
                    Map account = null;
                    var billing = sparkbar || peers == null ? null : new LocalUsage.Billing();
                    if (billing != null) billing.LoadHistory = (from, to) =>
                        account = UsageSync.LoadBilling(root, accountKey, peers, billing, from, to, now);
                    payload = LocalUsage.Read(ConfigurationRoot(), resolvedStart, end, now, resolvedIntervalStart, intervalEnd,
                        localOnly: accountKey == null, timeZone: timeZone, accountKey: accountKey, billing: billing,
                        retained: peers == null ? null : new Func<long, long, LocalUsage.RetainedUsage>(peers.Retained));
                    if (period == "cycle")
                        payload["cycle"] = cycle ?? new Dictionary<string, object> { { "fallback", "week" } };
                    var official = LastPlan;
                    var planName = official != null && official["scope"] == scope ? official["plan"] : "";
                    planOut = planName;
                    previousRefRevision = ReferenceRevision();
                    Map reference = null;
                    if (accountKey != null)
                    {
                        reference = ModelDialReferences.Snapshot(planName, proTier);
                        payload["reference"] = reference;
                    }
                    if (!sparkbar && accountKey != null && payload.ContainsKey("interval"))
                    {
                        var interval = (Dictionary<string, object>)payload["interval"];
                        var from = DateTimeOffset.Parse(resolvedIntervalStart, CultureInfo.InvariantCulture);
                        var to = DateTimeOffset.Parse(intervalEnd, CultureInfo.InvariantCulture);
                        interval["account"] = account;
                        if (!billing.ClockChanged)
                            payload["reference"] = UsageSync.IntervalReference(root, ConfigurationRoot(), accountKey,
                                (Map)payload["reference"], peers, from, to, now, cycle, billing, (bool)account["crossReset"]);
                        else ((Map)payload["reference"])["basis"] = "unverified";
                        billing.ApplyPlanWindows();
                        Func<bool> active = () => CurrentLogin == socket.Login;
                        if (active()) pendingSync = UsageSync.AttachInterval(root, ConfigurationRoot(), accountKey, interval, from, to, active,
                            refresh: allowSyncRefresh && !skipSync, billing: billing, view: peers);
                        previous = peers;
                        if (socket.LatestUsageRequest == requestId)
                        {
                            var local = (Map)interval["local"];
                            socket.MemberInterval = new Map {
                                { "start", resolvedIntervalStart }, { "end", intervalEnd }, { "timeline", billing },
                                { "revision", peers.Revision }, { "refRevision", previousRefRevision },
                                { "localRevision", previousLocalRevision },
                                { "histFrom", histFrom }, { "histToLimit", histToLimit },
                                { "stateExpiresTicks", period != "custom" ? billing.StateExpiresTicks : 0L },
                                { "local", new Map { { "models", local["models"] }, { "eventCount", local["eventCount"] }, { "partial", local["partial"] } } }
                            };
                        }
                    }
                    if (accountKey != null)
                    {
                        // The five-day chart prices today only, even after a historical panel query.
                        var todayStart = payload.ContainsKey("todayStartTicks") ? (long)payload["todayStartTicks"] : 0;
                        payload.Remove("todayStartTicks");
                        if (sparkbar || todayStart > 0)
                            payload[sparkbar ? "reference" : "todayReference"] =
                                UsageSync.PreviewReference(root, accountKey, reference, todayStart, now.UtcTicks);
                    }
                    return true;
                }
                catch (ArgumentException) { payload = new Dictionary<string, object> { { "errorCode", "INVALID_RANGE" } }; return false; }
                catch { payload = new Dictionary<string, object> { { "errorCode", "LOCAL_USAGE_UNAVAILABLE" } }; return false; }
            }

            if (refreshRef && accountKey != null)
            {
                try
                {
                    var checkedState = ModelDialReferences.RefreshNow(root);
                    if (checkedState["plans"] != null && CurrentLogin == socket.Login)
                    {
                        var retryOfficial = LastPlan;
                        var retryPlan = retryOfficial != null && retryOfficial["scope"] == scope ? retryOfficial["plan"] : "";
                        if (!String.IsNullOrEmpty(retryPlan))
                            await RunFollowUpCalibrationAsync(root, socket.Login, retryPlan, retryPlan == "pro" ? proTier : "", excludeNotify: socket);
                    }
                }
                catch (Exception error) { LogStartup("reference-retry-failed", 0, error); }
            }

            initialReady = BuildPayload(allowSyncRefresh: true, existingPeers: null, out syncPending, out initialPlanName);

            bool shouldRefreshRef = initialReady && !sparkbar && !refreshRef && accountKey != null && !ModelDialReferences.HasPlans &&
                (initialPlanName == "" || initialPlanName == "plus" || initialPlanName == "pro") &&
                System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable();

            await RunLocalUsageFollowUpsAsync(
                syncPending,
                shouldRefreshRef ? (Func<Task>)(() => StartOnDemandReferenceRefresh(root, socket, requestId)) : null,
                () => CurrentLogin == socket.Login && (!sparkbar && socket.LatestUsageRequest == requestId),
                () => SendPayload(payload, requireLatest: false) && initialReady && !sparkbar && accountKey != null,
                (syncDone, refDone) => {
                    var peers = new UsageSync.PeerView(root, accountKey);
                    var peersChanged = previous == null || previous.Revision != peers.Revision;
                    var refChanged = ReferenceRevision() != previousRefRevision;
                    var localChanged = previousLocalRevision != null &&
                        LocalEvidenceRevision(root, ConfigurationRoot(), accountKey, previousHistFrom, previousHistToLimit, DateTimeOffset.UtcNow) != previousLocalRevision;
                    if (!peersChanged && !refChanged && !localChanged)
                    {
                        if (!syncDone) return true;
                        // The background pull only changed presence, leave the original accounting intact.
                        var saved = socket.MemberInterval;
                        if (saved == null || CurrentLogin != socket.Login || socket.LatestUsageRequest != requestId) return false;
                        var prior = (Map)payload["interval"];
                        UsageSync.AttachInterval(root, ConfigurationRoot(), accountKey, prior,
                            DateTimeOffset.Parse((string)saved["start"], CultureInfo.InvariantCulture),
                            DateTimeOffset.Parse((string)saved["end"], CultureInfo.InvariantCulture),
                            () => CurrentLogin == socket.Login, refresh: false, billing: (LocalUsage.Billing)saved["timeline"], view: peers);
                        return SendPayload(payload, requireLatest: true);
                    }
                    Task ignoredSync;
                    string ignoredPlan;
                    var ok = BuildPayload(allowSyncRefresh: false, existingPeers: peers, out ignoredSync, out ignoredPlan);
                    return SendPayload(payload, requireLatest: true) && ok;
                });
        });
    }

    private static Task StartOnDemandReferenceRefresh(string root, CdpSocket socket, string requestId)
    {
        return Task.Run(async () => {
            try
            {
                if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
                var revBefore = ReferenceRevision();
                var checkedState = ModelDialReferences.RefreshIfDue(root);
                if (CurrentLogin != socket.Login) return;
                bool calibrated = false;
                if (checkedState["plans"] != null)
                {
                    bool stillOwns = socket.LatestUsageRequest == requestId;
                    calibrated = await RunFollowUpCalibrationAsync(root, socket.Login, excludeNotify: stillOwns ? socket : null);
                    if (CurrentLogin != socket.Login) return;
                    if (stillOwns && socket.LatestUsageRequest != requestId)
                        NotifyReferenceUpdatedSocket(socket);
                }
                if (CurrentLogin == socket.Login && socket.LatestUsageRequest != requestId && !calibrated &&
                    ReferenceRevision() != revBefore)
                    NotifyReferenceUpdated(socket.Scope);
            }
            catch (Exception error) { LogStartup("reference-ondemand-failed", 0, error); }
        });
    }

    internal static async Task RunLocalUsageFollowUpsAsync(
        Task syncPending,
        Func<Task> startRefPending,
        Func<bool> isActive,
        Func<bool> sendInitial,
        Func<bool, bool, bool> sendFollowUp)
    {
        // Send the cached first screen before launching on-demand ModelDial/calibration work.
        if (!sendInitial()) return;
        if (!isActive()) return;
        Task refPending = startRefPending == null ? null : startRefPending();
        while (syncPending != null || refPending != null)
        {
            Task completed = syncPending != null && refPending != null
                ? await Task.WhenAny(syncPending, refPending)
                : (syncPending ?? refPending);
            bool syncDone = false;
            bool refDone = false;
            if (syncPending != null && (completed == syncPending || syncPending.IsCompleted))
            {
                syncDone = true;
                try { await syncPending; }
                catch (Exception error) { LogStartup("usage-sync-followup-failed", 0, error); }
                syncPending = null;
            }
            if (refPending != null && (completed == refPending || refPending.IsCompleted))
            {
                refDone = true;
                try { await refPending; }
                catch (Exception error) { LogStartup("reference-followup-failed", 0, error); }
                refPending = null;
            }
            if (!isActive()) return;
            if (!sendFollowUp(syncDone, refDone)) return;
        }
    }

    private static void PublishTurnUsage(CdpSocket socket, string requestId, Dictionary<string, object> query)
    {
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        object raw;
        var values = query != null && query.TryGetValue("turnIds", out raw) ? raw as object[] : null;
        var ids = values == null ? null : values.Select(value => value as string).ToArray();
        var anchors = query != null && query.TryGetValue("conversationTurnIds", out raw) ? raw as object[] : null;
        var conversationIds = anchors == null ? null : anchors.Select(value => value as string).ToArray();
        var plan = query == null ? "" : StringValue(query, "referencePlan");
        var tier = ReferencePlans.Tier(plan);
        var target = socket.Endpoint; var scope = socket.Scope;
        var localOnly = socket.Login.AccountKey == null;
        Task.Run(() => {
            if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
            Dictionary<string, object> payload;
            try
            {
                if ((ids == null) == (conversationIds == null)) throw new ArgumentException("Expected one usage scope");
                payload = LocalUsage.Read(ConfigurationRoot(), "2022-01-01", null, DateTimeOffset.UtcNow, null, null, ids, conversationIds, localOnly, accountKey: socket.Login.AccountKey);
                var official = LastPlan;
                var planName = official != null && official["scope"] == scope ? official["plan"] : "";
                var reference = localOnly ? null : ModelDialReferences.Snapshot(planName,tier);
                var rows = conversationIds == null ? (List<Map>)payload["turns"] : new List<Map> { payload["conversation"] as Map };
                foreach (var bounds in rows)
                {
                    if (bounds == null) continue;
                    var first = bounds.ContainsKey("firstUsageTicks") ? (long)bounds["firstUsageTicks"] : 0;
                    var last = first > 0 ? (long)bounds["lastUsageTicks"] : 0;
                    bounds.Remove("firstUsageTicks"); bounds.Remove("lastUsageTicks");
                    if (!localOnly && last>0)
                        (conversationIds == null ? bounds : payload)["reference"] = UsageSync.PreviewReference(
                            AppDomain.CurrentDomain.BaseDirectory,socket.Login.AccountKey,reference,first,last);
                }
            }
            catch (ArgumentException) { payload = new Dictionary<string, object> { { "errorCode", "INVALID_RANGE" } }; }
            catch { payload = new Dictionary<string, object> { { "errorCode", "LOCAL_USAGE_UNAVAILABLE" } }; }
            if (CurrentLogin != socket.Login) return;
            try
            {
                using (var reply = new CdpSocket(target))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                        " && typeof globalThis.__codexQuotaUpdateTurnUsage==='function') globalThis.__codexQuotaUpdateTurnUsage(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* The requesting page may have closed. */ }
        });
    }

    #region Sync requests
    private static bool IsRequestFromMainPage(CdpSocket socket, int contextId)
    {
        try
        {
            // The console also receives messages from embedded previews.
            var origin = SendCommand(socket, "Runtime.evaluate", new Map { { "contextId", contextId },
                { "expression", "this===this.top?this.location.href:null" }, { "returnByValue", true } });
            object remote;
            return origin.TryGetValue("result", out remote) && remote is Map && IsCodexPageUrl(StringValue((Map)remote, "value"));
        }
        catch (InvalidOperationException) { return false; }
    }

    private static bool ReadSyncQuery(CdpSocket socket, ConsoleRequest request)
    {
        try
        {
            if (!IsRequestFromMainPage(socket, request.ContextId)) return false;
            object remote;
            var read = SendCommand(socket, "Runtime.evaluate", new Map { { "contextId", request.ContextId },
                { "expression", "globalThis.__codexQuotaTakeSyncRequest?.(" + Json.Serialize(request.Id) + ")" }, { "returnByValue", true } });
            var text = read.TryGetValue("result", out remote) && remote is Map ? StringValue((Map)remote, "value") : null;
            if (text == null || text.Length > 512 * 1024) return false;
            request.Query = Json.DeserializeObject(text) as Map;
            return request.Query != null;
        }
        catch (InvalidOperationException) { return false; }
        catch (ArgumentException) { return false; }
    }

    private static void PublishSyncSettings(CdpSocket socket, ConsoleRequest request)
    {
        var login = socket.Login;
        if (CurrentLogin != login || login.Dormant) return;
        var result = UsageSync.Handle(AppDomain.CurrentDomain.BaseDirectory, ConfigurationRoot(), login.AccountKey, request.Query, () => CurrentLogin == login);
        if (CurrentLogin == login && !login.Dormant)
        {
            Evaluate(socket, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(login.Scope) +
                ")globalThis.__codexQuotaUpdateSync?.(" + Json.Serialize(result) + "," + Json.Serialize(request.Id) + ")");
            if (result.ContainsKey("estimateChanged"))
            {
                NotifyReferenceUpdated(login.Scope);
                if (result.ContainsKey("needOffer")) RunFollowUpCalibrationAsync(AppDomain.CurrentDomain.BaseDirectory,login);
            }
        }
    }
    #endregion

    private static void PublishRelease(CdpSocket socket, string requestId, bool force)
    {
        if (!ValidRequestId(requestId) || CurrentLogin != socket.Login || socket.Login.Dormant) return;
        var target = socket.Endpoint;
        var scope = socket.Scope;
        Task.Run(() => {
            if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
            var root = AppDomain.CurrentDomain.BaseDirectory;
            var payload = CheckForUpdates(root, force);
            payload["selfUpdate"] = SelfUpdates.ReadStatus(root);
            payload["updateSettings"] = ReleaseUpdates.ReadSettings(root);
            if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
            try
            {
                using (var reply = new CdpSocket(target))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                        " && typeof globalThis.__codexQuotaUpdateRelease==='function') globalThis.__codexQuotaUpdateRelease(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* A page may close while the independent release check is running. */ }
        });
    }

    private static void PublishUpdateSettings(CdpSocket socket, string requestId, Dictionary<string, object> query)
    {
        if (!ValidRequestId(requestId) || CurrentLogin != socket.Login || socket.Login.Dormant) return;
        var target = socket.Endpoint;
        var scope = socket.Scope;
        var login = socket.Login;
        Task.Run(() => {
            if (CurrentLogin != login || login.Dormant) return;
            var root = AppDomain.CurrentDomain.BaseDirectory;
            Dictionary<string, object> result;
            Dictionary<string, object> saved = null;
            try
            {
                if (query == null || query.Count == 0) result = ReleaseUpdates.ReadSettings(root);
                else
                {
                    saved = ReleaseUpdates.SaveSettings(root, query);
                    result = saved;
                }
            }
            catch (ArgumentException error)
            {
                var code = error.Message == "UPDATE_PROXY_INVALID" ? "UPDATE_PROXY_INVALID" : "UPDATE_SETTINGS_INVALID";
                result = new Dictionary<string, object> { { "errorCode", code } };
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException || error is InvalidOperationException)
            {
                result = new Dictionary<string, object> { { "errorCode", "UPDATE_SETTINGS_UNAVAILABLE" } };
            }
            if (CurrentLogin == login && !login.Dormant)
            {
                try
                {
                    using (var reply = new CdpSocket(target))
                    {
                        reply.Connect();
                        Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(scope) +
                            ")globalThis.__codexQuotaUpdateSettingsReply?.(" + Json.Serialize(result) + "," + Json.Serialize(requestId) + ")");
                    }
                }
                catch { /* The originating window may have closed; still broadcast saved settings. */ }
            }
            if (saved != null)
            {
                var active = ActivePageSessions;
                if (active != null) active.UpdateSettingsChanged(saved);
            }
        });
    }

    private static void PublishSelfUpdateStatus(CdpSocket socket, string requestId)
    {
        if (!ValidRequestId(requestId) || CurrentLogin != socket.Login || socket.Login.Dormant) return;
        var status = SelfUpdates.ReadStatus(AppDomain.CurrentDomain.BaseDirectory);
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        Evaluate(socket, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
            ")globalThis.__codexQuotaSelfUpdateStatusReply?.(" + Json.Serialize(status) + "," + Json.Serialize(requestId) + ")");
    }

    private static void PublishSelfUpdate(CdpSocket socket, string requestId, string version, bool retry)
    {
        if (!ValidRequestId(requestId) || !ReleaseUpdates.ValidVersion(version) || CurrentLogin != socket.Login || socket.Login.Dormant) return;
        void Send(Map payload)
        {
            if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
            try
            {
                using (var reply = new CdpSocket(socket.Endpoint))
                {
                    reply.Connect();
                    Evaluate(reply, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                        " && typeof globalThis.__codexQuotaUpdateSelfUpdate==='function') globalThis.__codexQuotaUpdateSelfUpdate(" +
                        Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
                }
            }
            catch { /* The update continues if the requesting page closes. */ }
        }

        // SelfUpdates emits on a single worker. Queue in order without waiting on CDP in the download loop.
        Task sent = Task.CompletedTask;
        Task.Run(() => SelfUpdates.Run(AppDomain.CurrentDomain.BaseDirectory, version,
            payload => sent = sent.ContinueWith(_ => Send(payload), TaskScheduler.Default),
            ReleaseUpdates.Fetch, () => SettingsProxy(ReadNetworkSettings(), null), SelfUpdates.Launch, retry: retry));
    }

    #region Diagnosis payload
    private static Dictionary<string, object> SanitizeDiagnosis(Dictionary<string, object> raw)
    {
        if (raw == null) throw new InvalidOperationException("Invalid diagnosis");
        var result = new Dictionary<string, object>();
        foreach (var key in new[] { "Installed", "TaskFound", "TaskActionMatches", "HelperFilePresent", "HelperWindowless",
            "CodexRunning", "CdpEndpointFound", "MainPageFound", "CardVisible" })
        {
            object value;
            if (!raw.TryGetValue(key, out value) || (value != null && !(value is bool)))
                throw new InvalidOperationException("Invalid diagnosis status");
            result[key] = value;
        }
        foreach (var key in new[] { "HelperProcessCount", "WindowCount", "VisibleCardCount", "UninspectedWindowCount" })
        {
            object count;
            if (raw.TryGetValue(key, out count) && (count == null || (count is int && (int)count >= 0)))
                result[key] = count;
        }
        object startupPrompt;
        if (raw.TryGetValue("StartupPromptVisible", out startupPrompt))
        {
            if (!(startupPrompt is bool)) throw new InvalidOperationException("Invalid startup prompt status");
            result["StartupPromptVisible"] = startupPrompt;
        }
        foreach (var entry in new[] {
            new[] { "ActivationState", "InspectionFailed", "NotInstalled", "TaskActionMismatch", "HelperMissing", "TaskNotRunning",
                "HelperNotRunning", "HelperMultipleProcesses", "HelperWindowVisible", "InstalledWaitingForCodex",
                "InstalledWaitingForDebugPort", "InstalledWaitingForMainPage", "AwaitingStartupDecision", "Active", "InstalledCardMissing" },
            new[] { "TaskState", "Unknown", "Disabled", "Queued", "Ready", "Running" },
            new[] { "CardKind", "Api", "Official", "Local", "Mixed" }
        })
        {
            var value = StringValue(raw, entry[0]);
            result[entry[0]] = Array.IndexOf(entry, value, 1) >= 1 ? value : null;
        }
        var allowedCodes = new HashSet<string>(new[] { "TASK_INSPECTION_FAILED", "TASK_NOT_FOUND", "TASK_ACTION_MISMATCH",
            "TASK_NOT_RUNNING", "HELPER_FILE_NOT_FOUND", "HELPER_INSPECTION_FAILED", "HELPER_NOT_RUNNING",
            "HELPER_MULTIPLE_PROCESSES", "HELPER_WINDOW_VISIBLE", "CODEX_INSPECTION_FAILED", "CODEX_NOT_RUNNING",
            "CDP_PORT_UNAVAILABLE", "CDP_ENDPOINT_UNAVAILABLE", "CDP_MAIN_PAGE_UNAVAILABLE", "CDP_MAIN_PAGE_AMBIGUOUS",
            "CARD_NOT_VISIBLE", "CARD_INSPECTION_FAILED", "CDP_INSPECTION_FAILED", "STARTUP_CONFIRMATION_PENDING" });
        var codes = raw.ContainsKey("StageCodes") ? raw["StageCodes"] as object[] : null;
        var safeCodes = new List<string>();
        if (codes != null) foreach (var code in codes)
            if (code is string && allowedCodes.Contains((string)code)) safeCodes.Add((string)code);
        result["StageCodes"] = safeCodes;
        var sync = raw.ContainsKey("SyncDiagnostics") ? raw["SyncDiagnostics"] as object[] : null;
        if (sync != null)
        {
            var allowed = new HashSet<string>(new[] { "NotConfigured", "ConfigUnreadable", "ConfigInvalid", "Disabled", "NoCache",
                "CacheMismatch", "CacheUnreadable", "Attention", "Manual", "RecentPresence", "NoRecentPresence",
                "READ", "HISTORY", "CONFLICT", "NETWORK", "TIMEOUT", "AUTH", "OTHER", "SCAN_INCOMPLETE", "UPLOAD_PENDING",
                "HISTORY_HELD", "ACCOUNT_UNCONFIRMED", "SOURCE_UNCONFIRMED", "BILLING_PARTIAL", "PEER_ERROR", "PEER_COVERAGE_STALE", "LOCAL_USAGE_UNAVAILABLE",
                "SYNC_AUTH_FAILED", "SYNC_NETWORK_ERROR", "SYNC_PROVIDER_UNSUPPORTED", "REQUEST_TIMEOUT", "HISTORY_READ_FAILED", "HISTORY_CORRUPT" });
            var summaries = new List<string[]>();
            foreach (var account in sync.OfType<Dictionary<string,object>>())
            {
                var warnings = account.ContainsKey("Warnings") ? account["Warnings"] as object[] : null;
                var values = new[] { StringValue(account,"State"), StringValue(account,"Detail") }
                    .Concat((warnings ?? new object[0]).OfType<string>()).Where(allowed.Contains).Distinct().ToArray();
                if (values.Length>0) summaries.Add(values);
            }
            result["SyncChecks"] = summaries;
        }
        var calibration = raw.ContainsKey("Calibration") ? raw["Calibration"] as object[] : null;
        if (calibration != null)
        {
            var checks = new List<Dictionary<string,object>>();
            foreach (var item in calibration.OfType<Dictionary<string,object>>())
            {
                var plan = StringValue(item,"Plan");
                if (!new[] {"pro100","pro200","pro500","plus"}.Contains(plan)) continue;
                var check = new Dictionary<string,object> { { "Plan",plan } };
                checks.Add(check);
                if (StringValue(item,"Error")=="Unreadable") { check["Error"]="Unreadable"; continue; }
                var counts = new Dictionary<string,int>();
                var rawCounts = item.ContainsKey("Rejections") ? item["Rejections"] as Dictionary<string,object> : null;
                if (rawCounts!=null) foreach (var key in new[] {"small","partial","conflict","invalid","empty","mixed","edge","paid","unattributed"})
                    if (rawCounts.ContainsKey(key) && rawCounts[key] is int && (int)rawCounts[key]>0) counts[key]=(int)rawCounts[key];
                check["Rejections"]=counts;
                var models = new List<Dictionary<string,object>>();
                var rows = item.ContainsKey("Models") ? item["Models"] as object[] : null;
                if (rows!=null) foreach (var row in rows.OfType<Dictionary<string,object>>())
                {
                    var name = StringValue(row,"Model");
                    if (!Regex.IsMatch(name ?? "",@"\Agpt-\d(?:\.\d)?-(astra|sol|terra|luna)\z")) continue;
                    var fields = new[] {"ValidDays","FitDays","Recent","History","ModelDial"};
                    if (!fields.All(k=>row.ContainsKey(k) && row[k] is int && (int)row[k]>=0 && (int)row[k]<=100)) continue;
                    var model=fields.ToDictionary(k=>k,k=>row[k]);
                    if (row.ContainsKey("CarriedDays") && row["CarriedDays"] is int &&
                        (int)row["CarriedDays"]>0 && (int)row["CarriedDays"]<=28) model["CarriedDays"]=row["CarriedDays"];
                    model["Model"]=name;
                    models.Add(model);
                }
                check["Models"]=models;
                var study=item.ContainsKey("TokenExperiment") ? item["TokenExperiment"] as Dictionary<string,object> : null;
                if (study!=null && study.ContainsKey("PairedRuns") && study["PairedRuns"] is int)
                    check["PairedRuns"]=study["PairedRuns"];
            }
            result["Calibration"]=checks;
        }
        foreach (var entry in SanitizeNetworkDiagnosis(raw)) result[entry.Key] = entry.Value;
        var updateDiag = raw.ContainsKey("UpdateDiagnostics") ? raw["UpdateDiagnostics"] as Dictionary<string, object> : null;
        if (updateDiag != null) result["UpdateDiagnostics"] = SanitizeUpdateDiagnosticsReport(updateDiag);
        return result;
    }

    private static Dictionary<string, object> SanitizeUpdateDiagnosticsReport(Dictionary<string, object> raw)
    {
        if (raw == null) return null;
        var safe = new Dictionary<string, object>();
        var cur = StringValue(raw, "CurrentVersion");
        if (ReleaseUpdates.ValidVersion(cur)) safe["CurrentVersion"] = cur;
        var latest = StringValue(raw, "LatestVersion");
        if (ReleaseUpdates.ValidVersion(latest)) safe["LatestVersion"] = latest;
        var minReq = StringValue(raw, "MinimumRequiredVersion");
        if (ReleaseUpdates.ValidVersion(minReq)) safe["MinimumRequiredVersion"] = minReq;
        foreach (var key in new[] { "LastSuccessAt", "LastAttemptAt", "NextCheckAt" })
        {
            var rawStamp = StringValue(raw, key);
            DateTimeOffset dt;
            if (!String.IsNullOrEmpty(rawStamp) && rawStamp.Length <= 40 &&
                DateTimeOffset.TryParseExact(rawStamp, new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", "yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz", "yyyy-MM-dd'T'HH:mm:sszzz" },
                    CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out dt))
                safe[key] = dt.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
        }
        var src = StringValue(raw, "Source");
        if (src == "github-api" || src == "github-raw-manifest" || src == "github-release-manifest" || src == "cache" || src == "none")
            safe["Source"] = src;
        var route = StringValue(raw, "Route");
        if (route == "auto" || route == "direct" || route == "proxy") safe["Route"] = route;
        var proxy = StringValue(raw, "Proxy");
        if (proxy == "custom" || Array.IndexOf(new[] { "gh-proxy.com", "gh-proxy.org", "ghfast.top" }, proxy) >= 0)
            safe["Proxy"] = proxy;
        object obj;
        if (raw.TryGetValue("StateWritable", out obj) && obj is bool) safe["StateWritable"] = obj;
        if (raw.TryGetValue("ManifestTrustConfigured", out obj) && obj is bool) safe["ManifestTrustConfigured"] = obj;
        if (raw.TryGetValue("ManifestRevision", out obj) && (obj is int || obj is long))
        {
            var rev = Convert.ToInt64(obj, CultureInfo.InvariantCulture);
            if (rev > 0) safe["ManifestRevision"] = rev;
        }
        var err = StringValue(raw, "ErrorCode");
        if (err == "UPDATE_CHECK_FAILED" || err == "UPDATE_OFFLINE") safe["ErrorCode"] = err;
        if (raw.TryGetValue("ConsecutiveFailures", out obj) && (obj is int || obj is long))
        {
            var n = Convert.ToInt32(obj, CultureInfo.InvariantCulture);
            if (n >= 0 && n <= 100) safe["ConsecutiveFailures"] = n;
        }
        var stage = StringValue(raw, "Stage");
        if (Array.IndexOf(new[] { "idle", "github_api", "policy_api", "tag_api", "manifest_raw", "manifest_release", "required_reverify", "local_state", "installer_download", "archive_download", "verify", "install" }, stage) >= 0)
            safe["Stage"] = stage;
        var cat = StringValue(raw, "Category");
        if (Array.IndexOf(new[] { "OK", "DNS_FAILED", "TLS_FAILED", "TIMEOUT", "CONNECTION_FAILED", "PROXY_ERROR", "RATE_LIMITED", "INVALID_RESPONSE", "MANIFEST_SIGNATURE_INVALID", "LOCAL_IO_ERROR", "REQUIRED_REVERIFY_FAILED" }, cat) >= 0)
            safe["Category"] = cat;
        var det = StringValue(raw, "DetailCode");
        if (!String.IsNullOrEmpty(det) && (Regex.IsMatch(det, @"\AHTTP_[1-5][0-9]{2}\z") ||
            Array.IndexOf(new[] { "MANIFEST_TRUST_UNCONFIGURED", "MANIFEST_SIGNATURE_INVALID", "MANIFEST_KEY_REVOKED",
                "MANIFEST_KEY_EXPIRED", "MANIFEST_ROLLBACK", "MANIFEST_EXPIRED", "MANIFEST_CONFLICT", "MANIFEST_INVALID",
                "SOURCE_CONFLICT", "REQUIRED_WITHDRAWN", "REQUIRED_REVERIFY_FAILED", "UPDATE_STATE_UNWRITABLE",
                "PROXY_AUTH_REQUIRED", "PROXY_DNS_FAILED", "NETWORK_CONFIG_INVALID" }, det) >= 0))
            safe["DetailCode"] = det;
        if (raw.TryGetValue("HttpStatus", out obj) && (obj is int || obj is long))
        {
            var code = Convert.ToInt32(obj, CultureInfo.InvariantCulture);
            if (code >= 100 && code <= 599) safe["HttpStatus"] = code;
        }
        if (raw.TryGetValue("DurationMs", out obj) && (obj is int || obj is long))
        {
            var ms = Convert.ToInt32(obj, CultureInfo.InvariantCulture);
            if (ms >= 0 && ms <= 600000) safe["DurationMs"] = ms;
        }
        var suStatus = StringValue(raw, "SelfUpdateStatus");
        if (Array.IndexOf(new[] { "checking", "downloading", "verifying", "installing", "succeeded", "failed" }, suStatus) >= 0)
            safe["SelfUpdateStatus"] = suStatus;
        var suErr = StringValue(raw, "SelfUpdateErrorCode");
        if (!String.IsNullOrEmpty(suErr) && Regex.IsMatch(suErr, @"\ASELF_UPDATE_[A-Z_]{3,40}\z"))
            safe["SelfUpdateErrorCode"] = suErr;
        if (raw.TryGetValue("Attempts", out obj) && obj is System.Collections.IEnumerable && !(obj is string))
        {
            var list = new List<Dictionary<string, object>>();
            foreach (var item in (System.Collections.IEnumerable)obj)
            {
                if (list.Count >= 6) break;
                var m = item as Dictionary<string, object>;
                if (m == null) continue;
                var aStage = StringValue(m, "stage");
                var aRoute = StringValue(m, "route");
                var aCat = StringValue(m, "category");
                if (String.IsNullOrEmpty(aStage) || String.IsNullOrEmpty(aCat)) continue;
                var row = new Dictionary<string, object> {
                    { "stage", aStage },
                    { "route", Array.IndexOf(new[] { "direct_api", "direct_raw", "direct_release", "direct_github", "proxy_builtin", "proxy_custom", "none" }, aRoute) >= 0 ? aRoute : "none" },
                    { "category", aCat }
                };
                var aDet = StringValue(m, "detailCode");
                if (!String.IsNullOrEmpty(aDet) && (Regex.IsMatch(aDet, @"\AHTTP_[1-5][0-9]{2}\z") ||
                    Array.IndexOf(new[] { "MANIFEST_TRUST_UNCONFIGURED", "MANIFEST_SIGNATURE_INVALID", "MANIFEST_KEY_REVOKED",
                        "MANIFEST_KEY_EXPIRED", "MANIFEST_ROLLBACK", "MANIFEST_EXPIRED", "MANIFEST_CONFLICT", "MANIFEST_INVALID",
                        "SOURCE_CONFLICT", "REQUIRED_WITHDRAWN", "REQUIRED_REVERIFY_FAILED", "UPDATE_STATE_UNWRITABLE",
                        "PROXY_AUTH_REQUIRED", "PROXY_DNS_FAILED", "NETWORK_CONFIG_INVALID" }, aDet) >= 0))
                    row["detailCode"] = aDet;
                object aObj;
                if (m.TryGetValue("httpStatus", out aObj) && (aObj is int || aObj is long))
                {
                    var st = Convert.ToInt32(aObj, CultureInfo.InvariantCulture);
                    if (st >= 100 && st <= 599) row["httpStatus"] = st;
                }
                if (m.TryGetValue("durationMs", out aObj) && (aObj is int || aObj is long))
                {
                    var dur = Convert.ToInt32(aObj, CultureInfo.InvariantCulture);
                    if (dur >= 0 && dur <= 600000) row["durationMs"] = dur;
                }
                list.Add(row);
            }
            if (list.Count > 0) safe["Attempts"] = list;
        }
        return safe;
    }

    private static void DescribeUiBuild(Dictionary<string, object> payload, string bundle, Dictionary<string, object> active, string helperVersion)
    {
        var expected = Regex.Match(bundle ?? "", @"(?m)^// UI build: (?<version>[0-9]+(?:\.[0-9]+){2}) (?<hash>[a-f0-9]{64})\r?$");
        var uiVersion = active == null ? null : StringValue(active, "version");
        var uiHash = active == null ? null : StringValue(active, "hash");
        var versionKnown = Regex.IsMatch(uiVersion ?? "", @"\A[0-9]{1,9}(?:\.[0-9]{1,9}){2}\z");
        var hashKnown = Regex.IsMatch(uiHash ?? "", @"\A[a-f0-9]{64}\z");
        bool? matches = null;
        if (versionKnown && uiVersion != helperVersion) matches = false;
        else if (expected.Success && versionKnown && hashKnown)
            matches = expected.Groups["version"].Value == helperVersion && expected.Groups["hash"].Value == uiHash;
        payload["HelperVersion"] = helperVersion;
        payload["UiVersion"] = versionKnown ? uiVersion : null;
        payload["UiBuildMatches"] = matches;
        if (matches != true)
        {
            object raw;
            var codes = payload.TryGetValue("StageCodes", out raw) ? raw as List<string> : null;
            if (codes == null) { codes = new List<string>(); payload["StageCodes"] = codes; }
            codes.Add(matches == false ? "UI_BUILD_MISMATCH" : "UI_BUILD_UNVERIFIED");
        }
    }
    #endregion

    private static void PublishDiagnosis(CdpSocket socket, string requestId)
    {
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        Dictionary<string, object> payload;
        try
        {
            var root = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, ".."));
            var script = Path.Combine(root, "scripts", "doctor.ps1");
            if (!File.Exists(script)) script = Path.Combine(root, "scripts", "doctor_usage_card.ps1");
            if (!File.Exists(script)) throw new FileNotFoundException();
            var live = UsageSync.DiagnosisSnapshot(AppDomain.CurrentDomain.BaseDirectory, socket.Login.AccountKey);
            if (live == null && socket.Login.AccountKey != null)
                live = new Dictionary<string,object> { ["account"] = socket.Login.AccountKey.Replace('+','-').Replace('/','_').TrimEnd('=') };
            var command = "if ($PSVersionTable.PSVersion.Major -lt 7) { exit 7 }; $ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.Encoding]::UTF8; & '" +
                script.Replace("'", "''") + "' -InstallRoot '" + root.Replace("'", "''") + "' -SyncSnapshot ([Console]::ReadLine()) | ConvertTo-Json -Compress -Depth 7";
            var pwsh = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), @"PowerShell\7\pwsh.exe");
            if (!File.Exists(pwsh))
            {
                foreach (var entry in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
                {
                    var directory = entry.Trim().Trim('"');
                    if (!Path.IsPathRooted(directory)) continue;
                    var candidate = Path.Combine(directory, "pwsh.exe");
                    if (File.Exists(candidate)) { pwsh = candidate; break; }
                }
            }
            if (!File.Exists(pwsh)) pwsh = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"Microsoft\WindowsApps\pwsh.exe");
            if (!File.Exists(pwsh)) payload = new Dictionary<string, object> { { "errorCode", "PWSH7_NOT_FOUND" } };
            else using (var process = Process.Start(new ProcessStartInfo {
                FileName = pwsh,
                Arguments = "-NoProfile -NonInteractive -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(command)),
                UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8
            }))
            {
                if (process == null) throw new InvalidOperationException();
                var output = process.StandardOutput.ReadToEndAsync();
                process.ErrorDataReceived += (sender, line) => { }; // Drain, never log raw diagnostic errors.
                process.BeginErrorReadLine();
                var input = process.StandardInput.WriteLineAsync(Json.Serialize(live));
                if (!process.WaitForExit(15000))
                {
                    process.Kill();
                    payload = new Dictionary<string, object> { { "errorCode", "DIAGNOSIS_TIMEOUT" } };
                }
                else if (process.ExitCode == 7) payload = new Dictionary<string, object> { { "errorCode", "PWSH7_NOT_FOUND" } };
                else
                {
                    if (process.ExitCode != 0) throw new InvalidOperationException();
                    input.GetAwaiter().GetResult();
                    payload = SanitizeDiagnosis(Json.DeserializeObject(output.GetAwaiter().GetResult()) as Dictionary<string, object>);
                }
            }
        }
        catch
        {
            // Never publish process output, exception messages, file paths, or account data.
            payload = new Dictionary<string, object> { { "errorCode", "DIAGNOSIS_UNAVAILABLE" } };
        }
        if (CurrentLogin != socket.Login || socket.Login.Dormant) return;
        var response = Evaluate(socket, "globalThis.__codexQuotaUiBuild ?? null");
        var remote = response.ContainsKey("result") ? response["result"] as Dictionary<string, object> : null;
        var active = remote != null && remote.ContainsKey("value") ? remote["value"] as Dictionary<string, object> : null;
        DescribeUiBuild(payload, NativeScript, active, ProductVersion);
        var liveUpdate = ReleaseUpdates.ReadDiagnosisSnapshot(AppDomain.CurrentDomain.BaseDirectory);
        if (liveUpdate != null)
        {
            var su = SelfUpdates.ReadStatus(AppDomain.CurrentDomain.BaseDirectory);
            if (su != null)
            {
                var st = StringValue(su, "status");
                if (!String.IsNullOrEmpty(st)) liveUpdate["SelfUpdateStatus"] = st;
                var ec = StringValue(su, "errorCode");
                if (!String.IsNullOrEmpty(ec)) liveUpdate["SelfUpdateErrorCode"] = ec;
            }
            payload["UpdateDiagnostics"] = SanitizeUpdateDiagnosticsReport(liveUpdate);
        }
        if (CurrentLogin == socket.Login && !socket.Login.Dormant)
            Evaluate(socket, "if(globalThis.__codexQuotaSessionScope===" + Json.Serialize(socket.Scope) +
                "&&typeof globalThis.__codexQuotaUpdateDiagnosis==='function')globalThis.__codexQuotaUpdateDiagnosis(" +
                Json.Serialize(payload) + "," + Json.Serialize(requestId) + ")");
    }
}
