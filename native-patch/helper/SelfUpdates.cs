using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Map = System.Collections.Generic.Dictionary<string, object>;

internal static partial class CodexNativeQuotaPatch
{
    private static class SelfUpdates
    {
        private const string StatusName = "self-update-status.json";
        private const string StagingPrefix = "codex-usage-card-self-update-";
        private const string InstallerMutex = @"Local\CodexUsageCard.SelfUpdateInstaller";
        private const string Repository = "/DrFanghaiz/codex-usage-card";
        private const string ArchiveName = "codex-usage-card.skill.zip";
        private static int running;
        private static volatile Map requiredStatus;

        private sealed class Rejected : Exception
        {
            public Rejected(string code) : base(code) { }
        }

        public static void QueueRequired(string runtime, string target, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback = null)
        {
            if (Interlocked.CompareExchange(ref running, 1, 0) != 0) return;
            requiredStatus = Progress(target, "checking");
            Task.Run(() => RunClaimed(runtime, target, status => requiredStatus = status, fetch, readProxy, install, loopback));
        }

        public static void Run(string runtime, string target, Action<Map> publish, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback = null, bool retry = false)
        {
            if (Interlocked.CompareExchange(ref running, 1, 0) != 0)
            {
                publish(Failure(target, "SELF_UPDATE_IN_PROGRESS"));
                return;
            }

            requiredStatus = null;
            RunClaimed(runtime, target, publish, fetch, readProxy, install, loopback, retry);
        }

