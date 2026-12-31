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
| `eng/common/buildxl/buildxl-package.json` | BuildXL package pin (version, feed and per-RID SHA-256) shared by the driver and the Linux sandbox setup. |
| `eng/common/buildxl/buildxl-functions.ps1` | Helpers for scripts that consume the build outputs (for example test runners). |
| `eng/common/buildxl/initialize-change-journal.ps1` | Enables the NTFS change journal on a Windows CI agent. |
| `eng/common/buildxl/initialize-linux-sandbox.sh` | Provisions the verified BuildXL package and its eBPF sandbox runner on a Linux host. |
| `eng/common/buildxl/collect-logs.ps1` | Copies the build evidence for publishing and summarizes cache reuse. |
| `eng/common/templates/job/buildxl.yml`, `eng/common/templates-official/job/buildxl.yml` | Azure Pipelines job template. |

Repository-specific work stays in the repository and plugs into the extension points described below:
graph-compatibility MSBuild targets, unit test runners, output validation and packing.

## Requirements

- Windows x64 or Linux x64, and PowerShell 7. See [Linux](#linux) for the sandbox prerequisites.
- `-MSBuildRuntime FullFramework` needs a Visual Studio installation with desktop MSBuild (Windows only).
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
$output = Join-Path $repo 'artifacts' 'buildxl'
& (Join-Path $PSScriptRoot 'common' 'buildxl' 'buildxl.ps1') -Project $Project -Configuration $Configuration `
  -Engine $Engine -PrepareOnly:$PrepareOnly -OutputDirectory $output `
  -Properties ([ordered]@{
    # Keep BuildXL outputs separate from eng/build.ps1 outputs.
    ArtifactsDir = "$output$([IO.Path]::DirectorySeparatorChar)"
    BeforeMicrosoftNETSdkTargets = Join-Path $PSScriptRoot 'buildxl' 'msbuild.targets'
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
| `-MSBuildRuntime` | `DotNetCore` (default) uses the SDK's MSBuild. `FullFramework` uses Visual Studio's desktop `MSBuild.exe` (found with `vswhere`) for restore, graph construction and every pip, for projects such as UAP that the SDK's MSBuild cannot build. Windows only. |
| `-OutputDirectory` | BuildXL output root inside the repository. Default `artifacts/buildxl`. `-Project` and `-OutputDirectory` accept either path separator. |
| `-Targets` | Targets requested from every graph entry point. Default `Build`. |
| `-Properties` | Global properties. They override the driver defaults listed below. |
| `-EnvironmentVariables` | Additional environment variables visible to MSBuild inside the sandbox. |
| `-Metadata` | Values recorded in `toolchain.json` for repository scripts (for example settings that test runners need). |
| `-ModuleName` | BuildXL module name. Defaults to the project file name. |
| `-Jobs` | Maximum parallel processes. Defaults to the processor count. |
| `-BuildXLVersion`, `-BuildXLPackageSha256` | Override the BuildXL package pinned by Arcade for the current platform (`win-x64` or `linux-x64`). Both are required together; the package is verified against the hash. |
| `-ToolsDirectory` | Directory holding the verified BuildXL deployment. Defaults to `ARCADE_BUILDXL_TOOLS_DIRECTORY`, then `artifacts/buildxl-tools`. |
| `-DoubleWritePolicy` | `DoubleWritesAreErrors` (default) or `AllowSameContentDoubleWrites`, which lets several pips write identical bytes to the same file (for example inner builds that copy the same package files, or a pack entry that rebuilds projects inline). Different content always fails. |
| `-PrepareOnly` | Acquire BuildXL, set up the SDK and restore, without building. |
| `-SkipRestore` | Skip the restore. |
| `-NoJournal` | Force full input hashing even when a change journal is available. |
| `-NoHardlinks` | Copy outputs from the cache instead of hardlinking them, while keeping journal-backed tracking if available. Use this when a subsequent pack step depends on output timestamps. |

The driver sets these global properties, which repositories can override:
`Configuration`, `ShouldUnsetParentConfigurationAndPlatform=false` (BuildXL omits
`CurrentSolutionConfigurationContents`), `EnableProjectDataOnBuild=false` (the IDE project-data cache writes
outside the checkout), `UseSharedCompilation` (`true` on Windows; `false` for BuildXL on Linux, where the compiler server outlives the pip that started it and BuildXL reports it) and `UpdateXlfOnBuild=false` (never rewrite checked-in XLF
files from a sandboxed build). The restore uses the same global properties as the build.

MSBuild inside the sandbox sees `ARCADE_BUILDXL_BUILD=1`, the SDK variables (`DOTNET_ROOT`, `DOTNET_HOST_PATH`,
`DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR`), `NUGET_PACKAGES`, a fixed list of system variables and the repository's
`-EnvironmentVariables`. Pips also see `OS=Windows_NT` on Windows, a private `HOME` on Linux and, with
`-MSBuildRuntime FullFramework`, `DOTNET_TieredCompilation=1` (Roslyn's desktop compiler server otherwise disables
tiered JIT, roughly doubling analyzer-heavy compiles). Every value is part of the cache fingerprint. The restore and `-Engine MSBuild` run with
`ARCADE_BUILDXL_BUILD` and the repository's `-EnvironmentVariables` set too, so both engines evaluate projects alike.
The driver-managed variables `ARCADE_BUILDXL_BUILD`, `ARCADE_BUILDXL_ROOT`, `ARCADE_BUILDXL_MSBUILD`, `ARCADE_BUILDXL_HOME`, `PATH`, `HOME`, `OS`,
`DOTNET_ROOT`, `DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR`, `DOTNET_MULTILEVEL_LOOKUP` and
`DOTNET_CLI_TELEMETRY_OPTOUT` cannot be overridden through `-EnvironmentVariables`; use a different variable for
repository-specific configuration.

### Toolset

- The SDK pinned by `global.json` is installed with `InitializeDotNetCli` and must match exactly. On Linux, Arcade's Unix
  bootstrap (`tools.sh`) installs it.
- Runtimes listed under `tools.runtimes` in `global.json` are installed into the same SDK, so tests do not roll forward
  to the SDK's runtime. Architecture-qualified keys (for example `dotnet/x64`) and version properties from
  `eng/Versions.props` (for example `$(MicrosoftNetCoreAppVersion)`) are supported. `dotnet-install.ps1` (`dotnet-install.sh`
  on Linux) runs in a child process because Arcade's scripts call `exit`.
- `NUGET_PACKAGES` defaults to `%USERPROFILE%\.nuget\packages` (`~/.nuget/packages` on Linux). BuildXL mounts it read-only, so it must be stable
  between runs.
- BuildXL is downloaded from the feed in `buildxl-package.json` to `<ToolsDirectory>/<version>` and verified with
  SHA-256 before it is used, also when the deployment already exists.
- The caller's environment (`PATH`, `DOTNET_ROOT`, `NUGET_PACKAGES`, ...) is restored when the driver returns.

### File system mode

BuildXL tracks inputs with the NTFS change journal and hardlinks outputs from the cache. When a volume used by the
build has no journal (for example a Dev Drive or an agent without one), the driver logs the reason and switches to
full input hashing without hardlinks. The build is still correct and cacheable, only slower to check. In CI,
`initialize-change-journal.ps1` enables the journal when it is missing. On Linux BuildXL always tracks inputs by
content (`FileSystemMode` `Linux`).

### Linux

On Linux BuildXL runs every pip under its eBPF sandbox. The host needs kernel 6.6 or later, `libelf`, `zlib`, `libnuma`,`nbpffs at `/sys/fs/bpf` and a `bxl-ebpf-runner` with `cap_sys_admin`, `cap_bpf` and `cap_sys_ptrace`. To avoid granting
capabilities to files the build can rewrite, `initialize-linux-sandbox.sh` (`sudo`, `setcap`, `curl`, `python3`)
checks the prerequisites, mounts bpffs, downloads and verifies the pinned `linux-x64` package and extracts it into a
root-owned directory outside the checkout (default `/opt/arcade-buildxl`); only the runner receives capabilities.
Pass that directory to the driver with `-ToolsDirectory` or `ARCADE_BUILDXL_TOOLS_DIRECTORY`. The script exits 0 when
the sandbox is ready (including when it already was) and 1 when a prerequisite is missing; it never falls back to a
weaker sandbox.

NuGet and the SDK write lock and scratch files under `HOME`, so pips get a private, untracked `HOME` under
`~/.arcade-buildxl-home/<hash of the output directory>`. Its path is stable for cache hits, it is cleared before each
build, and a lock rejects a concurrent build that uses the same output directory.

### Exit codes

| Exit code | Meaning |
|---|---|
| `0` | Build succeeded, or `-PrepareOnly` completed. |
| restore exit code | The restore failed; the build is not attempted. |
| build exit code | `bxl` (or MSBuild with `-Engine MSBuild`) failed. |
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
`ProcessorCount`, `Rid`, `ToolsDirectory`, `MSBuildRuntime`, `MSBuildPath`, `CompilerDirectory`, `UseSharedCompilation`,
`DoubleWritePolicy`, `FileSystemMode`, `NoJournalRequested` and `NoHardlinksRequested`.
New fields can be added without changing `SchemaVersion`; removing or changing a field increments it.

## Consuming the outputs

Scripts that run after the build (for example unit test runners) use `buildxl-functions.ps1`:

```powershell
. (Join-Path $PSScriptRoot '..' 'common' 'buildxl' 'buildxl-functions.ps1')

# Throws unless the last build in this output directory succeeded for this configuration and the current commit.
$build = Get-BuildXLBuildOutput -OutputDirectory $output -Configuration $Configuration

# Runs with the SDK and runtimes recorded by the build on PATH, so tools and builds started by tests use them.
Invoke-WithBuildXLToolchain -Toolchain $build.Toolchain -ScriptBlock {
  & $build.DotNet test ...
}
```

`Get-BuildXLBuildOutput` returns the output directory, `Toolchain` (`toolchain.json`), `Phases`
(`phase-timings.json`) and `DotNet` (the recorded `dotnet` executable). Pass `-AllowStaleRevision` to accept outputs from
another commit.

Scripts that validate outputs and expect failures from child processes (for example negative tests) should end with
an explicit `exit 0`, so the last native exit code does not fail the pipeline step.

## Azure Pipelines job

```yaml
- template: /eng/common/templates/job/buildxl.yml   # templates-official in 1ES pipelines
  parameters:
    platform: windows                               # or linux
    configuration: Debug
    buildScript: eng/buildxl.ps1
    buildArguments: -Project MyRepo.slnx
    cacheKeyFiles: 'eng/common/buildxl/*,eng/buildxl.ps1,eng/buildxl/*'
    postBuildSteps:
    - pwsh: eng/buildxl/run-unit-tests.ps1 -Configuration Debug
      displayName: Run unit tests
    additionalEvidencePaths:
    - TestResults
```

Use one job per platform and configuration (for example a Debug and a Release job). The job checks out the
repository, enables the change journal (Windows) or provisions the eBPF sandbox (Linux), restores the BuildXL cache
with `Cache@2`, runs `preBuildSteps`, the build script and `postBuildSteps`, and publishes the evidence (toolchain,
configuration, logs and `additionalEvidencePaths`) even when the build fails. When engine statistics are available it
also writes a cache-reuse table to the build summary.

| Parameter | Default | Description |
|---|---|---|
| `platform` | `windows` | `windows` or `linux`. Selects the pool, the journal or sandbox setup and the default `NUGET_PACKAGES`. |
| `jobName`, `displayName` | `BuildXL_Windows`/`BuildXL_Linux`, `Windows BuildXL`/`Linux BuildXL` | Job identity. |
| `dependsOn`, `condition`, `variables` | | Standard job settings. |
| `pool` | Platform build pool | Agent pool. The Linux default is `build.ubuntu.2204.amd64`, which meets the sandbox prerequisites. |
| `timeoutInMinutes`, `cancelTimeoutInMinutes` | `180`, `5` | Job timeouts. |
| `configuration` | `Debug` | Passed to the build script as `-Configuration` and part of the cache key. |
| `buildScript`, `buildArguments` | `eng/common/buildxl/buildxl.ps1`, empty | The script is invoked as `<buildScript> -Configuration <configuration> <buildArguments>`. |
| `outputDirectory` | `artifacts/buildxl` | Must match the script's output directory. Exposed as `$(BuildXLOutputDirectory)`. |
| `enableCache` | `true` | Persist the action cache with `Cache@2`. |
| `cacheKeyPrefix` | `buildxl-actions-v1` | Separates the caches of several BuildXL jobs on the same platform and configuration. |
| `cacheKeyFiles` | `eng/common/buildxl/*` | Files whose change starts a new cache lineage. Add the wrapper and graph-compatibility targets. |
| `sdkKeyFiles` | `global.json` | Part of the saved key but not of the restore key, so an SDK update restores the previous snapshot and BuildXL reruns only actions whose inputs changed. |
| `discardPullRequestCache` | `true` | Pull requests restore the target branch's snapshot but save theirs under `<cacheKeyPrefix>-pr-discard` with its content replaced by a marker, so no unused multi-gigabyte snapshot is uploaded. |
| `initializeChangeJournal` | `true` | Windows: enable the change journal (requires an elevated agent). |
| `initializeLinuxSandbox`, `linuxToolsDirectory` | `true`, `/opt/arcade-buildxl` | Linux: run `initialize-linux-sandbox.sh` and pass the directory to the driver through `ARCADE_BUILDXL_TOOLS_DIRECTORY`. |
| `nugetPackagesDirectory` | `.packages` under the sources directory | `NUGET_PACKAGES` for the job. |
| `retryCountOnTaskFailure` | `1` | Retries of the build step. |
| `preBuildSteps`, `postBuildSteps` | empty | Repository steps around the build (for example Windows SDK installation, tests and validation). |
| `additionalEvidencePaths`, `artifactName` | empty, `buildxl-<platform>-<configuration>` | Evidence publishing. The job attempt is appended to the artifact name. |

### Cache hits

Each run saves a new cache snapshot and restores the latest one for the same prefix, platform, configuration and key
files. BuildXL validates every cached action against its inputs, so a stale cache is never incorrect, only less
effective.

A cached action is reused only when its fingerprint matches: the same global properties, environment variables
and input files. Keep build options identical between runs that should share a cache (for example always pass the
same `TreatWarningsAsErrors` value), and do not put run-specific values such as build numbers into global properties
or environment variables.

BuildXL writes per-process miss reasons to `logs/BuildXL.CacheMiss.log`. When engine statistics are available, the
evidence collector adds `logs/cache-summary.json` and `logs/cache-summary.md` to the published artifact and uploads
the Markdown table to the build summary. `PipelineCacheRestored` reports whether Azure Pipelines found an exact
(`true`), partial (`inexact`), or no (`false`) snapshot match; this is distinct from the action hit rate. Frontier
misses are misses whose dependencies were all cached, so they are the root causes.

## Feature parity with microsoft/testfx

microsoft/testfx carries the most complete repository-owned BuildXL integration. The table maps each of its features
(at `4afd149551854ea71f3ab796e05697fd9a20bae5`) to the shared infrastructure.

| TestFX feature | Shared infrastructure |
|---|---|
| Pinned, SHA-256-verified package from the public feed, `win-x64` and `linux-x64` | Driver, pin in `buildxl-package.json`; override with `-BuildXLVersion`/`-BuildXLPackageSha256`. |
| Exact SDK from `global.json`, environment restored afterwards | Driver. Runtimes from `global.json` are installed too. |
| Journal mode, full-hashing fallback, `-NoJournal` | Driver (`-NoJournal`, plus `-NoHardlinks`). |
| Linux content tracking under the eBPF sandbox, `-ToolsDirectory`, executable bits, private per-output `HOME` with lock, no shared compilation on Linux | Driver (`-ToolsDirectory`) and `initialize-linux-sandbox.sh`. |
| Root-owned Linux deployment with capabilities only on `bxl-ebpf-runner`, kernel and library preflight | `initialize-linux-sandbox.sh`, run by the job for `platform: linux`. |
| `-MSBuildRuntime FullFramework` (desktop MSBuild for UAP), `DOTNET_TieredCompilation=1` | Driver (`-MSBuildRuntime`). Windows SDK installation stays a `preBuildSteps` entry. |
| `doubleWritePolicy: allowSameContentDoubleWrites` | Driver (`-DoubleWritePolicy AllowSameContentDoubleWrites`). |
| `-Engine MSBuild` comparison, `-PrepareOnly`, `-SkipRestore`, `-Jobs` | Driver. |
| `-TargetFramework`, `-FastAcceptanceTest`, `-CI`, `-AdditionalTargets`, `-ConventionalLayout` | Wrapper passes the corresponding global properties (`TargetFrameworks`, `FastAcceptanceTest`, `ContinuousIntegrationBuild`, `CustomAfterMicrosoftCommonTargets`, `ArtifactsBinDir`/`ArtifactsObjDir`/`ArtifactsPackagesDir`) through `-Properties`. |
| `-OutputId` | `-OutputDirectory`. |
| Graph-compatibility targets (`CustomBeforeDirectoryBuildTargets`) | Repository file passed through `-Properties`. |
| Visual Studio telemetry MAC pre-cache, Azure summary file rotation on retry, `/cacheMiss+` | Driver. |
| `toolchain.json`, `phase-timings.json` | Driver, plus `Properties`, `EnvironmentVariables` and `Metadata`. |
| Per-configuration Cache@2 with `cacheHitVar`, restore across SDK updates, pull-request discard prefix and cleanup | Job template (`sdkKeyFiles`, `discardPullRequestCache`, `cacheKeyPrefix`). |
| Change journal creation only for `ERROR_JOURNAL_NOT_ACTIVE` | `initialize-change-journal.ps1`. |
| Cache-reuse summary (`cache-summary.json`/`.md`, `##vso[task.uploadsummary]`) | `collect-logs.ps1`, run by the job. |
| Evidence collection and publishing, `retryCountOnTaskFailure: 1`, CodeQL and component-governance opt-outs | Job template. |
| Debug/Release matrix | One job per configuration. |
| `-Pack` generated, sharded pack entry projects | Repository-specific (it encodes TestFX's `src/MTP` and `src` layout and dedicated shards). The wrapper generates the entry project and passes it as `-Project`, with `-DoubleWritePolicy AllowSameContentDoubleWrites`, `-NoHardlinks` (pack must not see cache timestamps) and `CustomAfterMicrosoftCommonCrossTargetingTargets` in `-Properties`. |
| Unit-test runner, acceptance tests, output and package validation, benchmarks | Repository-specific `postBuildSteps`, using `Get-BuildXLBuildOutput` and `Invoke-WithBuildXLToolchain`. |
| Windows SDK installer and Arcade `InstallDotNetCore` preparation for UAP | Repository-specific `preBuildSteps`. |
| Change-detection job conditions | Repository-specific `condition`. |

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
   and validation into `postBuildSteps`. Linux jobs use `platform: linux` instead of their own sandbox provisioning.
