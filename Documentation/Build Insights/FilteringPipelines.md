# Filter Azure DevOps pipelines

Build Insights analyzes all supported pull request pipelines by default. To analyze only selected pipelines, add `eng/build-analysis-configuration.json` to each target branch that needs a filter. The configuration filename has not changed.

```json
{
  "PipelinesToAnalyze": [
    {
      "PipelineId": 123,
      "PipelineName": "Optional display name"
    }
  ]
}
```

Set `PipelineId` to the `definitionId` from the Azure DevOps pipeline URL. `PipelineName` is optional.

Unlisted pipelines appear as **Excluded from Analysis** in the Build Insights check and do not block it. A pull request whose pipelines are all excluded passes the check.

After a configuration change, allow up to an hour for it to take effect. Use **Sync state** in the [Build Insights portal](https://build-insights.dot.net/) to apply the updated configuration immediately or to revalidate builds that were previously excluded.
