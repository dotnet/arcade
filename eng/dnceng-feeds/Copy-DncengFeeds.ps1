<#
.SYNOPSIS
    Copies dnceng/public Azure Artifacts feeds to same-named feeds in dnceng-feeds/public and
    verifies parity.

.DESCRIPTION
    Used for feeds listed in eng/dnceng-feeds/additional-feeds.txt (feeds that were not part of the
    initial dnceng-feeds migration) and for re-verifying copied feeds. For each feed the script:

      1. Reads the source feed in dnceng/public: settings, views, retention policy and all package
         versions (NuGet, npm and PyPI).
      2. Creates the same-named feed in dnceng-feeds/public if it does not exist, with the same views
         and no upstream sources. Explicit non-reader grants that feed creation gives the calling
         user are removed, because user identities never get push rights in dnceng-feeds. Readers
         come from the public project defaults.
      3. Adds the TEMPORARY copy upstream "migrate-dnceng" (internal, location
         azure-feed://dnceng/public/<same feed name>@Local). This is the only upstream the script ever
         adds. It never points at nuget.org, npmjs, PyPI or any other feed.
      4. Copies every version server-side: an authenticated GET of each package file through the
         target feed makes Azure Artifacts save it from the upstream. Only the response headers are
         read, so no package content is downloaded to the machine.
      5. Checks parity (same set of package versions) and re-copies gaps, then mirrors listing state,
         view promotions and the retention policy.
      6. Removes the upstream (upstreamSources empty, upstreamEnabled false) and verifies that the
         feed has no upstream sources left. This also runs when the copy fails.

    The script is idempotent; re-running it copies only what is missing and re-verifies parity.

    Requirements: PowerShell 7.2+, Azure CLI signed in (az login, or AzureCLI@2 in a pipeline) as an
    identity that can create and administer feeds in dnceng-feeds/public. Grants for pipeline
    identities in dnceng-feeds are made through the 1ES Permission Service, not by hand.

.PARAMETER Feed
    Feed names to copy. Defaults to the feeds in -ListFile.

.PARAMETER ListFile
    List of feeds to mirror, one feed name per line. Text after '#' is a comment.

.PARAMETER ValidateOnly
    Check the list without changing anything: every listed feed must exist in dnceng/public. Reports
    which feeds already exist in dnceng-feeds. Uses anonymous requests, so no sign-in is needed.

.PARAMETER AuditUpstreams
    List every upstream source on feeds in dnceng-feeds/public. Fails if any upstream is not the
    temporary migrate-dnceng copy upstream pointing at the same-named dnceng/public feed. Temporary
    copy upstreams are listed so they can be removed once their copy is verified.

.PARAMETER ThrottleLimit
    Number of package versions copied in parallel.

.PARAMETER OutputDirectory
    Where to write the per-feed parity reports. Defaults to artifacts/log/dnceng-feeds under the
    repository root.

.EXAMPLE
    pwsh eng/dnceng-feeds/Copy-DncengFeeds.ps1 -ValidateOnly

.EXAMPLE
    pwsh eng/dnceng-feeds/Copy-DncengFeeds.ps1 -Feed dotnet-libraries
#>
#Requires -Version 7.2
[CmdletBinding()]
param(
    [string[]] $Feed,
    [string] $ListFile = (Join-Path $PSScriptRoot 'additional-feeds.txt'),
    [switch] $ValidateOnly,
    [switch] $AuditUpstreams,
    [ValidateRange(1, 256)] [int] $ThrottleLimit = 32,
    [string] $OutputDirectory = (Join-Path $PSScriptRoot '..' '..' 'artifacts' 'log' 'dnceng-feeds')
)

Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

$SourceOrg = 'dnceng'
$TargetOrg = 'dnceng-feeds'
$Project = 'public'
$SourceCollectionId = 'b55de4ed-4b5a-4215-a8e4-0a0a5f71e7d8'
$SourceProjectId = '9ee6d478-d288-47f7-aacc-f6e6d082ae6d'
$UpstreamName = 'migrate-dnceng'
$UpstreamProtocols = @{ NuGet = 'nuget'; Npm = 'npm'; PyPI = 'pypi' }
$AzureDevOpsResource = '499b84ac-1321-427f-aa17-267ca6975798'

function Get-FeedsApi([string] $org) { "https://feeds.dev.azure.com/$org/$Project/_apis/packaging/feeds" }
function Get-PkgsApi([string] $org) { "https://pkgs.dev.azure.com/$org/$Project/_apis/packaging/feeds" }

$script:token = $null
$script:tokenExpires = [DateTimeOffset]::MinValue
function Get-Token {
    if ($script:tokenExpires - [DateTimeOffset]::UtcNow -gt [TimeSpan]::FromMinutes(10)) { return $script:token }
    $json = az account get-access-token --resource $AzureDevOpsResource -o json
    if ($LASTEXITCODE -ne 0) { throw 'az account get-access-token failed. Sign in with az login.' }
    $t = $json | ConvertFrom-Json
    $script:token = $t.accessToken
    $script:tokenExpires = [DateTimeOffset]::FromUnixTimeSeconds([long]$t.expires_on)
    return $script:token
}

function Invoke-Api {
    param([string] $Method = 'GET', [string] $Uri, $Body, [switch] $Anonymous, [int[]] $AllowStatus = @())
    for ($attempt = 1; ; $attempt++) {
        $params = @{ Method = $Method; Uri = $Uri; SkipHttpErrorCheck = $true; StatusCodeVariable = 'status' }
        if (-not $Anonymous) { $params.Headers = @{ Authorization = "Bearer $(Get-Token)" } }
        if ($null -ne $Body) { $params.Body = (ConvertTo-Json -InputObject $Body -Depth 20 -Compress); $params.ContentType = 'application/json' }
        $response = Invoke-RestMethod @params
        if (($status -ge 200 -and $status -lt 300) -or $AllowStatus -contains $status) {
            return [pscustomobject]@{ Status = $status; Body = $response }
        }
        if (($status -eq 429 -or $status -ge 500) -and $attempt -lt 6) { Start-Sleep -Seconds ([Math]::Min(60, 5 * $attempt)); continue }
        $text = if ($response -is [string]) { $response } else { $response | ConvertTo-Json -Depth 5 -Compress }
        if ($text.Length -gt 500) { $text = $text.Substring(0, 500) }
        throw "$Method $Uri failed with HTTP ${status}: $text"
    }
}

function Get-FeedOrNull([string] $org, [string] $name, [switch] $Anonymous) {
    $r = Invoke-Api -Uri "$(Get-FeedsApi $org)/$([Uri]::EscapeDataString($name))?api-version=7.1" -Anonymous:$Anonymous -AllowStatus 404
    if ($r.Status -eq 404) { return $null }
    return $r.Body
}

function Get-PackageVersions([string] $org, [string] $feedId) {
    $all = [System.Collections.Generic.List[object]]::new()
    for ($skip = 0; ; $skip += 1000) {
        $page = (Invoke-Api -Uri "$(Get-FeedsApi $org)/$feedId/packages?includeAllVersions=true&`$top=1000&`$skip=$skip&api-version=7.1").Body.value
        foreach ($p in $page) {
            $norm = if ($p.normalizedName) { $p.normalizedName } else { $p.name }
            foreach ($v in $p.versions) {
                $ver = if ($v.normalizedVersion) { $v.normalizedVersion } else { $v.version }
                $all.Add([pscustomobject]@{
                    Protocol = $p.protocolType; Name = $p.name; NormName = $norm; Version = $ver
                    Listed = if ($null -ne $v.isListed) { [bool]$v.isListed } else { $true }
                    Views = @($v.views | ForEach-Object { $_.name })
                    Key = "$($p.protocolType)|$norm|$ver".ToLowerInvariant()
                })
            }
        }
        if (@($page).Count -lt 1000) { break }
    }
    return $all
}

function Read-FeedList([string] $path) {
    if (-not (Test-Path $path)) { throw "Feed list not found: $path" }
    $names = foreach ($line in Get-Content $path) {
        $name = ($line -replace '#.*$', '').Trim()
        if ($name) { $name }
    }
    $dupes = $names | Group-Object | Where-Object Count -gt 1
    if ($dupes) { throw "Duplicate feed names in ${path}: $($dupes.Name -join ', ')" }
    foreach ($n in $names) { if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "Invalid feed name '$n' in $path" } }
    return @($names)
}

