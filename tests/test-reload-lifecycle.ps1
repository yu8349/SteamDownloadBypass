param(
  [string]$Manager=(Join-Path $PSScriptRoot '..\payload\Manage.ps1'),
  [string]$FixtureRoot=(Join-Path ([IO.Path]::GetTempPath()) ('sdb-reload-fixtures-'+[guid]::NewGuid().ToString('N')))
)
$ErrorActionPreference='Stop'
$utf8=[Text.UTF8Encoding]::new($false)
$hash=(Get-FileHash -LiteralPath $Manager).Hash
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($Manager,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Manager parse failed'}
$definitions=@($ast.EndBlock.Statements|Where-Object {$_ -is [Management.Automation.Language.FunctionDefinitionAst]})
$functions=($definitions|ForEach-Object {$_.Extent.Text}) -join [Environment]::NewLine
if((Test-Path -LiteralPath $FixtureRoot) -and (-not (Test-Path -LiteralPath $FixtureRoot -PathType Container) -or @(Get-ChildItem -LiteralPath $FixtureRoot -Force).Count)){throw 'FixtureRoot must be a new or empty isolated directory'}
New-Item -ItemType Directory -Path $FixtureRoot -Force|Out-Null
$results=@()
foreach($mode in @('success','dns-warning','native-failure','long-native-failure','outer-timeout','start-failure','logging-failure','rotation','rollback-success','rollback-failure')){
  $data=Join-Path $FixtureRoot $mode;New-Item -ItemType Directory -Path $data|Out-Null
  $outcome=& {
    param($functions,$mode,$data)
    . ([scriptblock]::Create($functions))
    $script:reloadMode=$mode;$script:runCalls=[Collections.Generic.List[object]]::new()
    function Run([string]$exe,[string[]]$arguments,[int]$timeout=45000,$execution=$null){
      $script:runCalls.Add(@{arguments=@($arguments);timeout=$timeout})
      if($arguments.Count -ne 3 -or $arguments[0] -ne '--reload' -or $arguments[1] -ne '--dir'){throw 'Unexpected native action in reload fixture'}
      $detail=[ordered]@{exitCode=0;timedOut=$false;timeoutMs=$timeout;elapsedMs=8648;stdout='native original output';stderr='原始诊断';error=$null}
      if($null -ne $execution){$execution.Value=$detail}
      if($script:reloadMode -in @('native-failure','long-native-failure','logging-failure','rollback-success','rollback-failure')){
        $detail.exitCode=1;$detail.error='fixture configs-response timeout phase=read elapsedMs=120000'
        if($script:reloadMode -eq 'long-native-failure'){$detail.error+=('z'*20000)}
        if($script:reloadMode -eq 'rollback-success' -and $script:runCalls.Count -eq 2){$detail.exitCode=0;return '{"reloaded":true,"configurationApplied":true,"dnsFlushed":true}'}
        throw $detail.error
      }
      if($script:reloadMode -eq 'outer-timeout'){$detail.timedOut=$true;$detail.exitCode=-1;throw 'fixture outer timeout 150000 ms'}
      if($script:reloadMode -eq 'start-failure'){$detail.exitCode=$null;throw 'fixture failed to start native process'}
      if($script:reloadMode -eq 'dns-warning'){return '{"reloaded":true,"configurationApplied":true,"dnsFlushed":false,"warning":"DNS flush did not finish"}'}
      return '{"reloaded":true,"configurationApplied":true,"dnsFlushed":true}'
    }
    function Check([bool]$ok,[string]$message){if(-not $ok){throw $message}}
    if($mode -eq 'logging-failure'){New-Item -ItemType Directory -Path (Join-Path $data 'lifecycle-latest.json')|Out-Null}
    if($mode -eq 'rotation'){[IO.File]::WriteAllText((Join-Path $data 'lifecycle-events.log'),('x'*524200),$utf8)}
    $failed=$false;$message='';$errorObject=$null;$value=$null
    try{$value=Reload 'inert-native.exe' $data 'Install' 'apply-installation'}catch{$failed=$true;$message=$_.Exception.Message;$errorObject=$_.Exception}
    $expectedFailure=$mode -in @('native-failure','long-native-failure','outer-timeout','start-failure','logging-failure','rollback-success','rollback-failure')
    Check ($failed -eq $expectedFailure) ('Unexpected reload outcome: '+$mode)
    Check ($script:runCalls.Count -eq 1) 'Reload automatically retried the native configuration PUT'
    Check ($script:runCalls[0].timeout -eq 150000) 'Reload did not use the 150 second outer deadline'
    if($failed){
      Check ($errorObject.Data['LifecycleFailure'] -eq $true) 'Reload failure did not retain a structured failure marker'
      Check ($message.Contains('fixture ') -and $message.Contains('ms') -and $message.Contains('lifecycle-failure.json')) 'Error lost the original cause, elapsed time or log location'
      Check ($message.IndexOf('lifecycle-failure.json') -lt $message.IndexOf('fixture ')) 'The diagnostic location appears after a potentially truncated error'
      if($mode -eq 'long-native-failure'){Check ($message.Length -lt 1024) 'Long native error can hide the diagnostic path in the installer message'}
      if($mode -eq 'logging-failure'){
        Check ($message.Contains('configs-response timeout') -and $message.Contains('诊断记录写入失败')) 'Logging failure replaced the primary reload error'
      }else{
        $saved=Get-Content -LiteralPath (Join-Path $data 'lifecycle-failure.json') -Raw -Encoding UTF8|ConvertFrom-Json
        Check ($saved.action -eq 'Install' -and $saved.phase -eq 'apply-installation' -and $saved.event -eq 'reload-failed') 'Failure phase/action was lost'
        Check ($saved.error.Contains('fixture ') -and $saved.execution.stderr -eq '原始诊断') 'Failure record lost the original process details'
        if($mode -in @('native-failure','rollback-success','rollback-failure')){Check ($saved.execution.exitCode -eq 1 -and $saved.execution.stdout -eq 'native original output' -and $saved.error.Contains('phase=read')) 'Native failure exit code, stdout or exact error phase was lost'}
        if($mode -eq 'outer-timeout'){Check ($saved.execution.timedOut -eq $true) 'Outer timeout was not recorded'}
      }
    }else{
      Check ($value.event -eq 'reload-completed' -and $value.nativeResult.configurationApplied -eq $true) 'Successful native result was not preserved'
      if($mode -eq 'dns-warning'){Check ($value.nativeResult.dnsFlushed -eq $false -and $value.nativeResult.warning) 'Optional DNS warning became failure or was lost'}
    }
    if($mode -like 'rollback-*'){
      $primary=[IO.File]::ReadAllText((Join-Path $data 'lifecycle-failure.json'))
      $rollbackFailed=$false
      try{$null=Reload 'inert-native.exe' $data 'InstallRollback' 'restore-installation'}catch{$rollbackFailed=$true}
      Check ($rollbackFailed -eq ($mode -eq 'rollback-failure')) 'Unexpected rollback outcome'
      Check ([IO.File]::ReadAllText((Join-Path $data 'lifecycle-failure.json')) -eq $primary) 'Rollback overwrote the original installation failure'
      Check ($script:runCalls.Count -eq 2) 'Rollback issued an unexpected retry'
      if($rollbackFailed){Check (Test-Path -LiteralPath (Join-Path $data 'lifecycle-rollback-failure.json')) 'Rollback failure was not separately recorded'}
    }
    if($mode -eq 'rotation'){
      Check (Test-Path -LiteralPath (Join-Path $data 'lifecycle-events.log.1')) 'Lifecycle events did not rotate'
      Check ((Get-Item -LiteralPath (Join-Path $data 'lifecycle-events.log')).Length -le 524288) 'Current lifecycle events exceeded the size cap'
    }
    if($mode -ne 'logging-failure'){
      $events=@(Get-Content -LiteralPath (Join-Path $data 'lifecycle-events.log')|ForEach-Object {$_|ConvertFrom-Json})
      Check ($events.Count -ge 2 -and $events[0].event -eq 'reload-started') 'Lifecycle events did not retain attempt ordering'
    }
    [pscustomobject]@{mode=$mode;passed=$true;expectedFailure=$failed;nativeCalls=$script:runCalls.Count}
  } $functions $mode $data
  $results+=@($outcome)
}
if((Get-FileHash -LiteralPath $Manager).Hash -ne $hash){throw 'Manager changed while testing; discard this report'}
$report=@{passed=$results.Count;managerHash=$hash;fixtureRoot=$FixtureRoot;cases=$results;scope='Only production functions are loaded. Native execution is mocked. No real core, GUI, task, routes, registry or installation is accessed.'}
[IO.File]::WriteAllText((Join-Path $FixtureRoot 'report.json'),($report|ConvertTo-Json -Depth 8),$utf8)
$report|ConvertTo-Json -Depth 8
