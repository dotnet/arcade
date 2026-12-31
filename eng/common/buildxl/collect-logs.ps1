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
. ([IO.Path]::Combine($PSScriptRoot, '..', 'pipeline-logging-functions.ps1'))
try {
$ErrorActionPreference = 'Stop'

$hasEvidence = $false
$paths = @('toolchain.json', 'config.dsc', 'logs', 'Out/Logs/MSBuild') + @($AdditionalPaths | Where-Object { $_ })
foreach ($relativePath in $paths) {
  $source = Join-Path $OutputDirectory $relativePath
  if (Test-Path -LiteralPath $source) {
    $target = Split-Path (Join-Path $Destination $relativePath) -Parent
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    Copy-Item -LiteralPath $source -Destination $target -Recurse -Force
    $hasEvidence = $true
  }
}

$stagedLogs = Join-Path $Destination 'logs'
$statsPath = [IO.Path]::Combine($OutputDirectory, 'logs', 'BuildXL.stats')
if (Test-Path -LiteralPath $statsPath -PathType Leaf) {
  $stats = @{}
  foreach ($line in Get-Content -LiteralPath $statsPath) {
    $name, $value = $line -split '=', 2
    $number = 0L
    if ($null -ne $value -and [long]::TryParse($value, [ref] $number)) {
      $stats[$name] = $number
    }
  }

  $total = $stats['TotalProcessPips']
  $hits = $stats['ProcessPipCacheHits']
  $cacheSummary = [ordered]@{
    SchemaVersion = 1
    PipelineCacheRestored = $env:BUILDXLCACHERESTORED
    ProcessPips = $total
    CacheHits = $hits
    CacheMisses = $stats['ProcessPipCacheMisses']
    HitRatePercent = if ($total -gt 0 -and $null -ne $hits) { [math]::Round(100.0 * $hits / $total, 1) } else { $null }
    WeakFingerprintMisses = $stats['PipExecution.CacheMissesForDescriptorsDueToWeakFingerprints']
    StrongFingerprintMisses = $stats['PipExecution.CacheMissesForDescriptorsDueToStrongFingerprints']
    FrontierWeakFingerprintMisses = $stats['PipExecution.CacheMissesForDescriptorsDueToWeakFingerprints_Frontier']
    FrontierStrongFingerprintMisses = $stats['PipExecution.CacheMissesForDescriptorsDueToStrongFingerprints_Frontier']
    TimeToFirstPipMs = $stats['TimeToFirstPipMs']
    EngineRunMs = $stats['TimeToEngineRunCompleteMs']
  }
  New-Item -ItemType Directory -Path $stagedLogs -Force | Out-Null
  $cacheSummary | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stagedLogs 'cache-summary.json') -Encoding utf8

  # Frontier misses have only cached dependencies, so they are the root causes; BuildXL.CacheMiss.log explains each.
  $rows = foreach ($entry in $cacheSummary.GetEnumerator()) {
    if ($entry.Key -ne 'SchemaVersion') { "| $($entry.Key) | $(if ($null -eq $entry.Value) { 'n/a' } else { $entry.Value }) |" }
  }
  $markdownPath = [IO.Path]::GetFullPath((Join-Path $stagedLogs 'cache-summary.md'))
  @(
    "## BuildXL cache ($(Split-Path $Destination -Leaf))"
    ''
    '| Metric | Value |'
    '| --- | ---: |'
    $rows
    ''
    'Per-pip miss reasons are in `logs/BuildXL.CacheMiss.log` of the published BuildXL artifact.'
  ) | Set-Content -LiteralPath $markdownPath -Encoding utf8
  Get-Content -LiteralPath $markdownPath | Write-Host
  if ($env:TF_BUILD -eq 'True') {
    Write-Host "##vso[task.uploadsummary]$markdownPath"
  }
}

Write-Host "##vso[task.setvariable variable=BuildXLHasEvidence]$hasEvidence"
exit 0
}
catch {
  Write-PipelineTelemetryError -Category 'Build' -Message $_
  throw
}
