<#
.SYNOPSIS
    Rewrites dnceng public-project Azure Artifacts feed references in a git branch to the
    same-named feeds in the dnceng-feeds organization, and verifies every referenced feed exists.

.DESCRIPTION
    The public Azure Artifacts feeds of the dnceng organization are moving to the dnceng-feeds
    organization. Feed names do not change, only the organization in the URL does:

      https://pkgs.dev.azure.com/dnceng/public/_packaging/<feed>/...
        -> https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...

    Legacy and alternate spellings of the same location are mapped the same way:
      https://dnceng.pkgs.visualstudio.com/public/_packaging/<feed>/...
      https://pkgs.dev.azure.com/dnceng/9ee6d478-d288-47f7-aacc-f6e6d082ae6d/_packaging/<feed>/...
      https://dnceng.pkgs.visualstudio.com/_packaging/<feed>/...   (only when <feed> exists in dnceng-feeds)
      https://pkgs.dev.azure.com/dnceng/_packaging/<feed>/...       (only when <feed> exists in dnceng-feeds)
      https://feeds.dev.azure.com/dnceng/public/_apis/packaging/...
    Feed IDs (GUIDs) are resolved to the feed name first, because feed IDs differ between
    organizations.

    The script:
      * scans the files tracked by git in the repository (NuGet.config, scripts, YAML, docs, ...),
      * checks every referenced feed (both the old references and existing dnceng-feeds references)
        against https://feeds.dev.azure.com/dnceng-feeds/public, anonymously,
      * rewrites references whose feed exists in dnceng-feeds,
      * leaves references to feeds that do not exist in dnceng-feeds yet unchanged and reports
        them (request them in eng/dnceng-feeds/additional-feeds.txt in dotnet/arcade), and
      * never adds package sources. In particular it never adds nuget.org or any upstream.

    Lines that publish packages (nuget push, npm publish, twine upload, publishing constants) are
    reported but not changed. Changing where packages are published goes through dedicated
    reviewed PRs, not this script.

    Files under eng/common are skipped by default because they are owned by dotnet/arcade and
    arrive through Arcade dependency flow. Use -IncludeEngCommon only in dotnet/arcade itself or on
    branches that no longer receive Arcade updates.

    See Documentation/dnceng-feeds-migration-faq.md in dotnet/arcade for the migration FAQ.

.PARAMETER RepoRoot
    Root of the git repository to update. Defaults to the repository that contains the current
    directory.

.PARAMETER WhatIf
    Report what would change without writing any files.

.PARAMETER IncludeEngCommon
    Also update files under eng/common.

.PARAMETER Exclude
    Additional wildcard patterns (matched against repo-relative paths with forward slashes) to skip.

.PARAMETER RewriteUnverified
    Also rewrite references to public-project feeds that do not exist in dnceng-feeds yet. Restores
    from such feeds fail until the feed is mirrored, so only use this when the feed is about to be
    copied.

.EXAMPLE
    pwsh eng/dnceng-feeds/Update-DncengFeedReferences.ps1 -WhatIf

.EXAMPLE
    pwsh eng/dnceng-feeds/Update-DncengFeedReferences.ps1 -RepoRoot C:\src\runtime
