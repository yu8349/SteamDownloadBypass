param(
  [string]$Manager=(Join-Path $PSScriptRoot '..\payload\Manage.ps1'),
  [string]$FixtureRoot=(Join-Path ([IO.Path]::GetTempPath()) ('sdb-run-fixtures-'+[guid]::NewGuid().ToString('N')))
)
$ErrorActionPreference='Stop'
$utf8=[Text.UTF8Encoding]::new($false)
$hash=(Get-FileHash -LiteralPath $Manager).Hash
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($Manager,[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Manager parse failed'}
$definition=@($ast.EndBlock.Statements|Where-Object {$_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Run'})
if($definition.Count -ne 1){throw 'Run function is not unique'}
. ([scriptblock]::Create($definition[0].Extent.Text))
if((Test-Path -LiteralPath $FixtureRoot) -and (-not (Test-Path -LiteralPath $FixtureRoot -PathType Container) -or @(Get-ChildItem -LiteralPath $FixtureRoot -Force).Count)){throw 'FixtureRoot must be a new or empty isolated directory'}
New-Item -ItemType Directory -Path $FixtureRoot -Force|Out-Null
$responder=Join-Path $FixtureRoot 'inert-responder.ps1'
$source=@'
param([string]$Mode)
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
if($Mode -eq 'success'){[Console]::Out.WriteLine('{"message":"成功诊断","configurationApplied":true}');exit 0}
if($Mode -eq 'failure'){[Console]::Out.WriteLine('fixture-primary-error phase=read '+('x'*50000));[Console]::Error.WriteLine('stderr 原始故障');exit 7}
if($Mode -eq 'hang'){[Console]::Out.WriteLine('fixture-waiting');Start-Sleep -Seconds 10;exit 0}
exit 9
'@
[IO.File]::WriteAllText($responder,$source,[Text.UTF8Encoding]::new($true))
$shell=(Get-Process -Id $PID).Path
$results=@()
$capturedFailure=$null
function Check([bool]$ok,[string]$message){if(-not $ok){throw $message}}
foreach($mode in @('success','success-no-diagnostics','failure','hang','missing-executable')){
  $details=$null;$failed=$false;$message='';$exception=$null;$output=''
  try{
    if($mode -eq 'success-no-diagnostics'){$output=Run $shell @('-NoLogo','-NoProfile','-NonInteractive','-File',$responder,'-Mode','success') 15000}
    elseif($mode -eq 'missing-executable'){$output=Run (Join-Path $FixtureRoot 'does-not-exist.exe') @() 500 ([ref]$details)}
    else{$timeout=if($mode -eq 'hang'){500}else{15000};$output=Run $shell @('-NoLogo','-NoProfile','-NonInteractive','-File',$responder,'-Mode',$mode) $timeout ([ref]$details)}
  }catch{$failed=$true;$message=$_.Exception.Message;$exception=$_.Exception}
  Check ($failed -eq ($mode -notin @('success','success-no-diagnostics'))) ('Unexpected process outcome: '+$mode)
  if($mode -eq 'success-no-diagnostics'){
    Check (($output|ConvertFrom-Json).message -eq '成功诊断') 'Legacy three-argument Run call failed without a diagnostic reference'
    $results+=@([pscustomobject]@{mode=$mode;passed=$true;exitCode=0;timedOut=$false;elapsedMs=$null});continue
  }
  Check ($details.elapsedMs -ge 0 -and $details.timeoutMs -gt 0) 'Execution timing was not retained'
  if($mode -eq 'success'){Check ($details.exitCode -eq 0 -and ($output|ConvertFrom-Json).message -eq '成功诊断') 'Success output or UTF-8 was corrupted'}
  if($mode -eq 'failure'){
    $capturedFailure=$exception
    Check ($details.exitCode -eq 7 -and $message.Contains('exitCode=7') -and $message.Contains('fixture-primary-error')) 'Original failure or exit code was lost'
    Check ($details.stdout.Length -eq 32768 -and $details.stdoutTruncated -eq $true -and $details.stdoutLength -gt 32768) 'Large stdout was not bounded with an explicit truncation indicator'
    Check ($details.stderr.Contains('原始故障')) 'Original stderr was not retained'
  }
  if($mode -eq 'hang'){Check ($details.timedOut -eq $true -and $message.Contains('500 ms') -and $details.elapsedMs -lt 8000) 'Outer timeout was misreported or cleanup did not stay bounded'}
  if($mode -eq 'missing-executable'){Check ($null -eq $details.exitCode -and $details.timedOut -eq $false -and $message.Contains('无法启动')) 'Start failure was confused with timeout or exit failure'}
  if($failed){Check ($null -ne $exception.Data['Execution'] -and $exception.Data['Execution'].elapsedMs -eq $details.elapsedMs) 'Thrown exception did not retain final execution details'}
  $results+=@([pscustomobject]@{mode=$mode;passed=$true;exitCode=$details.exitCode;timedOut=$details.timedOut;elapsedMs=$details.elapsedMs})
}
$allFunctions=(@($ast.EndBlock.Statements|Where-Object {$_ -is [Management.Automation.Language.FunctionDefinitionAst]})|ForEach-Object {$_.Extent.Text}) -join [Environment]::NewLine
$bridge=& {
  param($definitions,$originalFailure,$data)
  . ([scriptblock]::Create($definitions))
  $script:capturedNativeFailure=$originalFailure
  function Run([string]$exe,[string[]]$arguments,[int]$timeout=45000,$execution=$null){if($timeout -ne 150000){throw 'Wrong reload deadline'};if($null -ne $execution){$execution.Value=$script:capturedNativeFailure.Data['Execution']};throw $script:capturedNativeFailure}
  New-Item -ItemType Directory -Path $data|Out-Null
  $failed=$false;try{$null=Reload 'inert-placeholder.exe' $data 'Uninstall' 'after-official-gui-save'}catch{$failed=$true}
  if(-not $failed){throw 'Actual native execution error became success'}
  $saved=Get-Content -LiteralPath (Join-Path $data 'lifecycle-failure.json') -Raw -Encoding UTF8|ConvertFrom-Json
  if($saved.execution.exitCode -ne 7 -or -not $saved.error.Contains('fixture-primary-error') -or -not $saved.execution.stderr.Contains('原始故障') -or $saved.execution.stdout.Length -ne 32768 -or $saved.execution.stdoutTruncated -ne $true){throw 'Actual exit7/stdout/stderr did not survive into the structured failure log'}
  [pscustomobject]@{mode='actual-execution-error-to-lifecycle-log';passed=$true;exitCode=$saved.execution.exitCode;timedOut=$saved.execution.timedOut;elapsedMs=$saved.elapsedMs}
} $allFunctions $capturedFailure (Join-Path $FixtureRoot 'captured-error-log')
$results+=@($bridge)
if((Get-FileHash -LiteralPath $Manager).Hash -ne $hash){throw 'Manager changed while testing; discard this report'}
$report=@{passed=$results.Count;managerHash=$hash;fixtureRoot=$FixtureRoot;cases=$results;scope='Only Run is loaded. It starts only this test fixture responder or an absent executable. No real core, GUI, task, routes, registry or installation is accessed.'}
[IO.File]::WriteAllText((Join-Path $FixtureRoot 'report.json'),($report|ConvertTo-Json -Depth 8),$utf8)
$report|ConvertTo-Json -Depth 8
