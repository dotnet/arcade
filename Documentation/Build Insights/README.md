# Build Insights

Build Insights replaces the retired Build Analysis service. It combines Azure DevOps build and test results, Helix results, and known GitHub issues into a single **Build Insights** check for each pull request. The check groups failures, distinguishes failures also seen on the target branch, and links to the full report in the [Build Insights portal](https://build-insights.dot.net/).

## Use the check

On a pull request, select **Details** on the **Build Insights** check to see the report and links to relevant logs and test results. To find other builds with the same error, search [Build Timelines](https://build-insights.dot.net/build-timelines) in the portal.

Re-requesting the GitHub check refreshes the analysis. It does not rerun the Azure DevOps build.

## Enable Build Insights

1. Ask [.NET Engineering Services](https://github.com/dotnet/arcade/wiki/How-to-get-a-hold-of-.NET-Engineering-Services) to install the production **Build Insights** GitHub App on your repository.
2. Confirm that your pull request pipelines run in `dnceng/public` or `dnceng-public/public`.
3. Open a test pull request and verify that the check appears and its **Details** link opens the portal.

Basic analysis needs no repository configuration. See [Filter Azure DevOps pipelines](FilteringPipelines.md) to select specific pipelines.

## Override a failed check

If you have confirmed that it is safe to merge despite a failed **Build Insights** check, comment on the pull request:

```text
/bi-g <reason>
```

A reason is required. The override applies only to the current commit and is cleared when a new commit is pushed. The previous `/ba-g <reason>` command remains a compatibility alias.

## Related guides

- [Known issues](KnownIssues.md): Report a recurring build or test failure for matching.
- [Automatic build retries](BuildRetry.md): Configure retries for specific Azure DevOps pipeline failures.
- [Automatic Helix test retries](../AzureDevOps/HelixTestRetry.md): Configure test assembly retries separately from build retries.
- [Test reporting queries](../AzureDevOps/TestReportingQueries.md): Query Azure DevOps test data in Kusto.
- [Service guide](https://dev.azure.com/dnceng/internal/_git/dotnet-build-insights?path=/docs/build-insights.md) and [deployment and monitoring](https://dev.azure.com/dnceng/internal/_git/dotnet-build-insights?path=/docs/deployment.md) (Azure DevOps access required).

File bugs and feature requests **about Build Insights itself** in [dotnet/build-insights](https://github.com/dotnet/build-insights/issues) (repository access required). Use the [known issues workflow](KnownIssues.md) instead for recurring CI failures.
