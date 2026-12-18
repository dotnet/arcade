# dnceng-feeds migration FAQ

The public Azure Artifacts feeds in `dnceng/public` are moving to a new Azure DevOps organization,
`dnceng-feeds`. This page is the single reference for the move. Link here from announcements,
issues and PRs. It is updated when anything changes.

## What is changing?

The public .NET feeds (for example `dotnet-public`, `dotnet-tools`, `dotnet-eng`, `dotnet10`,
`dotnet10-transport` and the `darc-pub-*` feeds) are copied to the `public` project of the
`dnceng-feeds` organization. Each feed keeps its name and its packages. After the cutover, builds
restore from and publish to `dnceng-feeds`.

## When does it happen?

| Milestone | Date |
|-----------|------|
| Feeds copied to `dnceng-feeds` and kept in sync | In progress |
| `main` and active release branches updated to `dnceng-feeds` URLs | Before the cutover |
| Target cutover | **2027-01-15**, pending confirmation from Azure DevOps |

The cutover date is not final until Azure DevOps confirms it. This page will be updated with the
confirmed date and with any later changes.

## How do I change a feed URL?

Replace the `dnceng` organization with `dnceng-feeds`. The feed name stays the same.

| Old URL | New URL |
|---------|---------|
| `https://pkgs.dev.azure.com/dnceng/public/_packaging/<feed>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://dnceng.pkgs.visualstudio.com/public/_packaging/<feed>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://dnceng.pkgs.visualstudio.com/_packaging/<feed>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://pkgs.dev.azure.com/dnceng/9ee6d478-d288-47f7-aacc-f6e6d082ae6d/_packaging/<feed>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |

For example, the NuGet source for `dotnet-public` becomes:

```xml
<add key="dotnet-public" value="https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/dotnet-public/nuget/v3/index.json" />
```

The same applies to npm (`.../npm/registry/`), PyPI (`.../pypi/simple/`) and the other protocols.
Org-scoped feeds (`dnceng.pkgs.visualstudio.com/_packaging/<feed>`) only map to `dnceng-feeds` if a
same-named feed exists in `dnceng-feeds/public`. Internal feeds in `dnceng/internal` are not moving.

## Which branches are updated for me?

- **`main` and active release branches** of repositories that use these feeds are updated by the
  migration team.
- **Any other branch** (feature branches, old servicing branches, forks): update it yourself with
  the `dnceng-feeds-references` skill in
  [.github/skills/dnceng-feeds-references](../.github/skills/dnceng-feeds-references/SKILL.md), or
  run the script directly from the root of your repository:

  ```powershell
  pwsh <path-to-arcade>/eng/dnceng-feeds/Update-DncengFeedReferences.ps1 -WhatIf  # preview
  pwsh <path-to-arcade>/eng/dnceng-feeds/Update-DncengFeedReferences.ps1          # apply
  ```

  The script rewrites `NuGet.config`, scripts and docs, checks that each referenced feed exists in
  `dnceng-feeds`, and reports anything it could not map. It does not change publishing and never
  adds nuget.org. Files under `eng/common` come from Arcade and are updated by dependency flow.

## Can I add nuget.org or an upstream to my feeds?

No. Repositories must not add nuget.org, npmjs or any other public registry to their package
sources, and feeds in `dnceng-feeds` have no upstream sources. Every package a build restores comes
from a feed that we control.

The only exception is temporary: while a feed is copied, it has an upstream named
`migrate-dnceng` that points at the same-named feed in `dnceng/public`. It is removed as soon as the
copy is verified.

## A package from nuget.org is missing. What do I do?

Packages from nuget.org come from the `dotnet-public` feed:

```
https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/dotnet-public/nuget/v3/index.json
```

If a package or version is missing, get it into `dotnet-public` with the `dotnet-migrate-package`
pipeline. See [Mirroring packages from nuget.org to dotnet-public](MirroringPackages.md). Do not add
nuget.org as a source and do not push the package by hand.

## Can I push packages to a dnceng-feeds feed?

Not manually. Only pipeline (managed) identities can push to feeds in `dnceng-feeds`; user accounts
never get push rights there. Publishing happens through the official build and publishing
infrastructure (Arcade publishing and Maestro). Permissions in `dnceng-feeds` are managed through
the 1ES Permission Service; contact @dotnet/dnceng if a pipeline needs access.

Everyone can read the public feeds anonymously, as before.

## A feed I need is not in dnceng-feeds. How do I request it?

The initial migration copies the actively used feeds. To request another `dnceng/public` feed:

1. Open a PR to dotnet/arcade `main` that adds the feed name to
   [eng/dnceng-feeds/additional-feeds.txt](../eng/dnceng-feeds/additional-feeds.txt), with a comment
   saying who needs it.
2. After the PR merges, automation copies the feed to `dnceng-feeds/public` with the same name and
   verifies that it has the same packages.

If you cannot open a PR, file an issue in [dotnet/arcade](https://github.com/dotnet/arcade/issues)
with the feed name and the repository and branch that need it. See
[eng/dnceng-feeds/README.md](../eng/dnceng-feeds/README.md) for how the copy works.

## What happens to the old feeds?

The `dnceng/public` feeds stay available until after the cutover so existing branches keep
building. Timing for retiring them will be announced here. Do not add new references to
`dnceng/public` feeds.

## Who do I contact?

@dotnet/dnceng on GitHub, or dnceng@microsoft.com.
