using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

internal static partial class CodexNativeQuotaPatch
{
    private static int CachedPayloadGeneration;
    private static readonly object PayloadGate = new object();
    private static string CachedPayloadScope;
    private static Dictionary<string, object> CachedPayload;
    private static bool CachedServerCooldown;
    private static int ConsecutivePayloadFailures;
    private static string CachedNetworkStamp;
    private static int NetworkGeneration;
    private static volatile Dictionary<string, string> LastPlan;
    private static Action<LoginSession, string, double?> OnPlanConfirmed { get; set; }
    private static Action OnNetworkConfigChanged { get; set; }
    private static DateTimeOffset CachedPayloadExpiresAt;

    private static FileSystemWatcher WatchNetworkConfiguration(Action<int> changed)
    {
        var watcher = new FileSystemWatcher(AppDomain.CurrentDomain.BaseDirectory, NetworkSettingsName) {
            NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size
        };
        FileSystemEventHandler change = (sender, args) => {
            int generation;
            lock (PayloadGate)
            {
                ResetNetworkCooldown(NetworkStamp(), DateTimeOffset.UtcNow);
                generation = NetworkGeneration;
            }
            changed(generation);
            var onUpdateNet = OnNetworkConfigChanged;
            if (onUpdateNet != null) onUpdateNet();
        };
        watcher.Changed += change;
        watcher.Created += change;
        watcher.Deleted += change;
        watcher.Renamed += (sender, args) => change(sender, args);
        watcher.EnableRaisingEvents = true;
        return watcher;
    }

