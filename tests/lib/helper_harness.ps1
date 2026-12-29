# Load production C# as UTF-8 even in Windows PowerShell 5.1. Keep assembly
# attributes and the outer partial class out of the synthetic test classes.
function Get-HelperModuleBody {
    param([Parameter(Mandatory)][string[]]$Name)

    $bodies = foreach ($module in $Name) {
        $path = Join-Path $PSScriptRoot "../../native-patch/helper/$module.cs"
        $source = [IO.File]::ReadAllText($path)
        $wrapper = [regex]::Match($source, '(?ms)^internal static partial class CodexNativeQuotaPatch\s*\{\r?\n(?<body>.+)^\}\s*\z')
        if (-not $wrapper.Success) { throw "Missing Helper module wrapper in $path" }
        $wrapper.Groups['body'].Value
    }
    $bodies -join [Environment]::NewLine
}

# Use named, non-nested C# regions only when the fixture substitutes siblings.
# Keep synthetic checks offline even after production update keys are provisioned.
function Get-IsolatedReleaseBody {
    $body = Get-HelperModuleBody ReleaseUpdates
    $pattern = '(?s)(private static readonly TrustedManifestKey\[\] TrustedManifestKeys\s*=\s*).*?;'
    if ($body -notmatch $pattern) { throw 'Missing manifest key declaration in release fixture' }
    return ($body -creplace $pattern, '${1}new TrustedManifestKey[0];')
}

function Get-HelperModuleSection {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Region)

    $body = Get-HelperModuleBody -Name $Name
    $sections = foreach ($title in $Region) {
        $pattern = '(?ms)^[ \t]*#region ' + [regex]::Escape($title) + '\r?\n(.+?)^[ \t]*#endregion\r?$'
        $found = [regex]::Matches($body, $pattern)
        if ($found.Count -ne 1) { throw "Expected one '$title' region in $Name.cs" }
        $found[0].Groups[1].Value
    }
    $sections -join [Environment]::NewLine
}

function Get-HelperUsings {
    $directory = Join-Path $PSScriptRoot '../../native-patch/helper'
    $imports = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in [IO.Directory]::GetFiles($directory, '*.cs')) {
        foreach ($line in [IO.File]::ReadLines($path)) {
            if (-not $line.StartsWith('using ')) { break }
            [void]$imports.Add($line)
        }
    }
    ($imports -join [Environment]::NewLine) + [Environment]::NewLine
}

function Resolve-RoslynCsc {
    param([string]$CompilerPath)

    if ($CompilerPath -and (Test-Path -LiteralPath $CompilerPath -PathType Leaf)) {
        return (Resolve-Path -LiteralPath $CompilerPath).Path
    }
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
        $found = & $vswhere -latest -products '*' -find 'MSBuild/Current/Bin/Roslyn/csc.exe' | Select-Object -First 1
        if ($found -and (Test-Path -LiteralPath $found -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $found).Path
        }
    }
    $onPath = Get-Command 'csc.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) { return $onPath.Source }
    throw 'Visual Studio Roslyn csc.exe was not found.'
}