function Get-UpstreamCount([string] $targetId) {
    $f = (Invoke-Api -Uri "$(Get-FeedsApi $TargetOrg)/$targetId`?api-version=7.1").Body
    return @($f.upstreamSources).Count
}

function Remove-Upstreams([string] $feedName, [string] $targetId) {
    Invoke-Api -Method PATCH -Uri "$(Get-FeedsApi $TargetOrg)/$targetId`?api-version=7.1" -Body @{ upstreamEnabled = $false; upstreamSources = @() } | Out-Null
    $n = Get-UpstreamCount $targetId
    if ($n -ne 0) { throw "Feed $feedName still has $n upstream source(s) after removal." }
    Write-Host "  [$feedName] upstream sources removed; feed has 0 upstreams."
}

function Get-IngestUrl([string] $feedName, $v) {
    $b = "https://pkgs.dev.azure.com/$TargetOrg/$Project/_packaging/$feedName"
    switch ($v.Protocol) {
        'NuGet' {
            $id = [Uri]::EscapeDataString($v.NormName.ToLowerInvariant()); $ver = [Uri]::EscapeDataString($v.Version.ToLowerInvariant())
            return "$b/nuget/v3/flat2/$id/$ver/$id.$ver.nupkg"
        }
        'Npm' {
            $bare = if ($v.Name.Contains('/')) { $v.Name.Substring($v.Name.IndexOf('/') + 1) } else { $v.Name }
            return "$b/npm/registry/$($v.Name)/-/$bare-$($v.Version).tgz"
        }
        default { return $null }
    }
}

