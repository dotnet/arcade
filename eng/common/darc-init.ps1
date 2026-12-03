param (
    $darcVersion = $null,
    $versionEndpoint = 'https://maestro.dot.net/api/assets/darc-version?api-version=2020-02-20',
    $verbosity = 'minimal',
    $toolpath = $null,
    $framework = $null
)

. $PSScriptRoot\tools.ps1

function InstallDarcCli ($darcVersion, $toolpath, $framework) {
  $darcCliPackageName = 'microsoft.dotnet.darc'

  $dotnetRoot = InitializeDotNetCli -install:$true
  $dotnet = "$dotnetRoot\dotnet.exe"
  $toolList = & "$dotnet" tool list -g

  if ($toolList -like "*$darcCliPackageName*") {
    & "$dotnet" tool uninstall $darcCliPackageName -g
  }

  # If the user didn't explicitly specify the darc version,
  # query the Maestro API for the correct version of darc to install.
  if (-not $darcVersion) {
    $darcVersion = $(Invoke-WebRequest -Uri $versionEndpoint -UseBasicParsing).Content
  }

  $arcadeServicesSource = 'https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-eng/nuget/v3/index.json'

  Write-Host "Installing Darc CLI version $darcVersion..."
  Write-Host 'You may need to restart your command window if this is the first dotnet tool you have installed.'
  $installArguments = @('tool', 'install', $darcCliPackageName, '--version', $darcVersion, '--source', $arcadeServicesSource, '-v', $verbosity)
  if ($framework) {
    $installArguments += @('--framework', $framework)
  }
  if (-not $toolpath) {
    $installArguments += '-g'
  }else {
    $installArguments += @('--tool-path', $toolpath)
  }

  Write-Host "'$dotnet' $($installArguments -join ' ')"
  & "$dotnet" @installArguments
  if ($LASTEXITCODE -ne 0) {
    throw "Darc CLI installation failed with exit code $LASTEXITCODE."
  }
}

try {
  InstallDarcCli $darcVersion $toolpath $framework
}
catch {
  Write-Host $_.ScriptStackTrace
  Write-PipelineTelemetryError -Category 'Darc' -Message $_
  ExitWithExitCode 1
}