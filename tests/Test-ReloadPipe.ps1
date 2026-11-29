<#
.SYNOPSIS
Exercises native reload diagnostics against isolated Windows named-pipe mocks.
.EXAMPLE
.\tests\Test-ReloadPipe.ps1 -OutputRoot "$env:TEMP\sdb-reload-results"
.EXAMPLE
.\tests\Test-ReloadPipe.ps1 -CandidateExe .\payload\SteamDownloadBypass.exe -LongDeadlineOnly
.NOTES
Requires Windows. Mocks use random sdb-diagnostic-* pipe names. No real Clash
configuration is read or modified. BaselineExe is an optional r2 comparison.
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
[void][IO.Directory]::CreateDirectory($OutputRoot)
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.InteropServices;
public sealed class SdbRawCloseMock : IDisposable {
  [DllImport("kernel32.dll",SetLastError=true)] static extern bool FlushFileBuffers(IntPtr handle);
  readonly string name, fault; readonly int delayMs, closeDelayMs, configStatus, dnsStatus;
  readonly CancellationTokenSource stop=new CancellationTokenSource();
  readonly ConcurrentDictionary<int,NamedPipeServerStream> active=new ConcurrentDictionary<int,NamedPipeServerStream>();
  readonly ConcurrentQueue<Task> handlers=new ConcurrentQueue<Task>();
  readonly ConcurrentQueue<string> requests=new ConcurrentQueue<string>();
  readonly ConcurrentQueue<string> events=new ConcurrentQueue<string>();
  readonly System.Diagnostics.Stopwatch clock=System.Diagnostics.Stopwatch.StartNew();
  NamedPipeServerStream listener; readonly Task accept; int sequence;
  public SdbRawCloseMock(string pipe,int responseDelay,int responseStatus,int flushStatus,string responseFault,int delayedClose){
    if(!pipe.StartsWith("sdb-diagnostic-",StringComparison.Ordinal)||pipe.Contains("verge-mihomo"))throw new ArgumentException("Only diagnostic mock pipes are permitted");
    name=pipe;delayMs=responseDelay;configStatus=responseStatus;dnsStatus=flushStatus;fault=responseFault;closeDelayMs=delayedClose;
    listener=NewPipe();accept=Accept();
  }
  void Event(string value){events.Enqueue(clock.ElapsedMilliseconds+":"+value);}
  NamedPipeServerStream NewPipe(){return new NamedPipeServerStream(name,PipeDirection.InOut,8,PipeTransmissionMode.Byte,PipeOptions.Asynchronous,65536,65536);}
  async Task Accept(){try{while(!stop.IsCancellationRequested){
    var connected=listener;await connected.WaitForConnectionAsync(stop.Token);int id=Interlocked.Increment(ref sequence);
    active.TryAdd(id,connected);listener=NewPipe();handlers.Enqueue(Handle(connected,id));
  }}catch(OperationCanceledException){}catch(ObjectDisposedException){}catch(Exception e){Event("accept-error:"+e.GetType().Name+":"+e.Message);}}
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
    if(!config&&!dns)throw new IOException("Unexpected mock endpoint: "+first);
    if(config&&delayMs>0)await Task.Delay(delayMs,stop.Token);
    if(config&&fault=="drop"){Event("mock-close-before-response");return;}
    if(config&&fault=="truncated-header"){
      var incomplete=Encoding.ASCII.GetBytes("HTTP/1.1 204 No Content\r\n");await pipe.WriteAsync(incomplete,0,incomplete.Length,stop.Token);await pipe.FlushAsync(stop.Token);FlushFileBuffers(pipe.SafePipeHandle.DangerousGetHandle());Event("truncated-header-sent");return;
    }
    int status=config?configStatus:dnsStatus;string text=status==204?"":(config?"{\"message\":\"diagnostic config rejection\"}":"{\"message\":\"diagnostic DNS failure\"}");
    byte[] payload=Encoding.UTF8.GetBytes(text);string response="HTTP/1.1 "+status+(status==204?" No Content":" Internal Server Error")+"\r\nConnection: close\r\n";
    if(status!=204)response+="Content-Type: application/json\r\nContent-Length: "+payload.Length+"\r\n";
    response+="\r\n";byte[] headers=Encoding.ASCII.GetBytes(response);await pipe.WriteAsync(headers,0,headers.Length,stop.Token);if(payload.Length>0)await pipe.WriteAsync(payload,0,payload.Length,stop.Token);await pipe.FlushAsync(stop.Token);Event("response-sent:"+status);
    // FlushFileBuffers confirms bytes reached the client. Dispose then closes
    // the handle; this test never calls DisconnectNamedPipe/Disconnect().
    bool drained=FlushFileBuffers(pipe.SafePipeHandle.DangerousGetHandle());Event(drained?"response-drained":"drain-result:"+Marshal.GetLastWin32Error());
    if(config&&closeDelayMs>0)await Task.Delay(closeDelayMs,stop.Token);
  }catch(OperationCanceledException){}catch(ObjectDisposedException){}catch(Exception e){Event("handler-error:"+e.GetType().Name+":"+e.Message);}finally{NamedPipeServerStream removed;active.TryRemove(id,out removed);pipe.Dispose();Event("handle-closed");}}
  public string[] Requests(){return requests.ToArray();}
  public string[] Events(){return events.ToArray();}
  public void Dispose(){stop.Cancel();listener.Dispose();foreach(var pair in active)pair.Value.Dispose();try{accept.Wait(2000);}catch{}listener.Dispose();foreach(var pair in active)pair.Value.Dispose();try{Task.WaitAll(handlers.ToArray(),2000);}catch{}stop.Dispose();}
}
'@

