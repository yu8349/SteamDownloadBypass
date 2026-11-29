param(
  [Parameter(Mandatory=$true)][string]$NativePath,
  [string]$Manager='',
  [string]$FixtureRoot=(Join-Path ([IO.Path]::GetTempPath()) ('sdb-uninstall-modes-'+[guid]::NewGuid().ToString('N')))
)
$ErrorActionPreference='Stop'
if(-not $Manager){$Manager=Join-Path $PSScriptRoot '..\payload\Manage.ps1'}
$utf8=[Text.UTF8Encoding]::new($false)
$managerHash=(Get-FileHash -LiteralPath $Manager).Hash
$nativeHash=(Get-FileHash -LiteralPath $NativePath).Hash
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($Manager,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Manager source does not parse'}
$functions=(@($ast.EndBlock.Statements|Where-Object {$_ -is [Management.Automation.Language.FunctionDefinitionAst]})|ForEach-Object {$_.Extent.Text}) -join "`r`n"
$branches=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$Action -eq ''Uninstall'''},$true))
if($branches.Count -ne 1 -or ([regex]::Matches($branches[0].Extent.Text,';exit 0')).Count -ne 1){throw 'Cannot isolate one uninstall branch'}
$branch=$branches[0].Extent.Text.Replace(';exit 0',';return')
if((Test-Path -LiteralPath $FixtureRoot) -and (-not (Test-Path -LiteralPath $FixtureRoot -PathType Container) -or @(Get-ChildItem -LiteralPath $FixtureRoot -Force).Count)){throw 'FixtureRoot must be a new or empty isolated directory'}
New-Item -ItemType Directory -Path $FixtureRoot -Force|Out-Null
function Check([bool]$ok,[string]$message){if(-not $ok){throw $message}}
function Write-Json([string]$file,$value){[IO.File]::WriteAllText($file,($value|ConvertTo-Json -Depth 40),$utf8)}
function Project([string]$verb,[string]$inputFile,[string]$outputFile){
  if($verb -notin @('--setup-config','--remove-config')){throw 'Only pure projection commands are allowed in this fixture'}
  $p=[Diagnostics.Process]::new()
  try{
    $p.StartInfo=[Diagnostics.ProcessStartInfo]::new();$p.StartInfo.FileName=$NativePath;$p.StartInfo.Arguments='"'+$verb+'" "'+$inputFile+'" "'+$outputFile+'"'
    $p.StartInfo.UseShellExecute=$false;$p.StartInfo.CreateNoWindow=$true;$p.StartInfo.RedirectStandardOutput=$true;$p.StartInfo.RedirectStandardError=$true
    if(-not $p.Start()){throw 'Projection did not start'}
    $o=$p.StandardOutput.ReadToEndAsync();$e=$p.StandardError.ReadToEndAsync()
    if(-not $p.WaitForExit(15000)){try{$p.Kill()}catch{};throw 'Projection timed out'}
    if($p.ExitCode){throw ('Projection failed: '+$o.GetAwaiter().GetResult()+$e.GetAwaiter().GetResult())}
  }finally{$p.Dispose()}
}
$owner=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$other='S-1-5-21-100-200-300-400'
$results=@()
# The process reader and owner lookup are both replaced before calling the real
# detection functions. No live processes are enumerated or stopped by this test.
foreach($scenario in @('empty','client-foreground','client-tray','client-minimized','client-lightweight','other-user-client','own-core','profile-core','system-core','online-system-core','other-user-core','query-error','owner-error','owner-invalid','unexpected-name','creation-missing','creation-null','creation-blank','creation-invalid','creation-minimum','creation-maximum')){
  $outcome=& {
    param($functions,$scenario,$owner,$other)
    . ([scriptblock]::Create($functions))
    $script:scenario=$scenario;$script:owner=$owner;$script:other=$other
    function Get-CimInstance {param($ClassName,$Filter,$OperationTimeoutSec,$ErrorAction)
      if($ClassName -ne 'Win32_Process' -or $OperationTimeoutSec -ne 5 -or $Filter.Contains('clash-verge-service')){throw 'Unsafe process query'}
      if($script:scenario -eq 'query-error'){throw 'fixture CIM unavailable'}
      $p=@{Name='clash-verge.exe';ProcessId=123;CreationDate=[datetime]'2026-01-01';CommandLine='fixture';TestOwner=$script:owner}
      switch($script:scenario){
        'empty' {return}
        'other-user-client' {$p.TestOwner=$script:other}
        'own-core' {$p.Name='verge-mihomo.exe'}
        'profile-core' {$p.Name='mihomo.exe';$p.TestOwner=$script:other;$p.CommandLine='mihomo.exe -d "X:\fixture-clash"'}
        'system-core' {$p.Name='mihomo.exe';$p.TestOwner='S-1-5-18'}
        'online-system-core' {[pscustomobject]$p;$p=@{Name='mihomo.exe';ProcessId=234;CreationDate=[datetime]'2026-01-01';CommandLine='service core';TestOwner='S-1-5-18'}}
        'other-user-core' {$p.Name='clash-meta.exe';$p.TestOwner=$script:other}
        'unexpected-name' {$p.Name='clash-verge-service.exe'}
        'creation-missing' {$p.Remove('CreationDate')}
        'creation-null' {$p.CreationDate=$null}
        'creation-blank' {$p.CreationDate=' '}
        'creation-invalid' {$p.CreationDate='not-a-date'}
        'creation-minimum' {$p.CreationDate=[DateTime]::MinValue}
        'creation-maximum' {$p.CreationDate=[DateTime]::MaxValue}
      }
      [pscustomobject]$p
    }
    function Invoke-CimMethod {param($InputObject,$MethodName,$OperationTimeoutSec,$ErrorAction)
      if($MethodName -ne 'GetOwnerSid'){throw 'Unexpected CIM method'}
      if($script:scenario -eq 'owner-error'){throw 'fixture ownership denied'}
      if($script:scenario -eq 'owner-invalid'){return [pscustomobject]@{ReturnValue=2;Sid=$null}}
      [pscustomobject]@{ReturnValue=0;Sid=$InputObject.TestOwner}
    }
    $failed=$false;$errorText='';$value=$null
    try{$value=Get-ClashUninstallState ([pscustomobject]@{ownerSid=$owner;base='X:\fixture-clash'})}catch{$failed=$true;$errorText=$_.Exception.Message}
    [pscustomobject]@{failed=$failed;error=$errorText;mode=$value.mode}
  } $functions $scenario $owner $other
  $shouldFail=$scenario -in @('own-core','profile-core','system-core','query-error','owner-error','owner-invalid','unexpected-name','creation-missing','creation-null','creation-blank','creation-invalid','creation-minimum','creation-maximum')
  Check ($outcome.failed -eq $shouldFail) ('Process detection outcome mismatch: '+$scenario+' '+$outcome.error)
  if($scenario.StartsWith('creation-')){Check ($outcome.error.Contains('创建时间') -and $outcome.error.Contains('已保留恢复资料')) ('Creation identity failure omitted its reason: '+$scenario)}
  if(-not $shouldFail){$expected=if($scenario -in @('empty','other-user-client','other-user-core')){'offline'}else{'online'};Check ($outcome.mode -eq $expected) ('Wrong process mode: '+$scenario)}
  $results+=@([pscustomobject]@{case=('process-'+$scenario);passed=$true;expectedFailure=$outcome.failed;error=$outcome.error})
}
# Exercise the actual 4.2.0 cooperative-stop implementation separately. Only
# fixture stop/control JSON is written; every task/process operation is mocked.
foreach($scenario in @('empty','cooperative-worker','cooperative-helper','missing-control','invalid-role','mismatched-pid','timeout','unknown-version','legacy-4.1-worker','legacy-4.1-helper','legacy-4.1-idle','cooperative-old-4.1','cooperative-4.0.4')){
  $stopRoot=Join-Path $FixtureRoot ('stop-'+$scenario);New-Item -ItemType Directory -Path $stopRoot|Out-Null
  $outcome=& {
    param($functions,$scenario,$stopRoot,$owner)
    . ([scriptblock]::Create($functions))
    $script:scenario=$scenario;$script:polls=0;$script:disabled=$false;$script:forced=$false;$script:legacyStopped=$false
    $r=[pscustomobject]@{version='4.2.0';dataRoot=$stopRoot;executable=(Join-Path $stopRoot 'SteamDownloadBypass.exe');taskName='Fixture-Cooperative-Stop';ownerSid=$owner;instanceId='01234567-89ab-cdef-0123-456789abcdef'}
    if($scenario -eq 'unknown-version'){$r.version='9.9.9'}
    if($scenario.StartsWith('legacy-4.1') -or $scenario -eq 'cooperative-old-4.1'){$r.version='4.1.0'}
    if($scenario -eq 'cooperative-4.0.4'){$r.version='4.0.4'}
    if($scenario -notin @('empty','missing-control','unknown-version') -and -not $scenario.StartsWith('legacy-4.1')){Save (Join-Path $stopRoot 'worker-control.json') @{protocol=1;pid=11;instanceId=$r.instanceId}}
    function Get-ScheduledTask {param($TaskName,$ErrorAction);[pscustomobject]@{Actions=@([pscustomobject]@{Execute=$r.executable;Arguments=('--dir "'+$r.dataRoot+'"')})}}
    function Disable-ScheduledTask {param($TaskName,$ErrorAction);$script:disabled=$true}
    function Get-OwnedProcesses($record){
      $script:polls++
      if($script:legacyStopped -or $script:scenario -in @('empty','legacy-4.1-idle') -or ($script:polls -gt 1 -and $script:scenario -in @('cooperative-worker','cooperative-helper','cooperative-old-4.1','cooperative-4.0.4'))){return}
      $role=if($script:scenario -in @('cooperative-helper','legacy-4.1-helper')){'helper'}elseif($script:scenario -eq 'invalid-role'){'other'}else{'worker'}
      [pscustomobject]@{ProcessId=if($script:scenario -eq 'mismatched-pid'){22}else{11};Role=$role}
    }
    function Stop-ScheduledTask {if($script:scenario -notin @('legacy-4.1-worker','legacy-4.1-idle')){throw 'Unexpected legacy forced task stop'}}
    function Stop-Process {param($Id,[switch]$Force,$ErrorAction);$script:forced=$true;if($script:scenario -ne 'legacy-4.1-worker' -or $Id -ne 11){throw 'Unexpected forced process stop'};$script:legacyStopped=$true}
    function Wait-Process {param($Id,$Timeout,$ErrorAction);if($Id -ne 11){throw 'Unexpected wait PID'}}
    function Wait-StopPoll {}
    function Stop-ElapsedMilliseconds([long]$started){if($script:scenario -eq 'timeout'){100000}else{0}}
    $failed=$false;$errorText=''
    try{Stop-OwnedTask $r -Disable}catch{$failed=$true;$errorText=$_.Exception.Message}
    [pscustomobject]@{failed=$failed;error=$errorText;disabled=$script:disabled;forced=$script:forced;marker=(Test-Path -LiteralPath (Join-Path $stopRoot 'stop.request'))}
  } $functions $scenario $stopRoot $owner
  $expectedFailure=$scenario -in @('missing-control','invalid-role','mismatched-pid','timeout','unknown-version','legacy-4.1-helper')
  Check ($outcome.failed -eq $expectedFailure -and ($outcome.forced -eq ($scenario -eq 'legacy-4.1-worker'))) ('Cooperative stop failed or used force: '+$scenario+' '+$outcome.error)
  if($scenario -ne 'unknown-version'){Check ($outcome.disabled -and $outcome.marker) ('Cooperative stop omitted owned-task disable or stop marker: '+$scenario)}
  $results+=@([pscustomobject]@{case=('stop-'+$scenario);passed=$true;expectedFailure=$outcome.failed;error=$outcome.error})
}
$cases=@('online-success','online-reload-fails','online-preflight-fails','online-gui-fails','online-invalid-focus','online-verify-string','offline-success','offline-no-pipe','offline-stop-fails','offline-detect-fails','offline-validator-missing','offline-verify-fails','offline-verify-string','offline-final-verify-fails','offline-task-fails','offline-concurrent-edit','offline-switch-after-stop','offline-switch-before-release','offline-switch-before-write','offline-switch-before-task','offline-switch-before-data','offline-switch-after-backups','online-restart-before-release','offline-log-fails')
foreach($case in $cases){
  $caseRoot=Join-Path $FixtureRoot $case;$install=Join-Path $caseRoot 'install';$data=Join-Path $install 'data';$base=Join-Path $caseRoot 'clash';$profile=Join-Path $base 'profiles'
  foreach($dir in @($data,$profile)){New-Item -ItemType Directory -Path $dir -Force|Out-Null}
  $id='01234567-89ab-cdef-0123-456789abcdef'
  $baseline=@{script="function main(c) { c.keep='original'; return c; }`n";base="mode: rule`ntun:`n  route-exclude-address:`n  - 192.0.2.1/32`n";live="mode: rule`ntun:`n  enable: true`n  route-exclude-address:`n  - 192.0.2.2/32`ndns:`n  fake-ip-filter:`n  - keep.example`nrules:`n- MATCH,DIRECT`n"}
  Write-Json (Join-Path $caseRoot 'setup-input.json') @{inputs=$baseline;domains=@('+.cdn.example');instanceId=$id}
  Project '--setup-config' (Join-Path $caseRoot 'setup-input.json') (Join-Path $caseRoot 'setup-output.json')
  $setup=Get-Content -LiteralPath (Join-Path $caseRoot 'setup-output.json') -Raw -Encoding UTF8|ConvertFrom-Json
  $current=@{script=($setup.script+"// later user comment`n");base="mode: rule`ntun:`n  route-exclude-address:`n  - 192.0.2.1/32`n  - 198.51.100.8/32`n  - 198.51.100.4/32`n  - 198.51.100.9/32`n  - 192.0.2.149/32`nuser-setting: true`n";live="mode: rule`ntun:`n  enable: true`n  route-exclude-address:`n  - 192.0.2.2/32`n  - 198.51.100.8/32`n  - 198.51.100.4/32`n  - 198.51.100.9/32`n  - 192.0.2.150/32`ndns:`n  fake-ip-filter:`n  - keep.example`n  - +.cdn.example`n  - old.example`n  - later-user.example`nrules:`n- MATCH,DIRECT`n"}
  [IO.File]::WriteAllText((Join-Path $profile 'Script.js'),$current.script,$utf8);[IO.File]::WriteAllText((Join-Path $base 'config.yaml'),$current.base,$utf8);[IO.File]::WriteAllText((Join-Path $base 'clash-verge.yaml'),$current.live,$utf8)
  # These executables are inert text. Only Project executes the explicitly
  # supplied native helper and its side-effect-free setup/remove commands.
  $record=@{productId='5bcfb496-8858-4c0d-bc14-e09bc7fb7985';version='4.2.0';ownerSid=$owner;instanceId=$id;installRoot=$install;dataRoot=$data;base=$base;taskName=('Fixture-'+$case);executable=(Join-Path $install 'SteamDownloadBypass.exe')}
  [IO.File]::WriteAllText($record.executable,'inert fixture',$utf8)
  $validator=Join-Path $install 'MihomoValidator.exe';if($case -ne 'offline-validator-missing'){[IO.File]::WriteAllText($validator,'inert validator',$utf8)}
  Write-Json (Join-Path $install 'installation.json') $record;Write-Json (Join-Path $data 'baseline.json') $baseline
  $settings=@{core=$validator;pipeName='fixture-must-not-open'};if($case -eq 'offline-no-pipe'){$settings.Remove('pipeName')};Write-Json (Join-Path $data 'settings.json') $settings
  Write-Json (Join-Path $data 'manifest.json') @{domains=@('+.cdn.example');cidrs=@('198.51.100.9/32')}
  Write-Json (Join-Path $data 'state.json') @{managedCidrs=@('192.0.2.1/32','192.0.2.2/32','198.51.100.8/32');managedCidrsHistory=@('198.51.100.4/32');seedDomains=@('+.cdn.example');learnedDomains=@{};managedDomainsHistory=@('old.example');ownedRoutes=@();adjustedTunRoutes=@()}
  if($case -eq 'offline-log-fails'){New-Item -ItemType Directory -Path (Join-Path $data 'lifecycle-latest.json')|Out-Null}
  $outcome=& {
    param($functions,$branch,$case,$caseRoot,$install,$data,$base,$validator,$record,$utf8)
    . ([scriptblock]::Create($functions))
    $script:realRemove=(Get-Item function:Remove-OwnedData).ScriptBlock;$script:realJson=(Get-Item function:Json).ScriptBlock
    $script:events=[Collections.Generic.List[string]]::new();$script:fixtureCase=$case;$script:checks=0;$script:verificationCalls=0;$script:taskExists=$true;$script:union=$null
    $script:fixtureBoundary=[IO.Path]::GetFullPath($caseRoot)+'\';$script:fixtureValidator=$validator
    $Action='Uninstall';$InstallRoot=$install;$Options='';$Result=Join-Path $caseRoot 'result.ini';$dataRoot=$data
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent();$sid=$identity.User;$product='SteamDownloadBypass';$productId='5bcfb496-8858-4c0d-bc14-e09bc7fb7985';$legacyDataRoot=Join-Path $env:ProgramData ($product+'\'+$sid.Value);$script:resultValues=[ordered]@{}
    function Get-CimInstance {throw 'A mocked manager branch attempted a live process query'}
    function Invoke-CimMethod {throw 'A mocked manager branch attempted a live CIM method'}
    function Stop-Process {throw 'A fixture attempted to stop a process'}
    function Get-ClashUninstallState($record){
      $script:checks++;$script:events.Add('clash-state:'+$script:checks)
      if($script:fixtureCase -eq 'offline-detect-fails'){throw 'fixture process ownership unavailable'}
      $mode=if($script:fixtureCase.StartsWith('online')){'online'}else{'offline'};$signature=if($mode -eq 'online'){'client:123'}else{''}
      $changeAt=switch($script:fixtureCase){'offline-switch-after-stop'{2};'offline-switch-before-release'{3};'offline-switch-before-write'{4};'offline-switch-before-task'{5};'offline-switch-before-data'{6};'offline-switch-after-backups'{7};'online-restart-before-release'{3};default{0}}
      if($changeAt -gt 0 -and $script:checks -ge $changeAt){$mode='online';$signature='client:456'}
      [pscustomobject]@{mode=$mode;signature=$signature}
    }
    function Stop-OwnedTask($record,[switch]$Disable){if(-not $Disable){throw 'Task was not disabled'};$script:events.Add('stop');if($script:fixtureCase -eq 'offline-stop-fails'){throw 'fixture cooperative stop not confirmed'}}
    function Json([string]$p){if([IO.Path]::GetFileName($p) -in @('state.json','manifest.json','baseline.json') -and -not $script:events.Contains('stop')){throw 'Ownership was read before stopping the writer'};& $script:realJson $p}
    function Get-ScheduledTask {param($TaskName,$ErrorAction);if($script:taskExists){[pscustomobject]@{TaskName=$TaskName}}}
    function Unregister-ScheduledTask {param($TaskName,[switch]$Confirm,$ErrorAction);$script:events.Add('task:remove');if($script:fixtureCase -eq 'offline-task-fails'){throw 'fixture task removal denied'};$script:taskExists=$false}
    function Remove-OwnedData([string]$candidate,[switch]$AllowLegacy){if(-not ([IO.Path]::GetFullPath($candidate)+'\').StartsWith($script:fixtureBoundary,[StringComparison]::OrdinalIgnoreCase)){throw 'Fixture deletion escaped its boundary'};$script:events.Add('data:remove');& $script:realRemove $candidate -AllowLegacy:$AllowLegacy}
    function Run([string]$exe,[string[]]$arguments,[int]$timeout=45000,$execution=$null){
      if($exe -eq $script:fixtureValidator){$script:events.Add('validator');if($script:fixtureCase -eq 'offline-concurrent-edit'){[IO.File]::AppendAllText((Join-Path $record.base 'config.yaml'),"# concurrent edit`n",$utf8)};return ''}
      $verb=$arguments[0];$script:events.Add($verb)
      $monitor=@{foregroundUnchanged=$true;focusPreserved=$true;noClashActivation=$true;visibilityUnchanged=$true;iconicStateUnchanged=$true;windowExistenceUnchanged=$true}
      switch($verb){
        '--check-clash-ui' {if($script:fixtureCase -eq 'online-preflight-fails'){throw 'fixture UI preflight failed'};Save $arguments[2] @{ready=$true;guiStatePreserved=$true;monitor=$monitor};return ''}
        '--remove-config' {$script:union=& $script:realJson $arguments[1];Project $verb $arguments[1] $arguments[2];return ''}
        '--release-routes' {return ''}
        '--sync-clash-ui' {
          if($timeout -ne 120000){throw 'GUI timeout changed'}
          if($script:fixtureCase -eq 'online-gui-fails'){throw 'fixture official Save failed'}
          if($script:fixtureCase -eq 'online-invalid-focus'){$monitor.focusPreserved=$false}
          Save $arguments[2] @{synchronized=$true;expectedCidrs=@('192.0.2.1/32','192.0.2.2/32','192.0.2.149/32','192.0.2.150/32');guiStatePreserved=$true;monitor=$monitor};return ''
        }
        '--remove-live' {
          if($timeout -ne 150000){throw 'Full reload timeout changed'}
          if($null -ne $execution){$execution.Value=@{exitCode=1;stderr='original native cause';stdout='fixture';timeoutMs=$timeout}}
          if($script:fixtureCase -eq 'online-reload-fails'){throw 'fixture configs-response timeout 120000 ms'}
          return '{"reloaded":true,"configurationApplied":true}'
        }
        {$_ -in @('--verify-uninstall','--verify-uninstall-offline')} {
          $script:verificationCalls++;$q=& $script:realJson $arguments[1]
          if($verb -eq '--verify-uninstall-offline'){
            if($q.pipeName -or $null -eq $q.expectedInputs){throw 'Offline verification depended on online API or omitted expected files'}
            foreach($item in @(@('script','profiles\Script.js'),@('base','config.yaml'),@('live','clash-verge.yaml'))){if([IO.File]::ReadAllText((Join-Path $q.base $item[1])) -cne $q.expectedInputs.($item[0])){throw 'Offline expectedInputs do not match actual fixture files'}}
          }
          if($script:fixtureCase -in @('offline-verify-fails','offline-log-fails')){throw 'fixture offline route verification failed'}
          if($script:fixtureCase -eq 'offline-final-verify-fails' -and $script:verificationCalls -eq 2){throw 'fixture final offline verification failed'}
          $v=if($script:fixtureCase -in @('offline-verify-string','online-verify-string')){'true'}else{$true};Save $arguments[2] @{verified=$v};return ''
        }
        default {throw ('Unexpected native command: '+$verb)}
      }
    }
    $failed=$false;$errorText=''
    try{. ([scriptblock]::Create($branch))}catch{$failed=$true;$errorText=$_.Exception.Message}
    [pscustomobject]@{failed=$failed;error=$errorText;events=@($script:events);dataExists=(Test-Path -LiteralPath $data);taskExists=$script:taskExists;union=$script:union;keepFiles=$script:resultValues.KeepFiles;verificationCalls=$script:verificationCalls}
  } $functions $branch $case $caseRoot $install $data $base $validator $record $utf8
  $success=$case -in @('online-success','offline-success','offline-no-pipe')
  Check ($outcome.failed -ne $success) ('Unexpected outcome: '+$case+' '+$outcome.error+' events='+($outcome.events -join ','))
  if($success){Check (-not $outcome.dataExists -and -not $outcome.taskExists) ('Successful fixture cleanup incomplete: '+$case)}else{Check ($outcome.dataExists -and $outcome.keepFiles -eq '1' -and 'data:remove' -notin $outcome.events) ('Failure lost recovery data: '+$case)}
  if($case.StartsWith('offline')){foreach($forbidden in @('--check-clash-ui','--sync-clash-ui','--remove-live','--verify-uninstall')){Check ($forbidden -notin $outcome.events) ('Offline path attempted online operation: '+$case+' '+$forbidden)}}
  if($case -in @('offline-success','offline-no-pipe')){Check ($outcome.verificationCalls -eq 2) 'Offline cleanup did not repeat independent verification before data deletion'}
  if($case -eq 'online-success'){Check ($outcome.events.IndexOf('--sync-clash-ui') -lt $outcome.events.IndexOf('--remove-live') -and $outcome.events.IndexOf('--remove-live') -lt $outcome.events.IndexOf('--verify-uninstall')) 'Online official save/reload/verification order changed'}
  if(-not $success -and $case -ne 'offline-log-fails'){
    $failureFile=Join-Path $data 'lifecycle-failure.json';Check (Test-Path -LiteralPath $failureFile -PathType Leaf) ('Specific failure log missing: '+$case)
    $failure=Get-Content -LiteralPath $failureFile -Raw -Encoding UTF8|ConvertFrom-Json
    Check ($failure.error -and $failure.phase) ('Failure log lost exact phase/cause: '+$case)
    if($case -eq 'online-reload-fails'){Check ($failure.event -eq 'reload-failed' -and $failure.execution.stderr -eq 'original native cause' -and $failure.error.Contains('120000 ms')) 'Generic uninstall error overwrote original native reload details'}
  }
  if($case -eq 'offline-log-fails'){Check ($outcome.error.Contains('fixture offline route verification failed') -and $outcome.error.Contains('诊断记录写入失败')) 'Logging failure hid the original failure'}
  if($case -in @('offline-switch-after-stop','offline-switch-before-release','offline-switch-before-write','online-restart-before-release')){
    Check ([IO.File]::ReadAllText((Join-Path $base 'config.yaml')).Contains('198.51.100.8/32')) 'Mode transition unexpectedly continued configuration writes'
    Check ('task:remove' -notin $outcome.events) 'Mode transition unexpectedly removed task'
  }
  if($success){
    $finalBase=[IO.File]::ReadAllText((Join-Path $base 'config.yaml'));$finalLive=[IO.File]::ReadAllText((Join-Path $base 'clash-verge.yaml'));$finalScript=[IO.File]::ReadAllText((Join-Path $profile 'Script.js'))
    Check ($finalBase.Contains('192.0.2.1/32') -and $finalBase.Contains('192.0.2.149/32') -and $finalBase.Contains('user-setting: true')) 'Base baseline/later user entries were lost'
    Check ($finalLive.Contains('192.0.2.2/32') -and $finalLive.Contains('192.0.2.150/32') -and $finalLive.Contains('later-user.example') -and $finalLive.Contains('- MATCH,DIRECT')) 'Live baseline/later user rules were lost'
    foreach($text in @($finalBase,$finalLive)){foreach($owned in @('198.51.100.8/32','198.51.100.4/32','198.51.100.9/32')){Check (-not $text.Contains($owned)) 'Historical/manifest owned CIDR survived'}}
    Check (-not $finalLive.Contains('old.example') -and -not $finalLive.Contains('+.cdn.example') -and $finalLive.Contains('keep.example')) 'DNS ownership cleanup was incomplete'
    Check ($finalScript.Contains('// later user comment') -and $finalScript.Contains("c.keep='original'") -and -not $finalScript.Contains('BEGIN STEAM DOWNLOAD BYPASS')) 'User script was lost or managed wrapper remained'
  }
  $results+=@([pscustomobject]@{case=$case;passed=$true;expectedFailure=$outcome.failed;error=$outcome.error;events=$outcome.events})
}
Check ($managerHash -eq (Get-FileHash -LiteralPath $Manager).Hash) 'Manager changed during fixture test; discard result'
Check ($nativeHash -eq (Get-FileHash -LiteralPath $NativePath).Hash) 'Native helper changed during fixture test; discard result'
$report=@{passed=$results.Count;managerHash=$managerHash;nativeHash=$nativeHash;powerShell=$PSVersionTable.PSVersion.ToString();scope='Pure configuration projections and isolated fixture files only. Process/CIM, task, GUI, reload, route and privilege boundaries mocked. No live installation or uninstall executed.';cases=$results}
Write-Json (Join-Path $FixtureRoot 'report.json') $report
$report|ConvertTo-Json -Depth 9
