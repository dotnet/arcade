// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

// Template consumed by eng/common/buildxl/buildxl.ps1, which writes the generated configuration to
// <OutputDirectory>/config.dsc. Quoted "{{...}}" tokens are replaced with JSON-escaped string literals, except
// "{{UseManagedSharedCompilation}}", which becomes a boolean literal.
// Paths come from environment variables that the driver sets before starting BuildXL.
config({
    disableDefaultSourceResolver: true,
    disableInBoxSdkSourceResolver: true,
    mounts: [
        {
            name: a`Repo`,
            path: Environment.getPathValue("ARCADE_BUILDXL_ROOT"),
            isReadable: true,
            // The native resolver declares the checkout as a catch-all shared output.
            isWritable: true,
            isScrubbable: false,
            trackSourceFileChanges: true
        },
        {
            name: a`DotNet`,
            path: Environment.getPathValue("DOTNET_ROOT"),
            isReadable: true,
            isWritable: false,
            isScrubbable: false,
            trackSourceFileChanges: true
        },
        {
            name: a`NuGetPackages`,
            path: Environment.getPathValue("NUGET_PACKAGES"),
            isReadable: true,
            isWritable: false,
            isScrubbable: false,
            trackSourceFileChanges: true
        }
    ],
    resolvers: [{
        kind: "MsBuild",
        moduleName: "{{ModuleName}}",
        root: Environment.getDirectoryValue("ARCADE_BUILDXL_ROOT"),
        fileNameEntryPoints: [
            RelativePath.create("{{Project}}")
        ],
        msBuildRuntime: "{{MSBuildRuntime}}",
        msBuildSearchLocations: [Environment.getDirectoryValue("ARCADE_BUILDXL_MSBUILD")],
        dotNetSearchLocations: [Environment.getDirectoryValue("DOTNET_ROOT")],
        initialTargets: ["{{Targets}}"],
        doubleWritePolicy: "{{DoubleWritePolicy}}",
        environment: Map.empty<string, string>().addRange(
            ["PATH", Environment.getStringValue("PATH")],
            ["SystemRoot", Environment.getStringValue("SystemRoot")],
            ["SystemDrive", Environment.getStringValue("SystemDrive")],
            ["ComSpec", Environment.getStringValue("ComSpec")],
            ["TEMP", Environment.getStringValue("TEMP")],
            ["TMP", Environment.getStringValue("TMP")],
            ["USERPROFILE", Environment.getStringValue("USERPROFILE")],
            ["APPDATA", Environment.getStringValue("APPDATA")],
            ["LOCALAPPDATA", Environment.getStringValue("LOCALAPPDATA")],
            ["ProgramFiles", Environment.getStringValue("ProgramFiles")],
            ["ProgramFiles(x86)", Environment.getStringValue("ProgramFiles(x86)")],
            ["DOTNET_ROOT", Environment.getStringValue("DOTNET_ROOT")],
            ["DOTNET_HOST_PATH", Environment.getStringValue("DOTNET_ROOT") + "{{DotNetHost}}"],
            ["DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR", Environment.getStringValue("DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR")],
            ["DOTNET_MULTILEVEL_LOOKUP", "0"],
            ["DOTNET_NOLOGO", "1"],
            ["DOTNET_CLI_TELEMETRY_OPTOUT", "1"],
            ["NUGET_PACKAGES", Environment.getStringValue("NUGET_PACKAGES")],
            ["{{Environment}}", ""]
        ),
        // The driver passes the same global properties to the restore that precedes this build.
        globalProperties: Map.empty<string, string>().addRange(
            ["{{GlobalProperties}}", ""]
        ),
        logVerbosity: "minimal",
        enableBinLogTracing: true,
        keepProjectGraphFile: true,
        useManagedSharedCompilation: "{{UseManagedSharedCompilation}}",
        // On Linux pips get a private HOME (ARCADE_BUILDXL_HOME) for NuGet and SDK scratch files; do not track it.
        untrackedDirectoryScopes: Environment.hasVariable("ARCADE_BUILDXL_HOME")
            ? [Environment.getDirectoryValue("ARCADE_BUILDXL_HOME")]
            : []
    }]
});
