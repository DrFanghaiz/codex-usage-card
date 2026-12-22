using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.Serialization.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Xml;

internal static partial class CodexNativeQuotaPatch
{
    private sealed class LoginSession
    {
        public readonly string Scope, AccountKey;
        public readonly int Generation;
        public readonly bool Dormant;
        public LoginSession(string scope, string accountKey, int generation, bool dormant = false)
        {
            Scope = scope;
            AccountKey = accountKey;
            Generation = generation;
            Dormant = dormant;
        }
    }
    private enum LoginMode
    {
        Official,
        LoggedOut,
        ApiDormant
    }
    private static readonly object LoginGate = new object();
    private static volatile LoginSession CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), null, 0);
    private static Action OnLoginChanged { get; set; }
    private static void InvalidateLogin()
    {
        lock (LoginGate)
        {
            var login = CurrentLogin;
            CurrentLogin = new LoginSession(login.Scope, login.AccountKey, login.Generation + 1, login.Dormant);
        }
    }

    private sealed class OfficialConfiguration
    {
        public string Url;
        public string AccessToken;
        public string AccountId;
    }

    private static string ConfigurationRoot()
    {
        var configured = Environment.GetEnvironmentVariable("CODEX_HOME");
        var root = Path.GetFullPath(String.IsNullOrWhiteSpace(configured)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex")
            : configured);
        return root.Length > Path.GetPathRoot(root).Length
            ? root.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) : root;
    }

    private static string ConfigurationWatchParent(string root, out string pending)
    {
        pending = root;
        var parent = Path.GetDirectoryName(pending);
        while (parent != null && !Directory.Exists(parent))
        {
            pending = parent;
            parent = Path.GetDirectoryName(parent);
        }
        if (parent == null) throw new DirectoryNotFoundException("Codex configuration volume is unavailable");
        return parent;
    }

    // Only the default Codex home is managed by the per-user CC Switch state.
    private static string SwitchStatePath()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return String.Equals(ConfigurationRoot(), Path.Combine(home, ".codex"), StringComparison.OrdinalIgnoreCase)
            ? Path.Combine(home, ".cc-switch", "live-state.json") : null;
    }

    private static bool SwitchTakesOver(string path)
    {
        if (!File.Exists(path)) return false;
        Dictionary<string, object> state;
        try { state = Json.Deserialize<Dictionary<string, object>>(File.ReadAllText(path)); }
        catch (ArgumentException) { return true; } // A partial rewrite must not reuse old credentials.
        object item;
        if (state == null || !state.TryGetValue("apps", out item)) return true;
        var apps = item as Dictionary<string, object>;
        if (apps == null) return true;
        if (!apps.TryGetValue("codex", out item)) return false;
        var codex = item as Dictionary<string, object>;
        return codex == null || StringValue(codex, "mode") != "direct";
    }

    private static bool IsSwitchStateChange(FileSystemEventArgs change, string targetName)
    {
        var renamed = change as RenamedEventArgs;
        foreach (var path in new[] { change.FullPath, renamed == null ? null : renamed.OldFullPath })
        {
            if (String.Equals(Path.GetFileName(path), targetName, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    private static FileSystemWatcher CreateSwitchWatcher(Action onChanged, out string folder, out bool existed)
    {
        folder = null;
        existed = false;
        var path = SwitchStatePath();
        if (path == null) return null;
        folder = Path.GetDirectoryName(path);
        existed = Directory.Exists(folder);
        var watchDirectory = existed ? folder : Path.GetDirectoryName(folder);
        if (String.IsNullOrEmpty(watchDirectory) || !Directory.Exists(watchDirectory)) return null;
        var targetName = Path.GetFileName(existed ? path : folder);
        var watcher = new FileSystemWatcher(watchDirectory)
        {
            NotifyFilter = existed
                ? NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size
                : NotifyFilters.DirectoryName,
        };
        FileSystemEventHandler changed = (sender, args) =>
        {
            if (IsSwitchStateChange(args, targetName)) onChanged();
        };
        RenamedEventHandler renamed = (sender, args) => changed(sender, args);
        watcher.Changed += changed;
        watcher.Created += changed;
        watcher.Deleted += changed;
        watcher.Renamed += renamed;
        watcher.Error += (sender, args) => onChanged();
        try
        {
            watcher.EnableRaisingEvents = true;
            return watcher;
        }
        catch { watcher.Dispose(); throw; }
    }

    private static FileSystemWatcher WatchSwitchConfiguration(Action close)
    {
        Action restart = () => { InvalidateLogin(); close(); };
        string folder;
        bool exists;
        var watcher = CreateSwitchWatcher(restart, out folder, out exists);
        if (watcher == null) return null;
        try
        {
            var login = CurrentLogin;
            if (exists != Directory.Exists(folder) || !TryLoadLoginConfiguration(true) || CurrentLogin != login)
                restart();
            return watcher;
        }
        catch { watcher.Dispose(); throw; }
    }

    private static bool UsesCustomProvider(string path)
    {
        if (!File.Exists(path)) return false;
        string profile = null, provider = "openai";
        var selected = true;
        foreach (var raw in File.ReadLines(path))
        {
            var line = raw.TrimStart();
            if (line.StartsWith("[", StringComparison.Ordinal))
            {
                var section = Regex.Match(line, @"^\[\s*profiles\s*\.\s*['""]?([^'""\]\s]+)['""]?\s*\]");
                selected = profile != null && section.Success && section.Groups[1].Value == profile;
                continue;
            }
            if (!selected) continue;
            var setting = Regex.Match(line, @"^['""]?(profile|model_provider|openai_base_url|chatgpt_base_url)['""]?\s*=\s*['""]([^'""]+)['""]");
            if (!setting.Success) continue;
            var key = setting.Groups[1].Value;
            var value = setting.Groups[2].Value;
            if (key == "profile") profile = value;
            else if (key == "model_provider") provider = value;
            else if (value.TrimEnd('/') != (key == "openai_base_url" ? "https://api.openai.com/v1" : "https://chatgpt.com/backend-api"))
                return true;
        }
        return provider != "openai";
    }

    private static LoginMode ResolveLoginConfiguration(out OfficialConfiguration account)
    {
        account = null;
        if (SwitchTakesOver(SwitchStatePath()) || UsesCustomProvider(Path.Combine(ConfigurationRoot(), "config.toml")))
            return LoginMode.ApiDormant;
        var path = Path.Combine(ConfigurationRoot(), "auth.json");
        if (!File.Exists(path)) return LoginMode.LoggedOut;
        byte[] bytes;
        using (var file = File.OpenRead(path))
        {
            if (file.Length > 1024 * 1024) throw new InvalidOperationException("Invalid authentication JSON size");
            bytes = new byte[(int)file.Length];
            var read = 0;
            while (read < bytes.Length)
            {
                var count = file.Read(bytes, read, bytes.Length - read);
                if (count == 0) break;
                read += count;
            }
        }
        string accessToken = null, accountId = null;
        bool hasTokenFields = false;
        bool hasApiKey = false;
        var quotas = new XmlDictionaryReaderQuotas { MaxDepth = 32, MaxStringContentLength = 1024 * 1024 };
        try
        {
            // Inspect the mode before extracting any OAuth fields, even when tokens precede the mode in the file.
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(bytes, quotas))
            {
                if (reader.MoveToContent() != XmlNodeType.Element || reader.GetAttribute("type") != "object") return LoginMode.LoggedOut;
                reader.ReadStartElement();
                while (reader.MoveToContent() == XmlNodeType.Element)
                {
                    if (reader.LocalName == "auth_mode")
                    {
                        if (reader.GetAttribute("type") != "string") { reader.Skip(); continue; }
                        var mode = reader.ReadElementContentAsString();
                        if (String.Equals(mode, "api", StringComparison.OrdinalIgnoreCase) ||
                            String.Equals(mode, "apikey", StringComparison.OrdinalIgnoreCase) ||
                            String.Equals(mode, "api_key", StringComparison.OrdinalIgnoreCase) ||
                            String.Equals(mode, "api-key", StringComparison.OrdinalIgnoreCase)) return LoginMode.ApiDormant;
                        continue;
                    }
                    if (reader.LocalName == "OPENAI_API_KEY")
                    {
                        // Check only the JSON field type; never read or copy the secret value.
                        if (reader.GetAttribute("type") == "string") hasApiKey = true;
                        reader.Skip();
                        continue;
                    }
                    reader.Skip();
                }
            }
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(bytes, quotas))
            {
                reader.MoveToContent();
                reader.ReadStartElement();
                while (reader.MoveToContent() == XmlNodeType.Element)
                {
                    if (reader.LocalName != "tokens") { reader.Skip(); continue; }
                    var type = reader.GetAttribute("type");
                    if (type == "null") return hasApiKey ? LoginMode.ApiDormant : LoginMode.LoggedOut;
                    if (type != "object") throw new InvalidOperationException("Invalid OAuth token structure");
                    reader.ReadStartElement();
                    while (reader.MoveToContent() == XmlNodeType.Element)
                    {
                        var name = reader.LocalName;
                        if (name != "account_id" && name != "access_token") { reader.Skip(); continue; }
                        hasTokenFields = true;
                        string value = null;
                        if (reader.GetAttribute("type") == "string") value = reader.ReadElementContentAsString();
                        else reader.Skip();
                        if (name == "account_id") accountId = value; else accessToken = value;
                    }
                    break;
                }
            }
        }
        catch (XmlException) { throw new InvalidOperationException("Invalid authentication JSON"); }
        finally { Array.Clear(bytes, 0, bytes.Length); }
        if (!hasTokenFields) return hasApiKey ? LoginMode.ApiDormant : LoginMode.LoggedOut;
        if (String.IsNullOrWhiteSpace(accessToken) || String.IsNullOrWhiteSpace(accountId))
            throw new InvalidOperationException();
        account = new OfficialConfiguration
        {
            Url = "https://chatgpt.com/backend-api/wham/usage",
            AccessToken = accessToken,
            AccountId = accountId,
        };
        return LoginMode.Official;
    }

    private static OfficialConfiguration LoadOfficialConfiguration()
    {
        OfficialConfiguration account;
        return ResolveLoginConfiguration(out account) == LoginMode.Official ? account : null;
    }

    private static bool TryLoadLoginConfiguration(bool allowLocal = false)
    {
        try
        {
            OfficialConfiguration account;
            var mode = ResolveLoginConfiguration(out account);
            if (mode == LoginMode.ApiDormant)
            {
                bool dormantSwitched = false;
                lock (LoginGate)
                {
                    var login = CurrentLogin;
                    if (!login.Dormant || login.AccountKey != null)
                    {
                        CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), null, login.Generation + 1, dormant: true);
                        dormantSwitched = true;
                    }
                }
                if (dormantSwitched && OnLoginChanged != null) OnLoginChanged();
                return false;
            }
            if (account == null && !allowLocal) return false;
            // The credential fingerprint stays in the helper; pages receive only a random scope.
            var fingerprint = account == null ? null : AccountFingerprint(account.AccountId);
            bool switched = false;
            lock (LoginGate)
            {
                var login = CurrentLogin;
                if (login.AccountKey != fingerprint || login.Dormant)
                {
                    CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), fingerprint, login.Generation + 1, dormant: false);
                    switched = true;
                }
            }
            if (switched && OnLoginChanged != null) OnLoginChanged();
            return true;
        }
        catch (ArgumentException)
        {
            return false;
        }
        catch (InvalidOperationException)
        {
            return false;
        }
    }

    private static async Task WaitForLoginConfigurationChangeAsync(bool allowLocal = false)
    {
        var root = ConfigurationRoot();
        var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        string pending = null;
        var watchDirectory = root;
        if (!Directory.Exists(root))
            watchDirectory = ConfigurationWatchParent(root, out pending);
        string switchFolder;
        bool switchExists;
        using (var watcher = new FileSystemWatcher(watchDirectory))
        using (var switchWatcher = CreateSwitchWatcher(() => completion.TrySetResult(true), out switchFolder, out switchExists))
        {
            watcher.NotifyFilter = pending == null
                ? NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size
                : NotifyFilters.DirectoryName;
            FileSystemEventHandler changed = (sender, change) =>
            {
                if (pending == null
                    ? IsLoginConfigurationChange(change)
                    : String.Equals(Path.GetFileName(change.FullPath), Path.GetFileName(pending), StringComparison.OrdinalIgnoreCase))
                    completion.TrySetResult(true);
            };
            RenamedEventHandler renamed = (sender, change) => changed(sender, change);
            watcher.Changed += changed;
            watcher.Created += changed;
            watcher.Deleted += changed;
            watcher.Renamed += renamed;
            watcher.Error += (sender, error) => completion.TrySetException(error.GetException() ?? new IOException(pending == null ? "Login watcher failed" : "Configuration directory watcher failed"));
            watcher.EnableRaisingEvents = true;

            // Close the gap between the caller's first check and watcher startup.
            if ((pending != null && Directory.Exists(pending)) ||
                (switchFolder != null && switchExists != Directory.Exists(switchFolder)) ||
                TryLoadLoginConfiguration(allowLocal))
                return;
            await completion.Task;
        }
    }

    private static FileSystemWatcher WatchLoginConfiguration(Action close, bool allowLocal = false)
    {
        var login = CurrentLogin;
        var root = ConfigurationRoot();
        string pending = null;
        var watchPath = root;
        if (!Directory.Exists(root))
        {
            if (!allowLocal) { close(); return null; }
            watchPath = ConfigurationWatchParent(root, out pending);
        }
        var watcher = new FileSystemWatcher(watchPath)
        {
            NotifyFilter = pending == null ? NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size : NotifyFilters.DirectoryName,
        };
        FileSystemEventHandler changed = (sender, change) =>
        {
            if (pending == null ? IsLoginConfigurationChange(change) :
                String.Equals(change.FullPath, pending, StringComparison.OrdinalIgnoreCase))
            {
                InvalidateLogin();
                close();
            }
        };
        RenamedEventHandler renamed = (sender, change) => changed(sender, change);
        watcher.Changed += changed;
        watcher.Created += changed;
        watcher.Deleted += changed;
        watcher.Renamed += renamed;
        watcher.Error += (sender, error) => { InvalidateLogin(); close(); };
        try
        {
            watcher.EnableRaisingEvents = true;

            // Recheck after the watcher starts so a config write cannot fall into the setup gap.
            if (!TryLoadLoginConfiguration(allowLocal) || CurrentLogin != login || (pending != null && Directory.Exists(pending)))
            {
                InvalidateLogin();
                close();
            }
            return watcher;
        }
        catch
        {
            watcher.Dispose();
            throw;
        }
    }

    private static bool IsLoginConfigurationChange(FileSystemEventArgs change)
    {
        var renamed = change as RenamedEventArgs;
        foreach (var path in new[] { change.FullPath, renamed == null ? null : renamed.OldFullPath })
        {
            var name = Path.GetFileName(path);
            if (String.Equals(name, "auth.json", StringComparison.OrdinalIgnoreCase) ||
                String.Equals(name, "config.toml", StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }
}
