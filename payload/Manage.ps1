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
function Reload([string]$exe,[string]$data){try{Run $exe @('--reload','--dir',$data) 15000|Out-Null;return $true}catch{return $false}}
function Validate-Paths {
  $script:base=Full (Ini 'ClashBase');$script:steamDir=Full (Ini 'SteamDir');$script:core=Full (Ini 'Core');$script:pipe=Ini 'Pipe' 'verge-mihomo'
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
    $existing=$null;if(Test-Path -LiteralPath (Join-Path $dataRoot 'installation.json')){$existing=Json (Join-Path $dataRoot 'installation.json')}
    if($existing -and ($existing.productId -ne $productId -or $existing.ownerSid -ne $sid.Value -or (Full $existing.installRoot) -ne (Full $InstallRoot) -or (Full $existing.base) -ne $base)){throw '安装记录与目标路径不匹配。'}
    $current=Read-Inputs $base
    if(-not $existing -and $current.script -match 'BEGIN STEAM TUN BYPASS|BEGIN STEAM DOWNLOAD BYPASS'){throw '检测到其他版本正在管理此配置，已取消安装。'}
    $exe=Join-Path $InstallRoot 'SteamDownloadBypass.exe';$instance=if($existing){$existing.instanceId}else{[guid]::NewGuid().ToString()}
    $record=[pscustomobject]@{productId=$productId;version='4.0.0';dataLayout='install-directory';ownerSid=$sid.Value;instanceId=$instance;installRoot=(Full $InstallRoot);dataRoot=$dataRoot;base=$base;taskName=($product+'-'+$sid.Value);executable=$exe}
    $validator=Join-Path $InstallRoot 'MihomoValidator.exe'
    $settings=@{base=$base;work=$dataRoot;core=$validator;steam=(Join-Path $steamDir 'steam.exe');steamLog=(Join-Path $steamDir 'logs\content_log.txt');pipeName=$pipe;taskName=$record.taskName;instanceId=$instance;ownerSid=$sid.Value;pollSeconds=5;dnsRefreshSeconds=60;idleDnsRefreshSeconds=600;retainDays=7;maxIPs=1024;engine='4.0.0'}
    $beforeChanged=$false;$createdTask=$false;$createdData=$false
    try {
      Assert-DataRoot $dataRoot
      Protected-Directory $InstallRoot
      $createdData=-not (Test-Path -LiteralPath $dataRoot)
      Protected-Directory $dataRoot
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
      Reload $exe $dataRoot|Out-Null
      $createdTask=$true;Start-OwnedTask $record
      Save (Join-Path $InstallRoot 'installation.json') $record
      foreach($name in @('setup-input.json','setup-output.json','setup-candidate.yaml')){$p=Join-Path $dataRoot $name;if(Test-Path -LiteralPath $p){Remove-Item -LiteralPath $p -Force}}
      Put 'OK' '1';Put 'DataRoot' $dataRoot;Put 'OwnerSid' $sid.Value;Put 'Message' '安装完成，后台任务已启动。';exit 0
    } catch {
      $recovered=$true
      if($createdTask){Stop-OwnedTask $record;Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false -ErrorAction SilentlyContinue}
      if($beforeChanged){try{
        $files=@{script=(Join-Path $base 'profiles\Script.js');base=(Join-Path $base 'config.yaml');live=(Join-Path $base 'clash-verge.yaml')}
        foreach($key in $files.Keys){$present=[IO.File]::ReadAllText($files[$key]);if($present -eq $after.$key){Atomic $files[$key] $current[$key]}elseif($present -ne $current[$key]){$recovered=$false}}
        Reload $exe $dataRoot|Out-Null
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
    Ensure-NoLinks $InstallRoot;Ensure-NoLinks $dataRoot;Ensure-NoLinks $record.base
    $baseline=Json (Join-Path $dataRoot 'baseline.json');$current=Read-Inputs $record.base $baseline;$settings=Json (Join-Path $dataRoot 'settings.json')
    $manifest=Json (Join-Path $dataRoot 'manifest.json')
    $state=if(Test-Path -LiteralPath (Join-Path $dataRoot 'state.json')){Json (Join-Path $dataRoot 'state.json')}else{[pscustomobject]@{seedDomains=@($manifest.domains);learnedDomains=[pscustomobject]@{};managedCidrs=@($manifest.cidrs)}}
    $domains=@($state.seedDomains)+@($state.learnedDomains.PSObject.Properties.Name)|Where-Object {$_}
    if(-not $domains){$domains=@((Json (Join-Path $dataRoot 'manifest.json')).domains)}
    Save (Join-Path $dataRoot 'remove-input.json') @{inputs=$current;baseline=$baseline;instanceId=$record.instanceId;managedCidrs=@($state.managedCidrs);managedDomains=@($domains)}
    Run $record.executable @('--remove-config',(Join-Path $dataRoot 'remove-input.json'),(Join-Path $dataRoot 'remove-output.json'))|Out-Null
    $after=Json (Join-Path $dataRoot 'remove-output.json')
    Atomic (Join-Path $dataRoot 'remove-candidate.yaml') $after.live
    $complete=@('config.yaml','clash-verge.yaml','profiles\Script.js'|Where-Object {-not (Test-Path -LiteralPath (Join-Path $record.base $_))}).Count -eq 0
    if($complete -and (Test-Path -LiteralPath $settings.core)){Run $settings.core @('-t','-d',$record.base,'-f',(Join-Path $dataRoot 'remove-candidate.yaml'))|Out-Null}
    Stop-OwnedTask $record
    try {
      Run $record.executable @('--release-routes','--dir',$dataRoot)|Out-Null
      Apply-Inputs $record.base $current $after -SkipMissing
    } catch {Start-OwnedTask $record;throw}
    Reload $record.executable $dataRoot|Out-Null
    Unregister-ScheduledTask -TaskName $record.taskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-OwnedData $dataRoot -AllowLegacy
    $legacyParent=Full (Join-Path $env:ProgramData $product)
    if((Full $dataRoot) -eq (Full $legacyDataRoot) -and (Test-Path -LiteralPath $legacyParent) -and -not @(Get-ChildItem -LiteralPath $legacyParent -Force).Count){Remove-Item -LiteralPath $legacyParent -Force}
    Put 'OK' '1';Put 'Message' '卸载完成，已移除本工具的路由、规则和启动任务。';exit 0
  }
} catch {Put 'OK' '0';Put 'Message' $_.Exception.Message;exit 1}