    private static Dictionary<string, object> SharedPayload(string scope, int generation, bool background = false)
    {
        Dictionary<string, object> reply;
        LoginSession confirmedLogin = null;
        string confirmedPlan = null;
        double? confirmedReset = null;
        // ponytail: one fetch lock per helper; split by account only if concurrent accounts are supported.
        lock (PayloadGate)
        {
            var login = CurrentLogin;
            if (login.Dormant || scope != login.Scope || generation != login.Generation) throw new IOException("Login session changed");
            var now = DateTimeOffset.UtcNow;
            var networkStamp = NetworkStamp();
            ResetNetworkCooldown(networkStamp, now);
            if (CachedPayloadScope != scope || CachedPayloadGeneration != generation) ConsecutivePayloadFailures = 0;
            if (!(CachedPayload != null && CachedPayloadScope == scope &&
                (now < CachedPayloadExpiresAt || (background && StringValue(CachedPayload, "errorCode") == "" &&
                    now < CachedPayloadExpiresAt.AddSeconds(295))) &&
                (CachedPayloadGeneration == generation || CachedServerCooldown)))
            {
                Dictionary<string, object> payload;
                CachedNetworkStamp = networkStamp;
                CurrentNetworkDiagnosis = SanitizeNetworkDiagnosis(new Dictionary<string, object>());
                CurrentNetworkDiagnosis["NetworkCheckedAt"] = now.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
                try
                {
                    var account = LoadOfficialConfiguration();
                    // File watcher delivery may lag the credential write; never fetch a new account for an old scope.
                    if (account != null && AccountFingerprint(account.AccountId) != login.AccountKey)
                        throw new InvalidOperationException();
                    payload = account == null
                        ? new Dictionary<string, object> { { "errorCode", "AUTH_REQUIRED" } }
                        : FetchOfficialPayload(account);
                }
                catch (WebException exception) { payload = WebErrorPayload(exception); }
                catch (NetworkConfigurationException exception) { payload = new Dictionary<string, object> { { "errorCode", exception.Code } }; }
                catch { payload = new Dictionary<string, object> { { "errorCode", "INVALID_RESPONSE" } }; }
                var errorCode = StringValue(payload, "errorCode");
                CurrentNetworkDiagnosis["LastRequestError"] = errorCode;
                if (errorCode != "") RecentUsage.Break(scope);
                payload["network"] = SanitizeNetworkDiagnosis(CurrentNetworkDiagnosis);
                if (payload.ContainsKey("planName"))
                {
                    lock (LoginGate)
                    {
                        if (CurrentLogin != login) throw new IOException("Login session changed");
                        LastPlan = new Dictionary<string, string> { { "scope", scope }, { "plan", StringValue(payload, "planName").ToLowerInvariant() } };
                    }
                }
                var transient = errorCode == "NETWORK_ERROR" || errorCode == "REQUEST_TIMEOUT" || errorCode == "CONNECTION_FAILED" ||
                    errorCode == "PROXY_CONNECTION_FAILED" || errorCode == "DNS_FAILED" || errorCode == "TLS_FAILED";
                ConsecutivePayloadFailures = transient ? Math.Min(ConsecutivePayloadFailures + 1, 5) : 0;
                var seconds = transient ? Math.Min(900, 60 * (1 << (ConsecutivePayloadFailures - 1))) : errorCode == "" ? 5 : 60;
                CachedServerCooldown = errorCode == "RATE_LIMITED" || payload.ContainsKey("retryAfterSeconds");
                var networkFailure = transient || errorCode == "PROXY_AUTH_REQUIRED" || errorCode == "NETWORK_CONFIG_INVALID" || errorCode == "NETWORK_CONFIG_UNREADABLE";
                if (errorCode != "") payload["retryReason"] = CachedServerCooldown ? "server" : networkFailure ? "network" : "temporary";
                if (payload.ContainsKey("retryAfterSeconds")) seconds = Math.Max(seconds, (int)payload["retryAfterSeconds"]);
                CachedPayload = payload;
                CachedPayloadScope = scope;
                CachedPayloadGeneration = generation;
                CachedPayloadExpiresAt = DateTimeOffset.UtcNow.AddSeconds(seconds);
            }
            // Keep same-account Retry-After across a token rewrite, but never reply to the stale page session.
            if (CurrentLogin != login)
                throw new IOException("Login session changed");
            reply = new Dictionary<string, object>(CachedPayload);
            reply["networkGeneration"] = NetworkGeneration;
            if (StringValue(reply, "errorCode") != "")
            {
                reply["retryAt"] = CachedPayloadExpiresAt.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
                reply["retryAfterSeconds"] = Math.Max(1, (int)Math.Min(Int32.MaxValue, Math.Ceiling((CachedPayloadExpiresAt - DateTimeOffset.UtcNow).TotalSeconds)));
            }
            else if (reply.ContainsKey("planName"))
            {
                confirmedLogin = login;
                confirmedPlan = StringValue(reply, "planName").ToLowerInvariant();
                var windows = reply.ContainsKey("windows") ? reply["windows"] as List<object> : null;
                if (windows != null)
                {
                    foreach (var raw in windows)
                    {
                        var window = raw as Dictionary<string, object>;
                        double resetAt;
                        if (window != null && StringValue(window, "label") == "Weekly" &&
                            NumberValue(window, "resetAt", out resetAt) && resetAt > 0)
                        { confirmedReset = resetAt; break; }
                    }
                }
            }
        }
        if (confirmedPlan != null && OnPlanConfirmed != null)
            OnPlanConfirmed(confirmedLogin, confirmedPlan, confirmedReset);
        return reply;
    }

    // The caller holds PayloadGate, including when processing a configuration watcher event.
    private static bool ResetNetworkCooldown(string stamp, DateTimeOffset now)
    {
        if (stamp == null || stamp == CachedNetworkStamp || CachedPayload == null || CachedServerCooldown ||
            CachedPayloadScope != CurrentLogin.Scope || StringValue(CachedPayload, "retryReason") != "network" || now >= CachedPayloadExpiresAt) return false;
        CachedNetworkStamp = stamp;
        CachedPayloadExpiresAt = DateTimeOffset.MinValue;
        ConsecutivePayloadFailures = 0;
        NetworkGeneration++;
        ModelDialReferences.Wake();
        return true;
    }