# GETs each URL through the target feed and reads only the response headers. Returns failed URLs.
function Invoke-HeaderOnlyGets([string[]] $urls) {
    $failed = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
    for ($start = 0; $start -lt $urls.Count; $start += 1000) {
        $chunk = $urls[$start..([Math]::Min($start + 999, $urls.Count - 1))]
        $tok = Get-Token
        $chunk | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            $bag = $using:failed
            $client = [System.Net.Http.HttpClient]::new(); $client.Timeout = [TimeSpan]::FromMinutes(10)
            $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $using:tok)
            $ok = $false
            try {
                for ($a = 1; $a -le 6 -and -not $ok; $a++) {
                    try {
                        $r = $client.GetAsync($_, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                        $code = [int]$r.StatusCode
                        $retryAfter = $r.Headers.RetryAfter
                        $r.Dispose()
                        if ($code -eq 200) { $ok = $true; break }
                        if ($code -in 400, 401, 403, 410) { break }
                        $delay = if ($retryAfter -and $retryAfter.Delta) { $retryAfter.Delta.TotalSeconds } else { [Math]::Min(60, 3 * $a * $a) }
                        Start-Sleep -Seconds $delay
                    }
                    catch { Start-Sleep -Seconds (3 * $a) }
                }
            }
            finally { $client.Dispose() }
            if (-not $ok) { $bag.Add($_) }
        }
        Write-Host "    copied $([Math]::Min($start + 1000, $urls.Count))/$($urls.Count) (failed so far: $($failed.Count))"
    }
    return @($failed)
}

function Copy-Versions([string] $feedName, $versions) {
    $urls = @($versions | Where-Object { $_.Protocol -in 'NuGet', 'Npm' } | ForEach-Object { Get-IngestUrl $feedName $_ })
    $failed = if ($urls.Count -gt 0) { Invoke-HeaderOnlyGets $urls } else { @() }

    # PyPI file names cannot be derived from name and version: read the target's simple index (served
    # through the upstream) and GET each file.
    $pypi = @($versions | Where-Object Protocol -eq 'PyPI' | ForEach-Object NormName | Sort-Object -Unique)
    $pypiUrls = foreach ($name in $pypi) {
        $index = Invoke-Api -Uri "https://pkgs.dev.azure.com/$TargetOrg/$Project/_packaging/$feedName/pypi/simple/$name/" -AllowStatus 404
        if ($index.Status -ne 200) { Write-Warning "  [$feedName] PyPI index for $name returned HTTP $($index.Status)"; continue }
        foreach ($m in [regex]::Matches([string]$index.Body, 'href="([^"#]+)')) { [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value) }
    }
    if (@($pypiUrls).Count -gt 0) { $failed += Invoke-HeaderOnlyGets @($pypiUrls) }
    return @($failed)
}

function Get-VersionApi([string] $targetId, $v) {
    $b = "$(Get-PkgsApi $TargetOrg)/$targetId"
    switch ($v.Protocol) {
        'NuGet' { "$b/nuget/packages/$([Uri]::EscapeDataString($v.Name))/versions/$([Uri]::EscapeDataString($v.Version))?api-version=7.1-preview.1" }
        'Npm' { "$b/npm/packages/$($v.Name)/versions/$([Uri]::EscapeDataString($v.Version))?api-version=7.1-preview.1" }
        'PyPI' { "$b/pypi/packages/$([Uri]::EscapeDataString($v.NormName))/versions/$([Uri]::EscapeDataString($v.Version))?api-version=7.1-preview.1" }
        default { $null }
    }
}

