---
name: dnceng-feeds-references
description: "Update a branch's dnceng public Azure Artifacts feed references (NuGet.config, scripts, YAML, docs) to the same-named feeds in the dnceng-feeds organization, and verify that every referenced feed exists there. Use when asked to move a repo or branch to dnceng-feeds, fix feed URLs after the dnceng-feeds migration, or when restore fails because a dnceng/public feed moved. Never adds nuget.org or any upstream."
---

# Move dnceng feed references to dnceng-feeds

The public Azure Artifacts feeds of the `dnceng` organization (`dnceng/public`) are moving to the
`dnceng-feeds` organization. Feed names stay the same; only the organization in the URL changes.
The single reference for the migration is the FAQ:
[Documentation/dnceng-feeds-migration-faq.md](https://github.com/dotnet/arcade/blob/main/Documentation/dnceng-feeds-migration-faq.md).

## URL mapping

| Old | New |
|---|---|
| `https://pkgs.dev.azure.com/dnceng/public/_packaging/<feed>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://dnceng.pkgs.visualstudio.com/public/_packaging/<feed>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://pkgs.dev.azure.com/dnceng/9ee6d478-d288-47f7-aacc-f6e6d082ae6d/_packaging/<feed or feed ID>/...` | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://dnceng.pkgs.visualstudio.com/_packaging/<feed>/...` (when `<feed>` exists in dnceng-feeds) | `https://pkgs.dev.azure.com/dnceng-feeds/public/_packaging/<feed>/...` |
| `https://feeds.dev.azure.com/dnceng/public/_apis/packaging/feeds/<feed>` | `https://feeds.dev.azure.com/dnceng-feeds/public/_apis/packaging/feeds/<feed>` |

Feed IDs (GUIDs) differ between organizations, so references by feed ID become references by feed name.

## Rules

- Change only the organization in the URL. Keep feed names, `@view` suffixes, NuGet.config keys and
  package source mappings as they are.
- **Never add nuget.org**, any other public registry, or any new package source. dnceng-feeds feeds
  have no upstream sources. If a package from nuget.org is missing, it must be added to
  `dotnet-public` through the `dotnet-migrate-package` pipeline (see
  [MirroringPackages.md](https://github.com/dotnet/arcade/blob/main/Documentation/MirroringPackages.md)).
- Do not change where packages are **published** (`nuget push`, `npm publish`, `twine upload`,
  publishing constants, release pipelines). Publishing changes are made in dedicated, reviewed PRs.
  The script reports these lines and leaves them alone.
- Do not edit `eng/common` in repos other than dotnet/arcade. It arrives through Arcade dependency
  flow. The script skips it unless `-IncludeEngCommon` is passed.
- Organization-scoped dnceng feeds (`dnceng.pkgs.visualstudio.com/_packaging/<feed>` or
  `pkgs.dev.azure.com/dnceng/_packaging/<feed>`) are usually internal feeds. They are rewritten only
  when a same-named feed exists in dnceng-feeds/public.
- Do not reference a feed that does not exist in dnceng-feeds. If one is missing, request it (see
  below) and leave the reference unchanged for now.

## Steps

1. Check out the branch to update in the target repository and start from a clean working tree.
2. Get the script. In dotnet/arcade it is `eng/dnceng-feeds/Update-DncengFeedReferences.ps1`. In any
   other repository, download it into the `.git` directory so it is not committed:

   ```powershell
   $script = Join-Path (git rev-parse --absolute-git-dir) 'Update-DncengFeedReferences.ps1'
   Invoke-WebRequest https://raw.githubusercontent.com/dotnet/arcade/main/eng/dnceng-feeds/Update-DncengFeedReferences.ps1 -OutFile $script
   ```

3. Preview the changes from the repository root:

   ```powershell
   pwsh $script -WhatIf
   ```

4. Apply them:

   ```powershell
   pwsh $script
   ```

   The script exits with code 1 when a referenced feed does not exist in dnceng-feeds or a feed ID
   cannot be resolved. Those references are left unchanged.
5. Review the output:
   - **Not changed: feed does not exist in dnceng-feeds yet**: add the feed name to
     [eng/dnceng-feeds/additional-feeds.txt](https://github.com/dotnet/arcade/blob/main/eng/dnceng-feeds/additional-feeds.txt)
     in a PR to dotnet/arcade (or open an issue in dotnet/arcade). After the feed is mirrored, run the
     script again.
   - **Rewritten without verification**: the feed name is a variable or placeholder (for example
     `$(Feed)` or `{version}`). Check that every value it can take exists in dnceng-feeds.
   - **Package publishing line**: leave it. Publishing moves in dedicated PRs.
   - **Organization-scoped dnceng feed**: usually an internal feed that is not moving. Leave it.
6. Review `git diff`. Confirm that only URLs changed and that no package source was added or removed.
7. Restore or build the repository to confirm restore works against dnceng-feeds.
8. Commit with a message such as `Move dnceng public feed references to dnceng-feeds` and link the
   FAQ in the PR description.
