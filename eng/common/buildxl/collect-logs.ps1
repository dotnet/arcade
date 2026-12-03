#Requires -Version 7.0

<#
.SYNOPSIS
Copies BuildXL build evidence into a staging directory for publishing.

.DESCRIPTION
Copies toolchain.json, config.dsc, logs and the MSBuild logs written by BuildXL pips, plus any additional paths,
from the BuildXL output directory. Sets the BuildXLHasEvidence pipeline variable to True when anything was copied.
Missing paths are skipped so the script can run after any failure.
#>

[CmdletBinding(PositionalBinding = $false)]
param(
  [Parameter(Mandatory = $true)]
  [string] $OutputDirectory,
  [Parameter(Mandatory = $true)]
  [string] $Destination,
  # Additional paths relative to OutputDirectory (for example TestResults\Debug).
  [string[]] $AdditionalPaths = @()
)

[bool]$ci = if (Test-Path variable:ci) { $ci } else { $env:TF_BUILD -eq 'True' }
. (Join-Path $PSScriptRoot '..\pipeline-logging-functions.ps1')
try {
$ErrorActionPreference = 'Stop'

$hasEvidence = $false
$paths = @('toolchain.json', 'config.dsc', 'logs', 'Out\Logs\MSBuild') + @($AdditionalPaths | Where-Object { $_ })
foreach ($relativePath in $paths) {
  $source = Join-Path $OutputDirectory $relativePath
  if (Test-Path -LiteralPath $source) {
    $target = Split-Path (Join-Path $Destination $relativePath) -Parent
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    Copy-Item -LiteralPath $source -Destination $target -Recurse -Force
    $hasEvidence = $true
  }
}

Write-Host "##vso[task.setvariable variable=BuildXLHasEvidence]$hasEvidence"
exit 0
}
catch {
  Write-PipelineTelemetryError -Category 'Build' -Message $_
  throw
}