#>
[CmdletBinding()]
param(
    [string] $RepoRoot,
    [switch] $WhatIf,
    [switch] $IncludeEngCommon,
    [string[]] $Exclude = @(),
    [switch] $RewriteUnverified
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$TargetOrg = 'dnceng-feeds'
$TargetProject = 'public'
$SourcePublicProjectId = '9ee6d478-d288-47f7-aacc-f6e6d082ae6d'
$GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

# Each rule matches the prefix up to and including the feed name (and optional @view).
# Kind 'project' references are in the dnceng public project; 'org' references are organization-scoped
# feeds, which are rewritten only when a same-named feed exists in dnceng-feeds/public.
$feedChars = '[^/@\s"''<>;,\]\[]+'
$rules = @(
    @{ Kind = 'project'; Host = 'pkgs';  Regex = "(?i)https?://pkgs\.dev\.azure\.com/dnceng/(?:public|$SourcePublicProjectId)/_packaging/(?<feed>$feedChars)(?<view>@[^/\s""'<>;]+)?" },
    @{ Kind = 'project'; Host = 'pkgs';  Regex = "(?i)https?://dnceng\.pkgs\.visualstudio\.com/(?:public|$SourcePublicProjectId)/_packaging/(?<feed>$feedChars)(?<view>@[^/\s""'<>;]+)?" },
    @{ Kind = 'org';     Host = 'pkgs';  Regex = "(?i)https?://dnceng\.pkgs\.visualstudio\.com/_packaging/(?<feed>$feedChars)(?<view>@[^/\s""'<>;]+)?" },
    @{ Kind = 'org';     Host = 'pkgs';  Regex = "(?i)https?://pkgs\.dev\.azure\.com/dnceng/_packaging/(?<feed>$feedChars)(?<view>@[^/\s""'<>;]+)?" },
    @{ Kind = 'project'; Host = 'feeds'; Regex = "(?i)https?://(?:feeds\.dev\.azure\.com/dnceng|dnceng\.feeds\.visualstudio\.com)/(?:public|$SourcePublicProjectId)/_apis/packaging/feeds/(?<feed>$feedChars)" },
    @{ Kind = 'project'; Host = 'pkgs';  Regex = "(?i)https?://pkgs\.dev\.azure\.com/dnceng/(?:public|$SourcePublicProjectId)/_apis/packaging/feeds/(?<feed>$feedChars)" }
)
$existingTargetRegex = "(?i)https?://pkgs\.dev\.azure\.com/dnceng-feeds/public/_packaging/(?<feed>$feedChars)"
$publishLineRegex = '(?i)(nuget(\.exe)?\s+push|dotnet\s+nuget\s+push|npm\s+publish|twine\s+upload|PublishingConstants|PushToAzureDevOpsArtifacts|NuGetCommand@\d[^\n]*push)'

$defaultExcludes = @('*/Microsoft.DotNet.Build.Tasks.Feed/*')
if (-not $IncludeEngCommon) { $defaultExcludes += 'eng/common/*' }
$allExcludes = @($defaultExcludes + $Exclude)

if (-not $RepoRoot) {
    $RepoRoot = (& git rev-parse --show-toplevel 2>$null)
    if (-not $RepoRoot) { throw 'Not inside a git repository. Pass -RepoRoot.' }
}
$RepoRoot = (Resolve-Path $RepoRoot).Path

$feedExistsCache = @{}
function Test-TargetFeed([string] $feed) {
    $key = $feed.ToLowerInvariant()
    if ($feedExistsCache.ContainsKey($key)) { return $feedExistsCache[$key] }
    $url = "https://feeds.dev.azure.com/$TargetOrg/$TargetProject/_apis/packaging/feeds/$([Uri]::EscapeDataString($feed))?api-version=7.1"
    $exists = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop
            $exists = $response.StatusCode -eq 200
            break
        }
        catch {
            $status = 0
            if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            if ($status -eq 404 -or $status -eq 401 -or $status -eq 403 -or ($status -ge 300 -and $status -lt 400)) { $exists = $false; break }
            if ($attempt -eq 3) { throw "Could not check feed '$feed' in $TargetOrg ($url): $($_.Exception.Message)" }
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
    $feedExistsCache[$key] = $exists
    return $exists
}

$feedNameCache = @{}
function Resolve-SourceFeedName([string] $feed) {
    if ($feed -notmatch $GuidPattern) { return $feed }
    $key = $feed.ToLowerInvariant()
    if ($feedNameCache.ContainsKey($key)) { return $feedNameCache[$key] }
    $name = $null
    try {
        $j = Invoke-RestMethod -Uri "https://feeds.dev.azure.com/dnceng/$SourcePublicProjectId/_apis/packaging/feeds/$feed`?api-version=7.1" -UseBasicParsing
        $name = $j.name
    }
    catch { $name = $null }
    $feedNameCache[$key] = $name
    return $name
}

function Get-NewPrefix($rule, [string] $feedName, [string] $view) {
    if ($rule.Host -eq 'feeds') { return "https://feeds.dev.azure.com/$TargetOrg/$TargetProject/_apis/packaging/feeds/$feedName" }
    if ($rule.Regex -like '*_apis/packaging*') { return "https://pkgs.dev.azure.com/$TargetOrg/$TargetProject/_apis/packaging/feeds/$feedName" }
    return "https://pkgs.dev.azure.com/$TargetOrg/$TargetProject/_packaging/$feedName$view"
}

function Test-Excluded([string] $relativePath) {
    foreach ($pattern in $allExcludes) { if ($relativePath -like $pattern) { return $true } }
    return $false
}

# Only tracked text files that mention dnceng can contain a feed reference.
$files = & git -C $RepoRoot grep -z -l -I -i -e dnceng
if ($LASTEXITCODE -gt 1) { throw "git grep failed in $RepoRoot" }
$files = ($files -join '') -split "`0" | Where-Object { $_ }

$changedFiles = New-Object System.Collections.Generic.List[string]
$rewritten = New-Object System.Collections.Generic.List[object]
$notMigrated = New-Object System.Collections.Generic.List[object]
$skippedPublish = New-Object System.Collections.Generic.List[object]
$skippedOrgScoped = New-Object System.Collections.Generic.List[object]
$unresolved = New-Object System.Collections.Generic.List[object]
$templated = New-Object System.Collections.Generic.List[object]
$missingTargets = New-Object System.Collections.Generic.List[object]
$excludedHits = New-Object System.Collections.Generic.List[string]
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

foreach ($relativePath in $files) {
    $fullPath = Join-Path $RepoRoot $relativePath
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { continue }
    $bytes = [System.IO.File]::ReadAllBytes($fullPath)
    if ($bytes.Length -eq 0) { continue }
    $probe = [Math]::Min($bytes.Length, 8000)
    if ([Array]::IndexOf($bytes, [byte]0, 0, $probe) -ge 0) { continue }
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }
    if ($text -notmatch '(?i)dnceng') { continue }

    if (Test-Excluded $relativePath) {
        foreach ($rule in $rules) { if ($text -match $rule.Regex) { $excludedHits.Add($relativePath); break } }
        continue
    }

    $lines = [regex]::Split($text, '(?<=\n)')
    $fileChanged = $false
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        if ($line -notmatch '(?i)dnceng') { continue }

        foreach ($m in [regex]::Matches($line, $existingTargetRegex)) {
            $feed = $m.Groups['feed'].Value
            if ($feed -notmatch '[\$\{%]' -and -not (Test-TargetFeed $feed)) { $missingTargets.Add([pscustomobject]@{ File = $relativePath; Line = $i + 1; Feed = $feed; Url = $m.Value }) }
        }

        $isPublishLine = $line -match $publishLineRegex
        foreach ($rule in $rules) {
            $line = [regex]::Replace($line, $rule.Regex, {
                param($match)
                $feedToken = $match.Groups['feed'].Value
                $view = if ($match.Groups['view'].Success) { $match.Groups['view'].Value } else { '' }
                $location = [pscustomobject]@{ File = $relativePath; Line = $i + 1; Feed = $feedToken; Url = $match.Value }
                if ($isPublishLine) { $skippedPublish.Add($location); return $match.Value }
                $feedName = Resolve-SourceFeedName $feedToken
                if (-not $feedName) { $unresolved.Add($location); return $match.Value }
                $location.Feed = $feedName
                if ($feedName -match '[\$\{%]') {
                    if ($rule.Kind -eq 'org') { $skippedOrgScoped.Add($location); return $match.Value }
                    $templated.Add($location)
                    return (Get-NewPrefix $rule $feedName $view)
                }
                $exists = Test-TargetFeed $feedName
                if ($rule.Kind -eq 'org' -and -not $exists) { $skippedOrgScoped.Add($location); return $match.Value }
                if (-not $exists -and -not $RewriteUnverified) { $notMigrated.Add($location); return $match.Value }
                if (-not $exists) { $missingTargets.Add($location) }
                $rewritten.Add($location)
                return (Get-NewPrefix $rule $feedName $view)
            })
        }
        if ($line -ne $lines[$i]) { $lines[$i] = $line; $fileChanged = $true }
    }

    if ($fileChanged) {
        $changedFiles.Add($relativePath)
        if (-not $WhatIf) {
            $newText = $lines -join ''
            $encoding = if ($hasBom) { New-Object System.Text.UTF8Encoding($true) } else { $utf8NoBom }
            [System.IO.File]::WriteAllText($fullPath, $newText, $encoding)
        }
    }
}

