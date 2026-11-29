param([string]$Cxx='g++',[string]$NsisRoot=$env:NSIS_ROOT,[switch]$PackageOnly,[switch]$TestBuild)
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
if($TestBuild -and $PackageOnly){throw '-TestBuild cannot be combined with -PackageOnly'}
if($TestBuild){
  $testRoot=Join-Path $root 'tests\build'
  New-Item -ItemType Directory -Path $testRoot -Force|Out-Null
  $testBinary=Join-Path $testRoot 'SteamDownloadBypass-tests.exe'
  Push-Location (Join-Path $root 'src')
  try {& $Cxx -std=c++17 -Os -DNDEBUG -DSDB_TEST_BUILD -s -static -municode -mwindows worker.cpp -o $testBinary -liphlpapi -lws2_32 -lshell32 -lole32 -loleaut32 -luuid -ladvapi32;if($LASTEXITCODE -ne 0){throw 'Test worker compilation failed'}}finally{Pop-Location}
  Get-Item -LiteralPath $testBinary|Select-Object Name,Length
  return
}
New-Item -ItemType Directory -Path (Join-Path $root 'dist') -Force|Out-Null
if(-not $NsisRoot){$NsisRoot=Join-Path $root 'tools\nsis-3.11'}
$compiler=Join-Path $NsisRoot 'Bin\makensis.exe'
if(-not (Test-Path -LiteralPath $compiler)){$compiler=Join-Path $NsisRoot 'makensis.exe'}
if(-not (Test-Path -LiteralPath $compiler)){throw 'Install NSIS or set NSIS_ROOT to its directory'}
if(-not $PackageOnly){
Push-Location (Join-Path $root 'src')
try {& $Cxx -std=c++17 -Os -DNDEBUG -s -static -municode -mwindows worker.cpp -o '..\payload\SteamDownloadBypass.exe' -liphlpapi -lws2_32 -lshell32 -lole32 -loleaut32 -luuid -ladvapi32;if($LASTEXITCODE -ne 0){throw 'Worker compilation failed'}}finally{Pop-Location}
foreach($file in @((Join-Path $root 'installer.nsi'),(Join-Path $root 'payload\Manage.ps1'))){[IO.File]::WriteAllText($file,[IO.File]::ReadAllText($file),[Text.UTF8Encoding]::new($true))}
Push-Location $root
try {& $compiler /V3 /INPUTCHARSET UTF8 installer.nsi;if($LASTEXITCODE -ne 0){throw 'Installer compilation failed'}}finally{Pop-Location}
}
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$dist=Join-Path $root 'dist'
function Write-Archive([string]$destination,[string]$inputRoot,[string[]]$entries,[switch]$Flatten){
  $temporary=$destination+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
  try{
    $zip=[IO.Compression.ZipFile]::Open($temporary,[IO.Compression.ZipArchiveMode]::Create)
    try{foreach($entry in $entries){$archiveName=if($Flatten){Split-Path -Leaf $entry}else{$entry};[IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,(Join-Path $inputRoot $entry),$archiveName,[IO.Compression.CompressionLevel]::Optimal)|Out-Null}}finally{$zip.Dispose()}
    Move-Item -LiteralPath $temporary -Destination $destination -Force
  }finally{if(Test-Path -LiteralPath $temporary){Remove-Item -LiteralPath $temporary -Force}}
}
$sourceEntries=@('src/worker.cpp','src/controller.hpp','src/live_controller.hpp','src/lifecycle.hpp','src/gui_sync.hpp','src/auto_sync.hpp','src/sync_projection.hpp','src/test_support.hpp','src/json.hpp','payload/Manage.ps1','payload/seed-domains.json','payload/ThirdPartyNotices.txt','payload/使用说明.txt','installer.nsi','build.ps1','BUILD.txt','README.md','CHANGELOG.md','TESTING.md','UNINSTALL-REPAIR.md','tests/native-tests.hpp','tests/test-integration-boundaries.hpp','tests/test-sync-cache.cpp','tests/test-uninstall-modes.ps1','tests/test-upgrade-management.ps1','tests/test-real-cores.cjs','tests/test-release-cli.ps1','tests/Test-ReloadPipe.ps1','tests/test-reload-lifecycle.ps1','tests/test-run-capture.ps1')
Write-Archive (Join-Path $dist 'SteamDownloadBypass-Source-4.2.0.zip') $root $sourceEntries
Write-Archive (Join-Path $dist 'SteamDownloadBypass-UninstallFix-4.2.0.zip') $root @('payload/SteamDownloadBypass.exe','payload/Manage.ps1','UNINSTALL-REPAIR.md') -Flatten
Copy-Item -LiteralPath (Join-Path $root 'payload\使用说明.txt') -Destination (Join-Path $dist '使用说明-4.2.0.txt') -Force
$shared=@('SteamDownloadBypass-Setup-4.2.0-x64.exe','SteamDownloadBypass-Source-4.2.0.zip','SteamDownloadBypass-UninstallFix-4.2.0.zip','使用说明-4.2.0.txt')
$hashes=@($shared|ForEach-Object {((Get-FileHash -LiteralPath (Join-Path $dist $_) -Algorithm SHA256).Hash.ToLower()+'  '+$_)})
[IO.File]::WriteAllText((Join-Path $dist 'SHA256SUMS-4.2.0.txt'),($hashes -join "`r`n")+"`r`n",[Text.UTF8Encoding]::new($false))
Copy-Item -LiteralPath (Join-Path $dist '使用说明-4.2.0.txt') -Destination (Join-Path $dist '使用说明.txt') -Force
Copy-Item -LiteralPath (Join-Path $dist 'SHA256SUMS-4.2.0.txt') -Destination (Join-Path $dist 'SHA256SUMS.txt') -Force
Write-Archive (Join-Path $dist 'SteamDownloadBypass-通用安装包-4.2.0.zip') $dist @($shared+@('SHA256SUMS-4.2.0.txt'))
Get-Item -LiteralPath (Join-Path $root 'dist\SteamDownloadBypass-Setup-4.2.0-x64.exe')|Select-Object Name,Length
