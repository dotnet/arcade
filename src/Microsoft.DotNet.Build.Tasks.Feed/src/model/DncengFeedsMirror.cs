// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Collections.Generic;
using System.Collections.Immutable;
using System.Linq;
using System.Text.RegularExpressions;
using Microsoft.Build.Framework;

namespace Microsoft.DotNet.Build.Tasks.Feed.Model;

/// <summary>
/// Adds a mirror target feed in the dnceng-feeds organization for every target feed in the
/// dnceng organization's public project. The mirror feed has the same name as the original feed:
/// https://pkgs.dev.azure.com/dnceng/public/_packaging/&lt;feed&gt;/... is mirrored to
/// https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/&lt;feed&gt;/...
/// Legacy https://dnceng.pkgs.visualstudio.com/public/_packaging/&lt;feed&gt;/... URLs are mirrored the same way.
/// </summary>
public class DncengFeedsMirror
{
    private const string PublicProject = "public";

    private static readonly Regex DncengPublicFeedRegex = new Regex(
        $@"^https://pkgs\.dev\.azure\.com/{PublishingConstants.DncengOrganization}/{PublicProject}/_packaging/(?<feed>[^/]+)/nuget/v3/index\.json$",
        RegexOptions.IgnoreCase);

    private readonly ImmutableDictionary<string, string> _feedKeys;
    private readonly Func<string, string, string> _ensureMirrorFeedExists;
    private readonly Dictionary<string, string> _createdMirrorFeeds = new(StringComparer.OrdinalIgnoreCase);

    /// <param name="feedKeys">Feed keys by URL prefix. Only a prefix for the dnceng-feeds organization is used for mirrors.</param>
    /// <param name="ensureMirrorFeedExists">
    /// Creates (or reuses) a feed with the given name in the dnceng-feeds public project using the given token
    /// (null for Entra authentication) and returns its URL. Throws if the feed cannot be created.
    /// </param>
    public DncengFeedsMirror(ImmutableDictionary<string, string> feedKeys, Func<string, string, string> ensureMirrorFeedExists)
    {
        _feedKeys = feedKeys ?? ImmutableDictionary<string, string>.Empty;
        _ensureMirrorFeedExists = ensureMirrorFeedExists ?? throw new ArgumentNullException(nameof(ensureMirrorFeedExists));
    }

    public DncengFeedsMirror(ITaskItem[] feedKeys, IBuildEngine buildEngine)
        : this(ToFeedKeys(feedKeys), (feedName, token) => CreateMirrorFeed(buildEngine, feedName, token))
    {
    }

    /// <summary>
    /// Returns the URL of the same-named feed in the dnceng-feeds organization, or null if
    /// <paramref name="feedUrl"/> is not a feed in the dnceng organization's public project.
    /// </summary>
    public static string GetMirrorFeedUrl(string feedUrl)
    {
        string feedName = GetDncengPublicFeedName(feedUrl);
        return feedName == null ? null : GetDncengFeedsFeedUrl(feedName);
    }

