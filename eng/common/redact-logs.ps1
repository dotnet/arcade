[CmdletBinding(PositionalBinding=$False)]
param(
  [Parameter(Mandatory=$true, Position=0)][string] $InputPath,
  [Parameter(Mandatory=$false)][string] $BinlogToolVersion = '1.0.11',
  [Parameter(Mandatory=$false)][string] $DotnetPath,
  [Parameter(Mandatory=$false)][string] $PackageFeed = 'https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json',
  # File with strings to redact - separated by newlines.
  #  For comments start the line with '# ' - such lines are ignored
  [Parameter(Mandatory=$false)][string] $TokensFilePath,
  [Parameter(ValueFromRemainingArguments=$true)][String[]]$TokensToRedact,
  [Parameter(Mandatory=$false)][string] $runtimeSourceFeed,
  [Parameter(Mandatory=$false)][string] $runtimeSourceFeedKey
)

# Redacts secrets from all binlogs under $InputPath, in place.
# If redaction cannot be completed, the binlogs are deleted so that unredacted logs are never uploaded,
# and the script exits with a non-zero exit code.

function Remove-Binlogs([string] $path) {
  Get-ChildItem -Path $path -Filter '*.binlog' -Recurse -File -ErrorAction SilentlyContinue |
    ForEach-Object {
      Write-Host "Deleting unredacted binlog: $($_.FullName)"
      Remove-Item -Force -LiteralPath $_.FullName -ErrorAction SilentlyContinue
    }
}

if (!(Test-Path -LiteralPath $InputPath) -or
    !(Get-ChildItem -Path $InputPath -Filter '*.binlog' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1)) {
  Write-Host "No binlogs found under '$InputPath'. Nothing to redact."
  exit 0
}

# Resolve to an absolute path since the tool is run from the tool manifest directory.
$InputPath = (Resolve-Path -LiteralPath $InputPath).Path
if ($TokensFilePath -and (Test-Path -LiteralPath $TokensFilePath)) {
  $TokensFilePath = (Resolve-Path -LiteralPath $TokensFilePath).Path
}

$redactionSucceeded = $false

try {
  $ErrorActionPreference = 'Stop'
  Set-StrictMode -Version 2.0

  # `tools.ps1` checks $ci to perform some actions. Since this script
  # doesn't necessarily execute in the same step that ran the
  # build.ps1/sh script this variable isn't automatically set.
  $ci = $true
  $disableConfigureToolsetImport = $true
  . $PSScriptRoot\tools.ps1

  $packageName = 'binlogtool'

  $dotnet = $DotnetPath

  if (!$dotnet) {
    $dotnetRoot = InitializeDotNetCli -install:$true
    $dotnet = "$dotnetRoot\dotnet.exe"
  }

  $toolList = & "$dotnet" tool list -g

  if ($toolList -like "*$packageName*") {
    & "$dotnet" tool uninstall $packageName -g
  }

  $toolPath  = "$PSScriptRoot\..\..\.tools"
  $verbosity = 'minimal'

  New-Item -ItemType Directory -Force -Path $toolPath | Out-Null

  Push-Location -Path $toolPath

  try {
    Write-Host "Installing Binlog redactor CLI..."
    if (!(Test-Path (Join-Path $toolPath 'dotnet-tools.json')) -and !(Test-Path (Join-Path $toolPath '.config/dotnet-tools.json'))) {
      Write-Host "'$dotnet' new tool-manifest"
      & "$dotnet" new tool-manifest
      if ($LastExitCode -ne 0) {
        throw "Failed to create tool manifest (exit code: $LastExitCode)."
      }
    }
    Write-Host "'$dotnet' tool install $packageName --local --source '$PackageFeed' -v $verbosity --version $BinlogToolVersion"
    & "$dotnet" tool install $packageName --local --source "$PackageFeed" -v $verbosity --version $BinlogToolVersion
    if ($LastExitCode -ne 0) {
      throw "Failed to install $packageName (exit code: $LastExitCode)."
    }

    if ($TokensFilePath -and (Test-Path $TokensFilePath)) {
        Write-Host "Adding additional sensitive data for redaction from file: " $TokensFilePath
        $TokensToRedact += Get-Content -Path $TokensFilePath | Foreach {$_.Trim()} | Where { $_ -notmatch "^# " }
    }

    $optionalParams = [System.Collections.ArrayList]::new()

    Foreach ($p in $TokensToRedact)
    {
      if($p -match '^\$\(.*\)$')
      {
        Write-Host ("Ignoring token {0} as it is probably unexpanded AzDO variable"  -f $p)
      }
      elseif($p)
      {
        $optionalParams.Add("-p:" + $p) | Out-Null
      }
    }

    & $dotnet binlogtool redact --input:$InputPath --recurse --in-place `
      @optionalParams

    if ($LastExitCode -ne 0) {
      throw "Redactor tool failed (exit code: $LastExitCode)."
    }
  }
  finally {
    Pop-Location
  }

  $redactionSucceeded = $true
  Write-Host 'done.'
}
catch {
  Write-Host $_
  $message = "There was an error while trying to redact logs. Binlogs under '$InputPath' were deleted to avoid publishing unredacted logs. Error: $_"
  if (Get-Command Write-PipelineTelemetryError -ErrorAction SilentlyContinue) {
    Write-PipelineTelemetryError -Category 'Redactor' -Message $message
  } else {
    Write-Host "##vso[task.logissue type=error]$message"
  }
  exit 1
}
finally {
  # Also covers helpers in tools.ps1 that call 'exit' directly.
  if (!$redactionSucceeded) {
    Remove-Binlogs $InputPath
  }
}

exit 0