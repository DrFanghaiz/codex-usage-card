# Reproduce the long TMP inherited by the isolated Windows PowerShell 5.1
# verifier. The original weekly-context workspace produced a 294-char JSONL.
$ErrorActionPreference = 'Stop'
$previousTmp = $env:TMP
$previousTemp = $env:TEMP
$base = [IO.Path]::GetTempPath().TrimEnd('\')
$name = ('wc-path-' + [guid]::NewGuid().ToString('N')).PadRight([Math]::Max(0, 145 - $base.Length), 'x')
$nested = [IO.Path]::Combine($base, $name)
$null = New-Item -ItemType Directory -Path $nested
try {
    $env:TMP = $env:TEMP = $nested
    $desktop = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
    & $desktop -NoProfile -NonInteractive -File "$PSScriptRoot\weekly_cycle_context_regressions.ps1"
    if ($LASTEXITCODE) { throw 'Weekly replay failed with a long inherited temp directory' }
    if (Get-ChildItem -LiteralPath $nested -Force) { throw 'Weekly replay left files under the long temp directory' }
    Write-Host 'PASS weekly replay in Windows PowerShell 5.1 with a long inherited temp directory'
} finally {
    $env:TMP = $previousTmp
    $env:TEMP = $previousTemp
    [IO.Directory]::Delete($nested)
}
