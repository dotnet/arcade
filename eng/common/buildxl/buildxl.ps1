#Requires -Version 7.0

<#
.SYNOPSIS
Builds an MSBuild project or solution with BuildXL's native MSBuild resolver.

.DESCRIPTION
Shared BuildXL driver for repositories that consume Arcade. It acquires a pinned, hash-verified BuildXL package,
installs the SDK and runtimes pinned by global.json, restores the requested project with the same global properties
used by the build, generates the BuildXL resolver configuration and runs BuildXL with a local action cache.

Repositories keep a thin wrapper (typically eng\buildxl.ps1) that supplies repository-specific global properties
(for example a graph-compatibility targets file), environment variables and metadata. See
Documentation/BuildXL.md for the full contract.

Invoke this script with the call operator (&) so that dictionary parameters can be passed. The script ends with
`exit <code>`; when invoked with & it returns to the caller and sets $LASTEXITCODE.

Supported hosts are Windows x64 and Linux x64. On Linux BuildXL tracks inputs by content under its eBPF sandbox, whose
runner needs capabilities: provision it with initialize-linux-sandbox.sh and pass its directory as -ToolsDirectory.

Exit codes:
  0                 Success (or -PrepareOnly completed).
  restore exit code The restore failed; the build is not attempted.
  build exit code   bxl (or MSBuild when -Engine MSBuild) exit code.
  terminating error Invalid arguments, BuildXL acquisition or SDK setup failures.

Outputs written below -OutputDirectory:
  toolchain.json            Provenance of the build (schema documented in Documentation/BuildXL.md).
  config.dsc                Generated BuildXL configuration.
  logs\phase-timings.json   Restore and build durations and exit codes.
  logs\                     BuildXL logs, restore.binlog (and build.binlog with -Engine MSBuild).
  cache\                    BuildXL action cache. Persist it between CI runs to get cache hits.
  engine\                   BuildXL engine state.
#>

[CmdletBinding(PositionalBinding = $false)]
param(
  # MSBuild project or solution to build, relative to the repository root.
  [Parameter(Mandatory = $true)]
  [string] $Project,
  [Alias('c')]
  [string] $Configuration = 'Debug',
  [ValidateSet('BuildXL', 'MSBuild')]
  [string] $Engine = 'BuildXL',
  # MSBuild that evaluates and builds the graph. FullFramework uses Visual Studio's desktop MSBuild (Windows only), for
  # example for UAP projects that the .NET SDK's MSBuild cannot build.
  [ValidateSet('DotNetCore', 'FullFramework')]
  [string] $MSBuildRuntime = 'DotNetCore',
  # Output root, relative to the repository root or absolute. Must be inside the repository.
  [string] $OutputDirectory = 'artifacts/buildxl',
  # Initial targets requested from every graph entry point.
  [string[]] $Targets = @('Build'),
  # Additional global properties. They override the defaults set by this script.
  [Collections.IDictionary] $Properties = @{},
  # Additional environment variables visible to MSBuild inside the BuildXL sandbox.
  [Collections.IDictionary] $EnvironmentVariables = @{},
  # Additional values recorded in toolchain.json under "Metadata" for repository-specific consumers.
  [Collections.IDictionary] $Metadata = @{},
  # BuildXL module name. Defaults to the project file name.
  [string] $ModuleName = '',
  [ValidateRange(1, 1024)]
  [int] $Jobs = [Environment]::ProcessorCount,
  # Override the BuildXL package pinned by Arcade. Both values must be provided together.
  [string] $BuildXLVersion = '',
  [string] $BuildXLPackageSha256 = '',
  # Directory holding the verified BuildXL deployment. Defaults to $env:ARCADE_BUILDXL_TOOLS_DIRECTORY, then
  # artifacts/buildxl-tools. On Linux, CI points it at the root-owned directory prepared by initialize-linux-sandbox.sh.
  [string] $ToolsDirectory = '',
  # AllowSameContentDoubleWrites lets several pips write identical bytes to the same file (for example a pack step that
  # rebuilds a project inline). Different content always fails the build.
  [ValidateSet('DoubleWritesAreErrors', 'AllowSameContentDoubleWrites')]
  [string] $DoubleWritePolicy = 'DoubleWritesAreErrors',
  [switch] $PrepareOnly,
  [switch] $SkipRestore,
  [switch] $NoJournal,
  # Copy cached outputs instead of hardlinking them, without disabling journal-backed tracking.
  [switch] $NoHardlinks
)

[bool]$ci = if (Test-Path variable:ci) { $ci } else { $env:TF_BUILD -eq 'True' }
. ([IO.Path]::Combine($PSScriptRoot, '..', 'pipeline-logging-functions.ps1'))
try {
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-StrictMode -Version 2.0

# The package pin is shared with initialize-linux-sandbox.sh.
$packagePin = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'buildxl-package.json') -Raw | ConvertFrom-Json
$rid = if ($IsWindows) { 'win-x64' } else { 'linux-x64' }
$bxlName = if ($IsWindows) { 'bxl.exe' } else { 'bxl' }

