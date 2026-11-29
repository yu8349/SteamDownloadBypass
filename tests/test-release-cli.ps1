param(
  [string]$NativePath=(Join-Path $PSScriptRoot '..\payload\SteamDownloadBypass.exe'),
  [string]$FixtureRoot=(Join-Path ([IO.Path]::GetTempPath()) ('sdb-cli-'+[guid]::NewGuid().ToString('N')))
)
$ErrorActionPreference='Stop'
$NativePath=[IO.Path]::GetFullPath($NativePath)
if((Test-Path -LiteralPath $FixtureRoot) -and @(Get-ChildItem -LiteralPath $FixtureRoot -Force).Count){throw 'FixtureRoot must be a new or empty isolated directory'}
New-Item -ItemType Directory -Path $FixtureRoot -Force|Out-Null
# Every case must be rejected before file reads, worker construction or GUI/API work.
$arguments=@('--self-test','--project input.json output.json','--verify-background-save input.json output.json','--apply-managed-ui input.json output.json','--unknown','--dir','--dir ""','--dir data extra','--dry-run extra','--dns-test --dir','--sync-managed-ui --other data','--reload --dir data extra','--setup-config input.json','--verify-uninstall-offline input.json','--probe-controller input.json','--capture-live --dir data extra','--restore-live input.json output.json','--restore-clash-ui input.json','--snapshot-live --dir','--remove-live --other data')
$results=@(foreach($argument in $arguments){
  $info=[Diagnostics.ProcessStartInfo]::new($NativePath,$argument)
  $info.WorkingDirectory=$FixtureRoot;$info.UseShellExecute=$false;$info.CreateNoWindow=$true
  $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
  $process=[Diagnostics.Process]::Start($info)
  try{
    if(-not $process.WaitForExit(10000)){$process.Kill();throw ('Invalid arguments started a persistent process: '+$argument)}
    $stdout=$process.StandardOutput.ReadToEnd();$stderr=$process.StandardError.ReadToEnd()
    $result=$stdout|ConvertFrom-Json
    if($process.ExitCode -ne 1 -or $result.error -notin @('Unsupported command or invalid argument count','Data directory must not be empty')){throw ('Unexpected argument rejection: '+$argument+' '+$stdout+' '+$stderr)}
    if(@(Get-ChildItem -LiteralPath $FixtureRoot -Force).Count){throw ('Rejected command wrote files: '+$argument)}
    [pscustomobject]@{arguments=$argument;exitCode=$process.ExitCode;error=$result.error;passed=$true}
  }finally{$process.Dispose()}
})
$report=[ordered]@{scope='Only malformed or removed arguments; no worker, API, GUI, task, routes or real configuration is accessed';nativeHash=(Get-FileHash -LiteralPath $NativePath).Hash;passed=$results.Count;cases=$results}
$json=$report|ConvertTo-Json -Depth 8
[IO.File]::WriteAllText((Join-Path $FixtureRoot 'results.json'),$json,[Text.UTF8Encoding]::new($false))
$json