        private static void RunClaimed(string runtime, string target, Action<Map> publish, Func<Map> fetch,
            Func<IWebProxy> readProxy, Action<string, string, string, Action<Map>> install, Uri loopback, bool retry = false)
        {
            string staging = null;
            var failureCode = "SELF_UPDATE_DOWNLOAD_FAILED";
            try
            {
                var directory = new DirectoryInfo(runtime.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                var root = directory.Parent;
                if (root == null || !String.Equals(directory.Name, "native-patch", StringComparison.OrdinalIgnoreCase))
                    throw new Rejected("SELF_UPDATE_DEV_CHECKOUT");
                for (var folder = directory; folder != null; folder = folder.Parent)
                {
                    var git = Path.Combine(folder.FullName, ".git");
                    if (File.Exists(git) || Directory.Exists(git)) throw new Rejected("SELF_UPDATE_DEV_CHECKOUT");
                }
                if (!ReleaseUpdates.ValidVersion(target) || new Version(target).CompareTo(new Version(ProductVersion)) <= 0)
                    throw new Rejected("SELF_UPDATE_INVALID_VERSION");
                if (InstallerRunning()) throw new Rejected("SELF_UPDATE_IN_PROGRESS");

                publish(Progress(target, "checking"));
                try
                {
                    bool confirmed = retry ? ReleaseUpdates.ConfirmRetry(target, fetch) :
                        ReleaseUpdates.IsConfirmed(runtime, target) || StringValue(ReleaseUpdates.Parse(fetch()), "latestVersion") == target;
                    if (!confirmed) throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE");
                }
                catch (InvalidDataException) { throw new Rejected("SELF_UPDATE_UNCONFIRMED_RELEASE"); }

                var proxy = readProxy();
                staging = Path.Combine(Path.GetTempPath(), StagingPrefix + Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(staging);
                var installer = Path.Combine(staging, "install.ps1");
                var archive = Path.Combine(staging, ArchiveName);
                publish(Progress(target, "downloading"));
                Download(new Uri("https://raw.githubusercontent.com" + Repository + "/v" + target + "/install.ps1"), installer,
                    256 * 1024, IoDeadlineMilliseconds, 0, proxy, loopback);
                var script = File.ReadAllText(installer, Encoding.UTF8);
                var digest = Pin(script, "expectedSha256");
                if (Pin(script, "releaseTag") != "v" + target || digest == null || !Regex.IsMatch(digest, @"\A[0-9a-fA-F]{64}\z"))
                    throw new Rejected("SELF_UPDATE_INVALID_INSTALLER");

                Download(new Uri("https://github.com" + Repository + "/releases/download/v" + target + "/" + ArchiveName), archive,
                    50 * 1024 * 1024, 90000, 5, proxy, loopback, (received, total, finished) =>
                    {
                        var percent = finished ? 75 : total > 0 ? 15 + (int)(60 * received / total) : 15;
                        publish(Progress(target, "downloading", percent, received, total));
                    });
                publish(Progress(target, "verifying"));
                using (var hash = SHA256.Create())
                using (var stream = File.OpenRead(archive))
                    if (!String.Equals(BitConverter.ToString(hash.ComputeHash(stream)).Replace("-", ""), digest, StringComparison.OrdinalIgnoreCase))
                        throw new Rejected("SELF_UPDATE_HASH_MISMATCH");

                failureCode = "SELF_UPDATE_INSTALL_FAILED";
                publish(Progress(target, "installing"));
                install(staging, root.FullName, target, publish);
            }
            catch (Rejected error) { publish(Failure(target, error.Message)); }
            catch (Exception error) when (error is WebException || error is IOException || error is UnauthorizedAccessException ||
                error is CryptographicException || error is NetworkConfigurationException || error is System.Security.SecurityException ||
                error is ArgumentException || error is FormatException || error is InvalidOperationException)
            {
                var webError = error as WebException;
                if (webError != null && webError.Response != null) webError.Response.Dispose();
                publish(Failure(target, failureCode));
            }
            finally
            {
                try { if (staging != null && Directory.Exists(staging)) Directory.Delete(staging, true); }
                finally { Volatile.Write(ref running, 0); }
            }
        }

        private static string Pin(string script, string name)
        {
            var assignments = Regex.Matches(script, @"^[ \t]*\$" + name + @"[ \t]*=.*$", RegexOptions.IgnoreCase | RegexOptions.Multiline);
            if (assignments.Count != 1) return null;
            var value = Regex.Match(assignments[0].Value, "=[ \\t]*(['\"])([^'\"\\r\\n]+)\\1[ \\t]*\\r?$");
            return value.Success ? value.Groups[2].Value : null;
        }

        private static bool Trusted(Uri uri, Uri loopback)
        {
            if (uri.UserInfo.Length != 0) return false;
            if (loopback != null)
                return uri.IsLoopback && uri.GetLeftPart(UriPartial.Authority) == loopback.GetLeftPart(UriPartial.Authority);
            var host = uri.IdnHost;
            return uri.Scheme == Uri.UriSchemeHttps && uri.IsDefaultPort &&
                (host == "github.com" || host == "raw.githubusercontent.com" || host.EndsWith(".githubusercontent.com", StringComparison.Ordinal));
        }

        private static void Download(Uri uri, string path, int limit, int timeout, int redirects, IWebProxy proxy, Uri loopback,
            Action<long, long, bool> report = null)
        {
            if (loopback != null) uri = new Uri(loopback, uri.PathAndQuery);
            using (var deadline = new CancellationTokenSource(timeout))
            {
                for (int hop = 0; ; hop++)
                {
                    if (!Trusted(uri, loopback)) throw new Rejected("SELF_UPDATE_UNTRUSTED_HOST");
                    var request = (HttpWebRequest)WebRequest.Create(uri);
                    request.AllowAutoRedirect = false;
                    request.Proxy = proxy;
                    request.UserAgent = "CodexUsageCard/" + ProductVersion;
                    request.Timeout = IoDeadlineMilliseconds;
                    request.ReadWriteTimeout = IoDeadlineMilliseconds;
                    using (deadline.Token.Register(request.Abort))
                    using (var response = (HttpWebResponse)request.GetResponse())
                    {
                        var status = (int)response.StatusCode;
                        if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308)
                        {
                            var location = response.Headers["Location"];
                            Uri next;
                            if (String.IsNullOrWhiteSpace(location) || !Uri.TryCreate(uri, location, out next) || !Trusted(next, loopback))
                                throw new Rejected("SELF_UPDATE_UNTRUSTED_HOST");
                            if (hop >= redirects) throw new Rejected(redirects == 0 ? "SELF_UPDATE_INVALID_INSTALLER" : "SELF_UPDATE_DOWNLOAD_FAILED");
                            uri = next;
                            continue;
                        }
                        if (status != 200 || response.ContentLength > limit)
                            throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                        using (var source = response.GetResponseStream())
                        using (var output = new FileStream(path, FileMode.CreateNew))
                        {
                            var buffer = new byte[16384];
                            var total = response.ContentLength;
                            long received = 0, last = 0;
                            var elapsed = Stopwatch.StartNew();
                            int count;
                            while ((count = source.Read(buffer, 0, buffer.Length)) != 0)
                            {
                                received += count;
                                if (received > limit) throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                                output.Write(buffer, 0, count);
                                if (report != null && received != total && (elapsed.ElapsedMilliseconds >= 120 ||
                                    (total > 0 ? (received - last) * 100 >= total * 15 : last == 0)))
                                {
                                    report(received, total, false);
                                    last = received;
                                    elapsed.Restart();
                                }
                            }
                            if (total >= 0 && received != total) throw new Rejected("SELF_UPDATE_DOWNLOAD_FAILED");
                            report?.Invoke(received, total, true);
                        }
                        return;
                    }
                }
            }
        }

        private static bool InstallerRunning()
        {
            Mutex mutex;
            if (!Mutex.TryOpenExisting(InstallerMutex, out mutex)) return false;
            mutex.Dispose();
            return true;
        }

        private static Map Progress(string target, string stage, int? progress = null, long? receivedBytes = null, long totalBytes = 0)
        {
            var percent = progress ?? (stage == "checking" ? 8 : stage == "downloading" ? 12 : stage == "verifying" ? 82 : 90);
            var payload = new Map { { "status", stage }, { "stage", stage }, { "targetVersion", target }, { "progress", percent } };
            if (receivedBytes.HasValue) payload["receivedBytes"] = receivedBytes.Value;
            if (totalBytes > 0) payload["totalBytes"] = totalBytes;
            return payload;
        }

        private static Map Failure(string target, string code)
        {
            return new Map { { "status", "failed" }, { "targetVersion", target }, { "errorCode", code },
                { "completedAt", DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture) } };
        }