function Get-BuildXLFileSystemMode([string[]] $Paths, [switch] $NoJournal) {
  if (-not $IsWindows) {
    # BuildXL tracks inputs by content on Linux; there is no change journal to probe.
    Write-Host 'BuildXL filesystem mode: Linux content tracking.'
    return 'Linux'
  }

  if ($NoJournal) {
    Write-Host 'BuildXL filesystem mode: full input hashing without hardlinks (-NoJournal).'
    return 'FullHashing'
  }

  $volumes = @($Paths | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetPathRoot($_) } | Sort-Object -Unique)
  foreach ($volume in $volumes) {
    $diagnostics = & fsutil.exe usn queryjournal $volume 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
      Write-Host "BuildXL filesystem mode: full input hashing without hardlinks; journal unavailable on $volume (exit $code): $($diagnostics -join ' ')"
      return 'FullHashing'
    }
  }

  Write-Host 'BuildXL filesystem mode: journal-backed input tracking and hardlinks.'
  return 'Journal'
}

function Initialize-VisualStudioTelemetryMacCache([string] $KeyName = 'Software\Microsoft\VisualStudio\Telemetry\PersistentPropertyBag') {
  # Tasks that start Visual Studio telemetry launch getmac.exe without waiting when this per-user hash is missing.
  # BuildXL fails a pip whose child process outlives MSBuild, so cache the value Visual Studio telemetry would
  # persist and no tool needs to run getmac inside the sandbox.
  $valueName = 'mac.address'
  try {
    $cached = [Microsoft.Win32.Registry]::GetValue("HKEY_CURRENT_USER\$KeyName", $valueName, $null)
    if ($cached -is [string]) {
      # Mirror Visual Studio telemetry: parseable "d:" values are numbers; other strings need a lowercase hash.
      $number = 0.0
      $isNumber = $cached.StartsWith('d:', [StringComparison]::Ordinal) -and [double]::TryParse($cached.Substring(2), [ref] $number)
      if (-not $isNumber -and $cached -cmatch '[a-f0-9]{64}') {
        return
      }
    }

    $getmacOutput = @(& getmac.exe) -join "`n"
    $code = $LASTEXITCODE
    $mac = $null
    if ($code -eq 0) {
      $mac = [regex]::Matches($getmacOutput, '(?:[a-z0-9]{2}[:\-]){5}[a-z0-9]{2}', 'IgnoreCase') |
        Where-Object { $_.Value -notmatch '(?:00[:\-]){5}00' } |
        Select-Object -First 1
    }

    if ($null -eq $mac) {
      Write-Host "Visual Studio telemetry MAC hash not cached: getmac exited $code without a usable address."
      return
    }

    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($mac.Value))).ToLowerInvariant()
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($KeyName)
    try {
      $key.SetValue($valueName, "s:$hash", [Microsoft.Win32.RegistryValueKind]::String)
    }
    finally {
      $key.Dispose()
    }

    Write-Host 'Cached the Visual Studio telemetry MAC hash before starting BuildXL.'
  }
  catch {
    Write-Host "Visual Studio telemetry MAC hash not cached: $($_.Exception.Message)"
  }
}

