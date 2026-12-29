# Run under Windows PowerShell to validate against the exact .NET Framework release binary.
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Helper,
  [Parameter(Mandatory)][string]$Manifest
)
$ErrorActionPreference = 'Stop'
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($Helper))
$updates = $assembly.GetType('CodexNativeQuotaPatch', $true).GetNestedType('ReleaseUpdates', 'NonPublic')
$verify = $updates.GetMethod('VerifySignedManifest', [Reflection.BindingFlags]'NonPublic,Static')
# Null trust override is intentional. Only keys compiled into the shipped Helper are eligible.
$parameters = [object[]]@([IO.File]::ReadAllText($Manifest), [DateTimeOffset]::UtcNow, [long]0, $null, $null, $null, $null)
if (!$verify.Invoke($null, $parameters)) { throw "Manifest validation failed: $($parameters[6])" }
$accepted = $parameters[5]
$product = $updates.DeclaringType.GetField('ProductVersion',[Reflection.BindingFlags]'NonPublic,Static').GetRawConstantValue()
if ($accepted.LatestVersion -cne $product) {
  throw 'The signed version does not match the packaged Helper.'
}
Write-Output "Helper verified $($accepted.LatestVersion), key $($accepted.KeyId), revision $($accepted.Revision)"
