# Building with BuildXL

Arcade ships shared infrastructure for building a repository with
[BuildXL](https://github.com/microsoft/BuildXL) using its native MSBuild resolver. BuildXL schedules the
static MSBuild project graph in a sandbox and caches every project build as a fingerprinted action, so CI runs
replay unchanged projects from the cache instead of rebuilding them.

The infrastructure is opt-in and lives in `eng/common`, so it flows to repositories with the rest of Arcade:

| File | Purpose |
|---|---|
| `eng/common/buildxl/buildxl.ps1` | Driver: acquires BuildXL, sets up the SDK, restores, generates the configuration and runs the build. |
| `eng/common/buildxl/config.dsc` | Template for the generated BuildXL configuration. |
| `eng/common/buildxl/buildxl-functions.ps1` | Helpers for scripts that consume the build outputs (for example test runners). |
| `eng/common/buildxl/initialize-change-journal.ps1` | Enables the NTFS change journal on a CI agent. |
| `eng/common/buildxl/collect-logs.ps1` | Copies the build evidence for publishing. |
| `eng/common/templates/job/buildxl.yml`, `eng/common/templates-official/job/buildxl.yml` | Azure Pipelines job template. |

Repository-specific work stays in the repository and plugs into the extension points described below:
graph-compatibility MSBuild targets, unit test runners, output validation and packing.

## Requirements

- Windows x64 and PowerShell 7.
- The project or solution builds with MSBuild's static graph (`/graph`). Projects that call the `MSBuild` task on
  projects they do not reference need fixes, usually in a graph-compatibility targets file passed through
  `BeforeMicrosoftNETSdkTargets`.

## Driver contract

Repositories normally keep a thin wrapper (for example `eng/buildxl.ps1`) that calls the driver with the call
operator, so dictionaries can be passed, and forwards its exit code:

```powershell
#Requires -Version 7.0
[CmdletBinding(PositionalBinding = $false)]
param(
  [string] $Project = 'MyRepo.slnx',
  [Alias('c')]
  [string] $Configuration = 'Debug',
  [ValidateSet('BuildXL', 'MSBuild')]
  [string] $Engine = 'BuildXL',
  [switch] $PrepareOnly
)

$repo = Split-Path $PSScriptRoot -Parent
$output = Join-Path $repo 'artifacts\buildxl'
& (Join-Path $PSScriptRoot 'common\buildxl\buildxl.ps1') -Project $Project -Configuration $Configuration `
  -Engine $Engine -PrepareOnly:$PrepareOnly -OutputDirectory $output `
  -Properties ([ordered]@{
    # Keep BuildXL outputs separate from eng\build.ps1 outputs.
    ArtifactsDir = "$output\"
    BeforeMicrosoftNETSdkTargets = Join-Path $PSScriptRoot 'buildxl\msbuild.targets'
  }) `
  -EnvironmentVariables @{ MYREPO_BUILDXL_BUILD = '1' }
exit $LASTEXITCODE
```

### Parameters

| Parameter | Description |
|---|---|
| `-Project` | Required. Project or solution (`.csproj`, `.vbproj`, `.fsproj`, `.proj`, `.sln`, `.slnx`, `.slnf`) inside the repository. |
| `-Configuration` (`-c`) | Build configuration. Default `Debug`. |
| `-Engine` | `BuildXL` (default) or `MSBuild`. `MSBuild` builds the same project with the same properties using plain MSBuild, for comparison and diagnosis. |
| `-OutputDirectory` | BuildXL output root inside the repository. Default `artifacts\buildxl`. |
| `-Targets` | Targets requested from every graph entry point. Default `Build`. |
| `-Properties` | Global properties. They override the driver defaults listed below. |
| `-EnvironmentVariables` | Additional environment variables visible to MSBuild inside the sandbox. |
| `-Metadata` | Values recorded in `toolchain.json` for repository scripts (for example settings that test runners need). |
| `-ModuleName` | BuildXL module name. Defaults to the project file name. |
| `-Jobs` | Maximum parallel processes. Defaults to the processor count. |
| `-BuildXLVersion`, `-BuildXLPackageSha256` | Override the BuildXL package pinned by Arcade. Both are required together; the package is verified against the hash. |
| `-PrepareOnly` | Acquire BuildXL, set up the SDK and restore, without building. |
| `-SkipRestore` | Skip the restore. |
| `-NoJournal` | Force full input hashing even when a change journal is available. |
| `-NoHardlinks` | Copy outputs from the cache instead of hardlinking them, while keeping journal-backed tracking if available. Use this when a subsequent pack step depends on output timestamps. |

The driver sets these global properties, which repositories can override:
`Configuration`, `ShouldUnsetParentConfigurationAndPlatform=false` (BuildXL omits
`CurrentSolutionConfigurationContents`), `EnableProjectDataOnBuild=false` (the IDE project-data cache writes
outside the checkout), `UseSharedCompilation=true` and `UpdateXlfOnBuild=false` (never rewrite checked-in XLF
files from a sandboxed build). The restore uses the same global properties as the build.

MSBuild inside the sandbox sees `ARCADE_BUILDXL_BUILD=1`, the SDK variables (`DOTNET_ROOT`, `DOTNET_HOST_PATH`,
`DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR`), `NUGET_PACKAGES`, a fixed list of system variables and the repository's
`-EnvironmentVariables`. Every value is part of the cache fingerprint. The restore and `-Engine MSBuild` run with
`ARCADE_BUILDXL_BUILD` and the repository's `-EnvironmentVariables` set too, so both engines evaluate projects alike.
The driver-managed variables `ARCADE_BUILDXL_BUILD`, `ARCADE_BUILDXL_ROOT`, `ARCADE_BUILDXL_MSBUILD`, `PATH`,
`DOTNET_ROOT`, `DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR`, `DOTNET_MULTILEVEL_LOOKUP` and
`DOTNET_CLI_TELEMETRY_OPTOUT` cannot be overridden through `-EnvironmentVariables`; use a different variable for
repository-specific configuration.

### Toolset

- The SDK pinned by `global.json` is installed with `InitializeDotNetCli` and must match exactly.
- Runtimes listed under `tools.runtimes` in `global.json` are installed into the same SDK, so tests do not roll forward
  to the SDK's runtime. Architecture-qualified keys (for example `dotnet/x64`) and version properties from
  `eng/Versions.props` (for example `$(MicrosoftNetCoreAppVersion)`) are supported. `dotnet-install.ps1` runs in a
  child process because Arcade's scripts call `exit`.
- `NUGET_PACKAGES` defaults to `%USERPROFILE%\.nuget\packages`. BuildXL mounts it read-only, so it must be stable
  between runs.
- BuildXL is downloaded from the `BuildXL.External` feed to `artifacts\buildxl-tools\<version>` and verified with
  SHA-256 before it is used.
- The caller's environment (`PATH`, `DOTNET_ROOT`, `NUGET_PACKAGES`, ...) is restored when the driver returns.

### File system mode

BuildXL tracks inputs with the NTFS change journal and hardlinks outputs from the cache. When a volume used by the
build has no journal (for example a Dev Drive or an agent without one), the driver logs the reason and switches to
full input hashing without hardlinks. The build is still correct and cacheable, only slower to check. In CI,
`initialize-change-journal.ps1` enables the journal when it is missing.

### Exit codes

| Exit code | Meaning |
|---|---|
| `0` | Build succeeded, or `-PrepareOnly` completed. |
| restore exit code | The restore failed; the build is not attempted. |
| build exit code | `bxl.exe` (or MSBuild with `-Engine MSBuild`) failed. |
| terminating error | Invalid arguments or a toolset acquisition or setup failure. |

### Outputs

Below `-OutputDirectory`:

| Path | Content |
|---|---|
| `toolchain.json` | Build provenance (schema below). |
| `config.dsc` | Generated BuildXL configuration. |
| `logs\phase-timings.json` | `SchemaVersion`, `Engine`, `Configuration`, `Targets`, `RestoreSeconds`, `RestoreExitCode`, `BuildSeconds`, `BuildExitCode`. A phase that did not run is `null`. |
| `logs\` | BuildXL logs, `restore.binlog`, and `build.binlog` with `-Engine MSBuild`. |
| `cache\` | BuildXL action cache. Persist it between CI runs. |
| `engine\` | BuildXL engine state, including the cached pip graph. |
| `Out\Logs\MSBuild` | Per-project MSBuild logs written by BuildXL. |

`toolchain.json` (`SchemaVersion` 1) records `SourceRevision`, `Sdk`, `BuildXL`, `BuildXLPackageSha256`, `Engine`,
`DotNetRoot`, `Project`, `Configuration`, `Targets`, `Properties`, `EnvironmentVariables`, `Metadata`, `Jobs`,
`ProcessorCount`, `MSBuildRuntime`, `MSBuildPath`, `CompilerDirectory`, `FileSystemMode`, `NoJournalRequested` and
`NoHardlinksRequested`.
New fields can be added without changing `SchemaVersion`; removing or changing a field increments it.

## Consuming the outputs

Scripts that run after the build (for example unit test runners) use `buildxl-functions.ps1`:

```powershell
. (Join-Path $PSScriptRoot '..\common\buildxl\buildxl-functions.ps1')

# Throws unless the last build in this output directory succeeded for this configuration and the current commit.
$build = Get-BuildXLBuildOutput -OutputDirectory $output -Configuration $Configuration

# Runs with the SDK and runtimes recorded by the build on PATH, so tools and builds started by tests use them.
Invoke-WithBuildXLToolchain -Toolchain $build.Toolchain -ScriptBlock {
  & $build.DotNet test ...
}
```

`Get-BuildXLBuildOutput` returns the output directory, `Toolchain` (`toolchain.json`), `Phases`
(`phase-timings.json`) and `DotNet` (the recorded `dotnet.exe`). Pass `-AllowStaleRevision` to accept outputs from
another commit.

Scripts that validate outputs and expect failures from child processes (for example negative tests) should end with
an explicit `exit 0`, so the last native exit code does not fail the pipeline step.

## Azure Pipelines job

```yaml
- template: /eng/common/templates/job/buildxl.yml   # templates-official in 1ES pipelines
  parameters:
    configuration: Debug
    buildScript: eng/buildxl.ps1
    buildArguments: -Project MyRepo.slnx
    cacheKeyFiles: 'global.json,eng/common/buildxl/*,eng/buildxl.ps1,eng/buildxl/*'
    postBuildSteps:
    - pwsh: eng/buildxl/run-unit-tests.ps1 -Configuration Debug
      displayName: Run unit tests
    additionalEvidencePaths:
    - TestResults
```

The job checks out the repository, enables the change journal, restores the BuildXL cache with `Cache@2`, runs
`preBuildSteps`, the build script and `postBuildSteps`, and publishes the evidence (toolchain, configuration,
logs and `additionalEvidencePaths`) even when the build fails.

| Parameter | Default | Description |
|---|---|---|
| `jobName`, `displayName`, `dependsOn`, `condition`, `variables` | | Standard job settings. |
| `pool` | Windows build pool | Agent pool. |
| `timeoutInMinutes`, `cancelTimeoutInMinutes` | `180`, `5` | Job timeouts. |
| `configuration` | `Debug` | Passed to the build script as `-Configuration` and part of the cache key. |
| `buildScript`, `buildArguments` | `eng/common/buildxl/buildxl.ps1`, empty | The script is invoked as `<buildScript> -Configuration <configuration> <buildArguments>`. |
| `outputDirectory` | `artifacts/buildxl` | Must match the script's output directory. Exposed as `$(BuildXLOutputDirectory)`. |
| `enableCache`, `cacheKeyFiles` | `true`, `global.json,eng/common/buildxl/*` | Cache settings. Add the wrapper and graph-compatibility targets to the key files. |
| `initializeChangeJournal` | `true` | Enable the change journal (requires an elevated agent). |
| `nugetPackagesDirectory` | `$(Build.SourcesDirectory)\.packages` | `NUGET_PACKAGES` for the job. |
| `retryCountOnTaskFailure` | `1` | Retries of the build step. |
| `preBuildSteps`, `postBuildSteps` | empty | Repository steps around the build. |
| `additionalEvidencePaths`, `artifactName` | empty, `buildxl-<configuration>` | Evidence publishing. The job attempt is appended to the artifact name. |

### Cache hits

Each run saves a new cache snapshot and restores the latest one for the same configuration and key files. BuildXL
validates every cached action against its inputs, so a stale cache is never incorrect, only less effective.

A cached action is reused only when its fingerprint matches: the same global properties, environment variables
and input files. Keep build options identical between runs that should share a cache (for example always pass the
same `TreatWarningsAsErrors` value), and do not put run-specific values such as build numbers into global properties
or environment variables.

BuildXL writes per-process miss reasons to `logs/BuildXL.CacheMiss.log`. When engine statistics are available, the
evidence collector adds `logs/cache-summary.json` to the published artifact. `PipelineCacheRestored` reports whether
Azure Pipelines found an exact (`true`), partial (`inexact`), or no (`false`) snapshot match; this is distinct from
the action hit rate. Frontier misses highlight misses whose dependencies were cached.

The shared driver supports Windows x64 with .NET MSBuild. TestFX's Linux sandbox setup, Desktop MSBuild and
Windows SDK setup for UWP, solution-specific pack graph, and test and acceptance runners remain downstream.

## Adopting in a repository

Repositories that already carry their own BuildXL driver (for example dotnet/roslyn and microsoft/testfx) migrate
by:

1. Replacing the driver body with a wrapper around `eng/common/buildxl/buildxl.ps1` that passes the
   repository's global properties (`ArtifactsDir`, `BeforeMicrosoftNETSdkTargets`, `TreatWarningsAsErrors`, ...),
   environment variables and metadata.
2. Deleting the repository's `config.dsc`; the driver generates it. Repository variables that the configuration
   read (for example `ROSLYN_BUILDXL_BUILD`) are passed with `-EnvironmentVariables`.
3. Keeping graph-compatibility targets, test runners, output validation and packing in the repository, and
   using `Get-BuildXLBuildOutput` and `Invoke-WithBuildXLToolchain` in the test runners.
4. Replacing the pipeline job with `eng/common/templates/job/buildxl.yml` (or `templates-official`), moving tests
   and validation into `postBuildSteps`.
