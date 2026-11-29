<#
.SYNOPSIS
Exercises native reload diagnostics against isolated Windows named-pipe mocks.
.EXAMPLE
.\tests\Test-ReloadPipe.ps1 -OutputRoot "$env:TEMP\sdb-reload-results"
.EXAMPLE
.\tests\Test-ReloadPipe.ps1 -CandidateExe .\payload\SteamDownloadBypass.exe -LongDeadlineOnly
.NOTES
Requires Windows. Mocks use random sdb-diagnostic-* pipe names. No real Clash
configuration is read or modified. Fixtures explicitly disable system DNS flush.
BaselineExe is an optional legacy r2 comparison.
#>
param(
  [string]$CandidateExe=(Join-Path (Split-Path -Parent $PSScriptRoot) 'payload\SteamDownloadBypass.exe'),
  [string]$BaselineExe,
  [string]$OutputRoot,
  [string]$ExpectedCandidateHash,
  [switch]$IncludeLongDeadline,
  [switch]$LongDeadlineOnly
)
$ErrorActionPreference='Stop'
if(-not $OutputRoot){$OutputRoot=Join-Path ([IO.Path]::GetTempPath()) ('sdb-reload-regression-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,8))}
$OutputRoot=[IO.Path]::GetFullPath($OutputRoot)
$CandidateExe=[IO.Path]::GetFullPath($CandidateExe)
if(-not(Test-Path -LiteralPath $CandidateExe -PathType Leaf)){throw 'Candidate executable does not exist'}
$candidateHash=(Get-FileHash -LiteralPath $CandidateExe -Algorithm SHA256).Hash
if($ExpectedCandidateHash -and $candidateHash -cne $ExpectedCandidateHash){throw 'Candidate executable hash does not match the supplied release hash'}
if((Test-Path -LiteralPath $OutputRoot) -and @((Get-ChildItem -LiteralPath $OutputRoot -Force)).Count){throw 'OutputRoot must be a new or empty private test directory'}
[void][IO.Directory]::CreateDirectory($OutputRoot)
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.InteropServices;
public sealed class SdbRawCloseMock : IDisposable {
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool FlushFileBuffers(IntPtr handle);
  readonly string name, fault, runtimePath; readonly int delayMs, closeDelayMs, configStatus, dnsStatus;
  readonly object stateGate=new object(); string[] exclusions=new[]{"1.1.1.1/32"};
  readonly ConcurrentQueue<string> bodies=new ConcurrentQueue<string>();
  readonly CancellationTokenSource stop=new CancellationTokenSource();
  readonly ConcurrentDictionary<int,NamedPipeServerStream> active=new ConcurrentDictionary<int,NamedPipeServerStream>();
  readonly ConcurrentQueue<Task> handlers=new ConcurrentQueue<Task>();
  readonly ConcurrentQueue<string> requests=new ConcurrentQueue<string>();
  readonly ConcurrentQueue<string> events=new ConcurrentQueue<string>();
  readonly System.Diagnostics.Stopwatch clock=System.Diagnostics.Stopwatch.StartNew();
  NamedPipeServerStream listener; readonly Task accept; int sequence;
  public SdbRawCloseMock(string pipe,int responseDelay,int responseStatus,int flushStatus,string responseFault,int delayedClose,string source){
    if(!pipe.StartsWith("sdb-diagnostic-",StringComparison.Ordinal)||pipe.Contains("verge-mihomo"))throw new ArgumentException("Only diagnostic mock pipes are permitted");
    name=pipe;delayMs=responseDelay;configStatus=responseStatus;dnsStatus=flushStatus;fault=responseFault;closeDelayMs=delayedClose;runtimePath=Path.GetFullPath(source);
    listener=NewPipe();accept=Accept();
  }
  void Event(string value){events.Enqueue(clock.ElapsedMilliseconds+":"+value);}
  NamedPipeServerStream NewPipe(){return new NamedPipeServerStream(name,PipeDirection.InOut,8,PipeTransmissionMode.Byte,PipeOptions.Asynchronous,65536,65536);}
  async Task Accept(){try{while(!stop.IsCancellationRequested){
    var connected=listener;await connected.WaitForConnectionAsync(stop.Token);int id=Interlocked.Increment(ref sequence);
    active.TryAdd(id,connected);listener=NewPipe();handlers.Enqueue(Handle(connected,id));
  }}catch(OperationCanceledException){}catch(ObjectDisposedException){}catch(Exception e){Event("accept-error:"+e.GetType().Name+":"+e.Message);}}
  static string JsonString(string raw,string key){
    int at=raw.IndexOf("\""+key+"\"",StringComparison.Ordinal);if(at<0)return null;
    at=raw.IndexOf(':',at);if(at<0)throw new IOException("Malformed JSON property");
    for(at++;at<raw.Length&&char.IsWhiteSpace(raw[at]);at++){}
    if(at>=raw.Length||raw[at++]!='"')throw new IOException("Expected JSON string");
    var value=new StringBuilder();
    while(at<raw.Length){char c=raw[at++];if(c=='"')return value.ToString();if(c!='\\'){value.Append(c);continue;}if(at>=raw.Length)break;c=raw[at++];switch(c){case '"':case '\\':case '/':value.Append(c);break;case 'n':value.Append('\n');break;case 'r':value.Append('\r');break;case 't':value.Append('\t');break;case 'b':value.Append('\b');break;case 'f':value.Append('\f');break;case 'u':if(at+4>raw.Length)throw new IOException("Truncated JSON Unicode escape");value.Append((char)Convert.ToInt32(raw.Substring(at,4),16));at+=4;break;default:throw new IOException("Unexpected JSON escape");}}
    throw new IOException("Unterminated JSON string");
  }
  static string[] TunExclusions(string yaml){
    var values=new System.Collections.Generic.List<string>();bool tun=false,list=false;
    foreach(string line in yaml.Replace("\r","").Split('\n')){
      if(line=="tun:"){tun=true;continue;}
      if(tun&&line.Length>0&&!char.IsWhiteSpace(line[0]))break;
      if(!tun)continue;
      if(line.StartsWith("  route-exclude-address:",StringComparison.Ordinal)){list=true;continue;}
      if(list){var match=Regex.Match(line,"^\\s{2,}-\\s+(.+?)\\s*$");if(!match.Success)break;var value=match.Groups[1].Value.Trim();if(value.Length>1&&((value[0]=='\''&&value[value.Length-1]=='\'')||(value[0]=='\"'&&value[value.Length-1]=='\"')))value=value.Substring(1,value.Length-2);values.Add(value);}
    }
    return values.ToArray();
  }
  string ConfigJson(){lock(stateGate){return "{\"tun\":{\"enable\":true,\"route-exclude-address\":[\""+string.Join("\",\"",exclusions)+"\"]}}";}}
  void ApplyConfiguration(string body){
    string payload=JsonString(body,"payload");
    if(payload==null){string path=JsonString(body,"path");if(path==null||!string.Equals(Path.GetFullPath(path),runtimePath,StringComparison.OrdinalIgnoreCase))throw new IOException("Only the private fixture runtime path is accepted");payload=File.ReadAllText(runtimePath);}
    if(!Regex.IsMatch(payload,"(?m)^  enable: true\\r?$")||!payload.Contains("keep.example")||!payload.Contains("./providers/fixture.yaml"))throw new IOException("Payload lost the fixture TUN state or retained DNS/provider data");
    var updated=TunExclusions(payload);lock(stateGate){exclusions=updated;}
  }
  async Task Handle(NamedPipeServerStream pipe,int id){try{
    var buffer=new MemoryStream();var single=new byte[1];int header=-1,body=0;string raw="";
    while(true){int count=await pipe.ReadAsync(single,0,1,stop.Token);if(count==0)throw new IOException("Client closed before completing its request");buffer.WriteByte(single[0]);
      if(buffer.Length>65536)throw new IOException("Mock request exceeded the diagnostic limit");
      raw=Encoding.ASCII.GetString(buffer.ToArray());
      if(header<0){header=raw.IndexOf("\r\n\r\n",StringComparison.Ordinal);if(header>=0){foreach(string line in raw.Substring(0,header).Split(new[]{"\r\n"},StringSplitOptions.None))if(line.StartsWith("Content-Length:",StringComparison.OrdinalIgnoreCase))body=int.Parse(line.Substring(15).Trim());}}
      if(header>=0&&buffer.Length>=header+4+body)break;
    }
    string first=raw.Substring(0,raw.IndexOf("\r\n",StringComparison.Ordinal));requests.Enqueue(first);Event("request:"+first);
    bool config=first.StartsWith("PUT /configs ",StringComparison.Ordinal)||first.StartsWith("PUT /configs?",StringComparison.Ordinal);
    bool dns=first.StartsWith("POST /cache/dns/flush ",StringComparison.Ordinal);
        bool version=first.StartsWith("GET /version ",StringComparison.Ordinal),getConfig=first.StartsWith("GET /configs ",StringComparison.Ordinal),connections=first.StartsWith("GET /connections ",StringComparison.Ordinal),patch=first.StartsWith("PATCH /configs ",StringComparison.Ordinal);
    if(!config&&!dns&&!version&&!getConfig&&!connections&&!patch)throw new IOException("Unexpected mock endpoint: "+first);
    string requestBody=Encoding.UTF8.GetString(buffer.ToArray(),header+4,body);bodies.Enqueue(first+"\n"+requestBody);
    if(patch){if(!Regex.IsMatch(requestBody,"\\\"enable\\\"\\s*:\\s*true"))throw new IOException("PATCH omitted the current true TUN enable state");throw new IOException("Forced lifecycle reload unexpectedly used PATCH");}
    if(config&&delayMs>0)await Task.Delay(delayMs,stop.Token);
    if(config&&fault=="drop"){Event("mock-close-before-response");return;}
    if(config&&fault=="truncated-header"){
      var incomplete=Encoding.ASCII.GetBytes("HTTP/1.1 204 No Content\r\n");await pipe.WriteAsync(incomplete,0,incomplete.Length,stop.Token);await pipe.FlushAsync(stop.Token);FlushFileBuffers(pipe.SafePipeHandle.DangerousGetHandle());Event("truncated-header-sent");return;
    }
        int status=config?configStatus:dns?dnsStatus:200;
    if(config&&status==204)ApplyConfiguration(requestBody);
    string text=version?"{\"version\":\"isolated-fixture\"}":getConfig?ConfigJson():connections?"{\"connections\":[]}":status==204?"":(config?"{\"message\":\"diagnostic config rejection\"}":"{\"message\":\"diagnostic DNS failure\"}");
    byte[] payload=Encoding.UTF8.GetBytes(text);string response="HTTP/1.1 "+status+(status==204?" No Content":status==200?" OK":" Internal Server Error")+"\r\nConnection: close\r\n";
    if(status!=204)response+="Content-Type: application/json\r\nContent-Length: "+payload.Length+"\r\n";
    response+="\r\n";byte[] headers=Encoding.ASCII.GetBytes(response);await pipe.WriteAsync(headers,0,headers.Length,stop.Token);if(payload.Length>0)await pipe.WriteAsync(payload,0,payload.Length,stop.Token);await pipe.FlushAsync(stop.Token);Event("response-sent:"+status);
    // FlushFileBuffers confirms bytes reached the client. Dispose then closes
    // the handle; this test never calls DisconnectNamedPipe/Disconnect().
    bool drained=FlushFileBuffers(pipe.SafePipeHandle.DangerousGetHandle());Event(drained?"response-drained":"drain-result:"+Marshal.GetLastWin32Error());
    if(config&&closeDelayMs>0)await Task.Delay(closeDelayMs,stop.Token);
  }catch(OperationCanceledException){}catch(ObjectDisposedException){}catch(Exception e){Event("handler-error:"+e.GetType().Name+":"+e.Message);}finally{NamedPipeServerStream removed;active.TryRemove(id,out removed);pipe.Dispose();Event("handle-closed");}}
  public string[] Requests(){return requests.ToArray();}
  public string[] Bodies(){return bodies.ToArray();}
  public string[] Events(){return events.ToArray();}
  public void Dispose(){stop.Cancel();listener.Dispose();foreach(var pair in active)pair.Value.Dispose();try{accept.Wait(2000);}catch{}listener.Dispose();foreach(var pair in active)pair.Value.Dispose();try{Task.WaitAll(handlers.ToArray(),2000);}catch{}stop.Dispose();}
}
'@

function Invoke-Probe([string]$Exe,[string]$Label,$Case){
  $caseRoot=Join-Path $OutputRoot ($Label+'-'+$Case.name)
  $base=Join-Path $caseRoot 'base';$data=Join-Path $caseRoot 'data'
  [void][IO.Directory]::CreateDirectory($base);[void][IO.Directory]::CreateDirectory($data)
  $pipe='sdb-diagnostic-'+[guid]::NewGuid().ToString('N')
  $utf8=[Text.UTF8Encoding]::new($false)
  $runtime="tun:`n  enable: true`n  route-exclude-address:`n    - '1.1.1.1/32'`ndns:`n  fake-ip-filter-mode: blacklist`n  fake-ip-filter:`n    - 'keep.example'`nrule-providers:`n  fixture:`n    type: file`n    path: './providers/fixture.yaml'`nrules:`n  - MATCH,DIRECT`n"
  [void][IO.Directory]::CreateDirectory((Join-Path $base 'providers'))
  [IO.File]::WriteAllText((Join-Path $base 'providers\fixture.yaml'),"payload:`n  - DOMAIN,fixture.invalid`n",$utf8)
  [IO.File]::WriteAllText((Join-Path $base 'clash-verge.yaml'),$runtime,$utf8)
  [IO.File]::WriteAllText((Join-Path $data 'settings.json'),(@{pipeName=$pipe;base=$base;work=$data;instanceId=[guid]::NewGuid().ToString();flushSystemDns=$false}|ConvertTo-Json),$utf8)
  [IO.File]::WriteAllText((Join-Path $data 'baseline.json'),(@{script='function main(c){return c}';base=$runtime;live=$runtime}|ConvertTo-Json),$utf8)
  [IO.File]::WriteAllText((Join-Path $data 'manifest.json'),(@{domains=@('+.steamcontent.com');cidrs=@('8.8.8.8/32')}|ConvertTo-Json),$utf8)
  $beforeRuntimeHash=(Get-FileHash -LiteralPath (Join-Path $base 'clash-verge.yaml')).Hash
  $mock=[SdbRawCloseMock]::new($pipe,$Case.delay,$Case.configStatus,$Case.dnsStatus,$Case.fault,$Case.closeDelay,(Join-Path $base 'clash-verge.yaml'))
  $process=[Diagnostics.Process]::new();$watch=[Diagnostics.Stopwatch]::StartNew();$row=$null
  try{
    $start=[Diagnostics.ProcessStartInfo]::new();$start.FileName=$Exe;$start.WorkingDirectory=$caseRoot
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.WindowStyle=[Diagnostics.ProcessWindowStyle]::Hidden
    $start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    # The generated data directory cannot contain a double quote or end in a
    # backslash; quoting it directly also supports Windows PowerShell 5.1.
    $start.Arguments='--reload --dir "'+$data+'"'
    $process.StartInfo=$start;[void]$process.Start()
    $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
    $limit=15000;if($Case.ContainsKey('processLimit')){$limit=[int]$Case.processLimit}
    while(-not $process.WaitForExit(1000)){
      if($watch.ElapsedMilliseconds -gt $limit){$process.Kill();$process.WaitForExit();throw ('Diagnostic case exceeded its bounded process limit: '+$Case.name)}
    }
    $rawOut=$stdout.GetAwaiter().GetResult();$rawErr=$stderr.GetAwaiter().GetResult();$exit=$process.ExitCode
    $requests=@($mock.Requests());$puts=@($requests|Where-Object {$_ -match '^PUT /configs(?:\?| )'}).Count
    $diagnosticPath=Join-Path $data 'reload-latest.json';$diagnostic=$null
    if(Test-Path -LiteralPath $diagnosticPath){$diagnostic=Get-Content -LiteralPath $diagnosticPath -Raw -Encoding UTF8|ConvertFrom-Json}
    $eventsPath=Join-Path $data 'reload-events.log';$events=@();if(Test-Path -LiteralPath $eventsPath){$events=@(Get-Content -LiteralPath $eventsPath -Encoding UTF8|ForEach-Object {$_|ConvertFrom-Json})}
    $checks=[ordered]@{expectedExit=($exit -eq $Case.expectedExit);exactlyOneConfigPut=($puts -eq 1)}
    if($Label -eq 'candidate'){
            $checks.latestDiagnosticExists=($null -ne $diagnostic);$checks.eventsDiagnosticExists=($events.Count -gt 0)
      $checks.controllerWasProbed=(@($requests|Where-Object {$_ -match '^GET /version '}).Count -ge 1 -and @($requests|Where-Object {$_ -match '^GET /configs '}).Count -ge 1 -and @($requests|Where-Object {$_ -match '^GET /connections '}).Count -ge 1)
      $checks.privateRuntimeUnchanged=((Get-FileHash -LiteralPath (Join-Path $base 'clash-verge.yaml')).Hash -eq $beforeRuntimeHash)
      $checks.privatePipeSelected=($diagnostic.pipeName -eq $pipe)
      $checks.systemDnsFlushDisabled=((Get-Content -LiteralPath (Join-Path $data 'settings.json') -Raw -Encoding UTF8|ConvertFrom-Json).flushSystemDns -eq $false)
      $checks.forcedReloadDidNotPatch=(@($requests|Where-Object {$_ -match '^PATCH /configs '}).Count -eq 0)
      $checks.configRpcDiagnosticExists=($null -ne $diagnostic.configurationRPC)
      $checks.configBudgetRecorded=($diagnostic.configurationBudgetMs -eq 120000 -and $diagnostic.configurationRPC.totalBudgetMs -gt 0 -and $diagnostic.configurationRPC.totalBudgetMs -le 120000 -and $diagnostic.configurationRPC.ioTimeoutMs -eq 120000)
      $checks.appliedStateMatchesExit=($diagnostic.configurationApplied -eq ($Case.expectedExit -eq 0) -and $diagnostic.reloaded -eq ($Case.expectedExit -eq 0))
      if($Case.name -eq 'http-500'){
        $checks.httpErrorDetailRetained=($diagnostic.configurationRPC.httpStatus -eq 500 -and ($diagnostic.configurationRPC.error -match 'diagnostic config rejection'))
      }
      if($Case.name -eq 'dns-failure'){
        $checks.dnsWarningDetailRetained=($diagnostic.warning -match 'diagnostic DNS failure' -and $diagnostic.dnsFlushed -eq $false -and $diagnostic.dnsRPC.httpStatus -eq 500)
      }
      if($Case.expectedExit -eq 0){
        $checks.dnsAttempted=(@($requests|Where-Object {$_ -match '^POST /cache/dns/flush '}).Count -eq 1)
        $checks.configHttpSuccessRecorded=($diagnostic.configurationRPC.httpStatus -eq 204 -and $diagnostic.configurationRPC.phase -eq 'completed')
        if($Case.name -ne 'dns-failure'){$checks.dnsFlushed=($diagnostic.dnsFlushed -eq $true)}
      }else{$checks.dnsNotAttempted=(@($requests|Where-Object {$_ -match '^POST /cache/dns/flush '}).Count -eq 0)}
      if($Case.name -eq 'delayed-8650ms'){$checks.delayedReplyWasActuallyObserved=($diagnostic.configurationRPC.firstByteMs -ge 8500)}
      if($Case.name -eq 'deadline-120s'){
        $checks.finiteExpectedDeadline=($watch.ElapsedMilliseconds -ge 118000 -and $watch.ElapsedMilliseconds -lt 135000)
        $checks.timeoutDetailRetained=(($diagnostic.configurationRPC|ConvertTo-Json -Depth 20) -match 'timeout|timed out|deadline')
      }
    }
    $row=[ordered]@{label=$Label;case=$Case.name;elapsedMs=$watch.ElapsedMilliseconds;exitCode=$exit;stdout=$rawOut;stderr=$rawErr;requests=$requests;requestBodies=@($mock.Bodies());serverEvents=@($mock.Events());diagnostic=$diagnostic;events=$events;checks=$checks;passed=(@($checks.Values|Where-Object {-not $_}).Count -eq 0)}
    [IO.File]::WriteAllText((Join-Path $caseRoot 'probe-result.json'),($row|ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
  }finally{$process.Dispose();$mock.Dispose()}
  return [pscustomobject]$row
}

$cases=@(
  @{name='immediate-204';delay=0;configStatus=204;dnsStatus=204;fault='';closeDelay=0;expectedExit=0},
  @{name='delayed-8650ms';delay=8650;configStatus=204;dnsStatus=204;fault='';closeDelay=0;expectedExit=0},
  @{name='http-500';delay=0;configStatus=500;dnsStatus=204;fault='';closeDelay=0;expectedExit=1},
  @{name='dns-failure';delay=0;configStatus=204;dnsStatus=500;fault='';closeDelay=0;expectedExit=0},
  @{name='truncated-header';delay=0;configStatus=204;dnsStatus=204;fault='truncated-header';closeDelay=0;expectedExit=1},
  @{name='dropped-response';delay=0;configStatus=204;dnsStatus=204;fault='drop';closeDelay=0;expectedExit=1},
  @{name='complete-204-delayed-close';delay=0;configStatus=204;dnsStatus=204;fault='';closeDelay=8650;expectedExit=0}
)
$deadlineCase=@{name='deadline-120s';delay=130000;configStatus=204;dnsStatus=204;fault='';closeDelay=0;expectedExit=1;processLimit=135000}
if($LongDeadlineOnly){$cases=@($deadlineCase)}elseif($IncludeLongDeadline){$cases+=,$deadlineCase}
$results=@()
foreach($case in $cases){$row=Invoke-Probe $CandidateExe 'candidate' $case;$results+=,$row;Write-Output (($row|Select-Object label,case,elapsedMs,exitCode,passed,checks)|ConvertTo-Json -Depth 6 -Compress)}
$baselineHash=$null
if(-not $LongDeadlineOnly -and $BaselineExe -and(Test-Path -LiteralPath $BaselineExe -PathType Leaf)){
  $BaselineExe=[IO.Path]::GetFullPath($BaselineExe);$baselineHash=(Get-FileHash -LiteralPath $BaselineExe -Algorithm SHA256).Hash
  $baselineCase=@{name='delayed-8650ms';delay=8650;configStatus=204;dnsStatus=204;fault='';closeDelay=0;expectedExit=1}
  $row=Invoke-Probe $BaselineExe 'baseline-r2' $baselineCase;$results+=,$row;Write-Output (($row|Select-Object label,case,elapsedMs,exitCode,passed,checks)|ConvertTo-Json -Depth 6 -Compress)
}
$report=[ordered]@{realClashRequests=0;systemDnsFlushEnabled=$false;fixtureScope='Random diagnostic pipe; private profile, runtime YAML, baseline, manifest and owned data only';serverCloseMode='FlushFileBuffers then CloseHandle via Dispose; no DisconnectNamedPipe';candidateHash=$candidateHash;baselineHash=$baselineHash;passed=(@($results|Where-Object {-not $_.passed}).Count -eq 0);results=$results}
[IO.File]::WriteAllText((Join-Path $OutputRoot 'report.json'),($report|ConvertTo-Json -Depth 40),[Text.UTF8Encoding]::new($false))
Write-Output ('report='+[IO.Path]::GetFullPath((Join-Path $OutputRoot 'report.json')))
if(-not $report.passed){exit 1}
