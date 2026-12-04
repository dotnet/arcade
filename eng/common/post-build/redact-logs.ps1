[CmdletBinding(PositionalBinding=$False)]
param(
  [Parameter(Mandatory=$true, Position=0)][string] $InputPath,
  [Parameter(Mandatory=$false)][string] $BinlogToolVersion = '1.0.11',
  [Parameter(Mandatory=$false)][string] $DotnetPath,
  [Parameter(Mandatory=$false)][string] $PackageFeed = 'https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json',
  [Parameter(Mandatory=$false)][string] $TokensFilePath,
  [Parameter(ValueFromRemainingArguments=$true)][String[]]$TokensToRedact,
  [Parameter(Mandatory=$false)][string] $runtimeSourceFeed,
  [Parameter(Mandatory=$false)][string] $runtimeSourceFeedKey
)

# This script has moved to eng/common/redact-logs.ps1. This forwarder is kept for callers that reference the old path.
& "$PSScriptRoot\..\redact-logs.ps1" @PSBoundParameters
exit $LASTEXITCODE
