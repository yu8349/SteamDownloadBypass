param([ValidateSet('Detect','Validate','PrepareUpgrade','RollbackUpgrade','Install','Uninstall')][string]$Action,[string]$InstallRoot,[string]$Options,[string]$Result,[string]$UpgradeBackup)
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
function Run([string]$exe,[string[]]$arguments,[int]$timeout=45000){
  $proc=[Diagnostics.Process]::new()
  try {
    $quoted=@($arguments|ForEach-Object {'"'+$_.Replace('"','\"')+'"'})
    $proc.StartInfo=[Diagnostics.ProcessStartInfo]::new()
    $proc.StartInfo.FileName=$exe;$proc.StartInfo.Arguments=$quoted -join ' '
    $proc.StartInfo.UseShellExecute=$false;$proc.StartInfo.CreateNoWindow=$true
    $proc.StartInfo.RedirectStandardOutput=$true;$proc.StartInfo.RedirectStandardError=$true
    try{if(-not $proc.Start()){throw '无法启动配置检查程序。'}}catch{throw ('无法启动 '+$exe+'：'+$_.Exception.Message)}
    $stdout=$proc.StandardOutput.ReadToEndAsync();$stderr=$proc.StandardError.ReadToEndAsync()
    if(-not $proc.WaitForExit($timeout)){try{$proc.Kill();$proc.WaitForExit()}catch{};throw '验证程序运行超时。'}
    $output=$stdout.GetAwaiter().GetResult();$errorOutput=$stderr.GetAwaiter().GetResult()
    if($proc.ExitCode -ne 0){$details=$output+$errorOutput;throw ('配置检查失败。'+$details.Substring(0,[math]::Min(900,$details.Length)))}
    return $output
  } finally {$proc.Dispose()}
}
function Read-Inputs([string]$base,$fallback=$null){
  $paths=@{script=(Join-Path $base 'profiles\Script.js');base=(Join-Path $base 'config.yaml');live=(Join-Path $base 'clash-verge.yaml')};$values=@{}
  foreach($key in $paths.Keys){if(Test-Path -LiteralPath $paths[$key]){$values[$key]=[IO.File]::ReadAllText($paths[$key])}elseif($null -ne $fallback){$values[$key]=$fallback.$key}else{throw ('缺少配置文件：'+$paths[$key])}}
  return $values
}
function Apply-Inputs([string]$base,$before,$after,[switch]$SkipMissing){
  $paths=@{script=(Join-Path $base 'profiles\Script.js');base=(Join-Path $base 'config.yaml');live=(Join-Path $base 'clash-verge.yaml')}
  foreach($key in $paths.Keys){if($SkipMissing -and -not (Test-Path -LiteralPath $paths[$key])){continue};if([IO.File]::ReadAllText($paths[$key]) -ne $before[$key]){throw 'Clash 配置正在变化，请稍后重试。'}}
  $written=@()
  try {foreach($key in @('script','base','live')){if($SkipMissing -and -not (Test-Path -LiteralPath $paths[$key])){continue};if($before[$key] -ne $after.$key){if([IO.File]::ReadAllText($paths[$key]) -ne $before[$key]){throw 'Clash 配置在安装期间发生变化，请重试。'};Atomic $paths[$key] $after.$key;$written+=@($key)}}}
  catch {foreach($key in $written){if([IO.File]::ReadAllText($paths[$key]) -eq $after.$key){Atomic $paths[$key] $before[$key]}};throw}
}
function Stop-OwnedTask($record){
  $task=Get-ScheduledTask -TaskName $record.taskName -ErrorAction SilentlyContinue
  if($task){if(@($task.Actions).Count -ne 1 -or (Full $task.Actions[0].Execute) -ne (Full $record.executable) -or $task.Actions[0].Arguments -ne ('--dir "'+$record.dataRoot+'"')){throw '同名计划任务属于其他程序，已停止操作。'};Stop-ScheduledTask -TaskName $record.taskName}
  $processes=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -eq $record.executable -and $_.CommandLine -and $_.CommandLine.Contains($record.dataRoot)})
  foreach($p in $processes){Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue;Wait-Process -Id $p.ProcessId -Timeout 10 -ErrorAction SilentlyContinue}
}
function Start-OwnedTask($record){
  $action=New-ScheduledTaskAction -Execute $record.executable -Argument ('--dir "'+$record.dataRoot+'"') -WorkingDirectory $record.installRoot
  $trigger=New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
  $principal=New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Highest
  $setting=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval ([TimeSpan]::FromMinutes(1)) -Priority 7
  Register-ScheduledTask -TaskName $record.taskName -Action $action -Trigger $trigger -Principal $principal -Settings $setting -Description 'Steam download CDN updates and verified physical-interface bypass.' -Force|Out-Null
  Start-ScheduledTask -TaskName $record.taskName
}
function Probe-Controller([string]$exe,[string]$base,[string]$pipe){
  $probeRoot=if($Options){Split-Path -Parent (Full $Options)}elseif($Result){Split-Path -Parent (Full $Result)}else{$PSScriptRoot}
  Ensure-NoLinks $probeRoot
  $probeName='controller-probe-'+[guid]::NewGuid().ToString('N')
  $request=Join-Path $probeRoot ($probeName+'-input.json');$response=Join-Path $probeRoot ($probeName+'-output.json')
  try {
    Save $request @{base=$base;pipeName=$pipe;ownerSid=$sid.Value}
    Run $exe @('--probe-controller',$request,$response) 30000|Out-Null
    $controller=Json $response
    if($controller.apiAvailable -ne $true -or -not $controller.pipeName -or -not $controller.runtimeConfigPath){throw 'mihomo 控制接口未通过检查，请确认 Clash 正在运行且账户一致。'}
    return $controller
  } finally {
    foreach($temporary in @($request,$response)) {if(Test-Path -LiteralPath $temporary){Remove-Item -LiteralPath $temporary -Force}}
  }
}
function Reload([string]$exe,[string]$data){Run $exe @('--reload','--dir',$data) 45000|Out-Null}
function Remove-Live([string]$exe,[string]$data){Run $exe @('--remove-live','--dir',$data) 45000|Out-Null}
$upgradeFiles=@('SteamDownloadBypass.exe','MihomoValidator.exe','Manage.ps1','seed-domains.json','ThirdPartyNotices.txt','使用说明.txt','installation.json','Uninstall.exe')
function Upgrade-Root {return Full (Join-Path (Full $InstallRoot) 'upgrade-backups')}
function Assert-RegisteredLocation {
  $key='HKCU:\Software\SteamDownloadBypass'
  if(-not (Test-Path -LiteralPath $key)){return}
  $registered=Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
  if(-not $registered.InstallRoot){return}
  try {
    $otherRoot=Full $registered.InstallRoot
    if($otherRoot -eq (Full $InstallRoot)){return}
    $recordPath=Join-Path $otherRoot 'installation.json'
    if(-not (Test-Path -LiteralPath $recordPath -PathType Leaf)){return}
    $other=Json $recordPath
    $valid=$other.productId -eq $productId -and $other.ownerSid -eq $sid.Value -and (Full $other.installRoot) -eq $otherRoot -and (Full $other.executable) -eq (Full (Join-Path $otherRoot 'SteamDownloadBypass.exe'))
  }catch{return}
  if($valid){throw '此账户已在其他目录安装本工具，请选择原目录覆盖，或先卸载后更换位置。'}
}
function Read-Existing([string]$expectedBase){
  Assert-RegisteredLocation
  $rootRecord=Join-Path $InstallRoot 'installation.json';$dataRecord=Join-Path $dataRoot 'installation.json'
  if(-not (Test-Path -LiteralPath $rootRecord) -and -not (Test-Path -LiteralPath $dataRecord)){return $null}
  if(-not (Test-Path -LiteralPath $rootRecord -PathType Leaf) -or -not (Test-Path -LiteralPath $dataRecord -PathType Leaf)){throw '已有安装记录不完整，请先恢复或卸载原安装。'}
  Assert-DataRoot $dataRoot
  $record=Json $rootRecord;$dataRecordValue=Json $dataRecord
  foreach($candidate in @($record,$dataRecordValue)){
    if($candidate.productId -ne $productId -or $candidate.ownerSid -ne $sid.Value -or (Full $candidate.installRoot) -ne (Full $InstallRoot) -or (Full $candidate.dataRoot) -ne (Full $dataRoot) -or (Full $candidate.executable) -ne (Full (Join-Path $InstallRoot 'SteamDownloadBypass.exe')) -or $candidate.taskName -ne ($product+'-'+$sid.Value) -or $candidate.dataLayout -ne 'install-directory' -or $candidate.version -notin @('4.0.0','4.1.0') -or -not $candidate.instanceId){throw '仅支持当前账户、同一目录内的 4.0/4.1 安装覆盖；旧 ProgramData 版本或其他位置请先卸载。'}
    if($expectedBase -and (Full $candidate.base) -ne (Full $expectedBase)){throw '覆盖安装必须继续使用原 Clash 配置目录。'}
  }
  if($record.instanceId -ne $dataRecordValue.instanceId -or $record.version -ne $dataRecordValue.version -or (Full $record.base) -ne (Full $dataRecordValue.base)){throw '根目录和 data 的安装记录不一致，请先恢复原安装。'}
  foreach($file in @('settings.json','baseline.json','manifest.json')){if(-not (Test-Path -LiteralPath (Join-Path $dataRoot $file) -PathType Leaf)){throw ('缺少升级所需运行文件：'+$file)}}
  foreach($file in $upgradeFiles){$candidate=Join-Path $InstallRoot $file;if(Test-Path -LiteralPath $candidate){Ensure-NoLinks $candidate;if(-not (Test-Path -LiteralPath $candidate -PathType Leaf)){throw '程序文件路径被目录占用，无法安全覆盖。'}}}
  return $record
}
function Task-Snapshot($record){
  $task=Get-ScheduledTask -TaskName $record.taskName -ErrorAction SilentlyContinue
  if($task -and (@($task.Actions).Count -ne 1 -or (Full $task.Actions[0].Execute) -ne (Full $record.executable) -or $task.Actions[0].Arguments -ne ('--dir "'+$record.dataRoot+'"'))){throw '同名计划任务属于其他程序，已停止升级。'}
  $running=@(Get-CimInstance Win32_Process|Where-Object {$_.ExecutablePath -eq $record.executable -and $_.CommandLine -and $_.CommandLine.Contains($record.dataRoot)}).Count -gt 0
  return @{registered=($null -ne $task);running=($running -or ($task -and $task.State -eq 'Running'));xml=$(if($task){Export-ScheduledTask -TaskName $record.taskName}else{''})}
}
function Restore-TaskSnapshot($record,$snapshot){
  $present=Get-ScheduledTask -TaskName $record.taskName -ErrorAction SilentlyContinue
  if($present){
    if(@($present.Actions).Count -ne 1 -or (Full $present.Actions[0].Execute) -ne (Full $record.executable) -or $present.Actions[0].Arguments -ne ('--dir "'+$record.dataRoot+'"')){throw '同名计划任务已被其他程序使用，未覆盖。'}
    Stop-ScheduledTask -TaskName $record.taskName
  }
  if($snapshot.registered){
    if(-not $snapshot.xml){throw '原计划任务备份缺失。'}
    Register-ScheduledTask -TaskName $record.taskName -Xml $snapshot.xml -Force|Out-Null
    if($snapshot.running){Start-ScheduledTask -TaskName $record.taskName}
  } else {
    if($present){Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false}
    if($snapshot.running){Start-Process -FilePath $record.executable -ArgumentList @('--dir',('"'+$record.dataRoot+'"')) -WorkingDirectory $record.installRoot -WindowStyle Hidden|Out-Null}
  }
}
function Capture-UpgradeMetadata([string]$target){
  $keys=@('HKCU:\Software\SteamDownloadBypass','HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass')
  $values=@()
  foreach($keyPath in $keys){
    $exists=Test-Path -LiteralPath $keyPath;$entries=@()
    if($exists){$key=Get-Item -LiteralPath $keyPath;foreach($name in $key.GetValueNames()){$entries+=@(@{name=$name;kind=$key.GetValueKind($name).ToString();value=$key.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)})}}
    $values+=@(@{path=$keyPath;exists=$exists;values=$entries})
  }
  Save (Join-Path $target 'registry.json') $values
  $menu=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)) 'Steam 下载直连助手'
  $shortcuts=@();$backupMenu=Join-Path $target 'shortcuts';New-Item -ItemType Directory -Path $backupMenu|Out-Null
  foreach($name in @('使用说明.lnk','卸载.lnk')){$source=Join-Path $menu $name;Ensure-NoLinks $source;if(Test-Path -LiteralPath $source -PathType Leaf){Copy-Item -LiteralPath $source -Destination (Join-Path $backupMenu $name);$shortcuts+=@($name)}}
  Save (Join-Path $target 'shortcuts.json') @{files=$shortcuts}
}
function Restore-UpgradeMetadata([string]$target){
  $allowedKeys=@('HKCU:\Software\SteamDownloadBypass','HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass')
  $allowedNames=@('InstallRoot','DisplayName','DisplayVersion','InstallLocation','UninstallString','QuietUninstallString','NoModify','NoRepair','EstimatedSize')
  foreach($entry in @(Json (Join-Path $target 'registry.json'))){
    if($entry.path -notin $allowedKeys){throw '升级注册表备份路径无效。'}
    if($entry.exists){
      if(-not (Test-Path -LiteralPath $entry.path)){New-Item -Path $entry.path -Force|Out-Null}
      $current=Get-Item -LiteralPath $entry.path;$originalNames=@($entry.values|ForEach-Object {$_.name})
      foreach($name in $current.GetValueNames()){if($name -in $allowedNames -and $name -notin $originalNames){Remove-ItemProperty -LiteralPath $entry.path -Name $name}}
      foreach($value in $entry.values){New-ItemProperty -LiteralPath $entry.path -Name $value.name -PropertyType $value.kind -Value $value.value -Force|Out-Null}
    }elseif(Test-Path -LiteralPath $entry.path){
      $current=Get-Item -LiteralPath $entry.path
      if($current.GetSubKeyNames().Count -or @($current.GetValueNames()|Where-Object {$_ -notin $allowedNames}).Count){throw '产品注册表项包含新内容，已保留。'}
      Remove-Item -LiteralPath $entry.path
    }
  }
  $menu=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)) 'Steam 下载直连助手'
  $shortcuts=Json (Join-Path $target 'shortcuts.json')
  foreach($name in @('使用说明.lnk','卸载.lnk')){
    $destination=Join-Path $menu $name;Ensure-NoLinks $destination
    if($name -in @($shortcuts.files)){if(-not (Test-Path -LiteralPath $menu)){New-Item -ItemType Directory -Path $menu|Out-Null};Copy-Item -LiteralPath (Join-Path $target ('shortcuts\'+$name)) -Destination $destination -Force}
    elseif(Test-Path -LiteralPath $destination -PathType Leaf){Remove-Item -LiteralPath $destination -Force}
  }
  if((Test-Path -LiteralPath $menu) -and -not @(Get-ChildItem -LiteralPath $menu -Force).Count){Remove-Item -LiteralPath $menu -Force}
}
function Assert-BackupRoot {
  $root=Upgrade-Root;Ensure-NoLinks $root;$ownerPath=Join-Path $root 'owner.json'
  if(Test-Path -LiteralPath $root){
    if(-not (Test-Path -LiteralPath $ownerPath -PathType Leaf)){throw '升级备份目录缺少所有权记录，已停止操作。'}
    $owner=Json $ownerPath
    if($owner.productId -ne $productId -or $owner.ownerSid -ne $sid.Value -or (Full $owner.installRoot) -ne (Full $InstallRoot)){throw '升级备份目录属于其他安装，已停止操作。'}
    Ensure-NoLinks $ownerPath
  }
  return $root
}
function Read-Upgrade([string]$candidate){
  if(-not $candidate){$candidate=Ini 'UpgradeBackup'}
  if(-not $candidate){return $null}
  $root=Assert-BackupRoot;$target=Full $candidate
  if((Full (Split-Path -Parent $target)) -ne $root -or (Split-Path -Leaf $target) -notmatch '^\d{8}-\d{6}-[a-f0-9]{32}$'){throw '升级备份路径不属于当前安装。'}
  Ensure-NoLinks $target
  if(-not (Test-Path -LiteralPath (Join-Path $target 'upgrade.json') -PathType Leaf)){throw '升级备份记录缺失。'}
  if(@(Get-ChildItem -LiteralPath $target -Recurse -Force|Where-Object {$_.Attributes -band [IO.FileAttributes]::ReparsePoint}).Count){throw '升级备份包含链接，已停止操作。'}
  $backup=Json (Join-Path $target 'upgrade.json')
  if($backup.format -ne 1 -or $backup.productId -ne $productId -or $backup.ownerSid -ne $sid.Value -or (Full $backup.installRoot) -ne (Full $InstallRoot) -or (Full $backup.dataRoot) -ne (Full $dataRoot) -or (Full $backup.backupRoot) -ne $target -or $backup.phase -notin @('preparing','prepared','installed','rolled-back','rollback-incomplete')){throw '升级备份身份记录不匹配，已停止操作。'}
  if(@($backup.existingFiles|Where-Object {$_ -notin $upgradeFiles}).Count){throw '升级备份声明了非程序文件，已停止操作。'}
  return $backup
}
function Save-Upgrade($backup){Save (Join-Path $backup.backupRoot 'upgrade.json') $backup}
function Hash-UpgradeFile([string]$file){
  $stream=[IO.File]::OpenRead($file);$sha=[Security.Cryptography.SHA256]::Create()
  try {return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','').ToLowerInvariant()}
  finally {$sha.Dispose();$stream.Dispose()}
}
function Remember-BackupFile($backup,[string]$file){
  $root=Full $backup.backupRoot;$full=Full $file
  if(-not $full.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)){throw '升级恢复文件不在备份目录内。'}
  Ensure-NoLinks $full
  if(-not (Test-Path -LiteralPath $full -PathType Leaf)){throw '升级恢复文件缺失。'}
  $relative=$full.Substring($root.Length+1)
  $backup.fileManifest=@(@($backup.fileManifest)+@($relative)|Select-Object -Unique);Save-Upgrade $backup
}
function Check-BackupSources($backup){
  $root=Full $backup.backupRoot
  if(-not $backup.fileManifest){throw '升级备份缺少完整文件清单。'}
  foreach($relative in $backup.fileManifest){
    if([IO.Path]::IsPathRooted($relative)){throw '升级备份声明了绝对源路径。'}
    $source=Full (Join-Path $root $relative)
    if(-not $source.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)){throw '升级备份源文件超出备份目录。'}
    Ensure-NoLinks $source
    if(-not (Test-Path -LiteralPath $source -PathType Leaf)){throw ('升级备份源文件缺失：'+$relative)}
    if($relative -notin @('rollback-live-snapshot.json','recovery\recovery-result.ini')){
      $expected=$backup.fileHashes.PSObject.Properties[$relative].Value
      if(-not $expected -or $expected -notmatch '^[a-fA-F0-9]{64}$' -or (Hash-UpgradeFile $source) -ne $expected){throw ('升级备份完整性校验失败：'+$relative)}
    }
  }
  foreach($relative in @('data\installation.json','data\settings.json','data\baseline.json','data\manifest.json','live-snapshot.json')+@($backup.existingFiles|ForEach-Object {'payload\'+$_})){
    if($relative -notin @($backup.fileManifest)){throw ('升级备份清单缺少必要文件：'+$relative)}
  }
}
function Check-UpgradeBackups {
  $root=Assert-BackupRoot
  if(-not (Test-Path -LiteralPath $root)){return}
  foreach($item in Get-ChildItem -LiteralPath $root -Force){
    if($item.Name -eq 'owner.json' -and -not $item.PSIsContainer){continue}
    if(-not $item.PSIsContainer){throw '升级备份目录包含未知文件，已保留程序和备份。'}
    $backup=Read-Upgrade $item.FullName
    if(-not $backup.fileManifest){
      $contents=@(Get-ChildItem -LiteralPath $item.FullName -Force)
      if($backup.phase -eq 'rolled-back' -and $contents.Count -eq 1 -and $contents[0].Name -eq 'upgrade.json' -and -not $contents[0].PSIsContainer){continue}
      throw '升级备份缺少文件清单，已保留。'
    }
    $expected=@($backup.fileManifest)
    foreach($file in Get-ChildItem -LiteralPath $item.FullName -Recurse -File -Force){$relative=$file.FullName.Substring($item.FullName.Length+1);if($relative -ne 'upgrade.json' -and $relative -notin $expected){throw '升级备份包含未知文件，卸载时已保留程序和备份。'}}
  }
}
function Remove-UpgradeBackups {
  $root=Upgrade-Root
  if(-not (Test-Path -LiteralPath $root)){return}
  Check-UpgradeBackups
  foreach($item in Get-ChildItem -LiteralPath $root -Directory -Force){$owned=Read-Upgrade $item.FullName;if((Full $owned.backupRoot) -ne (Full $item.FullName)){throw '升级备份路径发生变化。'};Remove-Item -LiteralPath (Full $item.FullName) -Recurse -Force}
  Remove-Item -LiteralPath (Join-Path $root 'owner.json') -Force
  if(@(Get-ChildItem -LiteralPath $root -Force).Count){throw '升级备份目录发生变化，已保留剩余文件。'}
  Remove-Item -LiteralPath $root -Force
}
function Prepare-Upgrade {
  $record=Read-Existing (Full (Ini 'ClashBase'))
  if(-not $record){Put 'UpgradeBackup' '';return}
  $root=Assert-BackupRoot
  if(-not (Test-Path -LiteralPath $root)){Protected-Directory $root;Save (Join-Path $root 'owner.json') @{format=1;productId=$productId;ownerSid=$sid.Value;installRoot=(Full $InstallRoot)}}
  $task=Task-Snapshot $record
  $target=Join-Path $root ((Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N'));Protected-Directory $target
  $backup=[pscustomobject]@{format=1;productId=$productId;ownerSid=$sid.Value;installRoot=(Full $InstallRoot);dataRoot=(Full $dataRoot);backupRoot=(Full $target);sourceVersion=$record.version;instanceId=$record.instanceId;phase='preparing';createdAt=[DateTime]::UtcNow.ToString('o');record=$record;task=$task;existingFiles=@();beforeInputs=$null;expectedInputs=$null;liveSnapshot=$false;fileManifest=@();fileHashes=@{}}
  Save-Upgrade $backup;Put 'UpgradeBackup' $target
  $recovery=Join-Path $target 'recovery';New-Item -ItemType Directory -Path $recovery|Out-Null
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Manage.ps1') -Destination (Join-Path $recovery 'Manage.ps1')
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'SteamDownloadBypass.exe') -Destination (Join-Path $recovery 'SteamDownloadBypass.exe')
  $escapedRoot=(Full $InstallRoot).Replace("'","''");$escapedBackup=(Full $target).Replace("'","''")
  $recoveryLines=@('$ErrorActionPreference=''Stop''',('& (Join-Path $PSScriptRoot ''Manage.ps1'') -Action RollbackUpgrade -InstallRoot '''+$escapedRoot+''' -UpgradeBackup '''+$escapedBackup+''' -Result (Join-Path $PSScriptRoot ''recovery-result.ini'')'),'exit $LASTEXITCODE')
  Atomic (Join-Path $recovery 'Recover-Upgrade.ps1') ($recoveryLines -join [Environment]::NewLine)
  Atomic (Join-Path $recovery '恢复说明.txt') '请以当前使用 Clash 的管理员账户打开 PowerShell，运行本目录的 Recover-Upgrade.ps1。它会恢复该升级前的程序、数据及启动任务；结果保存在 recovery-result.ini。不要分享此目录，其中包含个人运行数据。'
  Capture-UpgradeMetadata $target
  Stop-OwnedTask $record
  $backup.beforeInputs=Read-Inputs $record.base;$backup.expectedInputs=$backup.beforeInputs
  $payload=Join-Path $target 'payload';New-Item -ItemType Directory -Path $payload|Out-Null
  foreach($file in $upgradeFiles){$source=Join-Path $InstallRoot $file;if(Test-Path -LiteralPath $source -PathType Leaf){Copy-Item -LiteralPath $source -Destination (Join-Path $payload $file);$backup.existingFiles+=@($file)}}
  Copy-Item -LiteralPath $dataRoot -Destination (Join-Path $target 'data') -Recurse
  Save-Upgrade $backup
  $request=Join-Path $target 'live-snapshot-request.json'
  Save $request @{base=$record.base;pipeName='auto';ownerSid=$sid.Value;work=$dataRoot;flushSystemDns=$true}
  Run (Join-Path $PSScriptRoot 'SteamDownloadBypass.exe') @('--snapshot-live',$request,(Join-Path $target 'live-snapshot.json')) 45000|Out-Null
  $backup.liveSnapshot=$true;$backup.phase='prepared'
  $backup.fileManifest=@(Get-ChildItem -LiteralPath $target -Recurse -File -Force|Where-Object {$_.FullName -ne (Join-Path $target 'upgrade.json')}|ForEach-Object {$_.FullName.Substring($target.Length+1)})
  foreach($relative in $backup.fileManifest){$backup.fileHashes[$relative]=Hash-UpgradeFile (Join-Path $target $relative)}
  Save-Upgrade $backup
}
function Rollback-Upgrade {
  $backup=Read-Upgrade $UpgradeBackup
  if(-not $backup){throw '缺少升级备份路径，无法回滚。'}
  Put 'UpgradeBackup' $backup.backupRoot;$record=$backup.record
  if($Result -and (Full $Result) -eq (Full (Join-Path $backup.backupRoot 'recovery\recovery-result.ini'))){Remember-BackupFile $backup $Result}
  if($record.productId -ne $productId -or $record.ownerSid -ne $sid.Value -or $record.instanceId -ne $backup.instanceId -or (Full $record.installRoot) -ne (Full $InstallRoot) -or (Full $record.dataRoot) -ne (Full $dataRoot) -or (Full $record.executable) -ne (Full (Join-Path $InstallRoot 'SteamDownloadBypass.exe')) -or $record.taskName -ne ($product+'-'+$sid.Value)){throw '升级备份中的安装记录无效。'}
  $liveRestored=$true;$diskRestored=$true;$messages=@()
  if($backup.phase -eq 'preparing'){
    Restore-TaskSnapshot $record $backup.task
    $backup.phase='rolled-back';$backup.fileManifest=@(Get-ChildItem -LiteralPath $backup.backupRoot -Recurse -File -Force|Where-Object {$_.Name -ne 'upgrade.json'}|ForEach-Object {$_.FullName.Substring($backup.backupRoot.Length+1)});Save-Upgrade $backup
    Put 'LiveRestored' '1';Put 'Message' '升级准备未完成，原程序文件未覆盖，实时配置未修改，已恢复原启动任务。';return
  }
  # A corrupt backup must not stop an otherwise valid current worker or routes.
  Check-BackupSources $backup
  Stop-OwnedTask $record
  $liveSnapshotPath=Join-Path $backup.backupRoot 'live-snapshot.json'
  if(Test-Path -LiteralPath $liveSnapshotPath -PathType Leaf){
    try {
      $restoreSnapshot=Json $liveSnapshotPath
      $newDomains=@($restoreSnapshot.managedDomains);$newCidrs=@($restoreSnapshot.managedCidrs)
      $previousRestore=Join-Path $backup.backupRoot 'rollback-live-snapshot.json'
      if(Test-Path -LiteralPath $previousRestore -PathType Leaf){$previousSnapshot=Json $previousRestore;$newDomains+=@($previousSnapshot.managedDomains);$newCidrs+=@($previousSnapshot.managedCidrs)}
      if(Test-Path -LiteralPath (Join-Path $dataRoot 'live-ownership.json')){
        $newOwnership=Json (Join-Path $dataRoot 'live-ownership.json')
        $newDomains+=@($newOwnership.ownedDomains);$newCidrs+=@($newOwnership.ownedCidrs)
      }
      if(Test-Path -LiteralPath (Join-Path $dataRoot 'state.json')){
        $newState=Json (Join-Path $dataRoot 'state.json')
        $newDomains+=@($newState.seedDomains)+@($newState.learnedDomains.PSObject.Properties.Name);$newCidrs+=@($newState.managedCidrs)
      }
      $restoreSnapshot|Add-Member -NotePropertyName managedDomains -NotePropertyValue @($newDomains|Where-Object {$_}|Select-Object -Unique) -Force
      $restoreSnapshot|Add-Member -NotePropertyName managedCidrs -NotePropertyValue @($newCidrs|Where-Object {$_}|Select-Object -Unique) -Force
      $liveSnapshotPath=Join-Path $backup.backupRoot 'rollback-live-snapshot.json'
      Save $liveSnapshotPath $restoreSnapshot;Remember-BackupFile $backup $liveSnapshotPath
    }catch{$diskRestored=$false;$messages+=@($_.Exception.Message)}
  }
  if(Test-Path -LiteralPath (Join-Path $dataRoot 'state.json')){
    try {Run (Join-Path $PSScriptRoot 'SteamDownloadBypass.exe') @('--release-routes','--dir',$dataRoot) 30000|Out-Null}
    catch {$diskRestored=$false;$messages+=@('新版本临时路由释放失败：'+$_.Exception.Message)}
  }
  try {
    Check-BackupSources $backup
    $sourceData=Join-Path $backup.backupRoot 'data'
    if(-not (Test-Path -LiteralPath (Join-Path $sourceData 'installation.json') -PathType Leaf)){throw '备份运行数据不完整。'}
    $savedRecord=Json (Join-Path $sourceData 'installation.json')
    if($savedRecord.productId -ne $productId -or $savedRecord.ownerSid -ne $sid.Value -or $savedRecord.instanceId -ne $record.instanceId -or $savedRecord.version -ne $backup.sourceVersion -or $savedRecord.dataLayout -ne 'install-directory' -or (Full $savedRecord.installRoot) -ne (Full $InstallRoot) -or (Full $savedRecord.dataRoot) -ne (Full $dataRoot) -or (Full $savedRecord.base) -ne (Full $record.base)){throw '备份运行数据身份不匹配。'}
    foreach($file in $backup.existingFiles){if(-not (Test-Path -LiteralPath (Join-Path $backup.backupRoot ('payload\'+$file)) -PathType Leaf)){throw ('缺少备份程序文件：'+$file)}}
    Assert-DataRoot $dataRoot;Remove-OwnedData $dataRoot
    Copy-Item -LiteralPath $sourceData -Destination $dataRoot -Recurse
    foreach($file in $upgradeFiles){
      $target=Join-Path $InstallRoot $file;Ensure-NoLinks $target
      if($file -in $backup.existingFiles){Copy-Item -LiteralPath (Join-Path $backup.backupRoot ('payload\'+$file)) -Destination $target -Force}
      elseif(Test-Path -LiteralPath $target -PathType Leaf){Remove-Item -LiteralPath $target -Force}
    }
    $present=Read-Inputs $record.base $backup.beforeInputs
    foreach($key in @('script','base','live')){if($present[$key] -ne $backup.beforeInputs.$key -and $present[$key] -ne $backup.expectedInputs.$key){throw 'Clash 配置在升级期间发生变化，已保留用户修改。'}}
    Apply-Inputs $record.base $present $backup.beforeInputs -SkipMissing
    Restore-UpgradeMetadata $backup.backupRoot
  } catch {$diskRestored=$false;$messages+=@($_.Exception.Message)}
  if($backup.liveSnapshot -and (Test-Path -LiteralPath $liveSnapshotPath -PathType Leaf)){
    try {Run (Join-Path $PSScriptRoot 'SteamDownloadBypass.exe') @('--restore-live',$liveSnapshotPath) 45000|Out-Null}
    catch {$liveRestored=$false;$messages+=@($_.Exception.Message)}
  }else{$liveRestored=$false;$messages+=@('缺少实时配置快照。')}
  try {Restore-TaskSnapshot $record $backup.task}catch{$diskRestored=$false;$messages+=@($_.Exception.Message)}
  $backup.phase=if($diskRestored -and $liveRestored){'rolled-back'}else{'rollback-incomplete'};Save-Upgrade $backup
  Put 'LiveRestored' $(if($liveRestored){'1'}else{'0'})
  if(-not $diskRestored){throw ('升级回滚未完成，已保留备份。'+($messages -join ' '))}
  Put 'Message' $(if($liveRestored){'已恢复升级前的程序、数据、配置和启动任务。'}else{'已恢复旧程序、运行数据和启动任务；实时配置恢复未通过验证，已保留备份。'+($messages -join ' ')})
}

function Validate-Paths {
  $script:base=Full (Ini 'ClashBase');$script:steamDir=Full (Ini 'SteamDir');$script:core=Full (Ini 'Core');$script:pipe=Ini 'Pipe' 'auto'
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
  $script:existing=Read-Existing $base
  if(-not $existing){
    if((Test-Path -LiteralPath $dataRoot) -and @(Get-ChildItem -LiteralPath $dataRoot -Force).Count){throw '运行数据目录已有内容但缺少有效安装记录，已停止操作。'}
    if($currentScript -match 'BEGIN STEAM TUN BYPASS|BEGIN STEAM DOWNLOAD BYPASS'){throw '该 Clash 配置已由其他 Steam 绕过程序管理。为避免影响现用版本，请不要重复安装。'}
    if((Test-Path -LiteralPath $InstallRoot) -and @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count){throw '请选择空文件夹作为安装位置。'}
  } else {
    Check-UpgradeBackups
    Put 'Upgrade' '1';Put 'ExistingVersion' $existing.version
  }
  $sameTask=Get-ScheduledTask -TaskName ($product+'-'+$sid.Value) -ErrorAction SilentlyContinue
  if($sameTask -and -not $existing){throw '存在同名任务但缺少安装记录，已停止操作以保护现有任务。'}
  Probe-Controller (Join-Path $PSScriptRoot 'SteamDownloadBypass.exe') $base $pipe|Out-Null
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
    try {
      $detected=Read-Existing ''
      if($detected){
        $candidate=Full $detected.base
        $previousSettings=Json (Join-Path $dataRoot 'settings.json')
        if($previousSettings.steam -and [IO.Path]::GetFileName($previousSettings.steam) -eq 'steam.exe' -and (Test-Path -LiteralPath $previousSettings.steam -PathType Leaf)){$steam=Full (Split-Path -Parent $previousSettings.steam)}
      }
    }catch{}
    Put 'SteamDir' $steam;Put 'ClashBase' $candidate;Put 'Core' $corePath;Put 'OwnerSid' $sid.Value;Put 'DataRoot' $dataRoot;Put 'OK' '1';exit 0
  }
  if(-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw '请以当前使用 Clash 的管理员账户安装。'}
  if($Action -eq 'Validate'){Validate-Paths;Put 'OK' '1';exit 0}
  if($Action -eq 'PrepareUpgrade'){Prepare-Upgrade;Put 'OK' '1';exit 0}
  if($Action -eq 'RollbackUpgrade'){Rollback-Upgrade;Put 'OK' '1';exit 0}
  if($Action -eq 'Install'){
    # NSIS copied only its known files into the selected directory after Validate.
    $script:base=Full (Ini 'ClashBase');$script:steamDir=Full (Ini 'SteamDir');$script:core=Full (Ini 'Core');$script:pipe=Ini 'Pipe' 'auto'
    $existing=Read-Existing $base
    $upgrade=Read-Upgrade $UpgradeBackup
    if($existing){
      if(-not $upgrade -or $upgrade.phase -ne 'prepared' -or $upgrade.instanceId -ne $existing.instanceId -or $upgrade.sourceVersion -ne $existing.version){throw '覆盖安装必须先完成当前安装的升级备份。'}
    }elseif($upgrade){throw '升级备份与目标现有安装不匹配。'}
    $current=Read-Inputs $base
    if(-not $existing -and $current.script -match 'BEGIN STEAM TUN BYPASS|BEGIN STEAM DOWNLOAD BYPASS'){throw '检测到其他版本正在管理此配置，已取消安装。'}
    $exe=Join-Path $InstallRoot 'SteamDownloadBypass.exe';$instance=if($existing){$existing.instanceId}else{[guid]::NewGuid().ToString()}
    $record=[pscustomobject]@{productId=$productId;version='4.1.0';dataLayout='install-directory';ownerSid=$sid.Value;instanceId=$instance;installRoot=(Full $InstallRoot);dataRoot=$dataRoot;base=$base;taskName=($product+'-'+$sid.Value);executable=$exe}
    $validator=Join-Path $InstallRoot 'MihomoValidator.exe'
    $settings=@{pollSeconds=5;dnsRefreshSeconds=60;idleDnsRefreshSeconds=600;retainDays=7;maxIPs=1024}
    if($existing){$oldSettings=Json (Join-Path $dataRoot 'settings.json');foreach($property in $oldSettings.PSObject.Properties){$settings[$property.Name]=$property.Value}}
    $settings.base=$base;$settings.work=$dataRoot;$settings.core=$validator;$settings.steam=(Join-Path $steamDir 'steam.exe');$settings.steamLog=(Join-Path $steamDir 'logs\content_log.txt');$settings.pipeName=$pipe;$settings.taskName=$record.taskName;$settings.instanceId=$instance;$settings.ownerSid=$sid.Value;$settings.engine='4.1.0'
    # Validate runs before extraction; verify the live interface again before changing configuration.
    Probe-Controller $exe $base $pipe|Out-Null
    $beforeChanged=$false;$createdTask=$false;$createdData=$false
    try {
      Assert-DataRoot $dataRoot
      if($existing){Stop-OwnedTask $existing}
      Protected-Directory $InstallRoot
      $createdData=-not (Test-Path -LiteralPath $dataRoot)
      Protected-Directory $dataRoot
      Copy-Item -LiteralPath $core -Destination $validator -Force
      Save (Join-Path $dataRoot 'settings.json') $settings;Save (Join-Path $dataRoot 'installation.json') $record
      Save (Join-Path $InstallRoot 'installation.json') $record
      if($existing){
        if(-not (Test-Path -LiteralPath (Join-Path $dataRoot 'live-ownership.json'))){Run $exe @('--capture-live','--dir',$dataRoot) 30000|Out-Null}
      }else{
        $manifest=Json (Join-Path $InstallRoot 'seed-domains.json')
        Save (Join-Path $dataRoot 'manifest.json') $manifest
        Save (Join-Path $dataRoot 'baseline.json') $current
        Run $exe @('--capture-live','--dir',$dataRoot) 30000|Out-Null
        Save (Join-Path $dataRoot 'setup-input.json') @{inputs=$current;domains=$manifest.domains;instanceId=$instance}
        Run $exe @('--setup-config',(Join-Path $dataRoot 'setup-input.json'),(Join-Path $dataRoot 'setup-output.json'))|Out-Null
        $after=Json (Join-Path $dataRoot 'setup-output.json')
        $candidate=Join-Path $dataRoot 'setup-candidate.yaml';Atomic $candidate $after.live
        Run $validator @('-t','-d',$base,'-f',$candidate)|Out-Null
        Apply-Inputs $base $current $after;$beforeChanged=$true
      }
      Reload $exe $dataRoot
      $createdTask=$true;Start-OwnedTask $record
      Save (Join-Path $InstallRoot 'installation.json') $record
      foreach($name in @('setup-input.json','setup-output.json','setup-candidate.yaml')){$p=Join-Path $dataRoot $name;if(Test-Path -LiteralPath $p){Remove-Item -LiteralPath $p -Force}}
      if($upgrade){$upgrade.phase='installed';$upgrade.expectedInputs=Read-Inputs $base;Save-Upgrade $upgrade;Put 'UpgradeBackup' $upgrade.backupRoot}
      Put 'OK' '1';Put 'DataRoot' $dataRoot;Put 'OwnerSid' $sid.Value;Put 'Message' '安装完成，后台任务已启动。';exit 0
    } catch {
      if($upgrade){Put 'KeepFiles' '1';Put 'UpgradeBackup' $upgrade.backupRoot;throw}
      $recovered=$true
      if($createdTask){Stop-OwnedTask $record;Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false -ErrorAction SilentlyContinue}
      if($beforeChanged){try{
        $files=@{script=(Join-Path $base 'profiles\Script.js');base=(Join-Path $base 'config.yaml');live=(Join-Path $base 'clash-verge.yaml')}
        foreach($key in $files.Keys){$present=[IO.File]::ReadAllText($files[$key]);if($present -eq $after.$key){Atomic $files[$key] $current[$key]}elseif($present -ne $current[$key]){$recovered=$false}}
        Remove-Live $exe $dataRoot
      }catch{$recovered=$false}}
      if($existing){try{Start-OwnedTask $existing}catch{}}
      elseif($recovered -and $createdData){
        try{Remove-OwnedData $dataRoot}catch{Put 'KeepFiles' '1';throw}
      }else{Put 'KeepFiles' '1'}
      throw
    }
  }
  if($Action -eq 'Uninstall'){
    Ensure-NoLinks $InstallRoot
    $record=Json (Join-Path $InstallRoot 'installation.json')
    if($record.productId -ne $productId -or $record.ownerSid -ne $sid.Value -or (Full $record.installRoot) -ne (Full $InstallRoot) -or (Full $record.executable) -ne (Full (Join-Path $InstallRoot 'SteamDownloadBypass.exe'))){throw '安装记录与当前账户不匹配，未进行卸载。'}
    Assert-DataRoot $record.dataRoot -AllowLegacy
    $dataRoot=Full $record.dataRoot
    Check-UpgradeBackups
    Ensure-NoLinks $InstallRoot;Ensure-NoLinks $dataRoot;Ensure-NoLinks $record.base
    $baseline=Json (Join-Path $dataRoot 'baseline.json');$current=Read-Inputs $record.base $baseline;$settings=Json (Join-Path $dataRoot 'settings.json')
    $manifest=Json (Join-Path $dataRoot 'manifest.json')
    $state=if(Test-Path -LiteralPath (Join-Path $dataRoot 'state.json')){Json (Join-Path $dataRoot 'state.json')}else{[pscustomobject]@{seedDomains=@($manifest.domains);learnedDomains=[pscustomobject]@{};managedCidrs=@($manifest.cidrs)}}
    $domains=@($state.seedDomains)+@($state.learnedDomains.PSObject.Properties.Name)|Where-Object {$_}
    if(-not $domains){$domains=@((Json (Join-Path $dataRoot 'manifest.json')).domains)}
    $managedCidrs=@($state.managedCidrs)
    if(Test-Path -LiteralPath (Join-Path $dataRoot 'live-ownership.json')){
      $ownership=Json (Join-Path $dataRoot 'live-ownership.json')
      $domains=@(@($domains)+@($ownership.ownedDomains)|Where-Object {$_}|Select-Object -Unique)
      $managedCidrs=@(@($managedCidrs)+@($ownership.ownedCidrs)|Where-Object {$_}|Select-Object -Unique)
    }
    Save (Join-Path $dataRoot 'remove-input.json') @{inputs=$current;baseline=$baseline;instanceId=$record.instanceId;managedCidrs=@($managedCidrs);managedDomains=@($domains)}
    Run $record.executable @('--remove-config',(Join-Path $dataRoot 'remove-input.json'),(Join-Path $dataRoot 'remove-output.json'))|Out-Null
    $after=Json (Join-Path $dataRoot 'remove-output.json')
    Atomic (Join-Path $dataRoot 'remove-candidate.yaml') $after.live
    $complete=@('config.yaml','clash-verge.yaml','profiles\Script.js'|Where-Object {-not (Test-Path -LiteralPath (Join-Path $record.base $_))}).Count -eq 0
    if($complete -and (Test-Path -LiteralPath $settings.core)){Run $settings.core @('-t','-d',$record.base,'-f',(Join-Path $dataRoot 'remove-candidate.yaml'))|Out-Null}
    Stop-OwnedTask $record
    $filesApplied=$false
    try {
      Run $record.executable @('--release-routes','--dir',$dataRoot)|Out-Null
      Apply-Inputs $record.base $current $after -SkipMissing;$filesApplied=$true
      Remove-Live $record.executable $dataRoot
    } catch {
      $originalError=$_.Exception.Message
      $restored=$true
      if($filesApplied){
        $paths=@{script=(Join-Path $record.base 'profiles\Script.js');base=(Join-Path $record.base 'config.yaml');live=(Join-Path $record.base 'clash-verge.yaml')}
        foreach($key in $paths.Keys){
          if(Test-Path -LiteralPath $paths[$key]){
            $present=[IO.File]::ReadAllText($paths[$key])
            if($present -eq $after.$key){Atomic $paths[$key] $current[$key]}elseif($present -ne $current[$key]){$restored=$false}
          }
        }
        if($restored){try{Reload $record.executable $dataRoot}catch{$restored=$false}}
      }
      try{Start-OwnedTask $record}catch{$restored=$false}
      if(-not $restored){throw ('卸载未完成，已保留程序和运行数据；部分配置需要检查。'+$originalError)}
      throw ('卸载未完成，已恢复后台任务并保留程序和运行数据。'+$originalError)
    }
    Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-UpgradeBackups
    Remove-OwnedData $dataRoot -AllowLegacy
    $legacyParent=Full (Join-Path $env:ProgramData $product)
    if((Full $dataRoot) -eq (Full $legacyDataRoot) -and (Test-Path -LiteralPath $legacyParent) -and -not @(Get-ChildItem -LiteralPath $legacyParent -Force).Count){Remove-Item -LiteralPath $legacyParent -Force}
    Put 'OK' '1';Put 'Message' '卸载完成，已移除本工具的路由、规则和启动任务。';exit 0
  }
} catch {Put 'OK' '0';Put 'Message' $_.Exception.Message;exit 1}