function Copy-Feed([string] $feedName) {
    Write-Host "[$feedName] reading source feed in $SourceOrg/$Project"
    $src = Get-FeedOrNull $SourceOrg $feedName
    if (-not $src) { throw "Feed '$feedName' does not exist in $SourceOrg/$Project." }
    $srcViews = @((Invoke-Api -Uri "$(Get-FeedsApi $SourceOrg)/$($src.id)/views?api-version=7.1").Body.value)
    $retention = Invoke-Api -Uri "$(Get-FeedsApi $SourceOrg)/$($src.id)/retentionpolicies?api-version=7.1" -AllowStatus 404
    $srcVersions = Get-PackageVersions $SourceOrg $src.id
    $protocols = @($srcVersions | ForEach-Object Protocol | Sort-Object -Unique)
    $unsupported = @($srcVersions | Where-Object { -not $UpstreamProtocols.ContainsKey($_.Protocol) })
    Write-Host "[$feedName] source: $($srcVersions.Count) versions, protocols: $($protocols -join ', ')"
    if ($unsupported.Count -gt 0) { Write-Warning "[$feedName] $($unsupported.Count) versions use protocols that cannot be copied through an upstream: $(($unsupported.Protocol | Sort-Object -Unique) -join ', ')" }

    $tgt = Get-FeedOrNull $TargetOrg $feedName
    if (-not $tgt) {
        Write-Host "[$feedName] creating $TargetOrg/$Project/$feedName (no upstream sources)"
        $body = @{ name = $feedName; description = [string]$src.description; hideDeletedPackageVersions = [bool]$src.hideDeletedPackageVersions; upstreamEnabled = $false; upstreamSources = @() }
        $tgt = (Invoke-Api -Method POST -Uri "$(Get-FeedsApi $TargetOrg)?api-version=7.1" -Body $body).Body
    }
    $targetId = $tgt.id

    # Same views as the source.
    $tViews = @((Invoke-Api -Uri "$(Get-FeedsApi $TargetOrg)/$targetId/views?api-version=7.1").Body.value)
    foreach ($sv in $srcViews | Where-Object type -ne 'implicit') {
        $existing = $tViews | Where-Object name -eq $sv.name
        if (-not $existing) {
            Invoke-Api -Method POST -Uri "$(Get-FeedsApi $TargetOrg)/$targetId/views?api-version=7.1" -Body @{ name = $sv.name; type = $sv.type; visibility = $sv.visibility } | Out-Null
        }
        elseif ($sv.visibility -and $existing.visibility -ne $sv.visibility) {
            Invoke-Api -Method PATCH -Uri "$(Get-FeedsApi $TargetOrg)/$targetId/views/$($existing.id)?api-version=7.1" -Body @{ visibility = $sv.visibility } | Out-Null
        }
    }

    # Feed creation makes the creator an explicit administrator. User identities must not hold push
    # rights in dnceng-feeds, so remove explicit non-reader grants to users.
    $perms = @((Invoke-Api -Uri "$(Get-FeedsApi $TargetOrg)/$targetId/permissions?api-version=7.1&includeIds=true").Body.value)
    $userGrants = @($perms | Where-Object {
        -not $_.isInheritedRole -and $_.identityDescriptor -like 'Microsoft.IdentityModel.Claims.ClaimsIdentity;*@*' -and $_.role -notin 'reader', 'none'
    })
    if ($userGrants.Count -gt 0) {
        Invoke-Api -Method PATCH -Uri "$(Get-FeedsApi $TargetOrg)/$targetId/permissions?api-version=7.1" -Body @($userGrants | ForEach-Object { @{ identityDescriptor = $_.identityDescriptor; role = 'none' } }) | Out-Null
        Write-Host "[$feedName] removed explicit user grants: $(($userGrants | ForEach-Object { "$($_.displayName):$($_.role)" }) -join ', ')"
    }

    $existingUpstreams = @($tgt.upstreamSources)
    $foreign = @($existingUpstreams | Where-Object { $_.name -ne $UpstreamName })
    if ($foreign.Count -gt 0) { Write-Warning "[$feedName] target has non-migration upstream sources ($(($foreign.name) -join ', ')); they will be removed." }

    $tgtVersions = Get-PackageVersions $TargetOrg $targetId
    $tKeys = [System.Collections.Generic.HashSet[string]]::new([string[]]@($tgtVersions | ForEach-Object Key))
    $missing = @($srcVersions | Where-Object { $UpstreamProtocols.ContainsKey($_.Protocol) -and -not $tKeys.Contains($_.Key) })
    $upstreamAdded = $false
    try {
        if ($missing.Count -gt 0) {
            $localView = $srcViews | Where-Object { $_.type -eq 'implicit' -or $_.name -eq 'Local' } | Select-Object -First 1
            $upstreams = @($protocols | Where-Object { $UpstreamProtocols.ContainsKey($_) } | ForEach-Object {
                @{
                    name = $UpstreamName; protocol = $UpstreamProtocols[$_]; location = "azure-feed://$SourceOrg/$Project/$feedName@Local"
                    upstreamSourceType = 'internal'; internalUpstreamCollectionId = $SourceCollectionId; internalUpstreamProjectId = $SourceProjectId
                    internalUpstreamFeedId = $src.id; internalUpstreamViewId = $localView.id
                }
            })
            Write-Host "[$feedName] adding temporary upstream '$UpstreamName' -> azure-feed://$SourceOrg/$Project/$feedName@Local"
            $upstreamAdded = $true
            Invoke-Api -Method PATCH -Uri "$(Get-FeedsApi $TargetOrg)/$targetId`?api-version=7.1" -Body @{ upstreamEnabled = $true; upstreamSources = $upstreams } | Out-Null

            # A new feed can take a few minutes to resolve on pkgs.dev.azure.com.
            $deadline = (Get-Date).AddMinutes(15)
            while ((Invoke-Api -Uri "https://pkgs.dev.azure.com/$TargetOrg/$Project/_packaging/$feedName/nuget/v3/index.json" -AllowStatus 404).Status -ne 200 -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 15 }

            for ($round = 1; $round -le 3 -and $missing.Count -gt 0; $round++) {
                Write-Host "[$feedName] copy round ${round}: $($missing.Count) versions"
                $failed = Copy-Versions $feedName $missing
                if ($failed.Count -gt 0) { Write-Warning "[$feedName] $($failed.Count) requests failed in round $round" }
                $tKeys = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-PackageVersions $TargetOrg $targetId | ForEach-Object Key))
                $missing = @($srcVersions | Where-Object { $UpstreamProtocols.ContainsKey($_.Protocol) -and -not $tKeys.Contains($_.Key) })
            }
        }
    }
    finally {
        if ($upstreamAdded -or $existingUpstreams.Count -gt 0) { Remove-Upstreams $feedName $targetId }
    }

    # Listing state and view promotions.
    $tgtVersions = Get-PackageVersions $TargetOrg $targetId
    $tMap = @{}; foreach ($t in $tgtVersions) { $tMap[$t.Key] = $t }
    $fixed = 0
    foreach ($s in $srcVersions) {
        $t = $tMap[$s.Key]; if (-not $t) { continue }
        $api = Get-VersionApi $targetId $s; if (-not $api) { continue }
        if ($s.Protocol -eq 'NuGet' -and $s.Listed -ne $t.Listed) { Invoke-Api -Method PATCH -Uri $api -Body @{ listed = $s.Listed } | Out-Null; $fixed++ }
        foreach ($view in $s.Views | Where-Object { $_ -ne 'Local' -and $t.Views -notcontains $_ }) {
            Invoke-Api -Method PATCH -Uri $api -Body @{ views = @{ op = 'add'; path = '/views/-'; value = $view } } | Out-Null; $fixed++
        }
    }
    if ($retention.Status -eq 200 -and ($null -ne $retention.Body.countLimit -or $null -ne $retention.Body.daysToKeepRecentlyDownloadedPackages)) {
        Invoke-Api -Method PUT -Uri "$(Get-FeedsApi $TargetOrg)/$targetId/retentionpolicies?api-version=7.1" -Body @{ countLimit = $retention.Body.countLimit; daysToKeepRecentlyDownloadedPackages = $retention.Body.daysToKeepRecentlyDownloadedPackages } | Out-Null
    }

    # Parity against a fresh listing of both feeds.
    $srcFinal = Get-PackageVersions $SourceOrg $src.id
    $tgtFinal = Get-PackageVersions $TargetOrg $targetId
    $sSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($srcFinal | ForEach-Object Key))
    $tSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($tgtFinal | ForEach-Object Key))
    $gap = @($srcFinal | Where-Object { -not $tSet.Contains($_.Key) })
    $extra = @($tgtFinal | Where-Object { -not $sSet.Contains($_.Key) })
    $upstreamsLeft = Get-UpstreamCount $targetId
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    $report = Join-Path $OutputDirectory "$feedName-parity.txt"
    @(
        "feed=$feedName source=$($srcFinal.Count) target=$($tgtFinal.Count) missing=$($gap.Count) extra=$($extra.Count) upstreams=$upstreamsLeft fixed=$fixed"
        $gap | ForEach-Object { "missing $($_.Protocol) $($_.Name) $($_.Version)" }
        $extra | ForEach-Object { "extra $($_.Protocol) $($_.Name) $($_.Version)" }
    ) | Set-Content $report
    $clean = $gap.Count -eq 0 -and $extra.Count -eq 0 -and $upstreamsLeft -eq 0
    $state = if ($clean) { 'PARITY CLEAN' } else { 'PARITY GAP' }
    Write-Host "[$feedName] $state source=$($srcFinal.Count) target=$($tgtFinal.Count) missing=$($gap.Count) extra=$($extra.Count) upstreams=$upstreamsLeft (report: $report)"
    return $clean
}

