param(
  [Parameter(Mandatory=$true)][string]$NativePath,
  [string]$Manager='',
  [string]$FixtureRoot=(Join-Path ([IO.Path]::GetTempPath()) ('sdb-upgrade-'+[guid]::NewGuid().ToString('N')))
)
$ErrorActionPreference='Stop'
if(-not $Manager){$Manager=Join-Path $PSScriptRoot '..\payload\Manage.ps1'}
$utf8=[Text.UTF8Encoding]::new($true)
$managerHash=(Get-FileHash -LiteralPath $Manager).Hash;$nativeHash=(Get-FileHash -LiteralPath $NativePath).Hash
$tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile($Manager,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Manager does not parse'}
$definitions=(@($ast.EndBlock.Statements|Where-Object {$_ -is [Management.Automation.Language.FunctionDefinitionAst]})|ForEach-Object {$_.Extent.Text}) -join "`r`n"
$installNodes=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$Action -eq ''Install'''},$true))
if($installNodes.Count -ne 1){throw 'Install branch is not unique'}
$installBranch=$installNodes[0].Extent.Text.Replace(';exit 0',';return')
if((Test-Path -LiteralPath $FixtureRoot) -and @(Get-ChildItem -LiteralPath $FixtureRoot -Force).Count){throw 'FixtureRoot must be new or empty'}
New-Item -ItemType Directory -Path $FixtureRoot -Force|Out-Null
function Check([bool]$value,[string]$message){if(-not $value){throw $message}}
function Write-Json([string]$path,$value){[IO.File]::WriteAllText($path,($value|ConvertTo-Json -Depth 40),$utf8)}
function Pure-Project([string]$verb,[string]$inputPath,[string]$outputPath){
  if($verb -notin @('--setup-config','--remove-config')){throw 'Only pure native projection commands are permitted'}
  $info=[Diagnostics.ProcessStartInfo]::new($NativePath,('"'+$verb+'" "'+$inputPath+'" "'+$outputPath+'"'))
  $info.UseShellExecute=$false;$info.CreateNoWindow=$true;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
  $p=[Diagnostics.Process]::Start($info)
  try{$o=$p.StandardOutput.ReadToEndAsync();$e=$p.StandardError.ReadToEndAsync();if(-not $p.WaitForExit(15000)){try{$p.Kill()}catch{};throw 'Pure projection timed out'};if($p.ExitCode){throw ('Projection failed: '+$o.GetAwaiter().GetResult()+$e.GetAwaiter().GetResult())}}finally{$p.Dispose()}
}
$versions=@('4.0.0','4.0.1','4.0.1-r2','4.0.1 r2','4.0.1-r3','4.0.1 r3','4.0.1-r4','4.0.1 r4','4.0.2','4.0.3','4.0.3-r2','4.0.3-r3','4.0.4','4.1.0','4.2.0')
$scenarios=@($versions|ForEach-Object {'accept-'+$_})+@('reject-version','reject-owner','reject-layout','reject-base','reject-incomplete','prepare-rollback-running','prepare-rollback-stopped','upgrade-4.0.4','upgrade-4.1.0','reinstall-4.2.0','install-failure-rollback','installed-rollback','corrupt-backup','ui-restore-failure','api-restore-failure','backup-unknown-file','backup-owner-mismatch','registry-other-install','prepare-ui-failure','rollback-ui-failure','rollback-current-control-missing','rollback-partial-metadata','rollback-foreign-current','preparing-before-stop-failure','preparing-stop-unconfirmed','preparing-stop-settled','rollback-live-baseline')
$results=@()
foreach($scenario in $scenarios){
  $caseRoot=Join-Path $FixtureRoot ($scenario.Replace(' ','_'));$install=Join-Path $caseRoot 'install';$data=Join-Path $install 'data';$base=Join-Path $caseRoot 'clash';$control=Join-Path $caseRoot 'control';$steam=Join-Path $caseRoot 'steam'
  foreach($path in @($data,(Join-Path $base 'profiles'),$control,$steam)){New-Item -ItemType Directory -Path $path -Force|Out-Null}
  [IO.File]::WriteAllText((Join-Path $control 'Functions.ps1'),$definitions,$utf8)
  foreach($name in @('Manage.ps1','SteamDownloadBypass.exe','verge-mihomo.exe')){[IO.File]::WriteAllText((Join-Path $control $name),('new fixture '+$name),$utf8)}
  foreach($name in @('SteamDownloadBypass.exe','MihomoValidator.exe','Manage.ps1','seed-domains.json','ThirdPartyNotices.txt','使用说明.txt','Uninstall.exe')){[IO.File]::WriteAllText((Join-Path $install $name),('old fixture '+$name),$utf8)}
  [IO.File]::WriteAllText((Join-Path $steam 'steam.exe'),'inert fixture',$utf8)
  $owner=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value;$version=if($scenario.StartsWith('accept-')){$scenario.Substring(7)}elseif($scenario -in @('upgrade-4.1.0','rollback-current-control-missing','rollback-partial-metadata')){'4.1.0'}elseif($scenario -eq 'reinstall-4.2.0'){'4.2.0'}else{'4.0.4'}
  $record=@{productId='5bcfb496-8858-4c0d-bc14-e09bc7fb7985';version=$version;dataLayout='install-directory';ownerSid=$owner;instanceId='01234567-89ab-cdef-0123-456789abcdef';installRoot=$install;dataRoot=$data;base=$base;taskName=('SteamDownloadBypass-'+$owner);executable=(Join-Path $install 'SteamDownloadBypass.exe')}
  if($scenario -eq 'reject-version'){$record.version='3.1.0'}
  if($scenario -eq 'reject-owner'){$record.ownerSid='S-1-5-21-100-200-300-400'}
  if($scenario -eq 'reject-layout'){$record.dataLayout='legacy'}
  Write-Json (Join-Path $install 'installation.json') $record;Write-Json (Join-Path $data 'installation.json') $record
  $baseline=@{script="function main(c) { c.user='retained'; return c; }`n";base="mode: rule`ntun:`n  route-exclude-address:`n  - 192.0.2.1/32`n";live="mode: rule`ntun:`n  enable: true`n  route-exclude-address:`n  - 192.0.2.1/32`ndns:`n  fake-ip-filter:`n  - keep.example`nrules:`n- MATCH,DIRECT`n"}
  Write-Json (Join-Path $caseRoot 'project-input.json') @{inputs=$baseline;instanceId=$record.instanceId;domains=@('+.cdn.example')}
  Pure-Project '--setup-config' (Join-Path $caseRoot 'project-input.json') (Join-Path $caseRoot 'project-output.json')
  $initial=Get-Content -LiteralPath (Join-Path $caseRoot 'project-output.json') -Raw -Encoding UTF8|ConvertFrom-Json
  $initial.base=$initial.base.Replace('  - 192.0.2.1/32',"  - 192.0.2.1/32`n  - 203.0.113.51/32")
  $initial.live=$initial.live.Replace('  - 192.0.2.1/32',"  - 192.0.2.1/32`n  - 203.0.113.51/32")
  [IO.File]::WriteAllText((Join-Path $base 'profiles\Script.js'),$initial.script,$utf8);[IO.File]::WriteAllText((Join-Path $base 'config.yaml'),$initial.base,$utf8);[IO.File]::WriteAllText((Join-Path $base 'clash-verge.yaml'),$initial.live,$utf8)
  Write-Json (Join-Path $data 'baseline.json') $baseline;Write-Json (Join-Path $data 'manifest.json') @{domains=@('+.cdn.example');cidrs=@('203.0.113.51/32')}
  Write-Json (Join-Path $data 'state.json') @{ips=@{'203.0.113.51'=@{lastSeen=123456}};managedCidrs=@('203.0.113.51/32');managedCidrsHistory=@('203.0.113.51/32');seedDomains=@('+.cdn.example');learnedDomains=@{};ownedRoutes=@();adjustedTunRoutes=@()}
  if($scenario -eq 'rollback-live-baseline'){Write-Json (Join-Path $data 'live-ownership.json') @{version=1;baselineFilters=@('keep.example');baselineExclusions=@('192.0.2.1/32','203.0.113.77/32');ownedDomains=@('+.cdn.example');ownedCidrs=@('203.0.113.51/32')}}
  Write-Json (Join-Path $data 'settings.json') @{base=$base;work=$data;core=(Join-Path $install 'MihomoValidator.exe');steam=(Join-Path $steam 'steam.exe');steamLog=(Join-Path $steam 'content_log.txt');pipeName='auto';taskName=$record.taskName;instanceId=$record.instanceId;ownerSid=$owner;engine=$record.version;pollSeconds=11;retainDays=9}
  [IO.File]::WriteAllText((Join-Path $caseRoot 'options.ini'),("[Setup]`r`nClashBase="+$base+"`r`nSteamDir="+$steam+"`r`nCore="+(Join-Path $control 'verge-mihomo.exe')+"`r`nPipe=auto`r`n"),[Text.Encoding]::Unicode)
  if($scenario -eq 'reject-incomplete'){Remove-Item -LiteralPath (Join-Path $data 'installation.json')}
  $outcome=& {
    param($scenario,$caseRoot,$install,$data,$base,$control,$steam,$record,$installBranch,$utf8)
    . (Join-Path $control 'Functions.ps1')
    $script:actualStop=(Get-Item function:Stop-OwnedTask).ScriptBlock
    $InstallRoot=$install;$dataRoot=$data;$Options=Join-Path $caseRoot 'options.ini';$Result=Join-Path $caseRoot 'result.ini';$UpgradeBackup=''
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent();$sid=$identity.User;$product='SteamDownloadBypass';$productId='5bcfb496-8858-4c0d-bc14-e09bc7fb7985';$legacyDataRoot=Join-Path $env:ProgramData ($product+'\'+$sid.Value)
    $upgradeFiles=@('SteamDownloadBypass.exe','MihomoValidator.exe','Manage.ps1','seed-domains.json','ThirdPartyNotices.txt','使用说明.txt','installation.json','Uninstall.exe')
    $script:resultValues=[ordered]@{};$script:events=[Collections.Generic.List[string]]::new();$script:fixtureScenario=$scenario;$script:registryRoot=if($scenario -eq 'registry-other-install'){Join-Path $caseRoot 'other-install'}else{''}
    $script:uiChecks=0;$script:stopCalls=0;$script:simulateNewWorker=$false;$script:forcedAttempt=$false;$script:taskRegistered=$true;$script:taskRunning=$scenario -ne 'prepare-rollback-stopped';$script:taskDisabled=$false;$script:uiSaved=$false
    function Test-Path {[CmdletBinding()]param($LiteralPath,$Path,[string]$PathType);$p=if($LiteralPath){[string]$LiteralPath}else{[string]$Path};if($p.StartsWith('HKCU:')){return [bool]$script:registryRoot};Microsoft.PowerShell.Management\Test-Path @PSBoundParameters}
    function Get-ItemProperty {[CmdletBinding()]param($LiteralPath,$Path);[pscustomobject]@{InstallRoot=$script:registryRoot}}
    function Get-CimInstance {throw 'Live CIM access is forbidden'}
    function Invoke-CimMethod {throw 'Live owner lookup is forbidden'}
    function Stop-Process {$script:forcedAttempt=$true;throw 'Real process termination is forbidden'}
    function Get-OwnedProcesses($record){if($script:simulateNewWorker){[pscustomobject]@{ProcessId=11;Role='worker'}}}
    function Protected-Directory([string]$path){New-Item -ItemType Directory -Path $path -Force|Out-Null}
    function Assert-StandardClashBase([string]$path){if((Full $path) -ne (Full $base)){throw 'Fixture base mismatch'}}
    function Stop-OwnedTask($record,[switch]$Disable){
      $script:events.Add('stop');$script:stopCalls++
      if($script:simulateNewWorker){& $script:actualStop $record -Disable:$Disable;return}
      if($Disable){$script:taskDisabled=$true}
      if($script:fixtureScenario -eq 'preparing-stop-unconfirmed' -or ($script:fixtureScenario -eq 'preparing-stop-settled' -and $script:stopCalls -eq 1)){throw 'fixture cooperative helper is still saving'}
      $script:taskRunning=$false;Save (Join-Path $record.dataRoot 'stop.request') @{protocol=1;instanceId=$record.instanceId}
    }
    function Get-ScheduledTask {[CmdletBinding()]param($TaskName);if($script:taskRegistered){[pscustomobject]@{State=if($script:taskRunning){'Running'}else{'Stopped'};Actions=@([pscustomobject]@{Execute=$record.executable;Arguments=('--dir "'+$record.dataRoot+'"')})}}}
    function Export-ScheduledTask {[CmdletBinding()]param($TaskName);'<Task><Fixture>Original</Fixture></Task>'}
    function Stop-ScheduledTask {[CmdletBinding()]param($TaskName);$script:taskRunning=$false;$script:events.Add('task-stop')}
    function Disable-ScheduledTask {[CmdletBinding()]param($TaskName);$script:taskDisabled=$true;$script:events.Add('task-disable')}
    function Start-ScheduledTask {[CmdletBinding()]param($TaskName);if(Test-Path -LiteralPath (Join-Path $dataRoot 'stop.request')){throw 'Restored cooperative worker would immediately exit because stop marker remains'};$script:taskRunning=$true;$script:taskDisabled=$false;$script:events.Add('task-start')}
    function Register-ScheduledTask {[CmdletBinding()]param($TaskName,$Action,$Trigger,$Principal,$Settings,$Description,$Xml,[switch]$Force);$script:taskRegistered=$true;$script:events.Add('task-register')}
    function Unregister-ScheduledTask {[CmdletBinding(SupportsShouldProcess=$true)]param($TaskName);$script:taskRegistered=$false;$script:events.Add('task-unregister')}
    function New-ScheduledTaskAction {param($Execute,$Argument,$WorkingDirectory);@{Execute=$Execute;Arguments=$Argument}}
    function New-ScheduledTaskTrigger {param([switch]$AtLogOn,$User);@{}}
    function New-ScheduledTaskPrincipal {param($UserId,$LogonType,$RunLevel);@{}}
    function New-ScheduledTaskSettingsSet {param([switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries,[switch]$StartWhenAvailable,$MultipleInstances,$ExecutionTimeLimit,$RestartCount,$RestartInterval,$Priority);@{}}
    function Capture-UpgradeMetadata([string]$path){if($script:fixtureScenario -eq 'preparing-before-stop-failure'){throw 'fixture metadata capture failed before task mutation'};Save (Join-Path $path 'registry.json') @();Save (Join-Path $path 'shortcuts.json') @{files=@()};New-Item -ItemType Directory -Path (Join-Path $path 'shortcuts')|Out-Null}
    function Restore-UpgradeMetadata([string]$path){$script:events.Add('restore-metadata')}
    function Run([string]$exe,[string[]]$arguments,[int]$timeout=45000,$execution=$null){
      $verb=$arguments[0];$script:events.Add($verb)
      $monitor=@{foregroundUnchanged=$true;focusPreserved=$true;noClashActivation=$true;visibilityUnchanged=$true;iconicStateUnchanged=$true;windowExistenceUnchanged=$true}
      switch($verb){
        '--probe-controller' {Save $arguments[2] @{apiAvailable=$true;pipeName='verge-mihomo-production-fixture';runtimeConfigPath=(Join-Path $base 'runtime.yaml')};return ''}
        '--snapshot-live' {Save $arguments[2] @{version=1;managedDomains=@('+.cdn.example');managedCidrs=@('203.0.113.51/32')};return ''}
        '--capture-live' {Save (Join-Path $dataRoot 'live-ownership.json') @{version=1;baselineFilters=@('keep.example');baselineExclusions=@('192.0.2.1/32');ownedDomains=@();ownedCidrs=@()};return ''}
        '--check-clash-ui' {$script:uiChecks++;if($script:fixtureScenario -eq 'prepare-ui-failure' -or ($script:fixtureScenario -eq 'rollback-ui-failure' -and $script:uiChecks -ge 2)){throw 'fixture prior Save remains pending'};Save $arguments[2] @{ready=$true;guiStatePreserved=$true;monitor=$monitor};return ''}
        '--release-routes' {return ''}
        {$_ -in @('--setup-config','--remove-config')} {Pure-Project $verb $arguments[1] $arguments[2];return ''}
        '--restore-live' {if($timeout -ne 150000){throw 'Restore API timeout changed'};if($script:fixtureScenario -eq 'api-restore-failure'){throw 'fixture API restore failed'};return '{"restored":true}'}
        '--restore-clash-ui' {
          if($timeout -ne 120000){throw 'GUI restore timeout changed'}
          $q=Json $arguments[1];if($q.instanceId -ne $record.instanceId -or $q.expectedCidrs -notcontains '203.0.113.51/32' -or $q.baselineCidrs -notcontains '192.0.2.1/32'){throw 'GUI restore did not retain expected old managed and baseline exclusions'}
          if($script:fixtureScenario -eq 'rollback-live-baseline'){if($q.baselineCidrs -notcontains '203.0.113.77/32' -or $q.expectedCidrs -contains '203.0.113.77/32'){throw 'Runtime-only baseline was lost from rollback protection request'};throw 'fixture runtime-only baseline conflict'};if($script:fixtureScenario -eq 'ui-restore-failure'){Save (Join-Path $dataRoot 'ui-sync-commit.json') @{phase='pending';instanceId=$record.instanceId};throw 'fixture pending GUI save'}
          $script:uiSaved=$true;Save $arguments[2] @{synchronized=$true;expectedCidrs=$q.expectedCidrs;guiStatePreserved=$true;monitor=$monitor};return ''
        }
        '--reload' {if($timeout -ne 150000){throw 'Full reload timeout changed'};if($script:fixtureScenario -eq 'install-failure-rollback'){throw 'fixture full reload failed'};return '{"configurationApplied":true}'}
        '--remove-live' {return '{"configurationApplied":true}'}
        '-t' {return ''}
        default {throw ('Unexpected operation: '+$verb)}
      }
    }
    $failed=$false;$errorText='';$backup=$null;$sourceVersion=$record.version;$sourceInstance=$record.instanceId;$oldDataHash=(Get-FileHash (Join-Path $data 'state.json')).Hash;$oldExeHash=(Get-FileHash $record.executable).Hash
    try{
      if($scenario -eq 'registry-other-install'){
        New-Item -ItemType Directory -Path $script:registryRoot|Out-Null;$other=$record.Clone();$other.installRoot=$script:registryRoot;$other.executable=Join-Path $script:registryRoot 'SteamDownloadBypass.exe';Save (Join-Path $script:registryRoot 'installation.json') $other
      }
      if($scenario.StartsWith('accept-') -or $scenario.StartsWith('reject-') -or $scenario -eq 'registry-other-install'){
        $expectedBase=if($scenario -eq 'reject-base'){Join-Path $caseRoot 'different-base'}else{$base};$found=Read-Existing $expectedBase
        if($null -eq $found -or $found.instanceId -ne $record.instanceId){throw 'Existing installation was not recognized'}
      }elseif($scenario.StartsWith('preparing-')){
        try{Prepare-Upgrade;throw 'Preparation failure was not injected'}catch{if(-not $script:resultValues.UpgradeBackup){throw};$script:events.Add('expected-prepare-failure')}
        $UpgradeBackup=$script:resultValues.UpgradeBackup
        Rollback-Upgrade
        if((Json (Join-Path $install 'installation.json')).version -ne $sourceVersion -or (Get-FileHash $record.executable).Hash -ne $oldExeHash -or (Get-FileHash (Join-Path $data 'state.json')).Hash -ne $oldDataHash -or -not $script:taskRunning){throw 'Early preparation recovery lost original files/task'}
        if($scenario -eq 'preparing-before-stop-failure' -and @($script:events|Where-Object {$_ -in @('stop','task-stop','task-register','task-start')}).Count){throw 'Untouched original task was interrupted during early recovery'}
        if($scenario -eq 'preparing-stop-settled' -and $script:stopCalls -ne 2){throw 'Cooperative helper was not settled before restoring task'}
      }else{
        Prepare-Upgrade;$UpgradeBackup=$script:resultValues.UpgradeBackup;$backup=Read-Upgrade $UpgradeBackup
        if(-not $backup -or $backup.phase -ne 'prepared' -or -not $script:taskDisabled){throw 'Prepare did not complete owned backup and stop old task'}
        Check-BackupSources $backup
        if($scenario -in @('rollback-current-control-missing','rollback-partial-metadata','rollback-foreign-current')){
          $current=Json (Join-Path $data 'installation.json');$current.version='4.2.0'
          if($scenario -eq 'rollback-foreign-current'){$current.instanceId='ffffffff-ffff-ffff-ffff-ffffffffffff'}
          Save (Join-Path $data 'installation.json') $current
          if($scenario -eq 'rollback-current-control-missing'){Save (Join-Path $install 'installation.json') $current;$script:simulateNewWorker=$true}
          Copy-Item -LiteralPath (Join-Path $control 'SteamDownloadBypass.exe') -Destination $record.executable -Force
        }
        if($scenario -eq 'backup-unknown-file'){[IO.File]::WriteAllText((Join-Path $backup.backupRoot 'unowned.txt'),'foreign',$utf8);Remove-UpgradeBackups;throw 'Unknown backup file accepted'}
        if($scenario -eq 'backup-owner-mismatch'){$p=Join-Path (Upgrade-Root) 'owner.json';$own=Json $p;$own.ownerSid='S-1-5-21-100-200-300-400';Save $p $own;Remove-UpgradeBackups;throw 'Foreign backup owner accepted'}
        if($scenario -eq 'corrupt-backup'){
          [IO.File]::AppendAllText((Join-Path $backup.backupRoot 'data\state.json'),'corrupt',$utf8);$script:events.Clear();Rollback-Upgrade;throw 'Corrupt backup was restored'
        }
        if($scenario -in @('upgrade-4.0.4','upgrade-4.1.0','reinstall-4.2.0','installed-rollback','install-failure-rollback')){
          Copy-Item -LiteralPath (Join-Path $control 'SteamDownloadBypass.exe') -Destination $record.executable -Force
          $Action='Install'
          try{. ([scriptblock]::Create($installBranch))}catch{if($scenario -ne 'install-failure-rollback'){throw};$script:events.Add('expected-install-failure')}
          if($scenario -ne 'install-failure-rollback'){
            $new=Json (Join-Path $install 'installation.json');$newSettings=Json (Join-Path $data 'settings.json')
            if($new.version -ne '4.2.0' -or $new.instanceId -ne $sourceInstance -or $newSettings.pollSeconds -ne 11 -or $newSettings.retainDays -ne 9 -or (Get-FileHash (Join-Path $data 'state.json')).Hash -ne $oldDataHash -or -not $script:taskRunning){throw 'Upgrade lost identity/settings/learned state or did not start new task'}
          }
        }
        if($scenario -notin @('upgrade-4.0.4','upgrade-4.1.0','reinstall-4.2.0')){
          Rollback-Upgrade
          if((Json (Join-Path $install 'installation.json')).version -ne $sourceVersion -or (Get-FileHash $record.executable).Hash -ne $oldExeHash -or (Get-FileHash (Join-Path $data 'state.json')).Hash -ne $oldDataHash -or $script:resultValues.UIRestored -ne '1' -or -not $script:uiSaved){throw 'Rollback did not restore original files/state/GUI'}
          if($scenario -eq 'prepare-rollback-stopped' -and $script:taskRunning){throw 'Originally stopped task was started'}
          if($scenario -ne 'prepare-rollback-stopped' -and -not $script:taskRunning){throw 'Originally running task was not restored'}
        }
      }
    }catch{$failed=$true;$errorText=$_.Exception.Message}
    $mustFail=$scenario.StartsWith('reject-') -or $scenario -in @('corrupt-backup','ui-restore-failure','api-restore-failure','backup-unknown-file','backup-owner-mismatch','registry-other-install','prepare-ui-failure','rollback-ui-failure','rollback-current-control-missing','rollback-foreign-current','preparing-stop-unconfirmed','rollback-live-baseline')
    if($failed -ne $mustFail){throw ('Unexpected outcome '+$scenario+': '+$errorText+' events='+($script:events -join ','))}
    if($scenario -eq 'corrupt-backup' -and @($script:events|Where-Object {$_ -in @('stop','--release-routes','--restore-live','task-register','task-start')}).Count){throw 'Corrupt backup changed worker/routes before verification'}
    if($scenario -in @('ui-restore-failure','api-restore-failure','rollback-live-baseline')){if($script:taskRunning -or $script:resultValues.LiveRestored -ne '0' -or -not (Test-Path -LiteralPath $UpgradeBackup)){throw 'Unconfirmed restoration restarted writer or discarded backup'}}
    if($scenario -in @('prepare-ui-failure','rollback-ui-failure') -and @($script:events|Where-Object {$_ -in @('--release-routes','restore-metadata','--restore-live','task-start')}).Count){throw 'Unconfirmed prior Save allowed recovery side effects'}
    if($scenario -in @('rollback-current-control-missing','rollback-foreign-current','preparing-stop-unconfirmed') -and ($script:forcedAttempt -or @($script:events|Where-Object {$_ -in @('task-stop','task-register','--release-routes','restore-metadata','--restore-live','task-start')}).Count)){throw 'Unverified current writer or pending helper was stopped by force or recovery continued'}
    if($scenario -eq 'ui-restore-failure' -and -not (Test-Path -LiteralPath (Join-Path $data 'ui-sync-commit.json'))){throw 'Pending GUI marker was lost'}
    [pscustomobject]@{case=$scenario;passed=$true;expectedFailure=$failed;error=$errorText;events=@($script:events)}
  } $scenario $caseRoot $install $data $base $control $steam $record $installBranch $utf8
  $results+=@($outcome)
}
Check ($managerHash -eq (Get-FileHash -LiteralPath $Manager).Hash) 'Manager changed during test'
Check ($nativeHash -eq (Get-FileHash -LiteralPath $NativePath).Hash) 'Native changed during test'
$report=[ordered]@{passed=$results.Count;managerHash=$managerHash;nativeHash=$nativeHash;powerShell=$PSVersionTable.PSVersion.ToString();scope='Only real file transactions and pure native projections in new isolated fixture directories. Process, task, registry, ACL, API and UI boundaries are mocked; no real installation, route or configuration is modified.';cases=$results}
Write-Json (Join-Path $FixtureRoot 'report.json') $report
$report|ConvertTo-Json -Depth 9