function Write-Section([string] $title, [System.Collections.IList] $items, [string] $color = 'Yellow') {
    if ($items.Count -eq 0) { return }
    Write-Host ''
    Write-Host $title -ForegroundColor $color
    foreach ($item in $items) { Write-Host ("  {0}:{1}  {2}  ({3})" -f $item.File, $item.Line, $item.Feed, $item.Url) }
}

$verb = if ($WhatIf) { 'Would rewrite' } else { 'Rewrote' }
Write-Host "$verb $($rewritten.Count) reference(s) in $($changedFiles.Count) file(s) under $RepoRoot."
foreach ($f in $changedFiles) { Write-Host "  $f" }

Write-Section 'Not changed: feed does not exist in dnceng-feeds yet. Request it in eng/dnceng-feeds/additional-feeds.txt in dotnet/arcade (see the FAQ), then run this script again:' $notMigrated 'Red'
Write-Section 'Referenced dnceng-feeds feeds that do not exist:' $missingTargets 'Red'
Write-Section 'Not changed: feed ID could not be resolved to a feed name in dnceng/public:' $unresolved 'Red'
Write-Section 'Rewritten without verification: the feed name is a variable or placeholder. Check the values it can take:' $templated
Write-Section 'Not changed: package publishing line. Publishing changes go through dedicated reviewed PRs:' $skippedPublish
Write-Section 'Not changed: organization-scoped dnceng feed with no dnceng-feeds counterpart (usually an internal feed):' $skippedOrgScoped 'DarkGray'
if ($excludedHits.Count -gt 0) {
    Write-Host ''
    Write-Host 'Skipped excluded files that reference dnceng feeds (eng/common is updated by Arcade dependency flow; use -IncludeEngCommon to override):' -ForegroundColor DarkGray
    $excludedHits | Sort-Object -Unique | ForEach-Object { Write-Host "  $_" }
}

$feedsReferenced = @($rewritten | ForEach-Object { $_.Feed } | Sort-Object -Unique)
if ($feedsReferenced.Count -gt 0) {
    Write-Host ''
    Write-Host "Verified in ${TargetOrg}: $($feedsReferenced -join ', ')"
}

if ($notMigrated.Count -gt 0 -or $missingTargets.Count -gt 0 -or $unresolved.Count -gt 0) { exit 1 }
exit 0