if ($AuditUpstreams) {
    # The only permitted upstream is the temporary copy upstream: named migrate-dnceng, internal, and
    # pointing at the same-named feed in dnceng/public. Anything else violates the no-upstreams policy.
    $all = @((Invoke-Api -Uri "$(Get-FeedsApi $TargetOrg)?api-version=7.1").Body.value)
    $sourceNames = @{}
    $temporary = 0; $violations = 0
    foreach ($f in $all) {
        foreach ($u in @($f.upstreamSources)) {
            $ok = $false
            if ($u.name -eq $UpstreamName -and $u.upstreamSourceType -eq 'internal' -and $u.internalUpstreamCollectionId -eq $SourceCollectionId -and $u.internalUpstreamProjectId -eq $SourceProjectId) {
                if (-not $sourceNames.ContainsKey($u.internalUpstreamFeedId)) {
                    $s = Invoke-Api -Uri "$(Get-FeedsApi $SourceOrg)/$($u.internalUpstreamFeedId)?api-version=7.1" -AllowStatus 404
                    $sourceNames[$u.internalUpstreamFeedId] = if ($s.Status -eq 200) { $s.Body.name } else { $null }
                }
                $ok = $sourceNames[$u.internalUpstreamFeedId] -eq $f.name
            }
            if ($ok) { $temporary++; Write-Host "  $($f.name): temporary copy upstream '$($u.name)' ($($u.protocol)); remove it once the copy is verified" }
            else { $violations++; Write-Host "  $($f.name): POLICY VIOLATION upstream '$($u.name)' ($($u.protocol)) -> $($u.location)" -ForegroundColor Red }
        }
    }
    Write-Host "$TargetOrg/$Project feeds: $($all.Count); temporary copy upstreams: $temporary; policy violations: $violations"
    if ($violations -gt 0) { exit 1 }
    exit 0
}