    #region HTTP errors
    private static Dictionary<string, object> HttpErrorPayload(int statusCode, string retryAfter, DateTimeOffset now)
    {
        var payload = new Dictionary<string, object> {
            { "errorCode", statusCode == 401 ? "AUTH_REQUIRED" : statusCode == 403 ? "ACCESS_DENIED" :
                statusCode == 407 ? "PROXY_AUTH_REQUIRED" : statusCode == 429 ? "RATE_LIMITED" : "NETWORK_ERROR" }
        };
        if (statusCode == 429 || statusCode == 503)
        {
            int seconds;
            DateTimeOffset date;
            if (Int32.TryParse(retryAfter, NumberStyles.None, CultureInfo.InvariantCulture, out seconds) && seconds >= 0)
                payload["retryAfterSeconds"] = Math.Max(1, seconds);
            else if (DateTimeOffset.TryParseExact(retryAfter, "r", CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal, out date) && date > now)
                payload["retryAfterSeconds"] = (int)Math.Min(Int32.MaxValue, Math.Ceiling((date - now).TotalSeconds));
        }
        return payload;
    }

    private static Dictionary<string, object> WebErrorPayload(WebException exception)
    {
        using (var response = exception.Response as HttpWebResponse)
        {
            if (response != null)
                return HttpErrorPayload((int)response.StatusCode, response.Headers["Retry-After"], DateTimeOffset.UtcNow);
        }
        string code;
        switch (exception.Status)
        {
            case WebExceptionStatus.Timeout: code = "REQUEST_TIMEOUT"; break;
            case WebExceptionStatus.ProxyNameResolutionFailure: code = "PROXY_CONNECTION_FAILED"; break;
            case WebExceptionStatus.ConnectFailure:
                code = CurrentNetworkDiagnosis != null && StringValue(CurrentNetworkDiagnosis, "NetworkMode") == "proxy"
                    ? "PROXY_CONNECTION_FAILED" : "CONNECTION_FAILED";
                break;
            case WebExceptionStatus.NameResolutionFailure: code = "DNS_FAILED"; break;
            case WebExceptionStatus.TrustFailure:
            case WebExceptionStatus.SecureChannelFailure: code = "TLS_FAILED"; break;
            default: code = "NETWORK_ERROR"; break;
        }
        return new Dictionary<string, object> { { "errorCode", code } };
    }
    #endregion

    #region Official quota
    private static Dictionary<string, object> FetchOfficialPayload(OfficialConfiguration official)
    {
        var login = CurrentLogin;
        var request = (HttpWebRequest)WebRequest.Create(official.Url);
        request.Method = "GET";
        request.Proxy = QuotaProxy();
        request.Timeout = 10000;
        request.ReadWriteTimeout = 10000;
        request.Accept = "application/json";
        request.Headers[HttpRequestHeader.Authorization] = "Bearer " + official.AccessToken;
        request.Headers["ChatGPT-Account-ID"] = official.AccountId;
        var response = ReadQuotaResponse(request);
        var planName = response != null && response.ContainsKey("plan_type") ? response["plan_type"] as string : null;
        var rateLimit = response != null && response.ContainsKey("rate_limit")
            ? response["rate_limit"] as Dictionary<string, object>
            : null;
        bool allowed, limitReached;
        if (String.IsNullOrWhiteSpace(planName) || rateLimit == null ||
            !BooleanValue(rateLimit, "allowed", out allowed) ||
            !BooleanValue(rateLimit, "limit_reached", out limitReached))
            throw new InvalidOperationException();
        var windows = new List<object>();
        var primary = OfficialWindowPayload(rateLimit, "primary_window", true);
        var secondary = OfficialWindowPayload(rateLimit, "secondary_window", false);
        if (primary != null) windows.Add(primary);
        if (secondary != null) windows.Add(secondary);
        var payload = new Dictionary<string, object> { { "planName", planName }, { "windows", windows } };
        if (CurrentLogin == login)
        {
            var status = RecentUsage.Record(AppDomain.CurrentDomain.BaseDirectory, AccountFingerprint(official.AccountId), login.Scope, payload, DateTimeOffset.UtcNow, observeClock: true, limitReached: limitReached);
            if (status != "saved") LogStartup("quota-history-" + status, 0);
        }
        return payload;
    }

