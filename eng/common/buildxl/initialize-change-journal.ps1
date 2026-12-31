#Requires -Version 7.0

<#
.SYNOPSIS
Ensures the NTFS change journal is active on a volume so BuildXL can track file changes.

.DESCRIPTION
Intended for CI agents (requires elevation). Creates a journal only when the volume reports
ERROR_JOURNAL_NOT_ACTIVE (1179); any other query failure is reported without changing volume settings.
The BuildXL driver never changes volume settings; without a journal it falls back to full input hashing.
#>

[CmdletBinding(PositionalBinding = $false)]
param(
  # Any path on the volume to initialize. Defaults to the volume of this checkout.
  [string] $Path = (Join-Path $PSScriptRoot '..\..\..')
)

[bool]$ci = if (Test-Path variable:ci) { $ci } else { $env:TF_BUILD -eq 'True' }
. (Join-Path $PSScriptRoot '..\pipeline-logging-functions.ps1')
try {
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$volume = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path)).TrimEnd('\')
$queryOutput = (& fsutil.exe usn queryjournal $volume 2>&1) -join [Environment]::NewLine
$queryExitCode = $LASTEXITCODE
Write-Host $queryOutput
if ($queryExitCode -ne 0) {
  # fsutil reuses exit 1; only ERROR_JOURNAL_NOT_ACTIVE (1179) permits creation.
  if ($queryOutput -notmatch '(?m)^[^:\r\n]+\s+1179\s*:') {
    throw "Cannot query the change journal on $volume (exit $queryExitCode). No journal changes were made."
  }

  & fsutil.exe usn createjournal m=0x20000000 a=0x8000000 $volume
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to enable the change journal on $volume (exit $LASTEXITCODE). The agent must run elevated."
  }

  & fsutil.exe usn queryjournal $volume | Out-Null
  if ($LASTEXITCODE -ne 0) {
    throw "The change journal on $volume is still unavailable after creation (exit $LASTEXITCODE)."
  }

  Write-Host "Enabled the change journal on $volume."
}

exit 0
}
catch {
  Write-PipelineTelemetryError -Category 'Build' -Message $_
  throw
}
