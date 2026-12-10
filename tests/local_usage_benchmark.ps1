[CmdletBinding()]
param([string]$LogRoot = $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }))

$ErrorActionPreference = 'Stop'
$source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../native-patch/CodexNativeQuotaPatch.cs'))
$first = $source.IndexOf('    private static class LocalUsage')
$last = $source.IndexOf('    private static async Task MainAsync()', $first)
$strings = $source.IndexOf('    private static string StringValue(')
$endStrings = $source.IndexOf('    private static CdpTarget TargetFromEvent(', $strings)
$code = $source.Substring(0, $source.IndexOf('[assembly:')) + 'public static class Bench { private static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue };' +
    $source.Substring($first, $last-$first) + $source.Substring($strings,$endStrings-$strings) + @"
    public static void Main(string[] args) {
        var root = args[0];
        var now = DateTimeOffset.UtcNow;
        var today = now.ToLocalTime().ToString("yyyy-MM-dd");
        Action read = () => LocalUsage.Read(root,today,today,now,now.AddHours(-6).ToString("o"),now.ToString("o"),localOnly:false);
        var watch = Stopwatch.StartNew(); read(); var cold = watch.ElapsedMilliseconds;
        if (args[1] == "indexedCold") { Console.WriteLine("indexedCold=" + cold); return; }
        watch.Restart(); read(); var warm = watch.ElapsedMilliseconds;
        watch.Restart(); LocalUsage.ReadSyncBuckets(root,now); var sync = watch.ElapsedMilliseconds;
        watch.Restart(); read(); var after = watch.ElapsedMilliseconds;
        Console.WriteLine("trueCold={0} warm={1} syncBuckets={2} afterSyncFlip={3}", cold, warm, sync, after);
        var index = Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"local-usage-index.v1.bin");
        if (!SpinWait.SpinUntil(() => File.Exists(index), 10000)) throw new IOException("Benchmark index was not saved.");
    }
}
"@
$stage = Join-Path ([IO.Path]::GetTempPath()) ('quota-benchmark-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    $exe = Join-Path $stage 'bench.exe'
    $cs = Join-Path $stage 'bench.cs'
    [IO.File]::WriteAllText($cs,$code,(New-Object Text.UTF8Encoding $false))
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    $compiler = & $vswhere -latest -products '*' -find 'MSBuild/Current/Bin/Roslyn/csc.exe' | Select-Object -First 1
    & $compiler /nologo /optimize+ /codepage:65001 /r:System.Web.Extensions.dll "/out:$exe" $cs
    if ($LASTEXITCODE) { throw 'Benchmark compilation failed.' }
    foreach ($mode in 'trueCold','indexedCold') {
        & $exe $LogRoot $mode
        if ($LASTEXITCODE) { throw "Benchmark failed in $mode." }
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($stage)
    if ([IO.Path]::GetDirectoryName($resolved) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($resolved) -like 'quota-benchmark-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
