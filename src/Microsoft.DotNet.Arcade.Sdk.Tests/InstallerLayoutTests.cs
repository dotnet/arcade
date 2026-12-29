// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Xml.Linq;
using Microsoft.Build.Evaluation;
using Microsoft.Build.Execution;
using Microsoft.Build.Framework;
using Xunit;

namespace Microsoft.DotNet.Arcade.Sdk.Tests;

public class InstallerLayoutTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void PkgLayoutDoesNotReuseCallerBuildInstance(bool callerHasOutputPath)
    {
        var directory = Path.Combine(Path.GetTempPath(), "arcade-installer-layout", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var layout = Path.Combine(directory, "layout");
            var project = XElement.Parse("""
                <Project>
                  <Target Name="Build">
                    <MSBuild Projects="$(MSBuildProjectFullPath)" Targets="CreatePkg"
                             Properties="GeneratePkg=true;_IsIndividualInstallerBuild=true" />
                  </Target>
                  <Target Name="CreatePkg" />
                  <Target Name="PublishToDisk" DependsOnTargets="GetFilesToPublish" />
                  <Target Name="GetFilesToPublish" />
                  <Target Name="_GetAllSharedFrameworkFiles" />
                </Project>
                """);
            project.AddFirst(
                new XElement("UsingTask", new XAttribute("TaskName", "MSBuild"),
                    new XAttribute("AssemblyFile", typeof(Microsoft.Build.Tasks.MSBuild).Assembly.Location)),
                new XElement("PropertyGroup", new XElement("_OutputPathRoot", layout)),
                new XElement("ItemGroup", new XElement("_GlobalPropertiesToRemoveForPublish",
                    new XAttribute("Include", "GeneratePkg;_IsIndividualInstallerBuild"))));

            // Execute the real nested calls without invoking native macOS packaging tools.
            project.Elements("Target").Single(target => (string)target.Attribute("Name") == "CreatePkg")
                .Add(ReadMSBuildTask("installer.build.targets", "CreatePkg"));
            project.Elements("Target").Single(target => (string)target.Attribute("Name") == "GetFilesToPublish")
                .Add(ReadMSBuildTask("sharedfx.targets", "GetFilesToPublish"));
            var projectPath = Path.Combine(directory, "InstallerLayout.proj");
            project.Save(projectPath);

            var properties = new Dictionary<string, string> { ["CallerProperty"] = "preserved" };
            if (callerHasOutputPath)
            {
                properties["OutputPath"] = Path.Combine(directory, "caller-output");
                properties["SymbolsOutputPath"] = Path.Combine(directory, "caller-symbols");
            }

            using var projects = new ProjectCollection();
            using var manager = new BuildManager();
            var logger = new ProjectLogger();
            var parameters = new BuildParameters(projects)
            {
                Loggers = new[] { logger },
                MaxNodeCount = 1,
                EnableNodeReuse = false
            };
            var request = new BuildRequestData(projectPath, properties, null, new[] { "Build" }, null);
            var result = manager.Build(parameters, request);
            Assert.True(result.OverallResult == BuildResultCode.Success, string.Join(Environment.NewLine, logger.Errors));

            var caller = Assert.Single(logger.Projects, item => item.TargetNames == "Build");
            var publication = Assert.Single(logger.Projects, item => item.TargetNames == "PublishToDisk");
            var gathering = Assert.Single(logger.Projects, item => item.TargetNames == "_GetAllSharedFrameworkFiles");
            Assert.True(caller.BuildEventContext.ProjectInstanceId >= 0);
            Assert.NotEqual(caller.BuildEventContext.ProjectInstanceId, gathering.BuildEventContext.ProjectInstanceId);
            Assert.Equal(layout, publication.GlobalProperties["OutputPath"]);
            Assert.Equal("preserved", gathering.GlobalProperties["CallerProperty"]);
            Assert.False(gathering.GlobalProperties.ContainsKey("OutputPath"));
            Assert.False(gathering.GlobalProperties.ContainsKey("SymbolsOutputPath"));
            Assert.False(gathering.GlobalProperties.ContainsKey("GeneratePkg"));
            Assert.False(gathering.GlobalProperties.ContainsKey("_IsIndividualInstallerBuild"));
        }
        finally
        {
            Directory.Delete(directory, recursive: true);
        }
    }

    private static XElement ReadMSBuildTask(string fileName, string targetName)
    {
        var path = Path.Combine(AppContext.BaseDirectory, "testassets", "InstallerLayout", fileName);
        var target = XDocument.Load(path).Root.Elements("Target")
            .Single(element => (string)element.Attribute("Name") == targetName);
        return new XElement(target.Elements("MSBuild").Single());
    }

    private sealed class ProjectLogger : ILogger
    {
        public ConcurrentQueue<ProjectStartedEventArgs> Projects { get; } = new();
        public ConcurrentQueue<string> Errors { get; } = new();
        public LoggerVerbosity Verbosity { get; set; } = LoggerVerbosity.Diagnostic;
        public string Parameters { get; set; } = string.Empty;

        public void Initialize(IEventSource eventSource)
        {
            eventSource.ProjectStarted += (_, args) => Projects.Enqueue(args);
            eventSource.ErrorRaised += (_, args) => Errors.Enqueue(args.Message);
        }

        public void Shutdown() { }
    }
}
