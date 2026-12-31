#Requires -Version 7.0

# Helpers for repository scripts that consume the outputs of eng/common/buildxl/buildxl.ps1 (for example unit-test
# runners and output validation). Dot-source this file:
#
#   . (Join-Path $repoRoot 'eng' 'common' 'buildxl' 'buildxl-functions.ps1')
#   $build = Get-BuildXLBuildOutput -OutputDirectory (Join-Path $repoRoot 'artifacts' 'buildxl') -Configuration Debug
#   Invoke-WithBuildXLToolchain -Toolchain $build.Toolchain -ScriptBlock { & $build.DotNet exec ... }
#   exit $LASTEXITCODE

# Returns the provenance of a successful BuildXL build and throws when the outputs cannot be trusted: no build, a
# failed build, a different configuration or project, or outputs built from another source revision.
function Get-BuildXLBuildOutput {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory = $true)]
    [string] $OutputDirectory,
    [string] $Configuration = '',
    [string] $Project = '',
    [switch] $AllowStaleRevision
  )

  $toolchainPath = Join-Path $OutputDirectory 'toolchain.json'
  if (-not (Test-Path -LiteralPath $toolchainPath -PathType Leaf)) {
    throw "No BuildXL build found at $OutputDirectory. Run the BuildXL build first."
  }

  $toolchain = Get-Content -LiteralPath $toolchainPath -Raw | ConvertFrom-Json
  if ($toolchain.SchemaVersion -ne 1) {
    throw "Unsupported BuildXL toolchain schema version '$($toolchain.SchemaVersion)' at $toolchainPath."
  }

  if ($Configuration -and $toolchain.Configuration -ne $Configuration) {
    throw "The BuildXL outputs at $OutputDirectory were built for $($toolchain.Configuration), not $Configuration."
  }

  # Compare repository-relative paths independently of the separator, which differs between Windows and Linux builds.
  $normalize = { param([string] $Path) ($Path -replace '[\\/]+', '/').TrimStart('.', '/') }
  if ($Project -and (& $normalize $toolchain.Project) -ne (& $normalize $Project)) {
    throw "The BuildXL outputs at $OutputDirectory were built for $($toolchain.Project), not $Project."
  }

  $revision = & git -C $OutputDirectory rev-parse HEAD
  if ($LASTEXITCODE -ne 0) {
    throw 'Cannot identify the current source revision.'
  }

  if ($toolchain.SourceRevision -ne $revision.Trim() -and -not $AllowStaleRevision) {
    throw "The BuildXL outputs at $OutputDirectory were built from $($toolchain.SourceRevision), not $($revision.Trim()). Rebuild or allow a stale revision."
  }

  # A failed build can leave partial outputs behind, and -PrepareOnly does not build at all.
  $phasesPath = [IO.Path]::Combine($OutputDirectory, 'logs', 'phase-timings.json')
  $phases = if (Test-Path -LiteralPath $phasesPath -PathType Leaf) { Get-Content -LiteralPath $phasesPath -Raw | ConvertFrom-Json } else { $null }
  if ($null -eq $phases -or $phases.BuildExitCode -ne 0 -or $phases.Engine -ne $toolchain.Engine) {
    throw "The last BuildXL build at $OutputDirectory did not succeed."
  }

  $dotnet = Join-Path $toolchain.DotNetRoot $(if ($IsWindows) { 'dotnet.exe' } else { 'dotnet' })
  if (-not (Test-Path -LiteralPath $dotnet -PathType Leaf)) {
    throw "The SDK recorded by the BuildXL build is missing: $dotnet"
  }

  return [pscustomobject]@{
    OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
    Toolchain = $toolchain
    Phases = $phases
    DotNet = $dotnet
  }
}

# Runs a script block with the SDK recorded by a BuildXL build on PATH, so tests that start builds or dotnet
# processes use the same SDK and runtimes as the build. The previous environment is restored afterwards.
function Invoke-WithBuildXLToolchain {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory = $true)]
    $Toolchain,
    [Parameter(Mandatory = $true)]
    [scriptblock] $ScriptBlock
  )

  $names = @('DOTNET_ROOT', 'DOTNET_INSTALL_DIR', 'DOTNET_MULTILEVEL_LOOKUP', 'PATH')
  $previous = @{}
  foreach ($name in $names) {
    $previous[$name] = [Environment]::GetEnvironmentVariable($name)
  }

  try {
    $env:DOTNET_ROOT = $Toolchain.DotNetRoot
    $env:DOTNET_INSTALL_DIR = $Toolchain.DotNetRoot
    $env:DOTNET_MULTILEVEL_LOOKUP = '0'
    $env:PATH = "$($Toolchain.DotNetRoot)$([IO.Path]::PathSeparator)$env:PATH"
    & $ScriptBlock
  }
  finally {
    foreach ($name in $names) {
      $value = if ($null -eq $previous[$name]) { [NullString]::Value } else { $previous[$name] }
      [Environment]::SetEnvironmentVariable($name, $value)
    }
  }
}
