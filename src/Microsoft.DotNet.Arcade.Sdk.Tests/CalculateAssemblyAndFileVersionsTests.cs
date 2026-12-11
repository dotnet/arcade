// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.IO;
using System.Linq;
using Microsoft.Arcade.Test.Common;
using Microsoft.Build.Framework;
using Xunit;

namespace Microsoft.DotNet.Arcade.Sdk.Tests;

public class CalculateAssemblyAndFileVersionsTests
{
    [Theory]
    [InlineData("1.0.0", "20190102.3", "1.0.0.0", "1.0.19.5203")]
    [InlineData("2.1.800", "20190314.5", "2.1.800.0", "2.108.19.16405")]
    [InlineData("65535.654.9999", "20991231.99", "65535.654.9999.0", "65535.65499.9999.63199")]
    [InlineData("1.0.0", "20261203.353", "1.0.0.0", "1.0.26.60653")]
    [InlineData("65535.654.9999", "20991231.1899", "65535.654.9999.0", "65535.65499.9999.64999")]
    public void AutoGenerateAssemblyVersion_False(string prefix, string buildNumber, string expectedAssemblyVersion, string expectedFileVersion)
    {
        var engine = new MockEngine();
        var task = new CalculateAssemblyAndFileVersions()
        {
            BuildEngine = engine,
            VersionPrefix = prefix,
            BuildNumber = buildNumber,
        };

        bool result = task.Execute();
        Assert.Equal(expectedAssemblyVersion, task.AssemblyVersion);
        Assert.Equal(expectedFileVersion, task.FileVersion);
        Assert.True(result);
        Assert.Empty(engine.Warnings);
        Assert.Empty(engine.Errors);
    }

    [Theory]
    [InlineData("20261203.99", false)]
    [InlineData("20261203.100", true)]
    [InlineData("20261203.1899", true)]
    public void BuildOfTheDayAtOrAbove100_LogsHighImportanceMessage(string buildNumber, bool expectMessage)
    {
        var engine = new MockEngine();
        var task = new CalculateAssemblyAndFileVersions()
        {
            BuildEngine = engine,
            VersionPrefix = "1.0.0",
            BuildNumber = buildNumber,
        };

        Assert.True(task.Execute());
        Assert.Equal(expectMessage, engine.Messages.Any(m => m.Importance == MessageImportance.High && m.Message.Contains(buildNumber)));
        Assert.Empty(engine.Warnings);
    }

    [Theory]
    [InlineData("20261203.1900")]
    [InlineData("2026120.1")]
    [InlineData("20261303.1")]
    public void InvalidBuildNumber_LogsError(string buildNumber)
    {
        var engine = new MockEngine() { ContinueOnError = true };
        var task = new CalculateAssemblyAndFileVersions()
        {
            BuildEngine = engine,
            VersionPrefix = "1.0.0",
            BuildNumber = buildNumber,
        };

        Assert.False(task.Execute());
        Assert.Contains(engine.Errors, e => e.Message.Contains($"Invalid format of BuildNumber: {buildNumber}"));
    }

    [Theory]
    [InlineData("1.0.0", 12345, "1.0.0.12345")]
    [InlineData("2.1.2", 12345, "2.1.0.12345")]
    [InlineData("65535.65535.65535", int.MaxValue, "65535.65535.42949.33647")]
    public void AutoGenerateAssemblyVersion_True(string prefix, int patchNumber, string expectedVersion)
    {
        var task = new CalculateAssemblyAndFileVersions()
        {
            VersionPrefix = prefix,
            PatchNumber = patchNumber,
            AutoGenerateAssemblyVersion = true
        };

        bool result = task.Execute();
        Assert.Equal(expectedVersion, task.AssemblyVersion);
        Assert.Equal(expectedVersion, task.FileVersion);
        Assert.True(result);
    }
}