    private static Dictionary<string, object> ReadQuotaResponse(HttpWebRequest request)
    {
        using (var deadline = new CancellationTokenSource(IoDeadlineMilliseconds))
        using (deadline.Token.Register(request.Abort))
        {
            try
            {
                using (var http = (HttpWebResponse)request.GetResponse())
                using (var reader = new StreamReader(http.GetResponseStream()))
                {
                    var text = new StringBuilder();
                    var buffer = new char[4096];
                    int count;
                    while ((count = reader.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        if (text.Length + count > 1024 * 1024) throw new InvalidOperationException("Quota response is too large");
                        text.Append(buffer, 0, count);
                    }
                    return Json.DeserializeObject(text.ToString()) as Dictionary<string, object>;
                }
            }
            catch (Exception error)
            {
                // Only our elapsed deadline turns an aborted request/body read into a timeout.
                var webError = error as WebException;
                if (!deadline.IsCancellationRequested || !(error is IOException ||
                    (webError != null && webError.Status == WebExceptionStatus.RequestCanceled))) throw;
                throw new WebException("Quota request timed out", error, WebExceptionStatus.Timeout, null);
            }
        }
    }

    private static Dictionary<string, object> OfficialWindowPayload(
        Dictionary<string, object> rateLimit,
        string name,
        bool required)
    {
        object raw;
        if (!rateLimit.TryGetValue(name, out raw) || raw == null)
        {
            if (required) throw new InvalidOperationException();
            return null;
        }
        var window = raw as Dictionary<string, object>;
        if (window == null) throw new InvalidOperationException();
        double used, seconds, resetAt;
        if (!NumberValue(window, "used_percent", out used) || used < 0 || used > 100 ||
            !NumberValue(window, "limit_window_seconds", out seconds) || seconds <= 0 ||
            !NumberValue(window, "reset_at", out resetAt) || resetAt < 0)
            throw new InvalidOperationException();
        var label = Math.Abs(seconds - 18000) < 0.5
            ? "5h"
            : Math.Abs(seconds - 604800) < 0.5 ? "Weekly" : (seconds / 60).ToString("0") + " min";
        return new Dictionary<string, object>
        {
            { "label", label }, { "usedPercent", used }, { "resetAt", resetAt }
        };
    }
    #endregion

    #region Proxy selection
    private static IWebProxy QuotaProxy()
    {
        CurrentNetworkDiagnosis = SanitizeNetworkDiagnosis(new Dictionary<string, object>());
        CurrentNetworkDiagnosis["NetworkCheckedAt"] = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture);
        try
        {
            return SettingsProxy(ReadNetworkSettings(out CachedNetworkStamp), CurrentNetworkDiagnosis);
        }
        catch (NetworkConfigurationException) { throw; }
        catch (UnauthorizedAccessException) { throw new NetworkConfigurationException("NETWORK_CONFIG_UNREADABLE"); }
        catch (IOException) { throw new NetworkConfigurationException("NETWORK_CONFIG_UNREADABLE"); }
        catch (System.Security.SecurityException) { throw new NetworkConfigurationException("NETWORK_CONFIG_UNREADABLE"); }
        catch (CryptographicException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
        catch (ArgumentException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
        catch (FormatException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
        catch (InvalidOperationException) { throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID"); }
    }
    #endregion

    #region Network settings
    private static IWebProxy SettingsProxy(Dictionary<string, object> settings, Dictionary<string, object> diagnosis)
    {
        var mode = StringValue(settings, "mode");
        if (diagnosis != null)
        {
            diagnosis["NetworkMode"] = mode;
            diagnosis["ProxySource"] = StringValue(settings, "source");
        }
        if (mode == "system") return WebRequest.DefaultWebProxy;
        var uri = NetworkProxyUri(DecryptNetworkProxy(StringValue(settings, "proxyProtected")));
        if (diagnosis != null) diagnosis["ProxyEndpoint"] = ProxyEndpoint(uri);
        var proxy = new WebProxy(new Uri(ProxyEndpoint(uri)));
        if (!String.IsNullOrEmpty(uri.UserInfo))
        {
            var credentials = uri.UserInfo.Split(new[] { ':' }, 2);
            proxy.Credentials = new NetworkCredential(Uri.UnescapeDataString(credentials[0]),
                credentials.Length == 2 ? Uri.UnescapeDataString(credentials[1]) : "");
        }
        return proxy;
    }

    // Quota requests and their diagnostic context are serialized by PayloadGate.
    private static Dictionary<string, object> CurrentNetworkDiagnosis;

    private sealed class NetworkConfigurationException : Exception
    {
        internal readonly string Code;
        internal NetworkConfigurationException(string code) : base(code) { Code = code; }
    }

    private static readonly string[] NetworkSources = { "default", "explicit", "legacy-process-https", "legacy-user-https",
        "legacy-process-http", "legacy-user-http", "legacy-file", "legacy-default" };
    private static readonly string[] NetworkErrors = { "REQUEST_TIMEOUT", "PROXY_CONNECTION_FAILED", "CONNECTION_FAILED",
        "DNS_FAILED", "TLS_FAILED", "PROXY_AUTH_REQUIRED", "AUTH_REQUIRED", "ACCESS_DENIED", "RATE_LIMITED", "NETWORK_ERROR",
        "NETWORK_CONFIG_INVALID", "NETWORK_CONFIG_UNREADABLE", "INVALID_RESPONSE" };
    private const string NetworkSettingsName = "network-settings.json";

    private static string NetworkStamp(string text)
    {
        using (var hash = SHA256.Create()) return Convert.ToBase64String(hash.ComputeHash(Encoding.UTF8.GetBytes(text)));
    }

    private static string NetworkStamp()
    {
        var path = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, NetworkSettingsName);
        try { return NetworkStamp(File.ReadAllText(path, Encoding.UTF8)); }
        catch (FileNotFoundException) { return ""; }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
    }

    private static string ProxyEndpoint(Uri uri)
    {
        return uri.Scheme + "://" + uri.Host + ":" + uri.Port.ToString(CultureInfo.InvariantCulture);
    }

    private static Uri NetworkProxyUri(string value)
    {
        Uri uri;
        // .NET Framework HttpWebRequest supports HTTP proxies (including CONNECT for HTTPS targets), not HTTPS proxies.
        if (String.IsNullOrWhiteSpace(value) || !Uri.TryCreate(value.Trim(), UriKind.Absolute, out uri) ||
            uri.Scheme != "http" || String.IsNullOrEmpty(uri.Host) || uri.HostNameType == UriHostNameType.IPv6 || uri.Port <= 0 ||
            uri.AbsolutePath != "/" || uri.Query.Length != 0 || uri.Fragment.Length != 0)
            throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        return uri;
    }

    private static string DecryptNetworkProxy(string encrypted)
    {
        return new UTF8Encoding(false, true).GetString(ProtectedData.Unprotect(Convert.FromBase64String(encrypted),
            null, DataProtectionScope.CurrentUser));
    }

    private static Dictionary<string, object> ValidateNetworkSettings(string json)
    {
        var settings = Json.DeserializeObject(json) as Dictionary<string, object>;
        object version;
        if (settings == null || !settings.TryGetValue("version", out version) || !(version is int) || (int)version != 1)
            throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        var mode = StringValue(settings, "mode");
        var source = StringValue(settings, "source");
        if (Array.IndexOf(NetworkSources, source) < 0 ||
            (mode != "system" && mode != "proxy") ||
            (mode == "system" && source != "default" && source != "explicit" && source != "legacy-default") ||
            (mode == "proxy" && (source == "default" || source == "legacy-default")))
            throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        if (mode == "proxy") NetworkProxyUri(DecryptNetworkProxy(StringValue(settings, "proxyProtected")));
        else if (settings.ContainsKey("proxyProtected")) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        return settings;
    }

    private static Dictionary<string, object> ReadNetworkSettings()
    {
        string stamp;
        return ReadNetworkSettings(out stamp);
    }

    private static Dictionary<string, object> ReadNetworkSettings(out string stamp)
    {
        stamp = null;
        var path = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, NetworkSettingsName);
        try
        {
            var json = File.ReadAllText(path, Encoding.UTF8);
            stamp = NetworkStamp(json);
            return ValidateNetworkSettings(json);
        }
        catch (FileNotFoundException) { }
        // Missing settings is an existing installation: preserve its previous selection once, then stop consulting it.
        var settings = MigrateNetworkSettings();
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            var json = Json.Serialize(settings);
            File.WriteAllText(temporary, json, new UTF8Encoding(false));
            try { File.Move(temporary, path); }
            catch (IOException)
            {
                // Another helper or explicit configuration may have won the race. Its valid settings take precedence.
                json = File.ReadAllText(path, Encoding.UTF8);
                stamp = NetworkStamp(json);
                return ValidateNetworkSettings(json);
            }
            stamp = NetworkStamp(json);
        }
        finally
        {
            try { File.Delete(temporary); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
        return settings;
    }
    #endregion

    #region Settings changes and diagnosis
    private static Dictionary<string, object> ChangeNetworkSettings(Dictionary<string, object> query)
    {
        if (query == null) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        var mode = StringValue(query, "mode");
        var address = StringValue(query, "endpoint");
        if (mode == "" && query.Count != 0 || mode == "system" && (query.Count != 1 || address != "") ||
            mode == "proxy" && (query.Count != 2 || address.Length > 512) ||
            (mode != "" && mode != "system" && mode != "proxy")) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        var endpoint = mode == "proxy" ? NetworkProxyUri(address) : null;
        if (endpoint != null && endpoint.UserInfo.Length != 0) throw new NetworkConfigurationException("NETWORK_CONFIG_INVALID");
        Dictionary<string, object> config = null;
        var status = new Dictionary<string, object>();
        try { config = ReadNetworkSettings(); SettingsProxy(config, status); }
        catch (Exception error)
        {
            if (mode == "" || !(error is ArgumentException || error is FormatException || error is InvalidOperationException ||
                error is NetworkConfigurationException || error is CryptographicException)) throw;
            config = null; // An explicit selection can replace malformed settings without losing the old backup.
        }
        if (mode == "" || (config != null && StringValue(status, "NetworkMode") == mode &&
            (endpoint == null || new Uri(StringValue(status, "ProxyEndpoint")) == new Uri(ProxyEndpoint(endpoint))))) return status;
        config = new Dictionary<string, object> { { "version", 1 }, { "mode", mode }, { "source", "explicit" } };
        if (endpoint != null)
            config["proxyProtected"] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(endpoint.AbsoluteUri), null, DataProtectionScope.CurrentUser));
        var root = AppDomain.CurrentDomain.BaseDirectory;
        var path = Path.Combine(root, NetworkSettingsName);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(temporary, Json.Serialize(config), new UTF8Encoding(false));
            if (File.Exists(path))
            {
                var backups = new DirectoryInfo(Path.Combine(root, "..", "backups"));
                if (backups.Exists && (backups.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException("Network backups are linked");
                var backup = backups.CreateSubdirectory("network-" + Guid.NewGuid().ToString("N")).FullName;
                File.Replace(temporary, path, Path.Combine(backup, NetworkSettingsName));
                try
                {
                    var previous = backups.GetDirectories("network-*").Where(directory => {
                        Guid id;
                        return (directory.Attributes & FileAttributes.ReparsePoint) == 0 &&
                            Guid.TryParseExact(directory.Name.Substring("network-".Length), "N", out id) &&
                            File.Exists(Path.Combine(directory.FullName, NetworkSettingsName));
                    }).OrderByDescending(directory => directory.CreationTimeUtc).ThenByDescending(directory => directory.Name).Skip(5);
                    foreach (var older in previous)
                    {
                        var files = older.GetFileSystemInfos();
                        if (files.Length != 1 || files[0].Name != NetworkSettingsName || !(files[0] is FileInfo) ||
                            (files[0].Attributes & FileAttributes.ReparsePoint) != 0) continue;
                        files[0].Delete();
                        older.Delete();
                    }
                }
                catch (IOException error) { LogStartup("network-backup-retained", 0, error); }
                catch (UnauthorizedAccessException error) { LogStartup("network-backup-retained", 0, error); }
            }
            else File.Move(temporary, path);
        }
        finally { File.Delete(temporary); }
        status.Clear();
        SettingsProxy(config, status);
        return status;
    }

    private static Dictionary<string, object> MigrateNetworkSettings()
    {
        string value = null, source = "legacy-default";
        foreach (var variable in new[] { "HTTPS_PROXY", "HTTP_PROXY" })
        {
            foreach (var target in new[] { EnvironmentVariableTarget.Process, EnvironmentVariableTarget.User })
            {
                var candidate = Environment.GetEnvironmentVariable(variable, target);
                if (String.IsNullOrWhiteSpace(candidate)) continue;
                try { NetworkProxyUri(candidate); }
                catch (NetworkConfigurationException) { LogStartup("legacy-proxy-unsupported", 0); continue; }
                value = candidate;
                source = "legacy-" + (target == EnvironmentVariableTarget.Process ? "process-" : "user-") +
                    (variable == "HTTPS_PROXY" ? "https" : "http");
                break;
            }
            if (!String.IsNullOrWhiteSpace(value)) break;
        }
        if (String.IsNullOrWhiteSpace(value))
        {
            try
            {
                value = new UTF8Encoding(false, true).GetString(ProtectedData.Unprotect(
                    File.ReadAllBytes(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "api-proxy.dat")),
                    null, DataProtectionScope.CurrentUser));
                if (!String.IsNullOrWhiteSpace(value)) source = "legacy-file";
            }
            catch (FileNotFoundException) { }
        }
        var settings = new Dictionary<string, object> {
            { "version", 1 }, { "mode", String.IsNullOrWhiteSpace(value) ? "system" : "proxy" }, { "source", source }
        };
        if (!String.IsNullOrWhiteSpace(value))
        {
            NetworkProxyUri(value);
            settings["proxyProtected"] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(value.Trim()),
                null, DataProtectionScope.CurrentUser));
        }
        return settings;
    }

    private static Dictionary<string, object> SanitizeNetworkDiagnosis(Dictionary<string, object> raw)
    {
        var mode = StringValue(raw, "NetworkMode");
        var source = StringValue(raw, "ProxySource");
        var error = StringValue(raw, "LastRequestError");
        string endpoint = null, checkedAt = null;
        Uri uri;
        var rawEndpoint = StringValue(raw, "ProxyEndpoint");
        if (mode == "proxy" && Uri.TryCreate(rawEndpoint, UriKind.Absolute, out uri) && uri.Scheme == "http" &&
            !String.IsNullOrEmpty(uri.Host) && uri.HostNameType != UriHostNameType.IPv6 && uri.Port > 0 && uri.UserInfo.Length == 0 && uri.AbsolutePath == "/" &&
            uri.Query.Length == 0 && uri.Fragment.Length == 0)
            endpoint = ProxyEndpoint(uri);
        DateTimeOffset date;
        if (DateTimeOffset.TryParseExact(StringValue(raw, "NetworkCheckedAt"),
            new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz" }, CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal, out date) && date.Offset == TimeSpan.Zero)
            checkedAt = date.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
        return new Dictionary<string, object> {
            { "NetworkMode", mode == "system" || mode == "proxy" ? mode : "unknown" },
            { "ProxySource", Array.IndexOf(NetworkSources, source) >= 0 ? source : "unknown" },
            { "ProxyEndpoint", endpoint }, { "LastRequestError", Array.IndexOf(NetworkErrors, error) >= 0 ? error : null },
            { "NetworkCheckedAt", checkedAt }
        };
    }
    #endregion
}
