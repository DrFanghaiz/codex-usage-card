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
        public LoginSession(string scope, string accountKey, int generation)
        {
            Scope = scope;
            AccountKey = accountKey;
            Generation = generation;
        }
    }
    private static readonly object LoginGate = new object();
    private static volatile LoginSession CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), null, 0);
    private static void InvalidateLogin()
    {
        lock (LoginGate)
        {
            var login = CurrentLogin;
            CurrentLogin = new LoginSession(login.Scope, login.AccountKey, login.Generation + 1);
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

    private static FileSystemWatcher WatchSwitchConfiguration(Action close)
    {
        var path = SwitchStatePath();
        if (path == null) return null;
        var folder = Path.GetDirectoryName(path);
        var exists = Directory.Exists(folder);
        var watcher = new FileSystemWatcher(exists ? folder : Path.GetDirectoryName(folder),
            Path.GetFileName(exists ? path : folder));
        Action restart = () => { InvalidateLogin(); close(); };
        watcher.Changed += (sender, args) => restart();
        watcher.Created += (sender, args) => restart();
        watcher.Deleted += (sender, args) => restart();
        watcher.Renamed += (sender, args) => restart();
        watcher.Error += (sender, args) => restart();
        try
        {
            watcher.EnableRaisingEvents = true;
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

    private static OfficialConfiguration LoadOfficialConfiguration()
    {
        if (SwitchTakesOver(SwitchStatePath()) || UsesCustomProvider(Path.Combine(ConfigurationRoot(), "config.toml")))
            return null;
        var path = Path.Combine(ConfigurationRoot(), "auth.json");
        if (!File.Exists(path)) return null;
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
        var quotas = new XmlDictionaryReaderQuotas { MaxDepth = 32, MaxStringContentLength = 1024 * 1024 };
        try
        {
            // Inspect the mode before extracting any OAuth fields, even when tokens precede the mode in the file.
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(bytes, quotas))
            {
                if (reader.MoveToContent() != XmlNodeType.Element || reader.GetAttribute("type") != "object") return null;
                reader.ReadStartElement();
                while (reader.MoveToContent() == XmlNodeType.Element)
                {
                    if (reader.LocalName != "auth_mode" || reader.GetAttribute("type") != "string") { reader.Skip(); continue; }
                    var mode = reader.ReadElementContentAsString();
                    if (String.Equals(mode, "api", StringComparison.OrdinalIgnoreCase) ||
                        String.Equals(mode, "apikey", StringComparison.OrdinalIgnoreCase) ||
                        String.Equals(mode, "api_key", StringComparison.OrdinalIgnoreCase) ||
                        String.Equals(mode, "api-key", StringComparison.OrdinalIgnoreCase)) return null;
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
                    if (type == "null") return null;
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
        if (!hasTokenFields) return null;
        if (String.IsNullOrWhiteSpace(accessToken) || String.IsNullOrWhiteSpace(accountId))
            throw new InvalidOperationException();
        return new OfficialConfiguration
        {
            Url = "https://chatgpt.com/backend-api/wham/usage",
            AccessToken = accessToken,
            AccountId = accountId,
        };
    }

    private static bool TryLoadLoginConfiguration(bool allowLocal = false)
    {
        try
        {
            var account = LoadOfficialConfiguration();
            if (account == null && !allowLocal) return false;
            // The credential fingerprint stays in the helper; pages receive only a random scope.
            var fingerprint = account == null ? null : AccountFingerprint(account.AccountId);
            lock (LoginGate)
            {
                var login = CurrentLogin;
                if (login.AccountKey != fingerprint)
                    CurrentLogin = new LoginSession(Guid.NewGuid().ToString("N"), fingerprint, login.Generation + 1);
            }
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

    private static async Task WaitForLoginConfigurationChangeAsync()
    {
        var root = ConfigurationRoot();
        var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!Directory.Exists(root))
        {
            string pending;
            var parent = ConfigurationWatchParent(root, out pending);
            using (var watcher = new FileSystemWatcher(parent))
            {
                watcher.NotifyFilter = NotifyFilters.DirectoryName;
                FileSystemEventHandler created = (sender, change) =>
                {
                    if (String.Equals(Path.GetFileName(change.FullPath), Path.GetFileName(pending), StringComparison.OrdinalIgnoreCase))
                        completion.TrySetResult(true);
                };
                RenamedEventHandler renamed = (sender, change) => created(sender, change);
                watcher.Created += created;
                watcher.Renamed += renamed;
                watcher.Error += (sender, error) => completion.TrySetException(error.GetException() ?? new IOException("Configuration directory watcher failed"));
                watcher.EnableRaisingEvents = true;
                if (Directory.Exists(pending)) return;
                await completion.Task;
                return;
            }
        }
        using (var watcher = new FileSystemWatcher(root))
        {
            watcher.NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size;
            FileSystemEventHandler changed = (sender, change) =>
            {
                if (IsLoginConfigurationChange(change)) completion.TrySetResult(true);
            };
            RenamedEventHandler renamed = (sender, change) => changed(sender, change);
            watcher.Changed += changed;
            watcher.Created += changed;
            watcher.Deleted += changed;
            watcher.Renamed += renamed;
            watcher.Error += (sender, error) => completion.TrySetException(error.GetException() ?? new IOException("Login watcher failed"));
            watcher.EnableRaisingEvents = true;

            // Close the gap between the caller's first check and watcher startup.
            if (TryLoadLoginConfiguration()) return;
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