$feeds = if ($Feed) { @($Feed) } else { Read-FeedList $ListFile }
if ($feeds.Count -eq 0) { Write-Host 'No feeds to process.'; exit 0 }

if ($ValidateOnly) {
    $bad = 0
    foreach ($name in $feeds) {
        $s = Get-FeedOrNull $SourceOrg $name -Anonymous
        $t = Get-FeedOrNull $TargetOrg $name -Anonymous
        if (-not $s) { Write-Host "  $name : ERROR - not found in $SourceOrg/$Project" -ForegroundColor Red; $bad++; continue }
        $status = if ($t) { "exists in $TargetOrg (re-verified on the next copy run)" } else { "will be copied to $TargetOrg" }
        Write-Host "  $name : $status"
    }
    if ($bad -gt 0) { exit 1 }
    exit 0
}

$results = [ordered]@{}
foreach ($name in $feeds) {
    try { $results[$name] = Copy-Feed $name }
    catch { Write-Host "[$name] ERROR: $($_.Exception.Message)" -ForegroundColor Red; $results[$name] = $false }
}
Write-Host ''
foreach ($k in $results.Keys) { Write-Host ("{0,-50} {1}" -f $k, $(if ($results[$k]) { 'parity clean, no upstreams' } else { 'NOT CLEAN' })) }
if ($results.Values -contains $false) { exit 1 }
exit 0
