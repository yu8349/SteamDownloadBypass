#pragma once

// Only this small scheduler resides in the download worker. COM, accessibility
// trees and the 20ms window monitor live in a short-lived child process.
namespace sdb_auto {
static bool confirmed(const J& result,const std::string& token,const std::vector<std::string>& expected){
  try {
    if(text(result,"syncToken")!=token)return false;
    for(auto key:{"synchronized","guiStatePreserved","verifiedFiles","verifiedCore"})if(!result.at(key).is_boolean()||!result.at(key).get<bool>())return false;
    auto monitor=result.at("monitor");
    if(!monitor.at("foregroundUnchanged").is_boolean())return false;
    for(auto key:{"focusPreserved","noClashActivation","visibilityUnchanged","iconicStateUnchanged","windowExistenceUnchanged"})if(!monitor.at(key).is_boolean()||!monitor.at(key).get<bool>())return false;
    auto values=result.at("expectedCidrs");if(!values.is_array()||!std::all_of(values.begin(),values.end(),[](const J&value){return value.is_string();}))return false;
    return sdb_gui::canonicalSet(strings(values))==sdb_gui::canonicalSet(expected);
  }catch(...){return false;}
}
struct Policy {
  std::set<std::string> verifiedTarget;
  bool verifiedOnce=false;
  long long firstPending=0,lastAttempt=0,retryAt=0;
  unsigned failures=0;
  bool pending(const std::vector<std::string>& target,const std::vector<std::string>& core)const{
    auto desired=sdb_gui::canonicalSet(target);
    return !verifiedOnce||desired!=verifiedTarget||desired!=sdb_gui::canonicalSet(core);
  }
  bool ready(long long now,bool needs,bool busy,bool available,bool stopping){
    if(!needs){firstPending=0;return false;}
    if(!firstPending)firstPending=now;
    return !busy&&available&&!stopping&&now-firstPending>=5000&&(!lastAttempt||now-lastAttempt>=30000)&&now>=retryAt;
  }
  void launched(long long now){lastAttempt=now;firstPending=0;}
  void success(const std::vector<std::string>& target){verifiedTarget=sdb_gui::canonicalSet(target);verifiedOnce=true;failures=0;retryAt=0;}
  void failed(long long now){failures=std::min(failures+1,4u);retryAt=now+std::min<long long>(300000,60000LL<<(failures-1));}
};
class Child {
  HANDLE process=nullptr,job=nullptr;
  fs::path directory;
  long long started=0;
  bool overdueReported=false;
  bool commitChecked=false,unresolvedCommit=false;
  std::uint64_t commitStamp=0;
public:
  Policy policy;
  std::string lastError,lastSuccess,token,instanceId;
  std::vector<std::string> launchedTarget;
  bool wanted=true;
  explicit Child(fs::path data):directory(std::move(data)){}
  bool active()const{return process!=nullptr;}
  bool stopping()const{return fs::exists(directory/L"stop.request");}
  bool blocked(){
    auto file=directory/L"ui-sync-commit.json";auto current=stamp(file);
    if(!commitChecked||current!=commitStamp){commitChecked=true;commitStamp=current;unresolvedCommit=false;if(fs::exists(file)){if(!current)unresolvedCommit=true;else try{auto value=readJson(file);auto pending=sdb_gui::managedCommitPending(value);sdb_gui::managedCommitExpected(value,instanceId);unresolvedCommit=pending;}catch(...){unresolvedCommit=true;}}}
    return unresolvedCommit;
  }
  void close(){if(process){CloseHandle(process);process=nullptr;}if(job){CloseHandle(job);job=nullptr;}}
  std::optional<J> poll(){
    if(!active())return {};
    if(WaitForSingleObject(process,0)!=WAIT_OBJECT_0){
      if(!overdueReported&&nowMs()-started>105000){overdueReported=true;lastError="Clash settings synchronization is unconfirmed; waiting for its existing Save to settle before any further configuration writes";policy.failed(nowMs());return J{{"event","ui-synchronization-unconfirmed"},{"error",lastError}};}
      return {};
    }
    DWORD code=1;GetExitCodeProcess(process,&code);close();
    J result=J::object();try{auto file=directory/L"ui-sync-output.json";if(fs::file_size(file)>1048576)throw std::runtime_error("Synchronization response exceeded safety limit");result=readJson(file);}catch(const std::exception&e){result["error"]=e.what();}
    if(code==0&&confirmed(result,token,launchedTarget)&&!blocked()){policy.success(launchedTarget);lastSuccess=iso();lastError.clear();return J{{"event","ui-synchronization-completed"},{"expectedCount",launchedTarget.size()},{"saved",result.value("saved",false)},{"added",result.value("addedCidrs",J::array()).size()},{"removed",result.value("removedCidrs",J::array()).size()}};}
    lastError=text(result,"error","Clash settings synchronization was not independently confirmed");policy.failed(nowMs());return J{{"event","ui-synchronization-deferred"},{"error",lastError},{"retryAfterMs",policy.retryAt-nowMs()}};
  }
  void launch(J request,const std::vector<std::string>& target){
    if(active()||stopping())throw std::runtime_error("Clash settings synchronization is busy or stopping");
    wchar_t executable[32768]{};if(!GetModuleFileNameW(nullptr,executable,32768))throw std::runtime_error("Cannot locate the synchronization executable");
    token=std::to_string(GetCurrentProcessId())+"-"+std::to_string(nowMs());request["syncToken"]=token;
    writeJson(directory/L"ui-sync-input.json",request);std::error_code removeError;fs::remove(directory/L"ui-sync-output.json",removeError);
    Handle newJob(CreateJobObjectW(nullptr,nullptr));if(!newJob.h||newJob.h==INVALID_HANDLE_VALUE)throw std::runtime_error("Cannot create synchronization lifetime job");
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};limits.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if(!SetInformationJobObject(newJob.h,JobObjectExtendedLimitInformation,&limits,sizeof(limits)))throw std::runtime_error("Cannot configure synchronization lifetime job");
    auto command=std::wstring(L"\"")+executable+L"\" --sync-managed-ui --dir \""+directory.wstring()+L"\"";
    STARTUPINFOW startup{};startup.cb=sizeof(startup);PROCESS_INFORMATION child{};
    if(!CreateProcessW(executable,command.data(),nullptr,nullptr,FALSE,CREATE_NO_WINDOW|CREATE_SUSPENDED,nullptr,directory.c_str(),&startup,&child))throw std::runtime_error("Cannot start background settings synchronization: "+std::to_string(GetLastError()));
    Handle childProcess(child.hProcess),childThread(child.hThread);
    if(!AssignProcessToJobObject(newJob.h,childProcess.h)){TerminateProcess(childProcess.h,1);WaitForSingleObject(childProcess.h,5000);throw std::runtime_error("Cannot bind synchronization process lifetime");}
    if(ResumeThread(childThread.h)==DWORD(-1)){TerminateProcess(childProcess.h,1);WaitForSingleObject(childProcess.h,5000);throw std::runtime_error("Cannot resume synchronization process");}
    process=childProcess.h;childProcess.h=nullptr;job=newJob.h;newJob.h=nullptr;started=nowMs();overdueReported=false;launchedTarget=target;policy.launched(started);
  }
  J status()const{return {{"guiSyncPending",wanted||active()||unresolvedCommit},{"guiSyncInProgress",active()},{"guiSyncUnconfirmedCommit",unresolvedCommit},{"guiSyncLastError",lastError.empty()?J(nullptr):J(lastError)},{"guiSyncLastSuccessfulAt",lastSuccess.empty()?J(nullptr):J(lastSuccess)},{"guiSyncHelperOverdue",active()&&nowMs()-started>105000}};}
  ~Child(){close();}
};
static void selfTest(){
  Policy p;std::vector<std::string>a{"1.1.1.1/32"},b{"1.1.1.1/32","8.8.8.8/32"};
  require(p.pending(a,a),"A fresh worker skipped GUI verification");require(!p.ready(1000,true,false,true,false)&&p.ready(6000,true,false,true,false),"GUI updates were not batched");
  p.launched(6000);p.success(a);require(!p.pending(a,a)&&p.pending(b,a),"Confirmed CIDRs caused repeated synchronization or new addresses were missed");
  require(!p.ready(10000,true,true,true,false)&&!p.ready(40000,true,false,false,false)&&!p.ready(40000,true,false,true,true),"Busy, offline or stopping worker launched a GUI helper");
  p.failed(40000);require(!p.ready(50000,true,false,true,false)&&p.ready(101000,true,false,true,false),"Failed GUI synchronization ignored retry backoff");
  for(int i=0;i<10;i++)p.failed(200000);require(p.retryAt==500000,"GUI retry backoff was not bounded");
  J monitor={{"foregroundUnchanged",true},{"focusPreserved",true},{"noClashActivation",true},{"visibilityUnchanged",true},{"iconicStateUnchanged",true},{"windowExistenceUnchanged",true}};
  J result={{"syncToken","token"},{"synchronized",true},{"guiStatePreserved",true},{"verifiedFiles",true},{"verifiedCore",true},{"monitor",monitor},{"expectedCidrs",a}};
  require(confirmed(result,"token",a)&&!confirmed(result,"old",a)&&!confirmed(result,"token",b),"Unmatched GUI transaction response was accepted");
  result["verifiedCore"]="true";require(!confirmed(result,"token",a),"A nonboolean GUI verification result was accepted");result["verifiedCore"]=true;result["monitor"].erase("iconicStateUnchanged");require(!confirmed(result,"token",a),"Missing minimized-state evidence was accepted");
  result["monitor"]=monitor;result["monitor"]["foregroundUnchanged"]=false;require(confirmed(result,"token",a),"A user switching between other applications was treated as Clash activation");
  for(auto key:{"focusPreserved","noClashActivation"}){auto missing=result;missing["monitor"].erase(key);require(!confirmed(missing,"token",a),"Missing Clash focus evidence was accepted");auto falseValue=result;falseValue["monitor"][key]=false;require(!confirmed(falseValue,"token",a),"Observed Clash activation was accepted");auto wrongType=result;wrongType["monitor"][key]="true";require(!confirmed(wrongType,"token",a),"Nonboolean Clash focus evidence was accepted");}
  result["monitor"].erase("foregroundUnchanged");require(!confirmed(result,"token",a),"Missing raw foreground diagnostic was accepted");
}
}
