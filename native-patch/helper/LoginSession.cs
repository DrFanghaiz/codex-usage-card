using System;
using System.IO;
using System.Runtime.Serialization.Json;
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

    private static OfficialConfiguration LoadOfficialConfiguration()
    {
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
            if (String.Equals(name, "auth.json", StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }
}
