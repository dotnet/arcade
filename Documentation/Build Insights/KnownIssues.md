# Known issues

A known issue is a GitHub issue with a matcher for a build or test failure that is not caused by the current pull request. Build Insights checks recent and future failures for matches and links matching issues from the GitHub check and the [portal](https://build-insights.dot.net/).

## Report a known issue

1. Check the [Known Build Errors board](https://github.com/orgs/dotnet/projects/111) for an existing issue.
2. Open [Create known issue](https://build-insights.dot.net/known-issues/new). Select a failing build and choose `dotnet/dnceng` for shared infrastructure failures or the affected repository for failures specific to that repository.
3. Enter a [matcher](#write-a-matcher) and validate it against the selected build in the portal before creating the issue.

For repository-specific known issues, the repository needs the Build Insights app and the `Known Build Error` and `blocking-clean-ci` labels. See [Enable Build Insights](README.md#enable-build-insights) to onboard a repository.

To edit a matcher directly in GitHub, update the JSON block in the issue body. For an issue created outside the portal, apply the `Known Build Error` label and include a link to a failing build so others can verify the match.

## Write a matcher

Use exactly one of `ErrorMessage` or `ErrorPattern` in the JSON block:

```json
{
  "ErrorMessage": "Connection to the build agent timed out",
  "BuildRetry": false,
  "ExcludeConsoleLog": false
}
```

- `ErrorMessage` looks for the exact text as a case-sensitive substring. Pick a stable, identifying part of the failure; avoid build IDs, machine names, and machine-specific paths.
- `ErrorPattern` uses a case-insensitive, non-backtracking .NET regular expression with single-line mode enabled. Escape backslashes for JSON: for example, write `\\d+` for the regex `\d+`.
- `ExcludeConsoleLog` skips Helix console logs only. Azure DevOps logs, test error messages and stack traces can still be matched.
- `BuildRetry` can retry a build once when the failure matches on its first attempt. Set it to `true` only for transient failures that are likely to pass on retry.

### Match multiple expressions

Either matcher accepts an array. Every entry must match in the **same** log, timeline error message, test error message, or stack trace. The entries can match in any order. When searching a log, each expression must match on a single line, but the different entries can match on different lines.

```json
{
  "ErrorMessage": ["Assert.True() Failure", "Actual:   False"]
}
```

For additional matching and retry guidance, see the [Build Insights service guide](https://dev.azure.com/dnceng/internal/_git/dotnet-build-insights?path=/docs/build-insights.md) (Azure DevOps access required).