    /// <summary>
    /// Returns the given target feeds followed by a mirror feed config for each dnceng public AzDO feed.
    /// Isolated (dynamically created, e.g. darc-pub-*) feeds are created in dnceng-feeds with the same name.
    /// Static feeds must already exist in dnceng-feeds.
    /// </summary>
    public List<TargetFeedConfig> AddMirrors(IEnumerable<TargetFeedConfig> feedConfigs)
    {
        var result = new List<TargetFeedConfig>();
        var mirrors = new List<TargetFeedConfig>();

        foreach (var feedConfig in feedConfigs)
        {
            result.Add(feedConfig);

            if (feedConfig.Type != FeedType.AzDoNugetFeed || feedConfig.IsMirror)
            {
                continue;
            }

            string feedName = GetDncengPublicFeedName(feedConfig.TargetURL);
            if (feedName == null)
            {
                continue;
            }

            // Same-named feeds are reused, so the mirror URL is known before isolated feeds are created.
            string token = GetMirrorFeedKey(GetDncengFeedsFeedUrl(feedName));
            string mirrorUrl = feedConfig.Isolated
                ? EnsureMirrorFeedExists(feedName, token)
                : GetDncengFeedsFeedUrl(feedName);

            mirrors.Add(new TargetFeedConfig(
                feedConfig.ContentType,
                mirrorUrl,
                FeedType.AzDoNugetFeed,
                token,
                feedConfig.LatestLinkShortUrlPrefixes,
                feedConfig.AkaMSCreateLinkPatterns,
                feedConfig.AkaMSDoNotCreateLinkPatterns,
                feedConfig.AssetSelection,
                feedConfig.Isolated,
                feedConfig.Internal,
                feedConfig.AllowOverwrite,
                feedConfig.SymbolPublishVisibility,
                feedConfig.Flatten,
                isMirror: true));
        }

        result.AddRange(mirrors);
        return result.Distinct().ToList();
    }

    private string EnsureMirrorFeedExists(string feedName, string token)
    {
        if (!_createdMirrorFeeds.TryGetValue(feedName, out string url))
        {
            url = _ensureMirrorFeedExists(feedName, token);
            _createdMirrorFeeds[feedName] = url;
        }

        return url;
    }

    private string GetMirrorFeedKey(string mirrorUrl)
    {
        // Use the longest key that is a prefix of the mirror feed URL, but only keys for the dnceng-feeds
        // organization itself. A plain prefix match would let a "https://pkgs.dev.azure.com/dnceng" key
        // apply to "https://pkgs.dev.azure.com/dnceng-feeds".
        string orgUrl = $"https://pkgs.dev.azure.com/{PublishingConstants.DncengFeedsOrganization}";
        string key = _feedKeys
            .Where(kv => kv.Key.TrimEnd('/').Equals(orgUrl, StringComparison.OrdinalIgnoreCase)
                || (kv.Key.StartsWith(orgUrl + "/", StringComparison.OrdinalIgnoreCase)
                    && mirrorUrl.StartsWith(kv.Key, StringComparison.OrdinalIgnoreCase)))
            .OrderByDescending(kv => kv.Key.Length)
            .Select(kv => kv.Value)
            .FirstOrDefault()?.Trim();

        return string.IsNullOrEmpty(key) ? null : key;
    }

    private static string GetDncengPublicFeedName(string feedUrl)
    {
        if (string.IsNullOrEmpty(feedUrl))
        {
            return null;
        }

        Match match = DncengPublicFeedRegex.Match(PublishingConstants.NormalizeAzDoFeedUrl(feedUrl));
        return match.Success ? match.Groups["feed"].Value : null;
    }

    private static string GetDncengFeedsFeedUrl(string feedName) =>
        $"https://pkgs.dev.azure.com/{PublishingConstants.DncengFeedsOrganization}/{PublicProject}/_packaging/{feedName}/nuget/v3/index.json";

    private static ImmutableDictionary<string, string> ToFeedKeys(ITaskItem[] feedKeys) =>
        (feedKeys ?? Array.Empty<ITaskItem>()).ToImmutableDictionary(i => i.ItemSpec, i => i.GetMetadata("Key"));

    private static string CreateMirrorFeed(IBuildEngine buildEngine, string feedName, string token)
    {
        var createFeedTask = new CreateAzureDevOpsFeed()
        {
            BuildEngine = buildEngine,
            AzureDevOpsOrg = PublishingConstants.DncengFeedsOrganization,
            AzureDevOpsProject = PublicProject,
            AzureDevOpsPersonalAccessToken = token,
            FeedName = feedName,
            ReuseExistingFeed = true,
        };

        if (!createFeedTask.Execute())
        {
            throw new Exception($"Problems creating the mirror feed '{feedName}' in Azure DevOps organization '{PublishingConstants.DncengFeedsOrganization}'.");
        }

        return createFeedTask.TargetFeedURL;
    }
}