        public static Map ReadStatus(string runtime, bool includeRequired = true)
        {
            var pending = requiredStatus;
            if (includeRequired && pending != null) return pending;
            var path = Path.Combine(runtime, StatusName);
            try
            {
                Map saved;
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                using (var reader = new StreamReader(stream, Encoding.UTF8))
                {
                    if (stream.Length > 4096) return null;
                    saved = Json.DeserializeObject(reader.ReadToEnd()) as Map;
                }
                if (saved == null) return null;
                var target = StringValue(saved, "targetVersion");
                var status = StringValue(saved, "status");
                if (!ReleaseUpdates.ValidVersion(target)) return null;
                DateTimeOffset completed;
                var timestamp = StringValue(saved, status == "installing" ? "startedAt" : "completedAt");
                if (!DateTimeOffset.TryParseExact(timestamp, "o", CultureInfo.InvariantCulture, DateTimeStyles.None, out completed)) return null;
                if (status == "installing" && (Volatile.Read(ref running) != 0 || InstallerRunning())) return Progress(target, "installing");
                if (status != "succeeded" && status != "failed" && status != "installing") return null;
                var result = new Map { { "status", status == "succeeded" ? status : "failed" }, { "targetVersion", target },
                    { "completedAt", timestamp }, { "errorCode", status == "succeeded" ? null : "SELF_UPDATE_INSTALL_FAILED" } };
                if (status == "succeeded") result["progress"] = 100;
                return result;
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException ||
                error is ArgumentException || error is InvalidOperationException) { return null; }
        }

        public static void Launch(string staging, string root, string target, Action<Map> publish)
        {
            var runtime = Path.Combine(root, "native-patch");
            var path = Path.Combine(runtime, StatusName);
            var runner = Path.Combine(staging, "run-update.ps1");
            try
            {
                using (var self = Process.GetCurrentProcess())
                    File.WriteAllText(runner, "$installRoot = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" +
                        Convert.ToBase64String(Encoding.UTF8.GetBytes(root)) + "'))\r\n$target = '" + target +
                        "'\r\n$ownerId = " + self.Id.ToString(CultureInfo.InvariantCulture) +
                        "\r\n$ownerTicks = " + self.StartTime.ToUniversalTime().Ticks.ToString(CultureInfo.InvariantCulture) + "\r\n" + Runner,
                        new UTF8Encoding(true));
                var pending = Progress(target, "installing");
                pending.Remove("progress"); // Persist the original handoff schema.
                pending["startedAt"] = DateTimeOffset.UtcNow.ToString("o", CultureInfo.InvariantCulture);
                ReleaseUpdates.Save(path, pending);
                using (var process = Process.Start(new ProcessStartInfo
                {
                    FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"),
                    Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + runner + "\"",
                    WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden
                }))
                {
                    if (!process.WaitForExit(600)) process.WaitForExit();
                    var status = ReadStatus(runtime, includeRequired: false);
                    if (status != null && StringValue(status, "status") == (process.ExitCode == 0 ? "succeeded" : "failed"))
                    {
                        publish(status);
                        return;
                    }
                }
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException ||
                error is Win32Exception || error is InvalidOperationException)
            {
                // The terminal code deliberately excludes script output, which can contain paths and proxy settings.
            }
            var failed = Failure(target, "SELF_UPDATE_INSTALL_FAILED");
            failed["message"] = "Installation failed.";
            ReleaseUpdates.Save(path, failed);
            publish(failed);
        }