function Invoke-Probe([string]$Exe,[string]$Label,$Case){
  $caseRoot=Join-Path $OutputRoot ($Label+'-'+$Case.name)
  $base=Join-Path $caseRoot 'base';$data=Join-Path $caseRoot 'data'
  [void][IO.Directory]::CreateDirectory($base);[void][IO.Directory]::CreateDirectory($data)
  $pipe='sdb-diagnostic-'+[guid]::NewGuid().ToString('N')
  [IO.File]::WriteAllText((Join-Path $data 'settings.json'),(@{pipeName=$pipe;base=$base}|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText((Join-Path $base 'clash-verge.yaml'),"port: 0`n",[Text.UTF8Encoding]::new($false))
  $mock=[SdbRawCloseMock]::new($pipe,$Case.delay,$Case.configStatus,$Case.dnsStatus,$Case.fault,$Case.closeDelay)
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
    if(Test-Path -LiteralPath $diagnosticPath){$diagnostic=Get-Content -LiteralPath $diagnosticPath -Raw|ConvertFrom-Json}
    $eventsPath=Join-Path $data 'reload-events.log';$events=@();if(Test-Path -LiteralPath $eventsPath){$events=@(Get-Content -LiteralPath $eventsPath|ForEach-Object {$_|ConvertFrom-Json})}
    $checks=[ordered]@{expectedExit=($exit -eq $Case.expectedExit);exactlyOneConfigPut=($puts -eq 1)}
    if($Label -eq 'candidate'){
      $checks.latestDiagnosticExists=($null -ne $diagnostic);$checks.eventsDiagnosticExists=($events.Count -gt 0)
      $checks.configRpcDiagnosticExists=($null -ne $diagnostic.configurationRPC)
      $checks.configBudgetRecorded=($diagnostic.configurationRPC.totalBudgetMs -eq 120000 -and $diagnostic.configurationRPC.ioTimeoutMs -eq 120000)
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
    $row=[ordered]@{label=$Label;case=$Case.name;elapsedMs=$watch.ElapsedMilliseconds;exitCode=$exit;stdout=$rawOut;stderr=$rawErr;requests=$requests;serverEvents=@($mock.Events());diagnostic=$diagnostic;events=$events;checks=$checks;passed=(@($checks.Values|Where-Object {-not $_}).Count -eq 0)}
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
$report=[ordered]@{realClashRequests=0;serverCloseMode='FlushFileBuffers then CloseHandle via Dispose; no DisconnectNamedPipe';candidateHash=$candidateHash;baselineHash=$baselineHash;passed=(@($results|Where-Object {-not $_.passed}).Count -eq 0);results=$results}
[IO.File]::WriteAllText((Join-Path $OutputRoot 'report.json'),($report|ConvertTo-Json -Depth 40),[Text.UTF8Encoding]::new($false))
Write-Output ('report='+[IO.Path]::GetFullPath((Join-Path $OutputRoot 'report.json')))
if(-not $report.passed){exit 1}
