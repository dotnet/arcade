# dnceng-feeds tooling

The public Azure Artifacts feeds in `dnceng/public` are moving to the `dnceng-feeds` organization.
Each feed keeps its name. For background, dates and policy, see the
[dnceng-feeds migration FAQ](../../Documentation/dnceng-feeds-migration-faq.md).

## Mirroring an additional feed

The initial migration copied the actively used feeds. To get another `dnceng/public` feed into
`dnceng-feeds/public`:

1. Add the feed name to [additional-feeds.txt](additional-feeds.txt), with a comment that says who
   needs it.
2. Check the list: `pwsh eng/dnceng-feeds/Copy-DncengFeeds.ps1 -ValidateOnly`. Every listed feed
   must exist in `dnceng/public`.
3. Open a PR to `main` in dotnet/arcade. After it merges,
   [mirror-additional-feeds.yml](mirror-additional-feeds.yml) copies the feed and publishes a
   parity report.

## How a feed is copied

[Copy-DncengFeeds.ps1](Copy-DncengFeeds.ps1) copies each feed server-side:

1. It creates the same-named feed in `dnceng-feeds/public` with the same views, no upstream sources
   and no explicit user grants. Readers come from the project defaults.
2. It adds a temporary upstream named `migrate-dnceng` (internal,
   `azure-feed://dnceng/public/<same feed name>@Local`). This is the only upstream it ever adds.
3. It requests every package version through the target feed, which saves the package from the
   upstream. Only response headers are read.
4. It checks that both feeds have the same package versions and re-copies any gaps. Then it mirrors
   listing state, view promotions and the retention policy.
5. It removes the upstream and verifies that none remain, including when the copy fails.

Every feed in `dnceng-feeds/public` ends with no upstream sources. The copy never uses nuget.org,
npmjs, PyPI or any other feed as an upstream. Use
`pwsh eng/dnceng-feeds/Copy-DncengFeeds.ps1 -AuditUpstreams` to list upstreams in
`dnceng-feeds/public`. It fails on anything other than an in-progress `migrate-dnceng` copy
upstream.

## Identity

The pipeline signs in through an Azure service connection whose identity administers feeds in
`dnceng-feeds/public`. Identity grants in `dnceng-feeds` are made through the 1ES Permission Service
configuration, not by hand. User identities never get push rights in `dnceng-feeds`; only pipeline
identities publish there. Until the pipeline identity is granted, the migration team runs the
script.

## Updating references in a branch

To change a branch to use the `dnceng-feeds` URLs, use
[Update-DncengFeedReferences.ps1](Update-DncengFeedReferences.ps1) or the
`dnceng-feeds-references` skill in `.github/skills`.