function Get-BuildXLDeployment([string] $ToolsRoot, [string] $Version, [string] $PackageSha256) {
  $tools = Join-Path $ToolsRoot $Version
  $package = Join-Path $tools "microsoft.buildxl.$rid.$Version.nupkg"
  $deployment = Join-Path $tools 'deployment'
  $bxl = Join-Path $deployment $bxlName
  if (-not (Test-Path -LiteralPath $bxl -PathType Leaf)) {
    New-Item -ItemType Directory -Path $tools -Force | Out-Null
  }

  if (-not (Test-Path -LiteralPath $package -PathType Leaf)) {
    $download = "$package.$([Guid]::NewGuid().ToString('N')).download"
    try {
      $feed = Invoke-RestMethod $packagePin.feed
      $base = @($feed.resources | Where-Object { $_.'@type' -eq 'PackageBaseAddress/3.0.0' })
      if ($base.Count -ne 1) {
        throw 'The BuildXL feed must expose exactly one NuGet package base address.'
      }

      $uri = "$($base[0].'@id')microsoft.buildxl.$rid/$Version/microsoft.buildxl.$rid.$Version.nupkg"
      Write-Host "Downloading BuildXL $Version."
      Invoke-WebRequest $uri -OutFile $download
      if ((Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash -ne $PackageSha256) {
        throw 'Downloaded BuildXL package failed SHA-256 verification.'
      }

      Move-Item -LiteralPath $download -Destination $package
    }
    finally {
      if (Test-Path -LiteralPath $download) {
        Remove-Item -LiteralPath $download
      }
    }
  }

  if ((Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -ne $PackageSha256) {
    throw "BuildXL package failed SHA-256 verification: $package"
  }

  if (-not (Test-Path -LiteralPath $bxl -PathType Leaf)) {
    $staging = Join-Path $tools "deployment-$([Guid]::NewGuid().ToString('N'))"
    try {
      [IO.Compression.ZipFile]::ExtractToDirectory($package, $staging)
      if (-not (Test-Path -LiteralPath (Join-Path $staging $bxlName) -PathType Leaf)) {
        throw "The BuildXL package does not contain $bxlName."
      }

      if (-not $IsWindows) {
        # NuGet packages carry no Unix modes. Mark only BuildXL's own entry points and sandbox helpers executable.
        $executableNames = @('bxl', 'bxl-env', 'bxl-ebpf-runner', 'ptracerunner', 'SandboxedProcessExecutor', 'AdoBuildRunner')
        Get-ChildItem -LiteralPath $staging -Recurse -File |
          Where-Object { $_.Name -in $executableNames } |
          ForEach-Object { [IO.File]::SetUnixFileMode($_.FullName, [IO.File]::GetUnixFileMode($_.FullName) -bor [IO.UnixFileMode]'UserExecute, GroupExecute, OtherExecute') }
      }

      # Antivirus scanners can briefly lock freshly extracted binaries; retry the atomic rename.
      for ($attempt = 1; ; $attempt++) {
        try {
          [IO.Directory]::Move($staging, $deployment)
          break
        }
        catch [UnauthorizedAccessException], [IO.IOException] {
          if ($attempt -ge 10 -or (Test-Path -LiteralPath $deployment)) {
            throw
          }

          Start-Sleep -Seconds $attempt
        }
      }
    }
    finally {
      if (Test-Path -LiteralPath $staging) {
        Remove-Item -LiteralPath $staging -Recurse -Force
      }
    }
  }

  return $bxl
}

# JSON string escaping is valid DScript (TypeScript) string literal escaping.
function ConvertTo-DScriptString([string] $Value) {
  return ConvertTo-Json -InputObject $Value -Compress
}

function ConvertTo-DScriptPairs([Collections.IDictionary] $Values, [string] $Indent) {
  $pairs = @($Values.GetEnumerator() | ForEach-Object { "$Indent[$(ConvertTo-DScriptString $_.Key), $(ConvertTo-DScriptString $_.Value)]" })
  return $pairs -join ",`n"
}

function ConvertTo-MSBuildPropertyArgument([string] $Name, [string] $Value) {
  # Escape MSBuild's property separators so each value reaches MSBuild unchanged, as it does through BuildXL.
  $escaped = $Value.Replace('%', '%25').Replace(';', '%3B').Replace(',', '%2C')
  return "/p:$Name=$escaped"
}

if (-not (($IsWindows -or $IsLinux) -and [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [Runtime.InteropServices.Architecture]::X64)) {
  throw 'The BuildXL build requires Windows or Linux x64 and PowerShell 7.'
}

if (-not $IsWindows -and $MSBuildRuntime -eq 'FullFramework') {
  throw 'MSBuildRuntime FullFramework requires Windows desktop MSBuild.'
}

if ([string]::IsNullOrEmpty($BuildXLVersion) -ne [string]::IsNullOrEmpty($BuildXLPackageSha256)) {
  throw 'BuildXLVersion and BuildXLPackageSha256 must be specified together.'
}

if ($BuildXLVersion) {
  if ($BuildXLVersion -notmatch '^[0-9A-Za-z][0-9A-Za-z.\-]*$' -or $BuildXLPackageSha256 -notmatch '^[0-9A-Fa-f]{64}$') {
    throw 'BuildXLVersion must be a NuGet version and BuildXLPackageSha256 a SHA-256 hash.'
  }
}
else {
  $BuildXLVersion = $packagePin.version
  $BuildXLPackageSha256 = $packagePin.sha256.$rid
}

$BuildXLPackageSha256 = $BuildXLPackageSha256.ToUpperInvariant()

$separator = [IO.Path]::DirectorySeparatorChar
# Accept either separator so the same wrapper arguments work on Windows and Linux.
$Project = $Project -replace '[\\/]', $separator
$OutputDirectory = $OutputDirectory -replace '[\\/]', $separator
$repo = [IO.Path]::GetFullPath(([IO.Path]::Combine($PSScriptRoot, '..', '..', '..'))).TrimEnd($separator)
$projectPath = [IO.Path]::GetFullPath($Project, $repo)
$relativeProject = [IO.Path]::GetRelativePath($repo, $projectPath)
if ($relativeProject.StartsWith('..', [StringComparison]::Ordinal) -or [IO.Path]::IsPathRooted($relativeProject) -or
  [IO.Path]::GetExtension($projectPath) -notin @('.csproj', '.vbproj', '.fsproj', '.proj', '.sln', '.slnx', '.slnf') -or
  -not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
  throw 'Project must name an existing MSBuild project or solution inside this checkout.'
}

$pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$output = [IO.Path]::GetFullPath($OutputDirectory, $repo).TrimEnd($separator)
if (-not $output.StartsWith($repo + $separator, $pathComparison)) {
  throw 'OutputDirectory must be inside this checkout.'
}

if (-not $ToolsDirectory) {
  $ToolsDirectory = if ($env:ARCADE_BUILDXL_TOOLS_DIRECTORY) { $env:ARCADE_BUILDXL_TOOLS_DIRECTORY } else { [IO.Path]::Combine($repo, 'artifacts', 'buildxl-tools') }
}

$ToolsDirectory = [IO.Path]::GetFullPath(($ToolsDirectory -replace '[\\/]', $separator), $repo)

$Targets = @($Targets | ForEach-Object { $_ -split ';' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Targets.Count -eq 0 -or @($Targets | Where-Object { $_ -notmatch '^[A-Za-z_][A-Za-z0-9_.\-]*$' }).Count -gt 0) {
  throw 'Targets must name one or more MSBuild targets.'
}

if (-not $ModuleName) {
  $ModuleName = [IO.Path]::GetFileNameWithoutExtension($projectPath)
}

if ($ModuleName -notmatch '^[A-Za-z_][A-Za-z0-9_.]*$') {
  throw "ModuleName '$ModuleName' must start with a letter or underscore and contain only letters, digits, '_' or '.'."
}

foreach ($name in @($Properties.Keys) + @($EnvironmentVariables.Keys)) {
  if ("$name" -notmatch '^[A-Za-z_][A-Za-z0-9_.\-()]*$') {
    throw "'$name' is not a valid MSBuild property or environment variable name."
  }
}

$driverManagedEnvironmentNames = @(
  'ARCADE_BUILDXL_BUILD', 'ARCADE_BUILDXL_ROOT', 'ARCADE_BUILDXL_MSBUILD', 'ARCADE_BUILDXL_HOME',
  'PATH', 'HOME', 'OS', 'DOTNET_ROOT', 'DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR',
  'DOTNET_MULTILEVEL_LOOKUP', 'DOTNET_CLI_TELEMETRY_OPTOUT'
)
$conflictingEnvironmentNames = @($EnvironmentVariables.Keys | Where-Object { "$_" -in $driverManagedEnvironmentNames })
if ($conflictingEnvironmentNames.Count -gt 0) {
  throw "EnvironmentVariables cannot override driver-managed variables: $($conflictingEnvironmentNames -join ', ')."
}

$logs = Join-Path $output 'logs'
foreach ($logName in 'BuildXL.stats', 'BuildXL.CacheMiss.log') {
  $logPath = Join-Path $logs $logName
  if (Test-Path -LiteralPath $logPath -PathType Leaf) {
    Remove-Item -LiteralPath $logPath -Force
  }
}

$bxl = Get-BuildXLDeployment -ToolsRoot $ToolsDirectory -Version $BuildXLVersion -PackageSha256 $BuildXLPackageSha256

$environmentNames = @(
  'PATH', 'DOTNET_INSTALL_DIR', 'DOTNET_NOLOGO', 'NUGET_PACKAGES', 'MSBUILDDEBUGPATH',
  'DOTNET_ROOT', 'DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR', 'DOTNET_MULTILEVEL_LOOKUP', 'DOTNET_CLI_TELEMETRY_OPTOUT',
  'ARCADE_BUILDXL_ROOT', 'ARCADE_BUILDXL_MSBUILD', 'ARCADE_BUILDXL_HOME'
)
$originalEnvironment = @{}
foreach ($name in $environmentNames) {
  $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
}

# tools.ps1 caches the SDK location in a global variable; resolve it again for this repository and restore it after.
$cachedSdk = Get-Variable -Name _DotNetInstallDir -Scope Global -ErrorAction SilentlyContinue
$cachedSdkValue = if ($null -ne $cachedSdk) { $cachedSdk.Value } else { $null }
$buildHomeLock = $null
try {
  Remove-Variable -Name _DotNetInstallDir -Scope Global -ErrorAction SilentlyContinue
  if (-not $IsWindows) {
    # tools.ps1 installs SDKs with dotnet-install.ps1, which targets Windows, and on Unix its PATH probe resolves its own
    # 'dotnet' function. Let Arcade's Unix bootstrap resolve and install the SDK, then hand its location to tools.ps1.
    $sdkProbe = @(& bash -c '. "$1/tools.sh" && InitializeDotNetCli true && echo "ARCADE_BUILDXL_DOTNET_ROOT=$_InitializeDotNetCli"' bash (Join-Path $PSScriptRoot '..'))
    $sdkRootLine = @($sdkProbe | Where-Object { "$_".StartsWith('ARCADE_BUILDXL_DOTNET_ROOT=', [StringComparison]::Ordinal) }) | Select-Object -Last 1
    if ($LASTEXITCODE -ne 0 -or -not $sdkRootLine) {
      $sdkProbe | Write-Host
      throw "Failed to install the .NET SDK pinned by global.json (exit $LASTEXITCODE)."
    }

    $env:DOTNET_INSTALL_DIR = "$sdkRootLine".Substring('ARCADE_BUILDXL_DOTNET_ROOT='.Length)
  }

  . ([IO.Path]::Combine($PSScriptRoot, '..', 'tools.ps1'))
  # tools.ps1 is not written for strict mode.
  $sdk = & { Set-StrictMode -Off; InitializeDotNetCli -install:$true -createSdkLocationFile:$false }
  $dotnet = Join-Path $sdk $(if ($IsWindows) { 'dotnet.exe' } else { 'dotnet' })
  # Resolve from the repository root: the SDK honors the global.json of the working directory.
  Push-Location $repo
  try {
    $sdkVersion = & $dotnet --version
    $sdkVersionExitCode = $LASTEXITCODE
  }
  finally {
    Pop-Location
  }
  $pinnedSdkVersion = GetDotNetSdkVersion
  if ($sdkVersionExitCode -ne 0 -or $sdkVersion -ne $pinnedSdkVersion) {
    throw "BuildXL must use the exact SDK pinned by global.json ($pinnedSdkVersion), found '$sdkVersion' in $sdk."
  }

  # Tests can target an older runtime than the SDK; do not silently roll them forward to the SDK's runtime.
  if ($GlobalJson.tools.PSObject.Properties['runtimes']) {
    $runtimeEntries = @($GlobalJson.tools.runtimes.PSObject.Properties)
    $versionProperties = @($runtimeEntries | ForEach-Object { $_.Value } | ForEach-Object { $_ } |
      Where-Object { "$_" -match '^\$\(([A-Za-z_][A-Za-z0-9_.-]*)\)$' } |
      ForEach-Object { [regex]::Match("$_", '^\$\((?<Name>[A-Za-z_][A-Za-z0-9_.-]*)\)$').Groups['Name'].Value } |
      Sort-Object -Unique)
    $resolvedVersionProperties = @{}
    if ($versionProperties.Count -gt 0) {
      $versionsPropsPath = [IO.Path]::Combine($repo, 'eng', 'Versions.props')
      if (-not (Test-Path -LiteralPath $versionsPropsPath -PathType Leaf)) {
        throw "Cannot resolve runtime version properties because '$versionsPropsPath' does not exist."
      }

      foreach ($propertyName in $versionProperties) {
        $resolvedValue = & $dotnet msbuild $versionsPropsPath "-getProperty:$propertyName" -nologo
        if ($LASTEXITCODE -ne 0 -or -not "$resolvedValue".Trim()) {
          throw "Unable to resolve runtime version property '$propertyName' from '$versionsPropsPath'."
        }
        $resolvedVersionProperties[$propertyName] = "$resolvedValue".Trim()
      }
    }

    foreach ($runtimeEntry in $runtimeEntries) {
      $runtimeName = "$($runtimeEntry.Name)"
      $architecture = ''
      if ($runtimeName -match '^([^/]+)/([^/]+)$') {
        $runtimeName = $Matches[1]
        $architecture = $Matches[2]
      }
      elseif ($runtimeName.Contains('/')) {
        throw "Invalid runtime key '$($runtimeEntry.Name)' in global.json."
      }

      if ($runtimeName -notmatch '^[A-Za-z0-9_.-]+$' -or ($architecture -and $architecture -notmatch '^[A-Za-z0-9_.-]+$')) {
        throw "Invalid runtime or architecture in global.json key '$($runtimeEntry.Name)'."
      }

      foreach ($runtimeVersion in $runtimeEntry.Value) {
        $runtimeVersion = "$runtimeVersion"
        if ($runtimeVersion -match '^\$\((?<Name>[A-Za-z_][A-Za-z0-9_.-]*)\)$') {
          $propertyName = $Matches['Name']
          if (-not $resolvedVersionProperties.ContainsKey($propertyName)) {
            throw "Unable to resolve runtime version property '$propertyName' from global.json."
          }
          $runtimeVersion = $resolvedVersionProperties[$propertyName]
        }

        # Run in a child process: Arcade's dotnet-install scripts call exit, including when the runtime is already installed.
        $runtimeInstallArguments = @('-dotnetPath', $sdk, '-version', $runtimeVersion, '-runtime', $runtimeName)
        if ($architecture) {
          $runtimeInstallArguments += @('-architecture', $architecture)
        }
        if ($IsWindows) {
          & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File ([IO.Path]::Combine($PSScriptRoot, '..', 'dotnet-install.ps1')) @runtimeInstallArguments
        }
        else {
          & bash ([IO.Path]::Combine($PSScriptRoot, '..', 'dotnet-install.sh')) @runtimeInstallArguments
        }
        if ($LASTEXITCODE -ne 0) {
          throw "Failed to install the pinned $runtimeName runtime $runtimeVersion."
        }
      }
    }
  }

  if (-not $env:NUGET_PACKAGES) {
    # BuildXL mounts the package folder read-only, so it must be known before the build starts.
    $userHome = if ($IsWindows) { $env:USERPROFILE } else { $HOME }
    $env:NUGET_PACKAGES = [IO.Path]::Combine($userHome, '.nuget', 'packages')
  }

  New-Item -ItemType Directory -Path $logs -Force | Out-Null

  $msbuildDirectory = [IO.Path]::Combine($sdk, 'sdk', $sdkVersion)
  $msbuildPath = Join-Path $msbuildDirectory 'MSBuild.dll'
  $msbuildExecutable = $dotnet
  $msbuildArguments = @('msbuild')
  $compilerDirectory = [IO.Path]::Combine($msbuildDirectory, 'Roslyn', 'bincore')
  if ($MSBuildRuntime -eq 'FullFramework') {
    $vswhere = [IO.Path]::Combine(${env:ProgramFiles(x86)}, 'Microsoft Visual Studio', 'Installer', 'vswhere.exe')
    if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
      throw 'MSBuildRuntime FullFramework requires Visual Studio desktop MSBuild; vswhere.exe was not found.'
    }

    $candidates = @(& $vswhere -latest -prerelease -products '*' -requires Microsoft.Component.MSBuild -find 'MSBuild\Current\Bin\MSBuild.exe')
    if ($LASTEXITCODE -ne 0 -or $candidates.Count -ne 1 -or -not (Test-Path -LiteralPath $candidates[0] -PathType Leaf)) {
      throw 'MSBuildRuntime FullFramework requires one Visual Studio installation with desktop MSBuild.'
    }

    $msbuildPath = $candidates[0]
    $msbuildDirectory = Split-Path $msbuildPath -Parent
    $msbuildExecutable = $msbuildPath
    $msbuildArguments = @()
    $compilerDirectory = Join-Path $msbuildDirectory 'Roslyn'
  }

  $buildHome = $null
  if (-not $IsWindows -and $Engine -eq 'BuildXL') {
    # NuGet and the SDK write lock and scratch files under HOME. Give pips a private HOME outside the checkout whose
    # path is stable for cache hits but distinct per output directory, so concurrent checkouts do not share it.
    $homeRoot = Join-Path $HOME '.arcade-buildxl-home'
    $privateMode = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
    $homeDirectory = [IO.Directory]::CreateDirectory($homeRoot, $privateMode)
    if (($homeDirectory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or [IO.File]::GetUnixFileMode($homeRoot) -ne $privateMode) {
      throw "BuildXL requires a private home directory at '$homeRoot' (mode 0700, not a symlink)."
    }

    $buildHome = Join-Path $homeRoot ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($output))))
    # Lock outside the home directory so a concurrent run cannot clear it.
    try {
      $buildHomeLock = [IO.File]::Open("$buildHome.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    }
    catch [IO.IOException] {
      throw [IO.IOException]::new("Cannot lock the BuildXL home for '$output'. Use a distinct -OutputDirectory for concurrent builds.", $_.Exception)
    }

    if (Test-Path -LiteralPath $buildHome) {
      Remove-Item -LiteralPath $buildHome -Recurse -Force
    }

    [IO.Directory]::CreateDirectory($buildHome) | Out-Null
  }

  # On Linux the compiler server outlives the pip that started it, which BuildXL reports as a surviving child process.
  $useSharedCompilation = $IsWindows -or $Engine -eq 'MSBuild'

  # Static-graph defaults shared by every repository. Repository properties are applied last and win.
  $globalProperties = [ordered]@{
    Configuration = $Configuration
    # BuildXL omits CurrentSolutionConfigurationContents from project command lines.
    ShouldUnsetParentConfigurationAndPlatform = 'false'
    # The SDK's IDE project-data cache writes outside the checkout.
    EnableProjectDataOnBuild = 'false'
    UseSharedCompilation = $useSharedCompilation.ToString().ToLowerInvariant()
    # Never rewrite checked-in XLF files from a sandboxed build.
    UpdateXlfOnBuild = 'false'
  }
  foreach ($property in $Properties.GetEnumerator()) {
    $globalProperties["$($property.Key)"] = "$($property.Value)"
  }
  $effectiveConfiguration = "$($globalProperties.Configuration)"
  if (-not $effectiveConfiguration) {
    throw 'The Configuration global property cannot be empty.'
  }

  # ARCADE_BUILDXL_BUILD lets repository targets detect a BuildXL build.
  $pipEnvironment = [ordered]@{ ARCADE_BUILDXL_BUILD = '1' }
  foreach ($variable in $EnvironmentVariables.GetEnumerator()) {
    $pipEnvironment["$($variable.Key)"] = "$($variable.Value)"
  }

  # Restore and -Engine MSBuild see the same variables as BuildXL pips, so both engines evaluate projects alike.
  foreach ($variable in $pipEnvironment.GetEnumerator()) {
    if (-not $originalEnvironment.ContainsKey($variable.Key)) {
      $originalEnvironment[$variable.Key] = [Environment]::GetEnvironmentVariable($variable.Key)
    }
    [Environment]::SetEnvironmentVariable($variable.Key, $variable.Value)
  }

  $msbuildProperties = @($globalProperties.GetEnumerator() | ForEach-Object { ConvertTo-MSBuildPropertyArgument $_.Key $_.Value })

  $env:DOTNET_ROOT = $sdk
  # tools.ps1 and dotnet-install.ps1 prepend the SDK to PATH depending on whether it was just installed. PATH is part
  # of every pip's fingerprint, so derive it from the caller's PATH to keep cache hits stable across runs.
  $env:PATH = "$sdk$([IO.Path]::PathSeparator)$($originalEnvironment['PATH'])"
  $env:DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR = $sdk
  $env:DOTNET_MULTILEVEL_LOOKUP = '0'
  $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
  $env:ARCADE_BUILDXL_ROOT = $repo
  $env:ARCADE_BUILDXL_MSBUILD = $msbuildDirectory
  $env:ARCADE_BUILDXL_HOME = $buildHome

  # Variables only BuildXL pips see; restore and -Engine MSBuild keep the caller's values.
  $sandboxEnvironment = [ordered]@{}
  if ($IsWindows) {
    $sandboxEnvironment.OS = 'Windows_NT'
  }
  else {
    $sandboxEnvironment.HOME = $buildHome
  }

  if ($MSBuildRuntime -eq 'FullFramework') {
    # Roslyn's .NET Framework Csc task disables tiered JIT for the compiler server unless this is set, which roughly
    # doubles analyzer-heavy compiles.
    $sandboxEnvironment.DOTNET_TieredCompilation = '1'
  }

  # Repository variables win over the sandbox defaults above (HOME and OS cannot be overridden).
  $configEnvironment = [ordered]@{}
  foreach ($variable in @($sandboxEnvironment.GetEnumerator()) + @($pipEnvironment.GetEnumerator())) {
    $configEnvironment[$variable.Key] = $variable.Value
  }

  $revision = & git -C $repo rev-parse HEAD
  if ($LASTEXITCODE -ne 0) {
    throw 'Cannot identify the BuildXL source revision.'
  }

  $fileSystemMode = Get-BuildXLFileSystemMode -Paths @($repo, $sdk, $env:NUGET_PACKAGES, $output) -NoJournal:$NoJournal
  [ordered]@{
    SchemaVersion = 1
    SourceRevision = $revision.Trim()
    Sdk = $sdkVersion
    BuildXL = $BuildXLVersion
    BuildXLPackageSha256 = $BuildXLPackageSha256
    Engine = $Engine
    DotNetRoot = $sdk
    Project = $relativeProject
    Configuration = $effectiveConfiguration
    Targets = $Targets -join ';'
    Properties = $globalProperties
    EnvironmentVariables = $pipEnvironment
    Metadata = $Metadata
    Jobs = $Jobs
    ProcessorCount = [Environment]::ProcessorCount
    Rid = $rid
    ToolsDirectory = $ToolsDirectory
    MSBuildRuntime = $MSBuildRuntime
    MSBuildPath = $msbuildPath
    CompilerDirectory = $compilerDirectory
    UseSharedCompilation = $globalProperties.UseSharedCompilation
    DoubleWritePolicy = $DoubleWritePolicy
    FileSystemMode = $fileSystemMode
    NoJournalRequested = $NoJournal.IsPresent
    NoHardlinksRequested = $NoHardlinks.IsPresent
  } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $output 'toolchain.json') -Encoding utf8

  # Wall-clock phase timings so restore and build can be compared across engines. The file is written in the
  # finally block because every path below calls exit.
  $phaseTimingsPath = Join-Path $logs 'phase-timings.json'
  Remove-Item -LiteralPath $phaseTimingsPath -Force -ErrorAction SilentlyContinue
  $phases = [ordered]@{
    SchemaVersion = 1
    Engine = $Engine
    Configuration = $effectiveConfiguration
    Targets = $Targets -join ';'
    RestoreSeconds = $null
    RestoreExitCode = $null
    BuildSeconds = $null
    BuildExitCode = $null
  }

  Push-Location $repo
  try {
    if (-not $SkipRestore) {
      $phaseWatch = [Diagnostics.Stopwatch]::StartNew()
      & $msbuildExecutable @msbuildArguments $projectPath /t:Restore @msbuildProperties "/m:$Jobs" /nr:false /nologo /v:minimal "/bl:$(Join-Path $logs 'restore.binlog')"
      $phases.RestoreExitCode = $LASTEXITCODE
      $phases.RestoreSeconds = [math]::Round($phaseWatch.Elapsed.TotalSeconds, 3)
      if ($LASTEXITCODE -ne 0) {
        Write-PipelineTelemetryError -Category 'Build' -Message "BuildXL restore failed with exit code $LASTEXITCODE."
        exit $LASTEXITCODE
      }
    }

    if ($PrepareOnly) {
      exit 0
    }

    if ($Engine -eq 'MSBuild') {
      $phaseWatch = [Diagnostics.Stopwatch]::StartNew()
      & $msbuildExecutable @msbuildArguments $projectPath "/t:$($Targets -join ';')" @msbuildProperties "/m:$Jobs" /nr:false /nologo /v:minimal "/bl:$(Join-Path $logs 'build.binlog')"
      $phases.BuildExitCode = $LASTEXITCODE
      $phases.BuildSeconds = [math]::Round($phaseWatch.Elapsed.TotalSeconds, 3)
      if ($LASTEXITCODE -ne 0) {
        Write-PipelineTelemetryError -Category 'Build' -Message "MSBuild failed with exit code $LASTEXITCODE."
      }
      exit $LASTEXITCODE
    }

    $config = Join-Path $output 'config.dsc'
    $template = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'config.dsc') -Raw
    $template.
      Replace('"{{ModuleName}}"', (ConvertTo-DScriptString $ModuleName)).
      Replace('"{{Project}}"', (ConvertTo-DScriptString $relativeProject)).
      Replace('"{{Targets}}"', (($Targets | ForEach-Object { ConvertTo-DScriptString $_ }) -join ', ')).
      Replace('"{{MSBuildRuntime}}"', (ConvertTo-DScriptString $MSBuildRuntime)).
      Replace('"{{DotNetHost}}"', (ConvertTo-DScriptString $(if ($IsWindows) { '/dotnet.exe' } else { '/dotnet' }))).
      Replace('"{{DoubleWritePolicy}}"', (ConvertTo-DScriptString ($DoubleWritePolicy.Substring(0, 1).ToLowerInvariant() + $DoubleWritePolicy.Substring(1)))).
      Replace('"{{UseManagedSharedCompilation}}"', $(if ($globalProperties.UseSharedCompilation -eq 'true') { 'true' } else { 'false' })).
      Replace('["{{Environment}}", ""]', (ConvertTo-DScriptPairs $configEnvironment '            ').TrimStart()).
      Replace('["{{GlobalProperties}}", ""]', (ConvertTo-DScriptPairs $globalProperties '            ').TrimStart()) |
      Set-Content -LiteralPath $config -Encoding utf8 -NoNewline

    $journalArguments = @()
    if ($fileSystemMode -eq 'FullHashing') {
      # Rehash inputs instead of relying on journal-backed file identities.
      $journalArguments = @('/verifyJournalForEngineVolumes-', '/scanChangeJournal-', '/useFileContentTable-', '/useHardlinks-')
    }
    elseif ($NoHardlinks) {
      $journalArguments = @('/useHardlinks-')
    }

    # BuildXL creates the Azure summary with CreateNew, including when a task retries.
    $summary = Join-Path $logs 'BuildXL.Summary.md'
    if (Test-Path -LiteralPath $summary -PathType Leaf) {
      $history = Join-Path $logs 'summary-history'
      New-Item -ItemType Directory -Path $history -Force | Out-Null
      Move-Item -LiteralPath $summary -Destination (Join-Path $history "BuildXL.Summary.$([Guid]::NewGuid().ToString('N')).md")
    }

    if ($IsWindows) {
      Initialize-VisualStudioTelemetryMacCache
    }

    Write-Host "BuildXL: $relativeProject ($Configuration, $($Targets -join ';')). Outputs: $output"
    $phaseWatch = [Diagnostics.Stopwatch]::StartNew()
    & $bxl "/config:$config" "/objectDirectory:$(Join-Path $output 'engine')" `
      "/cacheDirectory:$(Join-Path $output 'cache')" "/logsDirectory:$logs" "/maxProc:$Jobs" /server- /remoteTelemetry- /trackBuildsInUserFolder- /cacheMiss+ @journalArguments
    $phases.BuildExitCode = $LASTEXITCODE
    $phases.BuildSeconds = [math]::Round($phaseWatch.Elapsed.TotalSeconds, 3)
    if ($LASTEXITCODE -ne 0) {
      Write-PipelineTelemetryError -Category 'Build' -Message "BuildXL failed with exit code $LASTEXITCODE."
    }
    exit $LASTEXITCODE
  }
  finally {
    Pop-Location
    $phases | ConvertTo-Json | Set-Content -LiteralPath $phaseTimingsPath -Encoding utf8
  }
}
finally {
  if ($null -ne $buildHomeLock) {
    $buildHomeLock.Dispose()
  }

  foreach ($name in @($originalEnvironment.Keys)) {
    # An untyped null is converted to an empty string by PowerShell's method binder.
    $value = if ($null -eq $originalEnvironment[$name]) { [NullString]::Value } else { $originalEnvironment[$name] }
    [Environment]::SetEnvironmentVariable($name, $value)
  }

  if ($cachedSdk) {
    Set-Variable -Name _DotNetInstallDir -Scope Global -Value $cachedSdkValue
  }
  else {
    Remove-Variable -Name _DotNetInstallDir -Scope Global -ErrorAction SilentlyContinue
  }
}
}
catch {
  Write-PipelineTelemetryError -Category 'Build' -Message $_
  throw
}
