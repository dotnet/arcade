# Automatic Helix test retry

Helix can rerun failed tests at the assembly level. The number of retries is configurable. This is separate from [Build Insights pipeline retries](../Build%20Insights/BuildRetry.md).

It's important to know that all the reruns happen on the same machine and that the machines are not cleaned between reruns, this has an important implication: **tests should be idempotent on the same machine.** 

Ex. if you are uploading to any fixed URLs, those need to check if that process was completed, and if copying files on the hard drive, it should be resilient to the same copy command having previously ran. 

## How to get on board
Add an `eng/test-configuration.json` file following the [Helix SDK test retry instructions](../../src/Microsoft.DotNet.Helix/Sdk/Readme.md#test-retry). The Helix SDK picks up the file automatically.

There are a couple of rules that your test should meet:
1. Using Helix
2. Using Azure Reporter - if your tests are already reported on azure this means that is all good
3. Tests should be idempotent on the same machine
4. Helix workitem exit code is zero for non-exceptional cases: normal execution, even with test failures, should return exit code 0

**NOTE**: If your tests are not using the Helix SDK, you will need to replicate parts of Helix to ensure that the `test-configuration.json` file is uploaded with the payload. 

## How to know if a test was retried
There are a couple of ways in which you can confirm if a test was rerun, we are going to divide then in failed and succeeded tests:

### Test failed

When your test failed, and you want to verify if it was retried or want to see the errors of every retry you can do the following:

1. AzDO Artifacts tab: Navigate to your Tests tab, select the test that you want to verify and then select your artifacts tab

    ![](./Resources/AzureDevOpsArtifactsTab.PNG?raw=true)

    The Artifact tab now has the necessary context to know if a test was rerun, this will be easily recognizable by two things:
    * On the title you will see `multiple executions` message 
    * `Previous executions` will be listed
   
    ![](./Resources/ArtifactsTab.png?raw=true)

1. **Looking at the logs:** In there you will notice that you have 2 console.*.log files (one for each execution), furthermore in the run_client.log, will be some lines about the rerun:
 `Test configuration for test set indicates 'RERUN', re-executing workitem...`

### Test Succeeded 

When you want to know which test succeeded after a rerun you should go to the AzDO Tests tab of your build and filter the test that "Passed on rerun".

As can be appreciated in the image below:

![](./Resources/AzureDevOpsPassedOnRerun.PNG?raw=true)