        private const string Runner = @"
$ErrorActionPreference = 'Stop'
$runtime = Join-Path $installRoot 'native-patch'
$helper = Join-Path $runtime 'CodexNativeQuotaPatch.next.exe'
$statusPath = Join-Path $runtime 'self-update-status.json'
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$staging = [IO.Path]::GetFullPath($PSScriptRoot)
if ([IO.Path]::GetDirectoryName($staging) -ine $temp -or
    [IO.Path]::GetFileName($staging) -cnotmatch '\Acodex-usage-card-self-update-[0-9a-f]{32}\z') { exit 1 }
$created = $false
$mutex = [Threading.Mutex]::new($true, 'Local\CodexUsageCard.SelfUpdateInstaller', [ref]$created)
$status = 'failed'
$owner = $null
$ownerStoppedByRunner = $false
$rollbackFailed = $false
try {
  if (-not $created) { throw 'Another installer is running.' }
  $task = Get-ScheduledTask -TaskPath '\' -TaskName 'Codex Usage Card' -ErrorAction SilentlyContinue
  $action = if ($task.Actions.Count -eq 1) { $task.Actions[0] }
  $registered = $action -and $action.Execute -ieq $helper -and
    $action.WorkingDirectory -ieq $runtime -and [string]::IsNullOrWhiteSpace($action.Arguments)
  $owner = Get-Process -Id $ownerId -ErrorAction SilentlyContinue
  if ($owner -and -not $owner.HasExited) {
    if ($owner.Handle -eq [IntPtr]::Zero -or $owner.StartTime.ToUniversalTime().Ticks -ne $ownerTicks -or
        $owner.MainModule.FileName -ine $helper) { throw 'Helper process identity changed.' }
    if (-not $registered) {
      $owner.Kill()
      if (-not $owner.WaitForExit(5000)) { throw 'Helper did not exit.' }
      $ownerStoppedByRunner = $true
    }
  }
  $install = @{ ArchivePath = (Join-Path $staging 'codex-usage-card.skill.zip'); InstallRoot = $installRoot; SkipTaskRegistration = (-not $registered) }
  & (Join-Path $staging 'install.ps1') @install | Out-Null
  if (-not $registered) { Start-Process -FilePath $helper -WorkingDirectory $runtime -WindowStyle Hidden }
  $status = 'succeeded'
} catch {
  $rollbackFailed = $_.Exception.Message -like '*Rollback also failed*'
  throw
} finally {
  try {
    if ($created) {
      $errorCode = if ($status -eq 'failed') { 'SELF_UPDATE_INSTALL_FAILED' }
      $message = if ($errorCode) { 'Installation failed.' } else { 'Update installed.' }
      $result = @{
        status = $status; targetVersion = $target; completedAt = [DateTimeOffset]::UtcNow.ToString('o')
        errorCode = $errorCode; message = $message
      }
      $temporary = $statusPath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
      try {
        [IO.File]::WriteAllText($temporary, ($result | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($statusPath)) { [IO.File]::Replace($temporary, $statusPath, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $statusPath) }
      } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
    }
  } finally {
    try {
      if ($ownerStoppedByRunner -and -not $rollbackFailed -and $status -eq 'failed' -and [IO.File]::Exists($helper)) {
        Start-Process -FilePath $helper -WorkingDirectory $runtime -WindowStyle Hidden
      }
    } finally {
      if ($owner) { $owner.Dispose() }
      if ($created) { $mutex.ReleaseMutex() }
      $mutex.Dispose()
      Remove-Item -LiteralPath $staging -Recurse -Force
    }
  }
}
";
    }
}
