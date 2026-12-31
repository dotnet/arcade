# Automatic build retries

Build Insights can retry failed Azure DevOps builds that match a retry rule. For transient failures already tracked by a [known issue](KnownIssues.md#write-a-matcher), set `BuildRetry` on the issue instead of adding a pipeline rule.

## Configure a pipeline

1. [Enable Build Insights](README.md#enable-build-insights) for your repository.
2. Create `build-configuration.json` in a directory such as `eng/BuildConfiguration`.
3. Publish that directory as a [pipeline artifact](https://learn.microsoft.com/azure/devops/pipelines/artifacts/pipeline-artifacts) named `BuildConfiguration`. Make sure it is published on runs that can fail and need a retry.

   ```yaml
   - task: PublishPipelineArtifact@1
     condition: and(succeededOrFailed(), eq(variables['System.JobAttempt'], '1'))
     inputs:
       targetPath: $(System.DefaultWorkingDirectory)/eng/BuildConfiguration
       artifactName: BuildConfiguration
   ```

If your pipeline already publishes `BuildConfiguration`, update the JSON it includes instead of adding another publish step.

## Build configuration file structure

`RetryCountLimit` defaults to `0` and is capped at `10`. Setting it to `1` allows one retry after the original run. Build Insights retries a completed failed build if at least one rule matches and the limit has not been reached.

| Rule | Matches |
| --- | --- |
| `RetryByErrors` | An `ErrorRegex` matches an error on a failed Azure DevOps timeline record. |
| `RetryByPipeline` | A named job, stage, or job within a stage fails. Names can be the Azure DevOps timeline record name or identifier. |
| `RetryByErrorsInPipeline` | An `ErrorRegex` matches an error in a specified job, stage, or job within a stage. |
| `RetryByAnyError` | Any build failure. Defaults to `false`; prefer a narrower rule. |

This example shows the job and stage selectors. Include only the rules that are appropriate for your pipeline.

```json
{
  "RetryCountLimit": 1,
  "RetryByErrors": [
    { "ErrorRegex": "Connection to the build agent timed out" }
  ],
  "RetryByPipeline": {
    "RetryJobs": [{ "JobName": "Build" }],
    "RetryStages": [{ "StageName": "Restore" }],
    "RetryJobsInStage": [{ "StageName": "Test", "JobsNames": ["Linux"] }]
  },
  "RetryByErrorsInPipeline": {
    "ErrorInPipelineByStage": [
      { "StageName": "Restore", "ErrorRegex": ".*timed out" }
    ],
    "ErrorInPipelineByJobs": [
      { "JobsNames": ["Build"], "ErrorRegex": ".*timed out" }
    ],
    "ErrorInPipelineByJobsInStage": [
      { "StageName": "Test", "JobsNames": ["Linux"], "ErrorRegex": ".*timed out" }
    ]
  }
}
```
