param([ValidateSet('Detect','Validate','Install','Uninstall')][string]$Action,[string]$InstallRoot,[string]$Options,[string]$Result)
$ErrorActionPreference='Stop'
$product='SteamDownloadBypass'
$productId='5bcfb496-8858-4c0d-bc14-e09bc7fb7985'
$utf8=[Text.UTF8Encoding]::new($false)
$script:resultValues=[ordered]@{}
function Ini([string]$key,[string]$default=''){
  if(-not $Options -or -not (Test-Path -LiteralPath $Options)){return $default}
  $inside=$false
  foreach($line in [IO.File]::ReadAllLines($Options)){
    if($line -match '^\s*\[([^]]+)\]\s*$'){$inside=$matches[1] -eq 'Setup';continue}
    if($inside){$at=$line.IndexOf('=');if($at -ge 0 -and $line.Substring(0,$at).Trim() -eq $key){return $line.Substring($at+1).Trim().Trim('"')}}
  }
  return $default
}
function Put([string]$key,[string]$value){
  if($Result){$script:resultValues[$key]=$value.Replace("`r",' ').Replace("`n",' ');$lines=@('[Result]');foreach($item in $script:resultValues.GetEnumerator()){$lines+=($item.Key+'='+$item.Value)};[IO.File]::WriteAllText($Result,($lines -join "`r`n")+"`r`n",[Text.Encoding]::Unicode)}
}
function Full([string]$p){if(-not $p){throw '路径不能为空。'};return [IO.Path]::GetFullPath($p).TrimEnd('\')}
function Json([string]$p){return Get-Content -LiteralPath $p -Encoding UTF8 -Raw|ConvertFrom-Json}
function Save([string]$p,$obj){Atomic $p ($obj|ConvertTo-Json -Depth 30)}
function Atomic([string]$p,[string]$value){$temp=$p+'.setup.tmp';[IO.File]::WriteAllText($temp,$value,$utf8);Move-Item -LiteralPath $temp -Destination $p -Force}
function Ensure-NoLinks([string]$root){
  $cursor=Full $root
  while($cursor){
    if((Test-Path -LiteralPath $cursor) -and ((Get-Item -LiteralPath $cursor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw '安装路径或配置路径不能经过链接或目录联接。'}
    $parent=Split-Path -Parent $cursor;if(-not $parent -or $parent -eq $cursor){break};$cursor=$parent
  }
}
function Protected-Directory([string]$p){
  New-Item -ItemType Directory -Path $p -Force|Out-Null
  $a=[Security.AccessControl.DirectorySecurity]::new();$a.SetAccessRuleProtection($true,$false)
  $admins=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544');$system=[Security.Principal.SecurityIdentifier]::new('S-1-5-18')
  $a.SetOwner($admins);$inherit=[Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit';$prop=[Security.AccessControl.PropagationFlags]::None
  foreach($principal in @($admins,$system)){$a.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($principal,'FullControl',$inherit,$prop,'Allow'))}
  $a.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'ReadAndExecute',$inherit,$prop,'Allow'))
  Set-Acl -LiteralPath $p -AclObject $a
}
function Assert-DataRoot([string]$candidate,[switch]$AllowLegacy){
  $target=Full $candidate;$local=Full (Join-Path (Full $InstallRoot) 'data')
  $legacy=Full (Join-Path $env:ProgramData ($product+'\'+$sid.Value))
  if($target -ne $local -and -not ($AllowLegacy -and $target -eq $legacy)){throw '运行数据路径与安装目录不匹配，已停止操作。'}
  Ensure-NoLinks $candidate
  if((Test-Path -LiteralPath $candidate) -and @(Get-ChildItem -LiteralPath $candidate -Recurse -Force|Where-Object {$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw '运行数据目录中出现链接，已保留数据。'}
}
function Remove-OwnedData([string]$candidate,[switch]$AllowLegacy){
  Assert-DataRoot $candidate -AllowLegacy:$AllowLegacy
  if(Test-Path -LiteralPath $candidate){Remove-Item -LiteralPath (Full $candidate) -Recurse -Force}
}
function Run([string]$exe,[string[]]$arguments,[int]$timeout=45000,$execution=$null){
  if($null -ne $execution -and $execution -isnot [System.Management.Automation.PSReference]){throw '配置检查诊断参数必须是引用。'}
  $proc=[Diagnostics.Process]::new()
  $clock=[Diagnostics.Stopwatch]::StartNew();$stdout=$null;$stderr=$null;$started=$false
  $details=[ordered]@{executable=[IO.Path]::GetFileName($exe);arguments=@($arguments);startedAt=[DateTime]::UtcNow.ToString('o');timeoutMs=$timeout;elapsedMs=0;timedOut=$false;exitCode=$null;stdout='';stderr='';stdoutLength=0;stderrLength=0;stdoutTruncated=$false;stderrTruncated=$false;error=$null}
  if($null -ne $execution){$execution.Value=$details}
  try {
    $quoted=@($arguments|ForEach-Object {'"'+$_.Replace('"','\"')+'"'})
    $proc.StartInfo=[Diagnostics.ProcessStartInfo]::new()
    $proc.StartInfo.FileName=$exe;$proc.StartInfo.Arguments=$quoted -join ' '
    $proc.StartInfo.UseShellExecute=$false;$proc.StartInfo.CreateNoWindow=$true
    $proc.StartInfo.RedirectStandardOutput=$true;$proc.StartInfo.RedirectStandardError=$true
    $proc.StartInfo.StandardOutputEncoding=$utf8;$proc.StartInfo.StandardErrorEncoding=$utf8
    try{if(-not $proc.Start()){throw '无法启动配置检查程序。'};$started=$true}catch{throw ('无法启动 '+$exe+'：'+$_.Exception.Message)}
    $stdout=$proc.StandardOutput.ReadToEndAsync();$stderr=$proc.StandardError.ReadToEndAsync()
    if(-not $proc.WaitForExit($timeout)){
      $details.timedOut=$true
      try{$proc.Kill();$null=$proc.WaitForExit(5000)}catch{}
      throw ('验证程序运行超时（外层期限 '+$timeout+' ms）。')
    }
    $output=$stdout.GetAwaiter().GetResult();$errorOutput=$stderr.GetAwaiter().GetResult()
    $details.exitCode=$proc.ExitCode
    if($proc.ExitCode -ne 0){$message=$output+$errorOutput;throw ('配置检查失败（exitCode='+$proc.ExitCode+'）。'+$message.Substring(0,[math]::Min(4000,$message.Length)))}
    return $output
  } catch {
    $details.error=$_.Exception.Message
    $failure=[InvalidOperationException]::new($details.error,$_.Exception);$failure.Data['Execution']=$details
    throw $failure
  } finally {
    $clock.Stop();$details.elapsedMs=[long]$clock.ElapsedMilliseconds
    if($started){try{if($proc.HasExited){$details.exitCode=$proc.ExitCode}}catch{}}
    foreach($stream in @(@{name='stdout';task=$stdout},@{name='stderr';task=$stderr})){
      if($null -eq $stream.task){continue}
      try{
        if($stream.task.Wait(1000)){$captured=$stream.task.GetAwaiter().GetResult();$details[$stream.name+'Length']=$captured.Length;$details[$stream.name+'Truncated']=$captured.Length -gt 32768;$details[$stream.name]=$captured.Substring(0,[math]::Min(32768,$captured.Length))}
        else{$details[$stream.name]='[output capture did not finish within cleanup budget]'}
      }catch{$details[$stream.name]='[output capture failed: '+$_.Exception.Message+']'}
    }
    $proc.Dispose()
  }
}
function Get-InputPaths([string]$base){return @{script=(Join-Path $base 'profiles\Script.js');base=(Join-Path $base 'config.yaml');live=(Join-Path $base 'clash-verge.yaml')}}
function Read-Inputs([string]$base,$fallback=$null){
  $paths=Get-InputPaths $base;$values=@{}
  foreach($key in $paths.Keys){if(Test-Path -LiteralPath $paths[$key]){$values[$key]=[IO.File]::ReadAllText($paths[$key])}elseif($null -ne $fallback){$values[$key]=$fallback.$key}else{throw ('缺少配置文件：'+$paths[$key])}}
  return $values
}
function Apply-Inputs([string]$base,$before,$after,[switch]$SkipMissing){
  $paths=Get-InputPaths $base
  foreach($key in $paths.Keys){if($SkipMissing -and -not (Test-Path -LiteralPath $paths[$key])){continue};if([IO.File]::ReadAllText($paths[$key]) -ne $before[$key]){throw 'Clash 配置正在变化，请稍后重试。'}}
  $written=@()
  try {foreach($key in @('script','base','live')){if($SkipMissing -and -not (Test-Path -LiteralPath $paths[$key])){continue};if($before[$key] -ne $after.$key){if([IO.File]::ReadAllText($paths[$key]) -ne $before[$key]){throw 'Clash 配置在安装期间发生变化，请重试。'};Atomic $paths[$key] $after.$key;$written+=@($key)}}}
  catch {foreach($key in $written){if([IO.File]::ReadAllText($paths[$key]) -eq $after.$key){Atomic $paths[$key] $before[$key]}};throw}
}
function Get-OwnedProcesses($record){
  $ownedExe=Full $record.executable;$ownedData=Full $record.dataRoot
  $escapedData=[regex]::Escape($ownedData)
  $dataToken=if($ownedData -match '\s'){'"'+$escapedData+'"'}else{'(?:"'+$escapedData+'"|'+$escapedData+')'}
  $dataArgument='(?i)(?:^|\s)--dir\s+'+$dataToken+'(?=\s|$)'
  $commandPrefix='(?i)^\s*(?:"[^"]+"|\S+)\s+'
  $exactDirectory='--dir\s+'+$dataToken+'\s*$'
  foreach($process in @(Get-CimInstance Win32_Process -Filter "Name='SteamDownloadBypass.exe'" -OperationTimeoutSec 5 -ErrorAction Stop)){
    if(-not $process.ExecutablePath -or -not $process.CommandLine){continue}
    if((Full $process.ExecutablePath) -ne $ownedExe -or $process.CommandLine -notmatch $dataArgument){continue}
    $role=if($process.CommandLine -match ($commandPrefix+$exactDirectory)){'worker'}elseif($process.CommandLine -match ($commandPrefix+'--sync-managed-ui\s+'+$exactDirectory)){'helper'}else{'other'}
    [pscustomobject]@{ProcessId=[long]$process.ProcessId;Role=$role}
  }
}
function Get-ClashUninstallState($record){
  # Window visibility is not process lifetime: minimized, tray and lightweight
  # clients still require the official online save path. The resident service
  # alone is deliberately absent from this query.
  $filter="Name='clash-verge.exe' OR Name='verge-mihomo.exe' OR Name='verge-mihomo-alpha.exe' OR Name='mihomo.exe' OR Name='clash-meta.exe'"
  try{$processes=@(Get-CimInstance Win32_Process -Filter $filter -OperationTimeoutSec 5 -ErrorAction Stop)}catch{throw ('无法查询 Clash 进程状态，未假定其已退出，已保留恢复资料：'+$_.Exception.Message)}
  $clients=@();$cores=@();$uncertainCores=@()
  foreach($process in $processes){
    $name=[string]$process.Name
    if($name -notin @('clash-verge.exe','verge-mihomo.exe','verge-mihomo-alpha.exe','mihomo.exe','clash-meta.exe')){throw 'Clash 进程查询返回了无法识别的结果，已保留恢复资料。'}
    try{
      $owner=Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -OperationTimeoutSec 5 -ErrorAction Stop
      if($null -eq $owner -or $owner.ReturnValue -ne 0 -or -not $owner.Sid){throw 'GetOwnerSid 未返回有效的进程所有者。'}
      $ownerSid=[Security.Principal.SecurityIdentifier]::new([string]$owner.Sid).Value
    }catch{throw ('无法确认 '+$name+'（PID '+$process.ProcessId+'）的账户归属，未假定 Clash 已退出，已保留恢复资料：'+$_.Exception.Message)}
    if($process.ProcessId -le 0){throw 'Clash 进程查询返回了无效的进程编号，已保留恢复资料。'}
    try{
      if($null -eq $process.CreationDate -or [string]::IsNullOrWhiteSpace([string]$process.CreationDate)){throw '进程未提供创建时间。'}
      $created=[DateTime]$process.CreationDate
      if($created -eq [DateTime]::MinValue -or $created -eq [DateTime]::MaxValue){throw '进程创建时间无效。'}
      $stamp=$created.ToUniversalTime().ToString('o')
    }catch{throw ('无法确认 '+$name+'（PID '+$process.ProcessId+'）的创建时间，不能排除进程已重启或编号复用，已保留恢复资料：'+$_.Exception.Message)}
    $token=$name+':'+$process.ProcessId+':'+$stamp
    $isOwner=$ownerSid -eq $record.ownerSid
    if($name -eq 'clash-verge.exe'){
      if($isOwner){$clients+=@($token)}
      continue
    }
    $usesProfile=$process.CommandLine -and ([string]$process.CommandLine).IndexOf((Full $record.base),[StringComparison]::OrdinalIgnoreCase) -ge 0
    if($isOwner -or $usesProfile){$cores+=@($token)}
    elseif($ownerSid -in @('S-1-5-18','S-1-5-19','S-1-5-20')){$uncertainCores+=@($token)}
    # A core belonging to another identified interactive account is not ours.
  }
  if(-not $clients.Count -and $uncertainCores.Count){throw ('Clash 客户端已退出，但仍发现服务账户运行的 mihomo 内核，无法确认配置归属，已保留恢复资料；请先正常退出对应 Clash 内核后重试。进程：'+($uncertainCores -join ', '))}
  if(-not $clients.Count -and $cores.Count){throw ('Clash 客户端已退出，但相关 mihomo 内核仍在运行，不能使用离线卸载，已保留恢复资料；请先正常退出对应 Clash 内核后重试。进程：'+($cores -join ', '))}
  $mode=if($clients.Count){'online'}else{'offline'}
  return [pscustomobject]@{mode=$mode;signature=((@($clients)+@($cores)+@($uncertainCores)|Sort-Object) -join '|');clients=@($clients);cores=@($cores);serviceCores=@($uncertainCores)}
}
function Assert-ClashUninstallState($record,$expected){
  $current=Get-ClashUninstallState $record
  if($current.mode -cne $expected.mode -or $current.signature -cne $expected.signature){throw '卸载期间 Clash 或相关内核的运行状态发生变化，已停止后续清理并保留恢复资料；请等待状态稳定后重新运行卸载。'}
}
function Read-WorkerControl($record){
  $controlPath=Join-Path (Full $record.dataRoot) 'worker-control.json'
  if(-not (Test-Path -LiteralPath $controlPath)){return $null}
  Ensure-NoLinks $controlPath
  if(-not (Test-Path -LiteralPath $controlPath -PathType Leaf)){throw '后台控制记录不是普通文件，已保留数据。'}
  try{$control=Json $controlPath}catch{throw '后台控制记录无法读取，未强制结束进程，已保留数据。'}
  if(($control.protocol -isnot [int] -and $control.protocol -isnot [long]) -or $control.protocol -ne 1){throw '后台停止协议不受支持，未强制结束进程，已保留数据。'}
  if($control.instanceId -isnot [string] -or $control.instanceId -cne $record.instanceId){throw '后台控制记录的安装实例不匹配，已停止清理并保留数据。'}
  if(($control.pid -isnot [int] -and $control.pid -isnot [long]) -or $control.pid -le 0 -or $control.pid -gt [uint32]::MaxValue){throw '后台控制记录的进程编号无效，已保留数据。'}
  return $control
}
function Stop-ElapsedMilliseconds([long]$started){return [math]::Floor(1000.0*([Diagnostics.Stopwatch]::GetTimestamp()-$started)/[Diagnostics.Stopwatch]::Frequency)}
function Wait-StopPoll {Start-Sleep -Milliseconds 200}
function Stop-OwnedTask($record,[switch]$Disable){
  if($record.version -notin @('4.0.0','4.0.1','4.0.1-r2','4.0.1 r2','4.0.1-r3','4.0.1 r3','4.0.1-r4','4.0.2','4.0.3','4.0.3-r2','4.0.3-r3','4.0.4')){throw '此管理器不支持该安装版本的停止协议，未修改任务或配置。'}
  $task=Get-ScheduledTask -TaskName $record.taskName -ErrorAction SilentlyContinue
  if($task -and (@($task.Actions).Count -ne 1 -or (Full $task.Actions[0].Execute) -ne (Full $record.executable) -or $task.Actions[0].Arguments -ne ('--dir "'+$record.dataRoot+'"'))){throw '同名计划任务属于其他程序，已停止操作。'}
  if($task -and $Disable){Disable-ScheduledTask -TaskName $record.taskName -ErrorAction Stop|Out-Null}
  $stopPath=Join-Path (Full $record.dataRoot) 'stop.request'
  Ensure-NoLinks $stopPath
  if((Test-Path -LiteralPath $stopPath) -and -not (Test-Path -LiteralPath $stopPath -PathType Leaf)){throw '后台停止标记不是普通文件，已保留数据。'}
  Save $stopPath @{protocol=1;instanceId=$record.instanceId;requestedAtUtc=[DateTime]::UtcNow.ToString('o')}
  $processes=@(Get-OwnedProcesses $record)
  $control=Read-WorkerControl $record
  if($null -ne $control){
    # A cooperative worker settles its owned GUI child before exiting. Never terminate
    # either process here: an accepted official Save may still be committing.
    $started=[Diagnostics.Stopwatch]::GetTimestamp()
    while($true){
      if(-not $processes.Count){return}
      if(@($processes|Where-Object {$_.Role -eq 'other'}).Count){throw '存在未识别的自有后台命令，未强制结束进程，已保留数据。'}
      $workers=@($processes|Where-Object {$_.Role -eq 'worker'})
      if($workers.Count -gt 1 -or ($workers.Count -eq 1 -and $workers[0].ProcessId -ne [long]$control.pid)){throw '控制记录与正在运行的后台进程不匹配，未强制结束进程，已保留数据。'}
      if((Stop-ElapsedMilliseconds $started) -ge 100000){throw '后台更新或界面保存仍未结束，已停止卸载并保留程序和 data；请等待其正常完成后重试，不要强制终止保存。'}
      Wait-StopPoll
      $processes=@(Get-OwnedProcesses $record)
      $control=Read-WorkerControl $record
      if($null -eq $control -and $processes.Count){throw '等待期间后台控制记录消失，未强制结束进程，已保留数据。'}
    }
  }
  if(-not $processes.Count){
    # The marker also prevents a queued cooperative launch from becoming a new writer.
    if($record.version -notin @('4.0.0','4.0.1','4.0.1-r2','4.0.1 r2','4.0.1-r3','4.0.1 r3','4.0.2')){return}
  }
  if($record.version -notin @('4.0.0','4.0.1','4.0.1-r2','4.0.1 r2','4.0.1-r3','4.0.1 r3','4.0.2')){throw '后台停止协议记录缺失，未强制结束进程，已保留数据。'}
  if(@($processes|Where-Object {$_.Role -ne 'worker'}).Count){throw '旧版控制记录缺失但仍有界面子进程或未知命令，未强制结束进程，已保留数据。'}
  # Only known legacy workers without a GUI child use their original stop path.
  # Recheck the marker protocol before falling back, in case a cooperative launch began.
  if(Test-Path -LiteralPath (Join-Path (Full $record.dataRoot) 'worker-control.json')){throw '后台停止协议在检查期间出现变化，已保留数据，请重试。'}
  if($task){Stop-ScheduledTask -TaskName $record.taskName -ErrorAction Stop}
  foreach($process in @(Get-OwnedProcesses $record)){
    if($process.Role -ne 'worker'){throw '旧版停止期间出现界面子进程或未知命令，未继续强制结束进程。'}
    Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $process.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
  }
  if(@(Get-OwnedProcesses $record).Count){throw '后台更新程序未能停止，未继续修改配置，已保留数据。'}
}
function Start-OwnedTask($record){
  Assert-DataRoot $record.dataRoot -AllowLegacy
  $stopPath=Join-Path (Full $record.dataRoot) 'stop.request'
  Ensure-NoLinks $stopPath
  if(Test-Path -LiteralPath $stopPath){if(-not (Test-Path -LiteralPath $stopPath -PathType Leaf)){throw '后台停止标记不是普通文件，未重新启动任务。'};Remove-Item -LiteralPath $stopPath -Force -ErrorAction Stop}
  $action=New-ScheduledTaskAction -Execute $record.executable -Argument ('--dir "'+$record.dataRoot+'"') -WorkingDirectory $record.installRoot
  $trigger=New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
  $principal=New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
  $setting=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval ([TimeSpan]::FromMinutes(1)) -Priority 7
  Register-ScheduledTask -TaskName $record.taskName -Action $action -Trigger $trigger -Principal $principal -Settings $setting -Description 'Steam download CDN updates and verified physical-interface bypass.' -Force|Out-Null
  Start-ScheduledTask -TaskName $record.taskName
}
function Write-LifecycleLog([string]$data,$entry){
  $events=Join-Path $data 'lifecycle-events.log';$previous=$events+'.1';$latest=Join-Path $data 'lifecycle-latest.json'
  $failure=Join-Path $data $(if($entry.action -eq 'InstallRollback'){'lifecycle-rollback-failure.json'}else{'lifecycle-failure.json'})
  foreach($p in @($data,$events,$previous,$latest,($latest+'.setup.tmp'),$failure,($failure+'.setup.tmp'))){Ensure-NoLinks $p}
  foreach($p in @($events,$previous,$latest,($latest+'.setup.tmp'),$failure,($failure+'.setup.tmp'))){if((Test-Path -LiteralPath $p) -and -not (Test-Path -LiteralPath $p -PathType Leaf)){throw '生命周期诊断目标不是普通文件。'}}
  $line=($entry|ConvertTo-Json -Depth 30 -Compress)+[Environment]::NewLine
  $bytes=$utf8.GetByteCount($line);if($bytes -gt 262144){throw '生命周期诊断记录超过大小限制。'}
  if((Test-Path -LiteralPath $events) -and (Get-Item -LiteralPath $events).Length+$bytes -gt 524288){Move-Item -LiteralPath $events -Destination $previous -Force}
  [IO.File]::AppendAllText($events,$line,$utf8)
  Save $latest $entry
  if($entry.event -like '*failed'){Save $failure $entry}
}
function Reload([string]$exe,[string]$data,[string]$action='Unknown',[string]$phase='reload'){
  $clock=[Diagnostics.Stopwatch]::StartNew();$startedAt=[DateTime]::UtcNow.ToString('o');$execution=$null
  $entry=[ordered]@{action=$action;phase=$phase;event='reload-started';startedAt=$startedAt;elapsedMs=0;outerTimeoutMs=150000;error=$null;execution=$null}
  try{Write-LifecycleLog $data $entry}catch{}
  try {
    $output=Run $exe @('--reload','--dir',$data) 150000 ([ref]$execution)
    $clock.Stop();$entry.event='reload-completed';$entry.elapsedMs=[long]$clock.ElapsedMilliseconds;$entry.execution=$execution
    if($output){try{$entry['nativeResult']=$output|ConvertFrom-Json}catch{}}
    try{Write-LifecycleLog $data $entry}catch{}
    return [pscustomobject]$entry
  } catch {
    $primary=$_.Exception;$clock.Stop();$entry.event='reload-failed';$entry.elapsedMs=[long]$clock.ElapsedMilliseconds
    $entry.error=$primary.Message.Substring(0,[math]::Min(16384,$primary.Message.Length));$entry.execution=if($null -ne $execution){$execution}else{$primary.Data['Execution']}
    $logged=$true;try{Write-LifecycleLog $data $entry}catch{$logged=$false}
    $location=Join-Path $data $(if($action -eq 'InstallRollback'){'lifecycle-rollback-failure.json'}else{'lifecycle-failure.json'});$logNote=if($logged){'诊断记录：'+$location}else{'诊断记录写入失败，原始错误已保留；预期位置：'+$location}
    $summary=$entry.error.Substring(0,[math]::Min(400,$entry.error.Length))
    $failure=[InvalidOperationException]::new(('内核完整配置刷新未确认（耗时 '+$entry.elapsedMs+' ms）。'+$logNote+'。具体原因：'+$summary),$primary)
    $failure.Data['LifecycleFailure']=$true;$failure.Data['Lifecycle']=$entry
    throw $failure
  }
}
function Assert-UiState($value){
  if($value.guiStatePreserved -isnot [bool] -or -not $value.guiStatePreserved){throw '未能确认 Clash 的焦点保护及窗口状态，已停止操作并保留恢复资料。'}
  if($value.monitor.foregroundUnchanged -isnot [bool]){throw 'Clash 后台同步缺少有效的原始前台状态诊断，已停止操作并保留恢复资料。'}
  foreach($flag in @('focusPreserved','noClashActivation','visibilityUnchanged','iconicStateUnchanged','windowExistenceUnchanged')){
    if($value.monitor.$flag -isnot [bool] -or -not $value.monitor.$flag){throw ('Clash 后台同步状态核验失败：'+$flag+'，已停止操作并保留恢复资料。')}
  }
}
function Assert-StandardClashBase([string]$candidate){
  if((Full $candidate) -ne (Full (Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'))){throw '4.0.4 仅支持当前账户的默认 Clash Verge Rev 配置目录，不支持便携版或自定义配置目录；安装目录仍可自由选择。'}
}
function Validate-Paths {
  $script:base=Full (Ini 'ClashBase');$script:steamDir=Full (Ini 'SteamDir');$script:core=Full (Ini 'Core');$script:pipe=Ini 'Pipe' 'verge-mihomo'
  Assert-StandardClashBase $base
  if($pipe -notmatch '^[a-zA-Z0-9._-]{1,100}$'){throw '接口名称无效。'}
  foreach($p in @($InstallRoot,$base,$steamDir,$core,$dataRoot)){Ensure-NoLinks $p}
  if((Full $InstallRoot) -eq ([IO.Path]::GetPathRoot($InstallRoot).TrimEnd('\'))){throw '请选择独立的程序子文件夹。'}
  foreach($other in @($base,$steamDir)){if((Full $InstallRoot) -eq $other -or $other.StartsWith((Full $InstallRoot)+'\',[StringComparison]::OrdinalIgnoreCase) -or (Full $InstallRoot).StartsWith($other+'\',[StringComparison]::OrdinalIgnoreCase)){throw '程序安装目录必须与 Steam 和 Clash 配置目录分开。'}}
  if(-not (Test-Path -LiteralPath (Join-Path $steamDir 'steam.exe') -PathType Leaf)){throw 'Steam 路径中没有 steam.exe。'}
  if(-not (Test-Path -LiteralPath $core -PathType Leaf) -or [IO.Path]::GetFileName($core) -notmatch '^(verge-mihomo(-alpha)?|mihomo|clash-meta)[.]exe$'){throw '请选择 Clash 自带的 mihomo 内核文件。'}
  foreach($name in @('config.yaml','clash-verge.yaml','profiles\Script.js')){if(-not (Test-Path -LiteralPath (Join-Path $base $name) -PathType Leaf)){throw 'Clash 配置目录不完整，请先运行一次 Clash Verge Rev。'}}
  $drive=[IO.DriveInfo]::new([IO.Path]::GetPathRoot((Full $InstallRoot)));if($drive.DriveFormat -notin @('NTFS','ReFS')){throw '请选择支持 Windows 权限的本地 NTFS 或 ReFS 磁盘。'}
  $currentScript=[IO.File]::ReadAllText((Join-Path $base 'profiles\Script.js'))
  $script:existing=$null
  if(Test-Path -LiteralPath (Join-Path $legacyDataRoot 'installation.json')){throw '检测到使用旧版 ProgramData 数据目录的安装，请先通过原卸载程序卸载。'}
  if(Test-Path -LiteralPath (Join-Path $dataRoot 'installation.json')){$script:existing=Json (Join-Path $dataRoot 'installation.json');if($existing.productId -ne $productId -or $existing.ownerSid -ne $sid.Value -or (Full $existing.installRoot) -ne (Full $InstallRoot) -or (Full $existing.base) -ne $base){throw '已存在其他位置的安装，请先卸载该安装后再更换位置。'}}
  if(-not $existing){
    if((Test-Path -LiteralPath $dataRoot) -and @(Get-ChildItem -LiteralPath $dataRoot -Force).Count){throw '运行数据目录已有内容但缺少有效安装记录，已停止操作。'}
    if($currentScript -match 'BEGIN STEAM TUN BYPASS|BEGIN STEAM DOWNLOAD BYPASS'){throw '该 Clash 配置已由其他 Steam 绕过程序管理。为避免影响现用版本，请不要重复安装。'}
    if((Test-Path -LiteralPath $InstallRoot) -and @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count){throw '请选择空文件夹作为安装位置。'}
  } else {throw '此账户已经安装该工具。如需重新安装或更换安装位置，请先卸载原安装。'}
  $sameTask=Get-ScheduledTask -TaskName ($product+'-'+$sid.Value) -ErrorAction SilentlyContinue
  if($sameTask -and -not $existing){throw '存在同名任务但缺少安装记录，已停止操作以保护现有任务。'}
}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent();$sid=$identity.User
$legacyDataRoot=Join-Path $env:ProgramData ($product+'\'+$sid.Value)
$dataRoot=if($InstallRoot){Join-Path (Full $InstallRoot) 'data'}else{''}
try {
  if($Action -eq 'Detect'){
    $steam='';foreach($key in @('HKCU:\Software\Valve\Steam','HKLM:\SOFTWARE\WOW6432Node\Valve\Steam','HKLM:\SOFTWARE\Valve\Steam')){if(Test-Path $key){$p=Get-ItemProperty $key;$candidate=if($p.SteamPath){$p.SteamPath}else{$p.InstallPath};if($candidate -and (Test-Path -LiteralPath (Join-Path $candidate 'steam.exe'))){$steam=$candidate;break}}}
    $candidate=Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev';$corePath=''
    $proc=Get-CimInstance Win32_Process -Filter "Name='verge-mihomo.exe'" -ErrorAction SilentlyContinue|Select-Object -First 1;if($proc.ExecutablePath){$corePath=$proc.ExecutablePath}
    if(-not $corePath){$proc=Get-CimInstance Win32_Process -Filter "Name='clash-verge.exe'" -ErrorAction SilentlyContinue|Select-Object -First 1;if($proc.ExecutablePath){$try=Join-Path (Split-Path -Parent $proc.ExecutablePath) 'verge-mihomo.exe';if(Test-Path -LiteralPath $try){$corePath=$try}}}
    Put 'SteamDir' $steam;Put 'ClashBase' $candidate;Put 'Core' $corePath;Put 'OwnerSid' $sid.Value;Put 'DataRoot' $dataRoot;Put 'OK' '1';exit 0
  }
  if(-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw '请以当前使用 Clash 的管理员账户安装。'}
  if($Action -eq 'Validate'){Validate-Paths;Put 'OK' '1';exit 0}
  if($Action -eq 'Install'){
    # NSIS copied only its known files into the selected directory after Validate.
    $script:base=Full (Ini 'ClashBase');$script:steamDir=Full (Ini 'SteamDir');$script:core=Full (Ini 'Core');$script:pipe=Ini 'Pipe' 'verge-mihomo'
    Assert-StandardClashBase $base
    $existing=$null;if(Test-Path -LiteralPath (Join-Path $dataRoot 'installation.json')){$existing=Json (Join-Path $dataRoot 'installation.json')}
    if($existing -and ($existing.productId -ne $productId -or $existing.ownerSid -ne $sid.Value -or (Full $existing.installRoot) -ne (Full $InstallRoot) -or (Full $existing.base) -ne $base)){throw '安装记录与目标路径不匹配。'}
    $current=Read-Inputs $base
    if(-not $existing -and $current.script -match 'BEGIN STEAM TUN BYPASS|BEGIN STEAM DOWNLOAD BYPASS'){throw '检测到其他版本正在管理此配置，已取消安装。'}
    $exe=Join-Path $InstallRoot 'SteamDownloadBypass.exe';$instance=if($existing){$existing.instanceId}else{[guid]::NewGuid().ToString()}
    $record=[pscustomobject]@{productId=$productId;version='4.0.4';dataLayout='install-directory';ownerSid=$sid.Value;instanceId=$instance;installRoot=(Full $InstallRoot);dataRoot=$dataRoot;base=$base;taskName=($product+'-'+$sid.Value);executable=$exe}
    $validator=Join-Path $InstallRoot 'MihomoValidator.exe'
    $settings=@{base=$base;work=$dataRoot;core=$validator;steam=(Join-Path $steamDir 'steam.exe');steamLog=(Join-Path $steamDir 'logs\content_log.txt');pipeName=$pipe;taskName=$record.taskName;instanceId=$instance;ownerSid=$sid.Value;pollSeconds=5;dnsRefreshSeconds=60;idleDnsRefreshSeconds=600;retainDays=7;maxIPs=1024;engine='4.0.4'}
    $beforeChanged=$false;$createdTask=$false;$createdData=$false;$installStartedAt=[DateTime]::UtcNow.ToString('o');$installClock=[Diagnostics.Stopwatch]::StartNew()
    try {
      Assert-DataRoot $dataRoot
      Protected-Directory $InstallRoot
      $createdData=-not (Test-Path -LiteralPath $dataRoot)
      Protected-Directory $dataRoot
      Save (Join-Path $dataRoot 'install-ui-check-input.json') @{base=$base;pipeName=$pipe}
      Run $exe @('--check-clash-ui',(Join-Path $dataRoot 'install-ui-check-input.json'),(Join-Path $dataRoot 'install-ui-check-output.json')) 15000|Out-Null
      $uiReady=Json (Join-Path $dataRoot 'install-ui-check-output.json')
      if($uiReady.ready -isnot [bool] -or -not $uiReady.ready){throw '未开始写入 Clash 配置：请运行当前账户的 Clash 并关闭设置对话框后重试安装。'}
      Assert-UiState $uiReady
      Copy-Item -LiteralPath $core -Destination $validator -Force
      if($existing){Stop-OwnedTask $existing}else{
        $manifest=Json (Join-Path $InstallRoot 'seed-domains.json')
        Save (Join-Path $dataRoot 'manifest.json') $manifest
        Save (Join-Path $dataRoot 'baseline.json') $current
        Save (Join-Path $dataRoot 'setup-input.json') @{inputs=$current;domains=$manifest.domains;instanceId=$instance}
        Run $exe @('--setup-config',(Join-Path $dataRoot 'setup-input.json'),(Join-Path $dataRoot 'setup-output.json'))|Out-Null
        $after=Json (Join-Path $dataRoot 'setup-output.json')
        $candidate=Join-Path $dataRoot 'setup-candidate.yaml';Atomic $candidate $after.live
        Run $validator @('-t','-d',$base,'-f',$candidate)|Out-Null
        Apply-Inputs $base $current $after;$beforeChanged=$true
      }
      Save (Join-Path $dataRoot 'settings.json') $settings;Save (Join-Path $dataRoot 'installation.json') $record
      Reload $exe $dataRoot 'Install' 'apply-installation'|Out-Null
      $createdTask=$true;Start-OwnedTask $record
      Save (Join-Path $InstallRoot 'installation.json') $record
      foreach($name in @('setup-input.json','setup-output.json','setup-candidate.yaml')){$p=Join-Path $dataRoot $name;if(Test-Path -LiteralPath $p){Remove-Item -LiteralPath $p -Force}}
      Put 'OK' '1';Put 'DataRoot' $dataRoot;Put 'OwnerSid' $sid.Value;Put 'Message' '安装完成，后台任务已启动。';exit 0
    } catch {
      $installFailure=$_;$recovered=$true;$rollbackError='';$keepDiagnostics=$installFailure.Exception.Data['LifecycleFailure'] -eq $true
      if($createdTask){try{Stop-OwnedTask $record;Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false -ErrorAction SilentlyContinue}catch{Put 'KeepFiles' '1';throw ([InvalidOperationException]::new(($installFailure.Exception.Message+' 后台停止未确认，未继续回滚：'+$_.Exception.Message),$installFailure.Exception))}}
      if($beforeChanged){try{
        $files=Get-InputPaths $base
        foreach($key in $files.Keys){$present=[IO.File]::ReadAllText($files[$key]);if($present -eq $after.$key){Atomic $files[$key] $current[$key]}elseif($present -ne $current[$key]){$recovered=$false}}
        Reload $exe $dataRoot 'InstallRollback' 'restore-installation'|Out-Null
      }catch{$recovered=$false;$rollbackError=$_.Exception.Message;$keepDiagnostics=$true}}
      if($existing){try{Start-OwnedTask $existing}catch{}}
      elseif($recovered -and $createdData -and -not $keepDiagnostics){
        try{Remove-OwnedData $dataRoot}catch{Put 'KeepFiles' '1';throw}
      }else{Put 'KeepFiles' '1'}
      if($keepDiagnostics){
        $installClock.Stop();$originalLifecycle=$installFailure.Exception.Data['Lifecycle']
        $primaryError=if($null -ne $originalLifecycle){$originalLifecycle.error}else{$installFailure.Exception.Message}
        $failureSummary=[ordered]@{action='Install';phase='installation';event='installation-failed';installationComplete=$false;startedAt=$installStartedAt;elapsedMs=[long]$installClock.ElapsedMilliseconds;error=$primaryError;rollbackError=$rollbackError;rollbackConfirmed=$recovered;execution=if($null -ne $originalLifecycle){$originalLifecycle.execution}else{$installFailure.Exception.Data['Execution']}}
        try{Write-LifecycleLog $dataRoot $failureSummary}catch{}
        $failureMessage='安装未完成，程序和 data 诊断资料已保留。诊断位置：'+(Join-Path $dataRoot 'lifecycle-failure.json')+'。具体原因：'+$primaryError.Substring(0,[math]::Min(400,$primaryError.Length))
        if($rollbackError){$failureMessage+=' 安装回滚也未确认，详见 lifecycle-rollback-failure.json。'}
        $failure=[InvalidOperationException]::new($failureMessage,$installFailure.Exception);$failure.Data['LifecycleFailure']=$true;$failure.Data['Lifecycle']=$failureSummary
        throw $failure
      }
      throw $installFailure
    }
  }
  if($Action -eq 'Uninstall'){
    Ensure-NoLinks $InstallRoot
    $record=Json (Join-Path $InstallRoot 'installation.json')
    if($record.productId -ne $productId -or $record.ownerSid -ne $sid.Value -or (Full $record.installRoot) -ne (Full $InstallRoot) -or (Full $record.executable) -ne (Full (Join-Path $InstallRoot 'SteamDownloadBypass.exe'))){throw '安装记录与当前账户不匹配，未进行卸载。'}
    Assert-DataRoot $record.dataRoot -AllowLegacy
    $dataRoot=Full $record.dataRoot
    Ensure-NoLinks $InstallRoot;Ensure-NoLinks $dataRoot;Ensure-NoLinks $record.base
    $uninstallStartedAt=[DateTime]::UtcNow.ToString('o');$uninstallClock=[Diagnostics.Stopwatch]::StartNew();$uninstallPhase='detect-clash';$clashState=$null
    try {
      $settings=Json (Join-Path $dataRoot 'settings.json')
      # Decide before modifying our task, then pin this process snapshot for the
      # whole transaction. A tray/minimized client always takes the online path.
      $clashState=Get-ClashUninstallState $record
      # Stop new writers and let any accepted GUI Save settle before inspecting
      # the interface or reading final ownership/configuration snapshots.
      $uninstallPhase='stop-owned-writers'
      Stop-OwnedTask $record -Disable
      Assert-ClashUninstallState $record $clashState
      if($clashState.mode -eq 'online'){
        $uninstallPhase='online-ui-preflight'
        Save (Join-Path $dataRoot 'uninstall-ui-check-input.json') @{base=$record.base;pipeName=$settings.pipeName;dataRoot=$dataRoot;instanceId=$record.instanceId}
        Run $record.executable @('--check-clash-ui',(Join-Path $dataRoot 'uninstall-ui-check-input.json'),(Join-Path $dataRoot 'uninstall-ui-check-output.json')) 15000|Out-Null
        $uiReady=Json (Join-Path $dataRoot 'uninstall-ui-check-output.json')
        if($uiReady.ready -isnot [bool] -or -not $uiReady.ready){throw '未开始清理配置：请保持当前账户的 Clash 运行，并关闭其设置对话框后重试。'}
        Assert-UiState $uiReady
      }
      $uninstallPhase='ownership-projection'
      $baseline=Json (Join-Path $dataRoot 'baseline.json');$current=Read-Inputs $record.base $baseline
      $manifest=Json (Join-Path $dataRoot 'manifest.json')
      $state=if(Test-Path -LiteralPath (Join-Path $dataRoot 'state.json')){Json (Join-Path $dataRoot 'state.json')}else{[pscustomobject]@{}}
      $domains=@(@($manifest.domains)+@($state.seedDomains)+@($state.learnedDomains.PSObject.Properties.Name)+@($state.managedDomainsHistory)|Where-Object {$_}|Select-Object -Unique)
      $managedCidrs=@(@($manifest.cidrs)+@($state.managedCidrs)+@($state.managedCidrsHistory)|Where-Object {$_}|Select-Object -Unique)
      $request=@{inputs=$current;baseline=$baseline;instanceId=$record.instanceId;managedCidrs=@($managedCidrs);managedDomains=@($domains)}
      Save (Join-Path $dataRoot 'remove-input.json') $request
      Run $record.executable @('--remove-config',(Join-Path $dataRoot 'remove-input.json'),(Join-Path $dataRoot 'remove-output.json'))|Out-Null
      $after=Json (Join-Path $dataRoot 'remove-output.json')
      Atomic (Join-Path $dataRoot 'remove-candidate.yaml') $after.live
      foreach($name in @('config.yaml','clash-verge.yaml','profiles\Script.js')){if(-not (Test-Path -LiteralPath (Join-Path $record.base $name))){throw 'Clash 配置文件不完整，已保留安装和恢复数据。'}}
      if(-not (Test-Path -LiteralPath $settings.core)){throw '缺少配置验证程序，已保留安装和恢复数据。'}
      Run $settings.core @('-t','-d',$record.base,'-f',(Join-Path $dataRoot 'remove-candidate.yaml'))|Out-Null
      $backup=Join-Path $dataRoot 'uninstall-backup.json'
      if(-not (Test-Path -LiteralPath $backup)){Save $backup @{before=$current;after=$after;managedCidrs=$managedCidrs;managedDomains=$domains;mode=$clashState.mode;time=[DateTime]::UtcNow.ToString('o')}}
      $uninstallPhase='apply-owned-cleanup'
      Assert-ClashUninstallState $record $clashState
      Run $record.executable @('--release-routes','--dir',$dataRoot)|Out-Null
      Assert-ClashUninstallState $record $clashState
      Apply-Inputs $record.base $current $after
      $request.base=$record.base;$request.routeState=$state
      if($clashState.mode -eq 'online'){
        $uninstallPhase='online-ui-save'
        Save (Join-Path $dataRoot 'uninstall-ui-input.json') @{base=$record.base;pipeName=$settings.pipeName;managedCidrs=$managedCidrs;baselineCidrs=@($after.baselineCidrs)}
        Run $record.executable @('--sync-clash-ui',(Join-Path $dataRoot 'uninstall-ui-input.json'),(Join-Path $dataRoot 'uninstall-ui-output.json')) 120000|Out-Null
        $ui=Json (Join-Path $dataRoot 'uninstall-ui-output.json')
        if($ui.synchronized -isnot [bool] -or -not $ui.synchronized -or $null -eq $ui.expectedCidrs){throw '未能确认 Clash 设置界面的排除项已同步。'}
        Assert-UiState $ui
        $uninstallPhase='online-reload'
        try{Reload $record.executable $dataRoot 'Uninstall' 'after-official-gui-save'|Out-Null}catch{throw ([InvalidOperationException]::new(('Clash 界面已保存，但'+$_.Exception.Message),$_.Exception))}
        $request.pipeName=$settings.pipeName;$request.expectedCidrs=@($ui.expectedCidrs)
        $verifyCommand='--verify-uninstall'
      }else{
        # No client or related core exists: there is no in-memory GUI/kernel
        # state to synchronize. Verify each cleaned file and owned routes only.
        $request.expectedInputs=@{script=$after.script;base=$after.base;live=$after.live}
        $verifyCommand='--verify-uninstall-offline'
      }
      $uninstallPhase='verify-cleanup'
      Save (Join-Path $dataRoot 'uninstall-verify-input.json') $request
      Run $record.executable @($verifyCommand,(Join-Path $dataRoot 'uninstall-verify-input.json'),(Join-Path $dataRoot 'uninstall-verify-output.json')) 30000|Out-Null
      $verified=Json (Join-Path $dataRoot 'uninstall-verify-output.json')
      if($verified.verified -isnot [bool] -or -not $verified.verified){throw '卸载后的配置或路由验证未通过。'}
      $uninstallPhase='remove-owned-task'
      Assert-ClashUninstallState $record $clashState
      if(Get-ScheduledTask -TaskName $record.taskName -ErrorAction SilentlyContinue){Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false -ErrorAction Stop}
      if(Get-ScheduledTask -TaskName $record.taskName -ErrorAction SilentlyContinue){throw '配置已清理，但启动任务未能删除；已保留 data，请重新运行卸载。'}
      $uninstallPhase='final-verification'
      if($clashState.mode -eq 'offline'){
        Run $record.executable @($verifyCommand,(Join-Path $dataRoot 'uninstall-verify-input.json'),(Join-Path $dataRoot 'uninstall-verify-output.json')) 30000|Out-Null
        $verified=Json (Join-Path $dataRoot 'uninstall-verify-output.json')
        if($verified.verified -isnot [bool] -or -not $verified.verified){throw '最终离线配置或路由验证未通过，已保留恢复资料。'}
      }
      Assert-ClashUninstallState $record $clashState
      $uninstallPhase='remove-owned-data'
      Remove-OwnedData $dataRoot -AllowLegacy
    } catch {
      # The official GUI may already have committed an updated memory state.
      # Never restore stale files underneath it or restart the updater here.
      Put 'KeepFiles' '1'
      $primary=$_.Exception;$uninstallClock.Stop();$knownLifecycle=$null;$execution=$null;$cursor=$primary
      while($null -ne $cursor){if($null -eq $knownLifecycle -and $null -ne $cursor.Data['Lifecycle']){$knownLifecycle=$cursor.Data['Lifecycle']};if($null -eq $execution -and $null -ne $cursor.Data['Execution']){$execution=$cursor.Data['Execution']};$cursor=$cursor.InnerException}
      $entry=[ordered]@{action='Uninstall';phase=$uninstallPhase;event='uninstall-failed';mode=if($null -ne $clashState){$clashState.mode}else{'undetermined'};startedAt=$uninstallStartedAt;elapsedMs=[long]$uninstallClock.ElapsedMilliseconds;error=$primary.Message.Substring(0,[math]::Min(16384,$primary.Message.Length));execution=$execution}
      # A reload failure already has richer native details. Append context without
      # replacing its original lifecycle-failure.json, even through a wrapper.
      if($null -ne $knownLifecycle){$entry.event='uninstall-failure-summary';$entry['originalPhase']=$knownLifecycle.phase}
      $logged=$true;try{Write-LifecycleLog $dataRoot $entry}catch{$logged=$false}
      $location=Join-Path $dataRoot 'lifecycle-failure.json';$logNote=if($logged){'诊断记录：'+$location}else{'诊断记录写入失败，原始错误已保留；预期位置：'+$location}
      $brief=$primary.Message.Substring(0,[math]::Min(400,$primary.Message.Length))
      $failure=[InvalidOperationException]::new(('卸载未完成，程序和 data 恢复资料已保留。'+$logNote+'。请等待后台保存正常结束、确认 Clash 状态后重试，不要删除 data 或强制终止保存。具体原因：'+$brief),$primary)
      $failure.Data['LifecycleFailure']=$true;$failure.Data['Lifecycle']=if($null -ne $knownLifecycle){$knownLifecycle}else{$entry}
      throw $failure
    }
    $legacyParent=Full (Join-Path $env:ProgramData $product)
    if((Full $dataRoot) -eq (Full $legacyDataRoot) -and (Test-Path -LiteralPath $legacyParent) -and -not @(Get-ChildItem -LiteralPath $legacyParent -Force).Count){Remove-Item -LiteralPath $legacyParent -Force}
    $message=if($clashState.mode -eq 'offline'){'卸载完成。Clash 已退出，已离线清理本工具的配置、排除网段、DNS 过滤、路由和启动任务。'}else{'卸载完成，Clash 当前配置、设置排除项及运行内核已同步清理，已移除本工具的路由和启动任务。'}
    Put 'OK' '1';Put 'Message' $message;exit 0
  }
} catch {Put 'OK' '0';Put 'Message' $_.Exception.Message;exit 1}
