// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System.Collections.Generic;
using System.Collections.Immutable;
using System.Linq;
using AwesomeAssertions;
using Microsoft.DotNet.Build.Tasks.Feed.Model;
using Newtonsoft.Json;
using Newtonsoft.Json.Serialization;
using Xunit;

namespace Microsoft.DotNet.Build.Tasks.Feed.Tests;

public class DncengFeedsMirrorTests
{
    private const string DncengPublicFeed = "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-eng/nuget/v3/index.json";
    private const string DncengFeedsPublicFeed = "https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/dotnet-eng/nuget/v3/index.json";
    private const string DncengInternalFeed = "https://pkgs.dev.azure.com/dnceng/internal/_packaging/dotnet-eng-internal/nuget/v3/index.json";
    private const string StableFeed = "https://pkgs.dev.azure.com/dnceng/public/_packaging/darc-pub-dotnet-arcade-c0c0c0c0-1/nuget/v3/index.json";

    [Theory]
    [InlineData(DncengPublicFeed, DncengFeedsPublicFeed)]
    [InlineData("https://dnceng.pkgs.visualstudio.com/public/_packaging/dotnet-eng/nuget/v3/index.json", DncengFeedsPublicFeed)]
    [InlineData("https://dnceng.pkgs.visualstudio.com/internal/_packaging/dotnet-eng-internal/nuget/v3/index.json", null)]
    [InlineData(DncengInternalFeed, null)]
    [InlineData(DncengFeedsPublicFeed, null)]
    [InlineData("https://dotnetbuilds.blob.core.windows.net/public", null)]
    public void GetMirrorFeedUrlMapsOnlyDncengPublicFeeds(string feedUrl, string expectedMirrorUrl)
    {
        DncengFeedsMirror.GetMirrorFeedUrl(feedUrl).Should().Be(expectedMirrorUrl);
    }

    [Fact]
    public void AddMirrorsAddsSameNamedDncengFeedsFeedForPublicFeedsOnly()
    {
        var createdFeeds = new List<string>();
        var mirror = new DncengFeedsMirror(
            ImmutableDictionary<string, string>.Empty.Add("https://pkgs.dev.azure.com/dnceng", "dnceng-key"),
            (feedName, token) =>
            {
                createdFeeds.Add(feedName);
                return $"https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/{feedName}/nuget/v3/index.json";
            });

        var feeds = new[]
        {
            new TargetFeedConfig(TargetFeedContentType.Package, DncengPublicFeed, FeedType.AzDoNugetFeed, "dnceng-key", assetSelection: AssetSelection.ShippingOnly),
            new TargetFeedConfig(TargetFeedContentType.Package, DncengInternalFeed, FeedType.AzDoNugetFeed, "dnceng-key", @internal: true),
            new TargetFeedConfig(TargetFeedContentType.Package, StableFeed, FeedType.AzDoNugetFeed, "dnceng-key", isolated: true),
            new TargetFeedConfig(TargetFeedContentType.Symbols, StableFeed, FeedType.AzDoNugetFeed, "dnceng-key", isolated: true),
            new TargetFeedConfig(TargetFeedContentType.Installer, "https://dotnetbuilds.blob.core.windows.net/public", FeedType.AzureStorageContainer, "storage-key"),
        };

        List<TargetFeedConfig> result = mirror.AddMirrors(feeds);

        result.Take(feeds.Length).Should().Equal(feeds);
        List<TargetFeedConfig> mirrors = result.Where(f => f.IsMirror).ToList();
        mirrors.Select(f => f.TargetURL).Should().BeEquivalentTo(
            DncengFeedsPublicFeed,
            "https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/darc-pub-dotnet-arcade-c0c0c0c0-1/nuget/v3/index.json",
            "https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/darc-pub-dotnet-arcade-c0c0c0c0-1/nuget/v3/index.json");
        // The dnceng key must never be sent to dnceng-feeds; without a dnceng-feeds key, Entra auth is used.
        mirrors.Should().OnlyContain(f => f.Token == null && f.Type == FeedType.AzDoNugetFeed);
        mirrors.Single(f => f.TargetURL == DncengFeedsPublicFeed).AssetSelection.Should().Be(AssetSelection.ShippingOnly);
        // Dynamically created feeds are created once, with the same name, in dnceng-feeds.
        createdFeeds.Should().Equal("darc-pub-dotnet-arcade-c0c0c0c0-1");
    }

    [Fact]
    public void AddMirrorsUsesDncengFeedsKeyWhenProvided()
    {
        var mirror = new DncengFeedsMirror(
            ImmutableDictionary<string, string>.Empty
                .Add("https://pkgs.dev.azure.com/dnceng", "dnceng-key")
                .Add("https://pkgs.dev.azure.com/dnceng-feeds", "dnceng-feeds-key"),
            (feedName, token) => throw new System.InvalidOperationException("No feed should be created"));

        List<TargetFeedConfig> result = mirror.AddMirrors(new[]
        {
            new TargetFeedConfig(TargetFeedContentType.Package, DncengPublicFeed, FeedType.AzDoNugetFeed, "dnceng-key"),
        });

        result.Single(f => f.IsMirror).Token.Should().Be("dnceng-feeds-key");
    }

    [Fact]
    public void AddMirrorsUsesLongestDncengFeedsKeyMatchingTheMirrorFeed()
    {
        const string toolsFeed = "https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-tools/nuget/v3/index.json";
        const string toolsMirrorFeed = "https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/dotnet-tools/nuget/v3/index.json";
        var mirror = new DncengFeedsMirror(
            ImmutableDictionary<string, string>.Empty
                .Add("https://pkgs.dev.azure.com/dnceng", "dnceng-key")
                .Add("https://pkgs.dev.azure.com/dnceng-feeds", "dnceng-feeds-key")
                .Add("https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/dotnet-tools", "dotnet-tools-key"),
            (feedName, token) => throw new System.InvalidOperationException("No feed should be created"));

        List<TargetFeedConfig> result = mirror.AddMirrors(new[]
        {
            new TargetFeedConfig(TargetFeedContentType.Package, DncengPublicFeed, FeedType.AzDoNugetFeed, "dnceng-key"),
            new TargetFeedConfig(TargetFeedContentType.Package, toolsFeed, FeedType.AzDoNugetFeed, "dnceng-key"),
        });

        result.Single(f => f.IsMirror && f.TargetURL == DncengFeedsPublicFeed).Token.Should().Be("dnceng-feeds-key");
        result.Single(f => f.IsMirror && f.TargetURL == toolsMirrorFeed).Token.Should().Be("dotnet-tools-key");
    }

    [Fact]
    public void DncengFeedsFeedsAreCreatedWithoutUpstreamSources()
    {
        var settings = new JsonSerializerSettings
        {
            ContractResolver = new CamelCasePropertyNamesContractResolver(),
            NullValueHandling = NullValueHandling.Ignore
        };

        string dncengFeedsBody = JsonConvert.SerializeObject(new AzureDevOpsArtifactFeed("darc-pub-x", "dnceng-feeds", "public"), settings);
        string dncengBody = JsonConvert.SerializeObject(new AzureDevOpsArtifactFeed("darc-pub-x", "dnceng", "public"), settings);

        dncengFeedsBody.Should().Contain("\"upstreamEnabled\":false").And.Contain("\"upstreamSources\":[]");
        dncengBody.Should().NotContain("upstream");
    }
}
