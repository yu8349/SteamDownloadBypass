#pragma once

// These short-lived helpers run during removal or managed-list reconciliation.
// They submit the exclusion list through
// Clash Verge's own TUN editor so Config::clash and Config::runtime are updated
// together with the files and core.  There is no process injection, developer
// endpoint, background UI watcher, or private application protocol here.
#include <uiautomation.h>
#include <oleauto.h>
#include <shlobj.h>
#include <cwctype>
#include <memory>
#include <atomic>
#include <mutex>
#include <oleacc.h>
#include <functional>

namespace sdb_gui {
template<class T> struct Com {
  T* p=nullptr;
  Com()=default; explicit Com(T* value):p(value){}
  ~Com(){if(p)p->Release();}
  Com(const Com&)=delete; Com&operator=(const Com&)=delete;
  Com(Com&&v)noexcept:p(v.p){v.p=nullptr;}
  Com&operator=(Com&&v)noexcept{if(this!=&v){if(p)p->Release();p=v.p;v.p=nullptr;}return *this;}
  T*operator->()const{return p;} explicit operator bool()const{return p!=nullptr;}
  T**out(){if(p){p->Release();p=nullptr;}return &p;}
};
static void hr(HRESULT value,const char* context){if(FAILED(value))throw std::runtime_error(std::string("Clash UI synchronization: ")+context+" ("+std::to_string((unsigned long)value)+")");}
static std::wstring normName(const std::wstring& value){std::wstring out;for(auto c:value)if(!std::iswspace(c)&&c!=0x200b&&c!=0xfeff)out.push_back(c);return out;}
static std::wstring name(IUIAutomationElement*e){BSTR b=nullptr;hr(e->get_CurrentName(&b),"cannot read control name");std::wstring s=b?b:L"";SysFreeString(b);return s;}
static std::string value(IUIAutomationElement*e){Com<IUIAutomationValuePattern>p;hr(e->GetCurrentPatternAs(UIA_ValuePatternId,IID_IUIAutomationValuePattern,(void**)p.out()),"exclusion editor has no accessible value");BSTR b=nullptr;hr(p->get_CurrentValue(&b),"cannot read exclusions");std::string s=utf8(b?b:L"");SysFreeString(b);return s;}
static bool sameUser(HANDLE process){
  HANDLE a=nullptr,b=nullptr;if(!OpenProcessToken(GetCurrentProcess(),TOKEN_QUERY,&a))return false;
  if(!OpenProcessToken(process,TOKEN_QUERY,&b)){CloseHandle(a);return false;}
  DWORD an=0,bn=0;GetTokenInformation(a,TokenUser,nullptr,0,&an);GetTokenInformation(b,TokenUser,nullptr,0,&bn);
  std::vector<unsigned char>av(an),bv(bn);bool ok=an&&bn&&GetTokenInformation(a,TokenUser,av.data(),an,&an)&&GetTokenInformation(b,TokenUser,bv.data(),bn,&bn)&&EqualSid(((TOKEN_USER*)av.data())->User.Sid,((TOKEN_USER*)bv.data())->User.Sid);
  CloseHandle(a);CloseHandle(b);return ok;
}
struct WindowSearch{std::vector<HWND>windows;};
static BOOL CALLBACK collect(HWND hwnd,LPARAM context){
  if(GetWindow(hwnd,GW_OWNER))return TRUE;
  wchar_t title[256]{};GetWindowTextW(hwnd,title,256);if(normName(title)!=L"ClashVerge")return TRUE;
  DWORD pid=0;GetWindowThreadProcessId(hwnd,&pid);HANDLE process=OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,FALSE,pid);if(!process)return TRUE;
  wchar_t path[32768]{};DWORD n=32768;bool ok=QueryFullProcessImageNameW(process,0,path,&n)&&sameUser(process);CloseHandle(process);
  if(ok){std::wstring file=fs::path(path).filename().wstring();std::transform(file.begin(),file.end(),file.begin(),[](wchar_t c){return std::towlower(c);});std::error_code error;bool portable=fs::exists(fs::path(path).parent_path()/L".config"/L"PORTABLE",error);if(file==L"clash-verge.exe"&&!portable&&!error)((WindowSearch*)context)->windows.push_back(hwnd);}
  return TRUE;
}
// Parse the complete field, never a substring.  IPv4 and IPv6 are accepted;
// malformed or partially recognized lists fail closed before any Save action.
static std::string canonical(const std::string&raw){
  auto s=trim(raw);auto slash=s.find('/');if(slash==std::string::npos||slash==0||s.find('/',slash+1)!=std::string::npos)return "";
  auto count=s.substr(slash+1);if(count.empty()||count.find_first_not_of("0123456789")!=std::string::npos||count.size()>3)return "";
  int bits=std::stoi(count);auto ip=s.substr(0,slash);char out[INET6_ADDRSTRLEN]{};IN_ADDR v4{};IN6_ADDR v6{};
  if(InetPtonA(AF_INET,ip.c_str(),&v4)==1&&bits<=32){if(!InetNtopA(AF_INET,&v4,out,sizeof(out)))return "";}
  else if(InetPtonA(AF_INET6,ip.c_str(),&v6)==1&&bits<=128){if(!InetNtopA(AF_INET6,&v6,out,sizeof(out)))return "";}
  else return "";
  return lower(out)+"/"+std::to_string(bits);
}
static bool parse(const std::string&s,std::vector<std::string>&out){
  out.clear();if(trim(s).empty())return true;std::istringstream stream(s);std::string item;std::set<std::string>seen;
  while(std::getline(stream,item,',')){item=trim(item);auto c=canonical(item);if(c.empty())return false;if(seen.insert(c).second)out.push_back(item);}
  return !s.empty()&&s.back()!=',';
}
static std::set<std::string>canonicalSet(const std::vector<std::string>&items){std::set<std::string>out;for(auto&s:items){auto c=canonical(s);if(c.empty())throw std::runtime_error("Clash UI synchronization: invalid CIDR in removal ownership");out.insert(c);}return out;}
static std::vector<std::string>filtered(const std::vector<std::string>&before,const std::vector<std::string>&owned,const std::vector<std::string>&protect){auto remove=canonicalSet(owned),keep=canonicalSet(protect);std::vector<std::string>out;for(auto&s:before){auto c=canonical(s);if(!remove.count(c)||keep.count(c))out.push_back(s);}return out;}
static std::string listText(const std::vector<std::string>&items){std::string out;for(auto&s:items){if(!out.empty())out+=",";out+=s;}return out;}
// History identifies what this installation may remove; only the active list
// identifies what to add. Baseline entries are protected where they still
// exist, rather than resurrected merely because they appeared in a backup.
static std::vector<std::string>managedTarget(const std::vector<std::string>&before,const std::vector<std::string>&active,const std::vector<std::string>&history,const std::vector<std::string>&protect){
  auto owned=history;owned.insert(owned.end(),active.begin(),active.end());auto out=filtered(before,owned,protect);auto seen=canonicalSet(out);for(auto&s:active)if(seen.insert(canonical(s)).second)out.push_back(s);return out;
}
static bool managedProjectionMatches(const std::vector<std::string>&target,const std::vector<std::string>&base,const std::vector<std::string>&live,const std::vector<std::string>&active,const std::vector<std::string>&history,const std::vector<std::string>&protect){
  auto files=base;files.insert(files.end(),live.begin(),live.end());return canonicalSet(target)==canonicalSet(managedTarget(files,active,history,protect));
}
static bool managedAlreadyApplied(const std::vector<std::string>&target,const std::vector<std::string>&before,const std::vector<std::string>&base,const std::vector<std::string>&live,const std::vector<std::string>&core){
  auto expected=canonicalSet(target);return canonicalSet(before)==expected&&canonicalSet(base)==expected&&canonicalSet(live)==expected&&canonicalSet(core)==expected;
}
static std::vector<std::string>checkedCidrs(const J&object,const char*key){
  auto it=object.find(key);if(it==object.end()||!it->is_array())throw std::runtime_error(std::string("Clash UI synchronization: missing CIDR snapshot ")+key);std::vector<std::string>out;for(auto&item:*it){if(!item.is_string())throw std::runtime_error(std::string("Clash UI synchronization: non-string CIDR in ")+key);out.push_back(item.get<std::string>());}canonicalSet(out);return out;
}
static std::vector<std::string>managedCoreCidrs(const J&config){
  if(!config.is_object()||!config.contains("tun")||!config.at("tun").is_object())throw std::runtime_error("Clash UI synchronization: running core did not expose the TUN configuration");return checkedCidrs(config.at("tun"),"route-exclude-address");
}
static bool managedWrapperOwned(const std::string&script,const std::string&id){
  if(id.empty()||id.find_first_not_of("0123456789abcdef-")!=std::string::npos)return false;const std::string begin="// BEGIN STEAM DOWNLOAD BYPASS WRAPPER ",end="// END STEAM DOWNLOAD BYPASS WRAPPER ";int begins=0,ends=0;bool opened=false;for(auto&line:lines(script)){if(line.rfind(begin,0)==0){if(line!=begin+id||opened||ends)return false;begins++;opened=true;}if(line.rfind(end,0)==0){if(line!=end+id||!opened)return false;ends++;opened=false;}}return begins==1&&ends==1&&!opened;
}
static bool managedCommitPending(const J&marker){
  if(!marker.is_object()||!marker.contains("phase")||!marker.at("phase").is_string())throw std::runtime_error("Clash UI synchronization: commit marker is malformed; preserve pending recovery data");auto phase=marker.at("phase").get<std::string>();if(phase!="pending"&&phase!="settled")throw std::runtime_error("Clash UI synchronization: commit marker has an unknown phase; preserve pending recovery data");return phase=="pending";
}
static std::vector<std::string>managedCommitExpected(const J&marker,const std::string&instance){
  if(instance.empty()||text(marker,"instanceId")!=instance)throw std::runtime_error("Clash UI synchronization: commit marker belongs to another installation");return checkedCidrs(marker,"expectedCidrs");
}

static unsigned long long windowNumber(HWND window){return (unsigned long long)(uintptr_t)window;}
static J windowState(HWND window){auto foreground=GetForegroundWindow();DWORD pid=0;GetWindowThreadProcessId(window,&pid);return {{"foregroundHwnd",windowNumber(foreground)},{"clashHwnd",windowNumber(window)},{"clashPid",pid},{"clashForeground",foreground==window},{"clashVisible",bool(IsWindowVisible(window))},{"clashIsIconic",bool(IsIconic(window))},{"clashExists",bool(IsWindow(window))}};}
struct PreservedState {
  bool foregroundUnchanged=true,visibilityUnchanged=true,iconicStateUnchanged=true,windowExistenceUnchanged=true,focusPreserved=true;
  bool accepted()const{return focusPreserved&&visibilityUnchanged&&iconicStateUnchanged&&windowExistenceUnchanged;}
};
struct FocusWindowIdentity {
  unsigned long long window=0,rootOwner=0;
  DWORD process=0;
  std::vector<unsigned long long>owners;
};
static bool clashWindowFamily(const FocusWindowIdentity&candidate,unsigned long long mainWindow,DWORD mainProcess){
  if(!candidate.window||!mainWindow)return false;
  return candidate.window==mainWindow||(mainProcess&&candidate.process==mainProcess)||candidate.rootOwner==mainWindow||std::find(candidate.owners.begin(),candidate.owners.end(),mainWindow)!=candidate.owners.end();
}
static FocusWindowIdentity focusWindowIdentity(HWND candidate){
  FocusWindowIdentity result;result.window=windowNumber(candidate);if(!candidate)return result;
  GetWindowThreadProcessId(candidate,&result.process);result.rootOwner=windowNumber(GetAncestor(candidate,GA_ROOTOWNER));
  for(auto owner=GetWindow(candidate,GW_OWNER);owner&&result.owners.size()<32;owner=GetWindow(owner,GW_OWNER)){
    auto id=windowNumber(owner);if(std::find(result.owners.begin(),result.owners.end(),id)!=result.owners.end())break;result.owners.push_back(id);
  }return result;
}
struct FocusTrace {
  unsigned long long initial=0,previous=0,clash=0;
  bool foregroundUnchanged=true,noClashActivation=true,previousWasClash=false;
  FocusTrace(unsigned long long first,unsigned long long target):initial(first),previous(first),clash(target),previousWasClash(first==target){}
  FocusTrace(unsigned long long first,unsigned long long target,bool initialFamily):initial(first),previous(first),clash(target),previousWasClash(initialFamily){}
  void observe(unsigned long long current,bool currentFamily){if(current!=initial)foregroundUnchanged=false;if(currentFamily&&!previousWasClash)noClashActivation=false;previous=current;previousWasClash=currentFamily;}
  void observe(unsigned long long current){observe(current,current==clash);}
};
class StateMonitor {
  HWND window,foreground;bool visible,iconic,exists;DWORD pid=0;
  std::atomic<bool> running{true},foregroundChanged{false},clashActivated{false},visibilityChanged{false},iconicChanged{false},existenceChanged{false};
  std::mutex sampleMutex;FocusTrace focus;
  std::atomic<unsigned long> samples{0};std::thread sampler;J before;
public:
  explicit StateMonitor(HWND w):window(w),foreground(GetForegroundWindow()),visible(IsWindowVisible(w)!=FALSE),iconic(IsIconic(w)!=FALSE),exists(IsWindow(w)!=FALSE),focus(windowNumber(foreground),windowNumber(w)),before(windowState(w)){
    GetWindowThreadProcessId(window,&pid);focus=FocusTrace(windowNumber(foreground),windowNumber(window),clashWindowFamily(focusWindowIdentity(foreground),windowNumber(window),pid));sampler=std::thread([this]{while(running){sample();Sleep(20);}});
  }
  void sample(){std::lock_guard<std::mutex>lock(sampleMutex);DWORD currentPid=0;GetWindowThreadProcessId(window,&currentPid);auto currentForeground=GetForegroundWindow();focus.observe(windowNumber(currentForeground),clashWindowFamily(focusWindowIdentity(currentForeground),windowNumber(window),pid));if(!focus.foregroundUnchanged)foregroundChanged=true;if(!focus.noClashActivation)clashActivated=true;if((IsWindowVisible(window)!=FALSE)!=visible)visibilityChanged=true;if((IsIconic(window)!=FALSE)!=iconic)iconicChanged=true;if((IsWindow(window)!=FALSE)!=exists||currentPid!=pid)existenceChanged=true;samples++;}
  void stop(){running=false;if(sampler.joinable())sampler.join();sample();}
  PreservedState facts(){sample();return {!foregroundChanged.load(),!visibilityChanged.load(),!iconicChanged.load(),!existenceChanged.load(),!clashActivated.load()};}
  void guard(){if(!facts().accepted())throw std::runtime_error("Clash UI synchronization: Clash became the foreground window or its window state changed; synchronization is not confirmed");}
  J report(){auto state=facts();return {{"foregroundUnchanged",state.foregroundUnchanged},{"focusPreserved",state.focusPreserved},{"noClashActivation",state.focusPreserved},{"visibilityUnchanged",state.visibilityUnchanged},{"iconicStateUnchanged",state.iconicStateUnchanged},{"windowExistenceUnchanged",state.windowExistenceUnchanged},{"guiStatePreserved",state.accepted()},{"sampleIntervalMs",20},{"samples",samples.load()},{"before",before},{"after",windowState(window)}};}
  ~StateMonitor(){stop();}
};
static int selectRootKind(size_t renderers,size_t fallbacks){if(renderers==1)return 1;if(renderers>1)return 0;return fallbacks==1?2:0;}
struct ActionCandidate {
  bool legacySupported=false,enabled=false;
  DWORD legacyState=0;
  bool offscreen=false;
};
static bool candidateEligible(const ActionCandidate&c,bool action){
  if(c.legacyState&STATE_SYSTEM_INVISIBLE)return false;
  return !action||(c.legacySupported&&c.enabled&&!(c.legacyState&STATE_SYSTEM_UNAVAILABLE));
}
// A hidden/minimized top-level window can mark its only real control offscreen.
// Preserve that case. With duplicate retained-page controls, however, accept
// only a unique in-viewport candidate; never pick the first ambiguous match.
static int selectControlCandidate(const std::vector<ActionCandidate>&candidates,bool action){
  int only=-1,viewport=-1;size_t eligible=0,inViewport=0;
  for(size_t i=0;i<candidates.size();++i)if(candidateEligible(candidates[i],action)){
    only=(int)i;eligible++;
    if(!candidates[i].offscreen&&!(candidates[i].legacyState&STATE_SYSTEM_OFFSCREEN)){viewport=(int)i;inViewport++;}
  }
  if(eligible==1)return only;
  return eligible>1&&inViewport==1?viewport:-1;
}
static int selectActionCandidate(const std::vector<ActionCandidate>&candidates){return selectControlCandidate(candidates,true);}
static int selectPresenceCandidate(const std::vector<ActionCandidate>&candidates){return selectControlCandidate(candidates,false);}
static bool settingsPageConfirmed(const std::vector<ActionCandidate>&headings,bool tunControl){return selectPresenceCandidate(headings)>=0&&tunControl;}
static bool sameLiteral(const std::string&before,const std::string&after){return before==after;}
// The ValuePattern setter activated the hidden main window during a live
// same-value test. A missing Legacy setter must fail, never fall back to it.
static PATTERNID chooseTextSetter(bool legacyAvailable,bool /*valuePatternAvailable*/){return legacyAvailable?UIA_LegacyIAccessiblePatternId:0;}
static bool writableLegacyText(DWORD role,DWORD state){return role==ROLE_SYSTEM_TEXT&&(state&(STATE_SYSTEM_READONLY|STATE_SYSTEM_UNAVAILABLE|STATE_SYSTEM_INVISIBLE))==0;}
static bool equivalentEditProbe(const std::string&original,const std::string&probe){std::vector<std::string>a,b;return !sameLiteral(original,probe)&&parse(original,a)&&parse(probe,b)&&canonicalSet(a)==canonicalSet(b);}
static bool preservesRetainedCidrs(const std::vector<std::string>&target,const std::vector<std::string>&snapshot,const std::vector<std::string>&current){return canonicalSet(target)==canonicalSet(snapshot)&&canonicalSet(current)==canonicalSet(snapshot);}

enum class ModalState { Open, Closed, Unknown };
static constexpr ULONGLONG SAVE_COMPLETION_MS=30000;
static constexpr ULONGLONG NAVIGATION_MS=15000;
static constexpr ULONGLONG OPERATION_MS=75000;
struct ModalFacts {
  bool providerReady=true,windowUsable=true,recognizedBackground=false;
  int visibleScopes=0;
  bool incompleteScope=false,otherVisibleDialog=false;
};
static ModalState classifyModal(const ModalFacts&f){
  if(!f.providerReady||!f.windowUsable||f.incompleteScope||f.visibleScopes>1)return ModalState::Unknown;
  if(f.visibleScopes==1)return ModalState::Open;
  return f.recognizedBackground&&!f.otherVisibleDialog?ModalState::Closed:ModalState::Unknown;
}
struct SaveState {
  bool invoked=false,pending=false;
  void requested(){invoked=true;pending=true;}
  bool observe(ModalState state){if(state!=ModalState::Closed)return false;pending=false;return true;}
  bool mayCancel()const{return !pending;}
};
struct ModalObservation {
  ModalState state=ModalState::Unknown;
  Com<IUIAutomationElement> element;
  std::vector<int> runtimeId;
  std::string detail;
};
static std::vector<int> runtimeId(IUIAutomationElement*element){
  SAFEARRAY*array=nullptr;hr(element->GetRuntimeId(&array),"cannot read dialog identity");
  struct Release{SAFEARRAY*value;~Release(){if(value)SafeArrayDestroy(value);}} release{array};
  if(!array||SafeArrayGetDim(array)!=1||SafeArrayGetElemsize(array)!=sizeof(int))throw std::runtime_error("Clash UI synchronization: invalid dialog identity");
  LONG first=0,last=-1;hr(SafeArrayGetLBound(array,1,&first),"cannot read dialog identity bounds");hr(SafeArrayGetUBound(array,1,&last),"cannot read dialog identity bounds");
  if(last<first||last-first>255)throw std::runtime_error("Clash UI synchronization: invalid dialog identity size");
  int*data=nullptr;hr(SafeArrayAccessData(array,(void**)&data),"cannot access dialog identity");std::vector<int>out(data,data+(last-first+1));SafeArrayUnaccessData(array);return out;
}

class Editor {
  Com<IUIAutomation>automation;
  Com<IUIAutomationElement>root;
  HWND window=nullptr,accessWindow=nullptr;DWORD accessPid=0;std::wstring accessClass;
  std::unique_ptr<StateMonitor> monitor;
  J events=J::array();
  bool opened=false;
  SaveState saveState;
  std::vector<int>openedId;
  ULONGLONG started=GetTickCount64(),deadline=started+OPERATION_MS,stageStarted=started;
  std::string stage="initializing",lastObservation="not observed";
  void setStage(const std::string&name){stage=name;stageStarted=GetTickCount64();}
  void refreshRoot(){
    if(!IsWindow(window)||!IsWindow(accessWindow)||!IsChild(window,accessWindow))throw std::runtime_error("Clash UI synchronization: selected renderer no longer belongs to the verified main window");
    DWORD pid=0;GetWindowThreadProcessId(accessWindow,&pid);wchar_t cls[256]{};GetClassNameW(accessWindow,cls,256);if(pid!=accessPid||accessClass!=cls)throw std::runtime_error("Clash UI synchronization: selected renderer identity changed");
    hr(automation->ElementFromHandle(accessWindow,root.out()),"cannot refresh selected Clash renderer");
  }
  bool legacyAvailable(IUIAutomationElement*element){Com<IUIAutomationLegacyIAccessiblePattern>p;return SUCCEEDED(element->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId,IID_IUIAutomationLegacyIAccessiblePattern,(void**)p.out()))&&bool(p);}
  bool inactive(IUIAutomationElement*element){
    Com<IUIAutomationLegacyIAccessiblePattern>p;auto result=element->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId,IID_IUIAutomationLegacyIAccessiblePattern,(void**)p.out());if(result==UIA_E_NOTSUPPORTED)return false;hr(result,"cannot inspect control accessibility state");if(!p)return false;DWORD state=0;hr(p->get_CurrentState(&state),"cannot read control accessibility state");return (state&STATE_SYSTEM_INVISIBLE)!=0;
  }
  std::vector<Com<IUIAutomationElement>>find(IUIAutomationElement*scope,CONTROLTYPEID type,const std::wstring&label=L""){
    VARIANT v;VariantInit(&v);v.vt=VT_I4;v.lVal=type;Com<IUIAutomationCondition>condition;hr(automation->CreatePropertyCondition(UIA_ControlTypePropertyId,v,condition.out()),"cannot search controls");
    Com<IUIAutomationElementArray>all;hr(scope->FindAll(TreeScope_Descendants,condition.p,all.out()),"cannot enumerate controls");int count=0;hr(all->get_Length(&count),"cannot count controls");if(count>10000)throw std::runtime_error("Clash UI synchronization: too many controls");
    std::vector<Com<IUIAutomationElement>>out;for(int i=0;i<count;i++){Com<IUIAutomationElement>e;hr(all->GetElement(i,e.out()),"cannot access control");if(label.empty()||normName(name(e.p))==normName(label))out.push_back(std::move(e));}return out;
  }
  ActionCandidate candidateFacts(IUIAutomationElement*element){
    ActionCandidate result;BOOL enabled=FALSE,offscreen=FALSE;
    hr(element->get_CurrentIsEnabled(&enabled),"cannot inspect candidate enabled state");
    hr(element->get_CurrentIsOffscreen(&offscreen),"cannot inspect candidate viewport state");
    result.enabled=enabled!=FALSE;result.offscreen=offscreen!=FALSE;
    Com<IUIAutomationLegacyIAccessiblePattern>legacy;auto status=element->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId,IID_IUIAutomationLegacyIAccessiblePattern,(void**)legacy.out());
    if(status==UIA_E_NOTSUPPORTED)return result;
    hr(status,"cannot inspect candidate background action");
    if(!legacy)throw std::runtime_error("Clash UI synchronization: candidate accessibility pattern is unavailable");
    result.legacySupported=true;hr(legacy->get_CurrentState(&result.legacyState),"cannot read candidate accessibility state");return result;
  }
  J candidateSummary(const std::vector<ActionCandidate>&facts,int selected){
    J states=J::array();size_t actionable=0,present=0,viewport=0;
    for(auto&c:facts){if(candidateEligible(c,true))actionable++;if(candidateEligible(c,false)){present++;if(!c.offscreen&&!(c.legacyState&STATE_SYSTEM_OFFSCREEN))viewport++;}if(states.size()<8)states.push_back({{"legacy",c.legacySupported},{"enabled",c.enabled},{"state",c.legacyState},{"offscreen",c.offscreen}});}
    return {{"matches",facts.size()},{"actionable",actionable},{"present",present},{"inViewport",viewport},{"selected",selected},{"sample",states}};
  }
  Com<IUIAutomationElement>resolveButton(const std::wstring&label,IUIAutomationElement*scope,bool required,J*diagnostic=nullptr){
    auto all=find(scope?scope:root.p,UIA_ButtonControlTypeId,label);std::vector<ActionCandidate>facts;for(auto&e:all)facts.push_back(candidateFacts(e.p));
    auto selected=selectActionCandidate(facts);auto details=candidateSummary(facts,selected);if(diagnostic)*diagnostic=details;
    if(selected<0){if(required)throw std::runtime_error("Clash UI synchronization: required button missing, unavailable or ambiguous: "+utf8(label)+"; candidates="+details.dump());return {};}
    return std::move(all[(size_t)selected]);
  }
  Com<IUIAutomationElement>button(const std::wstring&label,IUIAutomationElement*scope=nullptr){return resolveButton(label,scope,true);}
  bool hasButton(const std::wstring&label,IUIAutomationElement*scope=nullptr){try{return bool(resolveButton(label,scope,false));}catch(...){return false;}}
  bool visibleButton(const std::wstring&label,IUIAutomationElement*scope){
    auto all=find(scope,UIA_ButtonControlTypeId,label);std::vector<ActionCandidate>facts;for(auto&e:all)facts.push_back(candidateFacts(e.p));
    auto selected=selectPresenceCandidate(facts);if(selected>=0)return true;
    if(std::any_of(facts.begin(),facts.end(),[](const ActionCandidate&c){return candidateEligible(c,false);}))throw std::runtime_error("Clash UI synchronization: dialog anchor is ambiguous: "+utf8(label));
    return false;
  }
  std::vector<int>settingsPageIdentity(){
    auto headings=find(root.p,UIA_TextControlTypeId,L"设置");std::vector<ActionCandidate>facts;for(auto&e:headings)facts.push_back(candidateFacts(e.p));auto heading=selectPresenceCandidate(facts);
    auto gear=resolveButton(L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理",root.p,false);
    if(!settingsPageConfirmed(facts,bool(gear))){lastObservation="Settings page not confirmed: unique static-text heading="+std::to_string(heading)+", TUN control="+std::to_string(bool(gear));return {};}
    auto identity=runtimeId(headings[(size_t)heading].p),gearId=runtimeId(gear.p);identity.push_back(-1);identity.insert(identity.end(),gearId.begin(),gearId.end());return identity;
  }
  void selectRenderer(){
    struct Children{std::vector<HWND>handles;bool truncated=false;}children;
    EnumChildWindows(window,[](HWND child,LPARAM context)->BOOL{auto&found=*(Children*)context;if(found.handles.size()>=32){found.truncated=true;return FALSE;}found.handles.push_back(child);return TRUE;},(LPARAM)&children);
    if(children.truncated)throw std::runtime_error("Clash UI synchronization: renderer enumeration is ambiguous");std::vector<HWND>renderers,fallbacks;J inspected=J::array();bool uncertain=false;
    for(auto child:children.handles){if(GetTickCount64()>=deadline)throw std::runtime_error("Clash UI synchronization: renderer discovery timed out");if(!IsChild(window,child))continue;wchar_t cls[256]{};GetClassNameW(child,cls,256);bool renderer=std::wstring(cls)==L"Chrome_RenderWidgetHostHWND",fallback=std::wstring(cls)==L"Chrome_WidgetWin_1";if(!renderer&&!fallback)continue;J candidate={{"class",utf8(cls)}};try{Com<IUIAutomationElement>scope;hr(automation->ElementFromHandle(child,scope.out()),"cannot inspect candidate renderer");auto settings=resolveButton(L"设置",scope.p,false,&candidate["settings"]);if(settings){if(renderer)renderers.push_back(child);else fallbacks.push_back(child);}else if(number(candidate["settings"],"matches")>0){uncertain=true;candidate["unconfirmedNavigation"]=true;}}catch(const std::exception&e){uncertain=true;candidate["error"]=e.what();}inspected.push_back(candidate);}
    auto kind=uncertain?0:selectRootKind(renderers.size(),fallbacks.size());if(!kind)throw std::runtime_error("Clash UI synchronization: a unique supported renderer is unavailable; candidate navigation="+inspected.dump());accessWindow=kind==1?renderers[0]:fallbacks[0];GetWindowThreadProcessId(accessWindow,&accessPid);wchar_t cls[256]{};GetClassNameW(accessWindow,cls,256);accessClass=cls;
  }
  void invoke(IUIAutomationElement*e,bool cleanup=false){
    if(GetTickCount64()>=deadline)throw std::runtime_error("Clash UI synchronization: total GUI synchronization budget exhausted before an action");
    if(!cleanup)monitor->guard();else if(normName(name(e))!=L"取消")throw std::runtime_error("Clash UI synchronization: cleanup can only cancel the owned unsaved dialog");
    BOOL enabled=FALSE;hr(e->get_CurrentIsEnabled(&enabled),"cannot read enabled state");if(!enabled)throw std::runtime_error("Clash UI synchronization: required control disabled");
    Com<IUIAutomationLegacyIAccessiblePattern>p;hr(e->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId,IID_IUIAutomationLegacyIAccessiblePattern,(void**)p.out()),"official control has no supported background action");
    auto before=windowState(window);auto label=utf8(name(e));auto result=p->DoDefaultAction();monitor->sample();events.push_back({{"action",label},{"pattern","LegacyIAccessible.DoDefaultAction"},{"cleanup",cleanup},{"before",before},{"after",windowState(window)},{"elapsedMs",GetTickCount64()-started},{"hresult",(unsigned long)result}});hr(result,"official background control action failed");if(!cleanup)monitor->guard();
  }
  template<class Predicate>void wait(Predicate predicate,const char*error,ULONGLONG timeout=NAVIGATION_MS){
    const auto end=std::min(deadline,GetTickCount64()+timeout);
    while(GetTickCount64()<end){monitor->guard();if(!IsWindow(window))throw std::runtime_error("Clash UI synchronization: Clash closed during removal");try{if(predicate()){monitor->guard();return;}}catch(const std::exception&e){lastObservation=e.what();}Sleep(100);}
    throw std::runtime_error(std::string("Clash UI synchronization: ")+error+"; completion unconfirmed");
  }
  ModalObservation observeDialog(){
    ModalObservation result;
    try {
    if(!IsWindow(window)){result.detail="Clash main window no longer exists";lastObservation=result.detail;return result;}
    refreshRoot();
    // The settings page behind the modal has the same title.  Search every
    // matching heading, but never accept the application root/background as
    // the editor's scope merely because it also contains the modal.
    auto titles=find(root.p,UIA_TextControlTypeId,L"虚拟网卡模式");Com<IUIAutomationTreeWalker>walker;hr(automation->get_ControlViewWalker(walker.out()),"cannot locate TUN dialog");std::vector<Com<IUIAutomationElement>>candidates;ModalFacts facts;
    for(auto&title:titles){bool partialTitle=false,foundTitle=false;Com<IUIAutomationElement>node=std::move(title);for(int i=0;i<10;i++){
      Com<IUIAutomationElement>parent;hr(walker->GetParentElement(node.p,parent.out()),"cannot locate TUN dialog parent");if(!parent)break;node=std::move(parent);BOOL isRoot=FALSE;hr(automation->CompareElements(node.p,root.p,&isRoot),"cannot check dialog scope");if(isRoot||!find(node.p,UIA_ButtonControlTypeId,L"设置").empty())break;
      auto exclude=visibleButton(L"排除自定义网段",node.p),save=visibleButton(L"保存",node.p),cancel=visibleButton(L"取消",node.p);
      if(exclude&&save&&cancel){bool duplicate=false;for(auto&candidate:candidates){BOOL same=FALSE;hr(automation->CompareElements(node.p,candidate.p,&same),"cannot compare dialog scopes");if(same)duplicate=true;}if(!duplicate)candidates.push_back(std::move(node));foundTitle=true;break;}
      // A partial tree or transition is not evidence that a dialog has closed.
      if(exclude||save||cancel)partialTitle=true;
    }if(partialTitle&&!foundTitle)facts.incompleteScope=true;}
    facts.visibleScopes=(int)candidates.size();
    facts.recognizedBackground=visibleButton(L"设置",root.p)&&!settingsPageIdentity().empty();
    auto windows=find(root.p,UIA_WindowControlTypeId);for(auto&e:windows)if(!inactive(e.p))facts.otherVisibleDialog=true;
    result.state=classifyModal(facts);
    if(result.state==ModalState::Open){result.element=std::move(candidates[0]);result.runtimeId=runtimeId(result.element.p);result.detail="one active scoped TUN dialog in verified renderer";}
    else if(result.state==ModalState::Closed)result.detail="recognized settings page with no active TUN dialog";
    else result.detail="ambiguous, incomplete or unrecognized accessibility state";
    }catch(const std::exception&e){result.state=ModalState::Unknown;result.detail=e.what();}
    lastObservation=result.detail;return result;
  }
  Com<IUIAutomationElement>dialog(){
    auto observed=observeDialog();if(observed.state!=ModalState::Open)throw std::runtime_error("Clash UI synchronization: official TUN editor missing or unconfirmed");
    if(!openedId.empty()&&observed.runtimeId!=openedId)throw std::runtime_error("Clash UI synchronization: TUN editor changed during removal");return std::move(observed.element);
  }
  bool observedClosed(){
    auto observed=observeDialog();if(observed.state==ModalState::Open&&!openedId.empty()&&observed.runtimeId!=openedId){lastObservation="a different TUN dialog replaced the owned dialog";return false;}
    return saveState.observe(observed.state);
  }
  Com<IUIAutomationElement>exclusionField(IUIAutomationElement*scope){
    auto fields=find(scope,UIA_EditControlTypeId);std::vector<Com<IUIAutomationElement>>matches;
    for(auto&e:fields){std::vector<std::string>parsed;try{auto s=value(e.p);if(parse(s,parsed))matches.push_back(std::move(e));}catch(...){}}
    if(matches.size()!=1)throw std::runtime_error("Clash UI synchronization: exclusion text editor missing or ambiguous");return std::move(matches[0]);
  }
  void setText(const std::string&expectedBefore,const std::string&replacementText,const std::string&purpose,const std::string*originalReference=nullptr){
    if(GetTickCount64()>=deadline)throw std::runtime_error("Clash UI synchronization: text edit deadline reached");monitor->guard();
    if(!sameLiteral(readRaw(),expectedBefore))throw std::runtime_error("Clash UI synchronization: exclusion text changed before editing");
    std::vector<std::string>parsed;if(!parse(replacementText,parsed))throw std::runtime_error("Clash UI synchronization: replacement exclusion text is malformed");
    auto d=dialog();auto field=exclusionField(d.p);Com<IUIAutomationLegacyIAccessiblePattern>p;auto setter=field->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId,IID_IUIAutomationLegacyIAccessiblePattern,(void**)p.out());
    if(!chooseTextSetter(SUCCEEDED(setter)&&bool(p),true)){hr(setter,"exclusion editor has no Legacy background setter");throw std::runtime_error("Clash UI synchronization: exclusion editor has no Legacy background setter; no foreground setter fallback is permitted");}
    DWORD role=0,state=0;hr(p->get_CurrentRole(&role),"cannot read exclusion editor role");hr(p->get_CurrentState(&state),"cannot read exclusion editor state");if(!writableLegacyText(role,state))throw std::runtime_error("Clash UI synchronization: exclusion editor is not writable Legacy text");if(!sameLiteral(readRaw(),expectedBefore))throw std::runtime_error("Clash UI synchronization: exclusion text changed immediately before editing");
    auto text=wide(replacementText);monitor->guard();auto beforeSet=windowState(window);auto changed=p->SetValue(text.c_str());monitor->sample();
    events.push_back({{"action","set-exclusion-text"},{"purpose",purpose},{"pattern","LegacyIAccessible.SetValue"},{"sameValue",sameLiteral(originalReference?*originalReference:expectedBefore,replacementText)},{"unchangedFromCurrent",sameLiteral(expectedBefore,replacementText)},{"role",role},{"state",state},{"before",beforeSet},{"after",windowState(window)},{"elapsedMs",GetTickCount64()-started},{"hresult",(unsigned long)changed}});
    hr(changed,"cannot set exclusion list with Legacy background setter");monitor->guard();if(!sameLiteral(readRaw(),replacementText))throw std::runtime_error("Clash UI synchronization: exclusion editor did not retain the exact requested text");
  }
public:
  Editor(){
    WindowSearch search;EnumWindows(collect,(LPARAM)&search);if(search.windows.size()!=1)throw std::runtime_error("Clash UI synchronization: the current user's single Clash Verge main window must exist; lightweight mode is unsupported");window=search.windows[0];monitor=std::make_unique<StateMonitor>(window);
    hr(CoCreateInstance(CLSID_CUIAutomation,nullptr,CLSCTX_INPROC_SERVER,IID_IUIAutomation,(void**)automation.out()),"Windows UI Automation unavailable");selectRenderer();refreshRoot();monitor->guard();
    // Any modal may contain unsaved edits or block the requested controls.
    // In WebView2 an ARIA dialog is exposed as a descendant Window control.
    // Native owned popups are checked as well.  Never dismiss either for users.
    auto popup=GetLastActivePopup(window);bool visibleModal=popup&&popup!=window&&IsWindowVisible(popup);
    auto windows=find(root.p,UIA_WindowControlTypeId);for(auto&e:windows)if(!inactive(e.p))visibleModal=true;
    auto exclusions=find(root.p,UIA_ButtonControlTypeId,L"排除自定义网段");for(auto&e:exclusions)if(!inactive(e.p))visibleModal=true;
    if(visibleModal)throw std::runtime_error("Clash UI synchronization: close existing Clash dialogs before uninstalling");
    auto settings=button(L"设置");if(!legacyAvailable(settings.p))throw std::runtime_error("Clash UI synchronization: Clash's main navigation has no supported background action");monitor->guard();
  }
  std::string describe(const std::string&message)const{return message+"; stage="+stage+"; stageElapsedMs="+std::to_string(GetTickCount64()-stageStarted)+"; totalElapsedMs="+std::to_string(GetTickCount64()-started)+"; saveInvoked="+(saveState.invoked?"true":"false")+"; savePending="+(saveState.pending?"true":"false")+"; lastObservation="+lastObservation;}
  J stateReport(bool finish=true){if(finish)monitor->stop();auto result=monitor->report();result["accessRootClass"]=utf8(accessClass);result["accessRootHwnd"]=windowNumber(accessWindow);result["method"]="official-tun-editor-legacy-save";result["events"]=events;result["saveInvoked"]=saveState.invoked;result["savePending"]=saveState.pending;return result;}
  void requireState(){monitor->guard();}
#ifdef SDB_GUI_DIAGNOSTICS
  // Private test builds can select an existing main navigation page while
  // retaining exactly the same action resolution and focus guards. This is
  // not compiled into the distributed program or exposed as a public CLI.
  void diagnosticNavigate(const std::wstring&label){
    static const std::set<std::wstring>allowed{L"首页",L"代理",L"订阅",L"连接",L"规则",L"日志",L"测试",L"设置"};
    if(!allowed.count(label)||opened)throw std::runtime_error("Clash UI synchronization: unsupported diagnostic navigation or an owned editor is still open");
    setStage("diagnostic-main-navigation");refreshRoot();auto navigation=button(label);invoke(navigation.p);std::vector<int>previousPage;
    wait([&]{try{refreshRoot();auto headings=find(root.p,UIA_TextControlTypeId,label);std::vector<ActionCandidate>facts;for(auto&e:headings)facts.push_back(candidateFacts(e.p));auto selected=selectPresenceCandidate(facts);if(selected<0){previousPage.clear();return false;}auto current=runtimeId(headings[(size_t)selected].p);auto stable=current==previousPage;previousPage=std::move(current);return stable;}catch(...){previousPage.clear();throw;}},"diagnostic destination page was not confirmed");
  }
  J diagnosticPage(){
    refreshRoot();J labels=J::array();for(auto&label:{L"设置",L"Clash设置",L"外部控制",L"网页界面",L"端口设置",L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理"})for(auto type:{UIA_TextControlTypeId,UIA_ButtonControlTypeId}){
      auto all=find(root.p,type,label);J candidates=J::array();for(auto&e:all){auto facts=candidateFacts(e.p);Com<IUIAutomationLegacyIAccessiblePattern>legacy;DWORD role=0;if(facts.legacySupported){hr(e->GetCurrentPatternAs(UIA_LegacyIAccessiblePatternId,IID_IUIAutomationLegacyIAccessiblePattern,(void**)legacy.out()),"cannot inspect diagnostic role");hr(legacy->get_CurrentRole(&role),"cannot read diagnostic role");}candidates.push_back({{"runtimeId",runtimeId(e.p)},{"legacy",facts.legacySupported},{"role",role},{"state",facts.legacyState},{"enabled",facts.enabled},{"offscreen",facts.offscreen}});}labels.push_back({{"label",utf8(label)},{"controlType",type},{"count",all.size()},{"candidates",candidates}});
    }auto identity=settingsPageIdentity();monitor->guard();return {{"settingsPageConfirmed",!identity.empty()},{"settingsPageIdentity",identity},{"labels",labels},{"lastObservation",lastObservation}};
  }
#endif
  void open(){
    openedId.clear();setStage("opening-settings");refreshRoot();
    // Cached off-page controls may still be exposed by WebView2. Navigate via
    // the resolved main Settings action before trusting the TUN control.
    auto settings=button(L"设置");invoke(settings.p);std::vector<int>previousPage;
    wait([&]{try{refreshRoot();auto current=settingsPageIdentity();if(current.empty()){previousPage.clear();return false;}auto stable=current==previousPage;previousPage=std::move(current);return stable;}catch(...){previousPage.clear();throw;}},"settings page did not become identifiable and stable");
    setStage("opening-tun-editor");auto gear=button(L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理");invoke(gear.p);opened=true;wait([&]{auto observed=observeDialog();if(observed.state!=ModalState::Open)return false;openedId=observed.runtimeId;return true;},"TUN editor did not open");auto d=dialog();auto toggle=button(L"排除自定义网段",d.p);invoke(toggle.p);setStage("opening-bulk-editor");wait([&]{auto d=dialog();auto field=exclusionField(d.p);return bool(field);},"bulk exclusion editor did not open");
  }
  std::string readRaw(){auto d=dialog();auto field=exclusionField(d.p);auto raw=value(field.p);std::vector<std::string>parsed;if(!parse(raw,parsed))throw std::runtime_error("Clash UI synchronization: malformed GUI exclusion list");return raw;}
  std::vector<std::string>read(){std::vector<std::string>out;auto raw=readRaw();if(!parse(raw,out))throw std::runtime_error("Clash UI synchronization: malformed GUI exclusion list");return out;}
  void verifyEditRoundtrip(const std::string&original){
    setStage("verifying-background-edit");auto probe=original+" ";std::vector<std::string>originalCidrs;if(!equivalentEditProbe(original,probe)||!parse(original,originalCidrs))throw std::runtime_error("Same-value verification could not form a semantically unchanged edit probe");
    setText(original,probe,"diagnostic-whitespace-edit",&original);if(canonicalSet(read())!=canonicalSet(originalCidrs))throw std::runtime_error("Same-value verification edit probe changed exclusions");
    setStage("restoring-background-edit");setText(probe,original,"diagnostic-exact-restore",&original);if(!sameLiteral(readRaw(),original))throw std::runtime_error("Same-value verification did not restore the exact original text");
  }
  void save(const std::vector<std::string>&before,const std::vector<std::string>&target,const std::string*sameRaw=nullptr,std::function<void()>beforeCommit={}){
    setStage("preparing-official-save");
    auto currentRaw=readRaw();std::vector<std::string>current;if(!parse(currentRaw,current)||canonicalSet(current)!=canonicalSet(before)||(sameRaw&&!sameLiteral(currentRaw,*sameRaw)))throw std::runtime_error("Clash UI synchronization: exclusion list changed concurrently; no Save was submitted");
    if(sameRaw&&canonicalSet(before)!=canonicalSet(target))throw std::runtime_error("Clash UI synchronization: same-value verification cannot alter exclusions");
    auto replacementText=sameRaw?*sameRaw:listText(target);setText(currentRaw,replacementText,"official-save-text",sameRaw);
    auto updatedRaw=readRaw();if(!sameLiteral(updatedRaw,replacementText)||canonicalSet(read())!=canonicalSet(target))throw std::runtime_error("Clash UI synchronization: exclusion editor rejected updated list");auto d=dialog();auto saveButton=button(L"保存",d.p);
    if(beforeCommit)beforeCommit();
    // Invoke can report a transport failure after the app accepted the Save.
    // Never cancel this editor while an asynchronous Save might still commit.
    saveState.requested();setStage("waiting-official-save");invoke(saveButton.p);wait([&]{return observedClosed();},"timed out waiting for official TUN Save confirmation; the save may still be running",SAVE_COMPLETION_MS);opened=false;openedId.clear();
  }
  void cancel(){if(opened){if(!saveState.mayCancel())throw std::runtime_error("Clash UI synchronization: Save is still unconfirmed; editor left untouched");setStage("closing-readback-editor");auto d=dialog();auto cancelButton=button(L"取消",d.p);invoke(cancelButton.p);wait([&]{return observedClosed();},"readback TUN editor did not close");opened=false;openedId.clear();}}
  void cleanup(){if(opened&&saveState.mayCancel()&&!openedId.empty())try{auto d=dialog();auto cancelButton=button(L"取消",d.p);invoke(cancelButton.p,true);opened=false;openedId.clear();}catch(...){}}
  ~Editor(){cleanup();}
};
struct Apartment{bool release=false;Apartment(){auto result=CoInitializeEx(nullptr,COINIT_MULTITHREADED);if(result==RPC_E_CHANGED_MODE)throw std::runtime_error("Clash UI synchronization requires a separate native helper process");hr(result,"cannot initialize COM");release=true;}~Apartment(){if(release)CoUninitialize();}};
}

static void validateOfficialGuiProfile(const J&request){
  // A single visible window does not prove which portable profile it uses.
  // Automatic editing is limited to the current user's official default
  // profile; portable/custom profiles are unsupported by this version.
  wchar_t roaming[MAX_PATH]{};sdb_gui::hr(SHGetFolderPathW(nullptr,CSIDL_APPDATA,nullptr,SHGFP_TYPE_CURRENT,roaming),"cannot locate current user's Clash profile");auto expected=fs::weakly_canonical(fs::path(roaming)/L"io.github.clash-verge-rev.clash-verge-rev");auto supplied=text(request,"base");if(supplied.empty()||CompareStringOrdinal(fs::weakly_canonical(pathOf(supplied)).c_str(),-1,expected.c_str(),-1,TRUE)!=CSTR_EQUAL)throw std::runtime_error("Clash UI synchronization: custom or portable profiles are unsupported by this version");
}
static std::vector<std::string> retainedFileCidrs(const J&request){auto base=pathOf(text(request,"base"));auto cidrs=readList(readFile(base/L"config.yaml"),"tun","route-exclude-address"),runtime=readList(readFile(base/L"clash-verge.yaml"),"tun","route-exclude-address");cidrs.insert(cidrs.end(),runtime.begin(),runtime.end());sdb_gui::canonicalSet(cidrs);return cidrs;}
static void ensureManagedCommitSettled(const J&request);
static J checkOfficialTunGUI(const J&request){validateOfficialGuiProfile(request);ensureManagedCommitSettled(request);sdb_gui::Apartment com;sdb_gui::Editor editor;editor.requireState();auto state=editor.stateReport();if(!state.at("guiStatePreserved").get<bool>())throw std::runtime_error("Clash UI synchronization: background state preflight failed");return {{"ready",true},{"guiStatePreserved",true},{"monitor",state},{"method","official-tun-editor-legacy-save"}};}
static J syncOfficialTunGUI(const J&request){
  auto owned=strings(request.value("managedCidrs",J::array())),protect=strings(request.value("baselineCidrs",J::array()));validateOfficialGuiProfile(request);
  sdb_gui::canonicalSet(owned);sdb_gui::canonicalSet(protect);auto retained=retainedFileCidrs(request);sdb_gui::Apartment com;sdb_gui::Editor editor;try{editor.open();auto before=editor.read(),target=sdb_gui::filtered(before,owned,protect);
  if(!sdb_gui::preservesRetainedCidrs(target,retained,retained))throw std::runtime_error("Clash UI synchronization: GUI/file exclusion conflict; retained file CIDRs would be lost or stale GUI CIDRs restored, no Save submitted");
  // Even an unchanged list is submitted through Save: previous file-only
  // cleanup may have left an otherwise identical cached runtime projection.
  editor.save(before,target,nullptr,[&]{if(!sdb_gui::preservesRetainedCidrs(target,retained,retainedFileCidrs(request)))throw std::runtime_error("Clash UI synchronization: GUI/file exclusion conflict or retained CIDRs changed before Save; recovery data must be preserved");});editor.open();auto verified=editor.read();if(sdb_gui::canonicalSet(verified)!=sdb_gui::canonicalSet(target))throw std::runtime_error("Clash UI synchronization: official editor still contains stale exclusions");editor.cancel();
  std::set<std::string>keep=sdb_gui::canonicalSet(target);std::vector<std::string>removed;for(auto&s:before)if(!keep.count(sdb_gui::canonical(s)))removed.push_back(s);
  editor.requireState();auto state=editor.stateReport();if(!state.at("guiStatePreserved").get<bool>())throw std::runtime_error("Clash UI synchronization: background state changed after official Save");
  return {{"synchronized",true},{"guiStatePreserved",true},{"monitor",state},{"beforeCidrs",before},{"expectedCidrs",verified},{"removedCidrs",removed},{"method","official-tun-editor-legacy-save"}};
  }catch(const std::exception&e){throw std::runtime_error(editor.describe(e.what()));}
}

static bool managedSamePath(const std::string&a,const std::string&b){return !a.empty()&&!b.empty()&&CompareStringOrdinal(fs::weakly_canonical(pathOf(a)).c_str(),-1,fs::weakly_canonical(pathOf(b)).c_str(),-1,TRUE)==CSTR_EQUAL;}
static J managedFiles(const fs::path&base){return {{"base",readFile(base/L"config.yaml")},{"live",readFile(base/L"clash-verge.yaml")},{"script",readFile(base/L"profiles"/L"Script.js")}};}
static void requireManagedIdentity(const J&request){
  auto instance=text(request,"instanceId"),dataRoot=text(request,"dataRoot");if(instance.empty()||dataRoot.empty())throw std::runtime_error("Clash UI synchronization: installation identity or data directory is missing");auto data=pathOf(dataRoot);auto settings=readJson(data/L"settings.json"),installation=readJson(data/L"installation.json");
  if(text(settings,"instanceId")!=instance||text(installation,"instanceId")!=instance||text(installation,"productId")!="5bcfb496-8858-4c0d-bc14-e09bc7fb7985"||text(installation,"dataLayout")!="install-directory"||text(settings,"ownerSid").empty()||text(settings,"ownerSid")!=text(installation,"ownerSid")||!managedSamePath(text(settings,"base"),text(request,"base"))||!managedSamePath(text(installation,"base"),text(request,"base"))||!managedSamePath(text(settings,"work"),dataRoot)||!managedSamePath(text(installation,"dataRoot"),dataRoot)||!managedSamePath(utf8((pathOf(text(installation,"installRoot"))/L"data").wstring()),dataRoot))throw std::runtime_error("Clash UI synchronization: settings or installation identity changed; no managed Save submitted");
}
static void settleManagedCommit(const fs::path&data,const std::string&instance,const std::vector<std::string>&expected){
  auto markerPath=data/L"ui-sync-commit.json";auto marker=readJson(markerPath);sdb_gui::managedCommitPending(marker);if(sdb_gui::canonicalSet(sdb_gui::managedCommitExpected(marker,instance))!=sdb_gui::canonicalSet(expected))throw std::runtime_error("Clash UI synchronization: commit target changed; preserve pending recovery data");marker["phase"]="settled";marker["settledAt"]=iso();writeJson(markerPath,marker);
}
// Recovery never opens or edits the TUN dialog. Construction checks that no
// application modal remains; only an exact committed file/core projection and
// unchanged window state can release the persistent uncertainty barrier.
static void ensureManagedCommitSettled(const J&request){
  auto dataRoot=text(request,"dataRoot");if(dataRoot.empty())return;auto data=pathOf(dataRoot),markerPath=data/L"ui-sync-commit.json";if(!fs::exists(markerPath))return;auto marker=readJson(markerPath);auto pending=sdb_gui::managedCommitPending(marker);auto instance=text(request,"instanceId");auto expected=sdb_gui::canonicalSet(sdb_gui::managedCommitExpected(marker,instance));if(!pending)return;
  validateOfficialGuiProfile(request);requireManagedIdentity(request);selectedPipe=wide(text(request,"pipeName","verge-mihomo"));sdb_gui::Apartment com;sdb_gui::Editor editor;
  try {auto files=managedFiles(pathOf(text(request,"base")));auto base=sdb_gui::canonicalSet(readList(text(files,"base"),"tun","route-exclude-address")),live=sdb_gui::canonicalSet(readList(text(files,"live"),"tun","route-exclude-address"));auto core=sdb_gui::canonicalSet(sdb_gui::managedCoreCidrs(rpc("/configs")));editor.requireState();if(base!=expected||live!=expected||core!=expected)throw std::runtime_error("Clash UI synchronization: pending Save has not reached its exact file/core target; recovery remains pending");requireManagedIdentity(request);if(readJson(markerPath)!=marker)throw std::runtime_error("Clash UI synchronization: pending commit marker changed during read-only verification");auto state=editor.stateReport();if(!state.at("guiStatePreserved").get<bool>())throw std::runtime_error("Clash UI synchronization: read-only pending Save verification changed window state");settleManagedCommit(data,instance,sdb_gui::managedCommitExpected(marker,instance));}catch(const std::exception&e){throw std::runtime_error(editor.describe(e.what()));}
}
struct ManagedGuiSnapshot {
  J request,files;fs::path data,base;std::string instance;
  std::vector<std::string>active,history,protect;
  explicit ManagedGuiSnapshot(const J&input):request(input),data(pathOf(text(input,"dataRoot"))),base(pathOf(text(input,"base"))),instance(text(input,"instanceId")),active(sdb_gui::checkedCidrs(input,"managedCidrs")),history(sdb_gui::checkedCidrs(input,"managedCidrsHistory")),protect(sdb_gui::checkedCidrs(input,"baselineCidrs")){
    if(text(input,"dataRoot").empty()||instance.empty())throw std::runtime_error("Clash UI synchronization: installation identity or data directory is missing");validateOfficialGuiProfile(request);requireCurrent();files=managedFiles(base);if(!sdb_gui::managedWrapperOwned(text(files,"script"),instance))throw std::runtime_error("Clash UI synchronization: this installation no longer owns the global script wrapper");
  }
  void requireCurrent()const {
    if(fs::exists(data/L"stop.request"))throw std::runtime_error("Clash UI synchronization: stopping was requested; no managed Save submitted");
    requireManagedIdentity(request);
    auto state=readJson(data/L"state.json");if(sdb_gui::canonicalSet(sdb_gui::checkedCidrs(state,"managedCidrs"))!=sdb_gui::canonicalSet(active)||sdb_gui::canonicalSet(sdb_gui::checkedCidrs(state,"managedCidrsHistory"))!=sdb_gui::canonicalSet(history))throw std::runtime_error("Clash UI synchronization: the active CIDR or ownership snapshot changed; retry a fresh generation");
    auto baseline=readJson(data/L"baseline.json");if(!baseline.contains("base")||!baseline.at("base").is_string()||!baseline.contains("live")||!baseline.at("live").is_string())throw std::runtime_error("Clash UI synchronization: baseline exclusion data is incomplete");auto original=readList(text(baseline,"base"),"tun","route-exclude-address"),runtime=readList(text(baseline,"live"),"tun","route-exclude-address");original.insert(original.end(),runtime.begin(),runtime.end());if(sdb_gui::canonicalSet(original)!=sdb_gui::canonicalSet(protect))throw std::runtime_error("Clash UI synchronization: baseline protection changed; no managed Save submitted");
    if(!sdb_gui::managedWrapperOwned(readFile(base/L"profiles"/L"Script.js"),instance))throw std::runtime_error("Clash UI synchronization: managed script ownership changed; no managed Save submitted");
  }
  void beforeCommit()const {requireCurrent();if(managedFiles(base)!=files)throw std::runtime_error("Clash UI synchronization: configuration files changed concurrently; no managed Save submitted");}
};

// The resident worker launches this entry in a separate, serialized process.
// A stop/generation check is performed only before commit: after requesting
// Save the official application's asynchronous transaction must settle.
static J syncManagedTunGUI(const J&request){
  const auto end=GetTickCount64()+sdb_gui::OPERATION_MS;ensureManagedCommitSettled(request);ManagedGuiSnapshot snapshot(request);selectedPipe=wide(text(request,"pipeName","verge-mihomo"));sdb_gui::Apartment com;sdb_gui::Editor editor;
  try {
    if(editor.stateReport(false).at("before").at("clashForeground").get<bool>())throw std::runtime_error("Clash UI synchronization: managed synchronization is deferred while Clash is in the foreground");
    editor.open();auto before=editor.read();auto target=sdb_gui::managedTarget(before,snapshot.active,snapshot.history,snapshot.protect);
    auto baseCidrs=readList(text(snapshot.files,"base"),"tun","route-exclude-address"),liveCidrs=readList(text(snapshot.files,"live"),"tun","route-exclude-address");
    if(!sdb_gui::managedProjectionMatches(target,baseCidrs,liveCidrs,snapshot.active,snapshot.history,snapshot.protect))throw std::runtime_error("Clash UI synchronization: GUI/file non-owned exclusion conflict; no managed Save submitted");
    snapshot.beforeCommit();auto coreCidrs=sdb_gui::managedCoreCidrs(rpc("/configs"));editor.requireState();bool skipped=sdb_gui::managedAlreadyApplied(target,before,baseCidrs,liveCidrs,coreCidrs);bool saved=false;
    if(skipped){snapshot.beforeCommit();editor.cancel();}
    else {editor.save(before,target,nullptr,[&]{snapshot.beforeCommit();writeJson(snapshot.data/L"ui-sync-commit.json",{{"phase","pending"},{"instanceId",snapshot.instance},{"expectedCidrs",target},{"time",iso()}});});settleManagedCommit(snapshot.data,snapshot.instance,target);saved=true;}
    // A no-op still proves the visible editor and every active projection.
    // Save readback also detects a superficially successful but stale cache.
    if(saved){editor.open();auto after=editor.read();if(sdb_gui::canonicalSet(after)!=sdb_gui::canonicalSet(target))throw std::runtime_error("Clash UI synchronization: managed editor readback does not match the requested active list");editor.cancel();}
    bool verifiedFiles=false,verifiedCore=false;std::string lastVerification="configuration did not settle";
    for(;;){
      editor.requireState();if(GetTickCount64()>=end)throw std::runtime_error("Clash UI synchronization: managed projection verification timed out; "+lastVerification);
      try {auto current=managedFiles(snapshot.base);auto currentBase=readList(text(current,"base"),"tun","route-exclude-address"),currentLive=readList(text(current,"live"),"tun","route-exclude-address");auto expected=sdb_gui::canonicalSet(target);verifiedFiles=sdb_gui::canonicalSet(currentBase)==expected&&sdb_gui::canonicalSet(currentLive)==expected&&sdb_gui::managedWrapperOwned(text(current,"script"),snapshot.instance);auto currentCore=sdb_gui::managedCoreCidrs(rpc("/configs"));verifiedCore=sdb_gui::canonicalSet(currentCore)==expected;lastVerification="file/core exclusions or managed wrapper do not match the confirmed editor";}catch(const std::exception&e){verifiedFiles=false;verifiedCore=false;lastVerification=e.what();}
      editor.requireState();if(verifiedFiles&&verifiedCore)break;
      Sleep(100);
    }
    std::vector<std::string>added,removed;auto oldSet=sdb_gui::canonicalSet(before),newSet=sdb_gui::canonicalSet(target);for(auto&s:target)if(!oldSet.count(sdb_gui::canonical(s)))added.push_back(s);for(auto&s:before)if(!newSet.count(sdb_gui::canonical(s)))removed.push_back(s);
    editor.requireState();auto state=editor.stateReport();if(!state.at("guiStatePreserved").get<bool>())throw std::runtime_error("Clash UI synchronization: background state changed during managed synchronization");
    return {{"synchronized",true},{"guiStatePreserved",true},{"monitor",state},{"beforeCidrs",before},{"expectedCidrs",target},{"addedCidrs",added},{"removedCidrs",removed},{"verifiedFiles",verifiedFiles},{"verifiedCore",verifiedCore},{"saved",saved},{"skipped",skipped},{"method","official-tun-editor-legacy-save"}};
  }catch(const std::exception&e){throw std::runtime_error(editor.describe(e.what()));}
}

// Deliberately separate from ownership cleanup. This entry can only submit the
// exact current text; an installation/remove request is rejected before UI work.
static J verifyBackgroundSave(const J&request){
  try {
    const std::set<std::string>allowed{"base","pipeName","requireBackground","requireHidden","requireMinimized"};
    for(auto it=request.begin();it!=request.end();++it)if(!allowed.count(it.key()))throw std::runtime_error("Same-value verification accepts no replacement or ownership data");
    for(auto key:{"requireBackground","requireHidden","requireMinimized"})if(request.contains(key)&&!request.at(key).is_boolean())throw std::runtime_error("Same-value verification state requirements must be booleans");
    validateOfficialGuiProfile(request);sdb_gui::Apartment com;sdb_gui::Editor editor;bool editRoundtripVerified=false;
    try {
      auto initial=editor.stateReport(false).at("before");
      if(request.value("requireBackground",true)&&initial.at("clashForeground").get<bool>())throw std::runtime_error("Same-value verification requires Clash to start in the background");
      if(request.value("requireHidden",false)&&initial.at("clashVisible").get<bool>())throw std::runtime_error("Same-value verification requires the main window to start hidden");
      if(request.value("requireMinimized",false)&&!initial.at("clashIsIconic").get<bool>())throw std::runtime_error("Same-value verification requires the main window to start minimized");
      editor.open();auto raw=editor.readRaw();std::vector<std::string>before;if(!sdb_gui::parse(raw,before))throw std::runtime_error("Same-value verification could not parse the current list");
      editor.verifyEditRoundtrip(raw);editRoundtripVerified=true;editor.save(before,before,&raw);editor.open();auto after=editor.read();if(sdb_gui::canonicalSet(after)!=sdb_gui::canonicalSet(before))throw std::runtime_error("Same-value verification readback changed exclusions");editor.cancel();editor.requireState();auto state=editor.stateReport();bool preserved=state.at("guiStatePreserved").get<bool>();
      return {{"passed",preserved},{"guiStatePreserved",preserved},{"monitor",state},{"sameValueOnly",true},{"editRoundtripVerified",editRoundtripVerified},{"editProof","whitespace-then-exact-restore-before-save"},{"setValueCalled",true},{"saved",true},{"beforeCidrs",before},{"afterCidrs",after},{"cidrCount",after.size()},{"method","official-tun-editor-legacy-save"}};
    }catch(const std::exception&e){auto error=editor.describe(e.what());editor.cleanup();auto state=editor.stateReport();return {{"passed",false},{"guiStatePreserved",state.at("guiStatePreserved")},{"monitor",state},{"sameValueOnly",true},{"editRoundtripVerified",editRoundtripVerified},{"error",error}};}
  }catch(const std::exception&e){return {{"passed",false},{"guiStatePreserved",false},{"sameValueOnly",true},{"editRoundtripVerified",false},{"error",e.what()}};}
}

static void guiProjectionTest(){
  std::vector<std::string>parsed;require(sdb_gui::parse("1.1.1.1/32, 2001:DB8::/32",parsed)&&parsed.size()==2,"GUI CIDR parser rejected IPv4/IPv6");require(!sdb_gui::parse("1.1.1.1/32,not-a-cidr",parsed)&&!sdb_gui::parse("1.1.1.1/32,",parsed),"GUI CIDR parser accepted partial input");
  auto out=sdb_gui::filtered({"1.1.1.1/32","8.8.8.8/32","9.9.9.9/32"},{"1.1.1.1/32","8.8.8.8/32"},{"1.1.1.1/32"});require(out==std::vector<std::string>({"1.1.1.1/32","9.9.9.9/32"}),"GUI removal changed baseline or unrelated exclusion");
  sdb_gui::ModalFacts facts;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Blank UIA tree was treated as a closed dialog");facts.recognizedBackground=true;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Closed,"Hidden retained controls prevented positive closed-page recognition");facts.visibleScopes=2;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Ambiguous dialogs were treated as closed");facts.visibleScopes=0;facts.providerReady=false;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"UIA lookup failure was treated as closed");facts.providerReady=true;facts.incompleteScope=true;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Incomplete dialog scope was treated as closed");facts.incompleteScope=false;facts.windowUsable=false;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Minimized window was treated as closed");
  for(int completedAt:{8000,13000}){sdb_gui::SaveState state;state.requested();bool completed=false;for(ULONGLONG elapsed=0;elapsed<=sdb_gui::SAVE_COMPLETION_MS;elapsed+=100){auto observed=elapsed>=(ULONGLONG)completedAt?sdb_gui::ModalState::Closed:sdb_gui::ModalState::Open;if(state.observe(observed)){completed=true;break;}}require(completed&&state.mayCancel(),"A slow successful Save was rejected by the extended completion budget");}
  sdb_gui::SaveState uncertain;uncertain.requested();for(ULONGLONG elapsed=0;elapsed<=sdb_gui::SAVE_COMPLETION_MS;elapsed+=100)require(!uncertain.observe(sdb_gui::ModalState::Unknown),"Unknown UIA state confirmed Save");require(!uncertain.mayCancel(),"Unconfirmed asynchronous Save allowed destructor cancellation");
  require(sdb_gui::selectRootKind(1,1)==1&&sdb_gui::selectRootKind(0,1)==2&&sdb_gui::selectRootKind(2,1)==0&&sdb_gui::selectRootKind(0,2)==0&&sdb_gui::selectRootKind(0,0)==0,"Renderer root choice accepted missing or ambiguous roots");
  sdb_gui::PreservedState preserved;require(preserved.accepted(),"Unchanged window state was rejected");preserved.foregroundUnchanged=false;require(preserved.accepted(),"Switching between unrelated apps was treated as Clash activation");preserved.focusPreserved=false;require(!preserved.accepted(),"Clash activation was accepted");preserved.focusPreserved=true;preserved.visibilityUnchanged=false;require(!preserved.accepted(),"Window display change was accepted");preserved.visibilityUnchanged=true;preserved.iconicStateUnchanged=false;require(!preserved.accepted(),"Minimized state change was accepted");preserved.iconicStateUnchanged=true;preserved.windowExistenceUnchanged=false;require(!preserved.accepted(),"Replaced window was accepted");
  using Action=sdb_gui::ActionCandidate;const Action normal{true,true,STATE_SYSTEM_FOCUSABLE,false},retained{true,true,STATE_SYSTEM_FOCUSABLE|STATE_SYSTEM_OFFSCREEN,true};
  require(sdb_gui::selectActionCandidate({normal,retained})==0&&sdb_gui::selectActionCandidate({retained,normal})==1,"Retained off-page Settings shadowed the real navigation action");
  require(sdb_gui::selectActionCandidate({retained})==0&&sdb_gui::selectActionCandidate({Action{true,true,0,true}})==0,"A unique minimized-window action was discarded only for being offscreen");
  require(sdb_gui::selectActionCandidate({normal,normal})==-1&&sdb_gui::selectActionCandidate({retained,retained})==-1,"Ambiguous active or wholly offscreen actions were accepted");
  require(sdb_gui::selectActionCandidate({normal,Action{true,true,STATE_SYSTEM_OFFSCREEN,false}})==0&&sdb_gui::selectActionCandidate({Action{true,true,0,true},normal})==1,"Conflicting UIA/MSAA viewport flags were ignored");
  require(sdb_gui::selectActionCandidate({Action{true,true,STATE_SYSTEM_INVISIBLE,false},normal})==1&&sdb_gui::selectActionCandidate({Action{true,true,STATE_SYSTEM_UNAVAILABLE,false},normal})==1,"Invisible or unavailable retained actions remained eligible");
  require(sdb_gui::selectActionCandidate({Action{false,true,0,false},Action{true,false,0,false}})==-1,"Unsupported or disabled actions were accepted");
  require(sdb_gui::selectPresenceCandidate({Action{false,false,0,false}})==0&&sdb_gui::selectPresenceCandidate({Action{true,false,STATE_SYSTEM_UNAVAILABLE,false}})==0,"Disabled or unsupported modal anchors were mistaken for absent dialogs");
  require(sdb_gui::selectPresenceCandidate({normal,retained})==0&&sdb_gui::selectPresenceCandidate({retained,retained})==-1&&sdb_gui::selectPresenceCandidate({Action{true,true,STATE_SYSTEM_INVISIBLE,false}})==-1,"Dialog presence resolution accepted ambiguity or invisible controls");
  require(!sdb_gui::settingsPageConfirmed({},true)&&!sdb_gui::settingsPageConfirmed({normal},false),"Shared home-page TUN controls or a heading without its TUN control proved Settings navigation");
  require(sdb_gui::settingsPageConfirmed({retained},true)&&!sdb_gui::settingsPageConfirmed({normal,normal},true)&&!sdb_gui::settingsPageConfirmed({Action{true,true,STATE_SYSTEM_INVISIBLE,false}},true),"Settings page evidence rejected a unique minimized heading or accepted ambiguous/invisible content");
  sdb_gui::FocusTrace otherApps(101,900);otherApps.observe(102);otherApps.observe(103);otherApps.observe(101);require(!otherApps.foregroundUnchanged&&otherApps.noClashActivation,"Unrelated app switching was treated as Clash activation");
  otherApps.observe(900);otherApps.observe(101);require(!otherApps.noClashActivation,"Brief Clash activation was forgotten after focus moved away");
  sdb_gui::FocusTrace initiallyClash(900,900);initiallyClash.observe(900);initiallyClash.observe(101);require(initiallyClash.noClashActivation&&!initiallyClash.foregroundUnchanged,"Leaving an initially focused Clash window was rejected");initiallyClash.observe(900);require(!initiallyClash.noClashActivation,"Clash reacquisition after the user switched away was accepted");
  require(sdb_gui::clashWindowFamily({900,900,40,{}},900,40)&&sdb_gui::clashWindowFamily({901,901,40,{}},900,40),"The main or same-process Clash window was not classified as Clash");
  require(sdb_gui::clashWindowFamily({902,900,50,{}},900,40)&&sdb_gui::clashWindowFamily({903,904,51,{904,900}},900,40),"Root-owned or owner-chain Clash popup activation escaped classification");
  require(!sdb_gui::clashWindowFamily({101,101,60,{}},900,40)&&!sdb_gui::clashWindowFamily({102,102,0,{}},900,0)&&!sdb_gui::clashWindowFamily({0,900,40,{}},900,40),"An unrelated, unidentified or null foreground window was classified as Clash");
  sdb_gui::FocusTrace popupFocus(101,900);popupFocus.observe(902,sdb_gui::clashWindowFamily({902,900,50,{}},900,40));popupFocus.observe(101,false);require(!popupFocus.noClashActivation&&!popupFocus.foregroundUnchanged,"An owned popup's temporary focus gain was forgotten");
  sdb_gui::FocusTrace unrelatedFocus(101,900);unrelatedFocus.observe(102,sdb_gui::clashWindowFamily({102,102,60,{}},900,40));unrelatedFocus.observe(103,false);require(unrelatedFocus.noClashActivation&&!unrelatedFocus.foregroundUnchanged,"Switching between unrelated processes was treated as Clash activation");
  sdb_gui::FocusTrace initiallyPopup(902,900,true);initiallyPopup.observe(101,false);require(initiallyPopup.noClashActivation,"Leaving an initially focused Clash popup was rejected");initiallyPopup.observe(901,true);require(!initiallyPopup.noClashActivation,"Returning to any Clash family window was accepted after focus left it");
  require(sdb_gui::sameLiteral("1.1.1.1/32, 1.1.1.1/32","1.1.1.1/32, 1.1.1.1/32")&&!sdb_gui::sameLiteral("1.1.1.1/32, 1.1.1.1/32","1.1.1.1/32"),"Same-value diagnostic lost literal spacing or duplicates");
  auto refused=verifyBackgroundSave({{"base","unused"},{"managedCidrs",{"8.8.8.8/32"}}});auto badFlag=verifyBackgroundSave({{"base","unused"},{"requireHidden","true"}});require(!refused.at("passed").get<bool>()&&!badFlag.at("passed").get<bool>(),"Same-value verification accepted a replacement list or nonboolean state requirement");
  require(sdb_gui::chooseTextSetter(true,false)==UIA_LegacyIAccessiblePatternId&&sdb_gui::chooseTextSetter(true,true)==UIA_LegacyIAccessiblePatternId&&sdb_gui::chooseTextSetter(false,true)==0&&sdb_gui::chooseTextSetter(false,false)==0,"Text editing fell back to the focus-stealing ValuePattern setter");
  require(sdb_gui::writableLegacyText(ROLE_SYSTEM_TEXT,STATE_SYSTEM_FOCUSABLE)&&!sdb_gui::writableLegacyText(ROLE_SYSTEM_PUSHBUTTON,STATE_SYSTEM_FOCUSABLE)&&!sdb_gui::writableLegacyText(ROLE_SYSTEM_TEXT,STATE_SYSTEM_READONLY)&&!sdb_gui::writableLegacyText(ROLE_SYSTEM_TEXT,STATE_SYSTEM_UNAVAILABLE)&&!sdb_gui::writableLegacyText(ROLE_SYSTEM_TEXT,STATE_SYSTEM_INVISIBLE),"Legacy text editing accepted an unsupported or nonwritable control");
  require(sdb_gui::equivalentEditProbe("1.1.1.1/32, 1.1.1.1/32","1.1.1.1/32, 1.1.1.1/32 ")&&!sdb_gui::equivalentEditProbe("1.1.1.1/32","8.8.8.8/32")&&!sdb_gui::equivalentEditProbe("1.1.1.1/32","1.1.1.1/32")&&!sdb_gui::equivalentEditProbe("1.1.1.1/32","not-a-cidr"),"Diagnostic edit proof changed the original exclusion set or made no actual edit");
  require(!sdb_gui::preservesRetainedCidrs({"1.1.1.1/32"},{"1.1.1.1/32","9.9.9.9/32"},{"1.1.1.1/32","9.9.9.9/32"}),"GUI save could erase a later file-only user exclusion");
  auto protectedTarget=sdb_gui::filtered({"1.1.1.1/32","8.8.8.8/32","9.9.9.9/32"},{"1.1.1.1/32","8.8.8.8/32"},{"1.1.1.1/32"});require(sdb_gui::preservesRetainedCidrs(protectedTarget,{"1.1.1.1/32","9.9.9.9/32"},{"9.9.9.9/32","1.1.1.1/32"})&&!sdb_gui::preservesRetainedCidrs(protectedTarget,{"1.1.1.1/32","9.9.9.9/32"},{"1.1.1.1/32","9.9.9.9/32","4.2.2.2/32"}),"Retained-CIDR guard rejected protected baseline data or accepted a concurrent file edit");
  std::vector<std::string>userCidrs{"9.9.9.9/32","2001:DB8::/32","192.0.2.0/24"},active{"8.8.8.8/32"},history{"1.1.1.1/32","8.8.8.8/32"},protect{"1.1.1.1/32"};auto userAndOld=userCidrs;userAndOld.push_back("1.1.1.1/32");auto managed=sdb_gui::managedTarget(userAndOld,active,history,protect);auto expected=userAndOld;expected.push_back("8.8.8.8/32");require(managed==expected,"Managed GUI additions changed baseline, later user CIDRs, IPv6, or existing order");
  auto expired=sdb_gui::managedTarget({"9.9.9.9/32","1.1.1.1/32","8.8.8.8/32"},{},{"1.1.1.1/32","8.8.8.8/32"},{"1.1.1.1/32"});require(expired==std::vector<std::string>({"9.9.9.9/32","1.1.1.1/32"}),"Managed GUI expiry kept inactive ownership or removed protected/user CIDRs");
  require(sdb_gui::managedTarget(userCidrs,active,history,protect)==std::vector<std::string>({"9.9.9.9/32","2001:DB8::/32","192.0.2.0/24","8.8.8.8/32"}),"Managed GUI reconciliation resurrected historical baseline or inactive IPs");
  require(sdb_gui::managedProjectionMatches(managed,managed,userAndOld,active,history,protect),"Owned-only file/GUI lag prevented safe managed additions");
  auto fileOnly=managed;fileOnly.push_back("4.2.2.2/32");require(!sdb_gui::managedProjectionMatches(managed,fileOnly,userAndOld,active,history,protect),"Managed Save could erase a later file-only user exclusion");
  require(!sdb_gui::managedProjectionMatches(fileOnly,managed,userAndOld,active,history,protect),"Managed Save could restore an unknown stale GUI-only exclusion");
  require(sdb_gui::managedAlreadyApplied(managed,managed,managed,managed,managed)&&!sdb_gui::managedAlreadyApplied(managed,userAndOld,managed,managed,managed)&&!sdb_gui::managedAlreadyApplied(managed,managed,userAndOld,managed,managed)&&!sdb_gui::managedAlreadyApplied(managed,managed,managed,userAndOld,managed)&&!sdb_gui::managedAlreadyApplied(managed,managed,managed,managed,userAndOld),"Managed no-op skipped a stale GUI, base, runtime file, or running core");
  int rejectedCidrs=0;for(auto bad:{J{{"cidrs",J::array({"8.8.8.8/32",42})}},J::object(),J{{"cidrs",J::array({"invalid"})}}})try{sdb_gui::checkedCidrs(bad,"cidrs");}catch(...){rejectedCidrs++;}require(rejectedCidrs==3,"Managed ownership snapshots silently discarded invalid CIDR data");
  std::string ownedScript="// BEGIN STEAM DOWNLOAD BYPASS WRAPPER 0123-abcd\r\nfunction main(c) {return c;}\r\n// END STEAM DOWNLOAD BYPASS WRAPPER 0123-abcd\r\n";require(sdb_gui::managedWrapperOwned(ownedScript,"0123-abcd")&&!sdb_gui::managedWrapperOwned(ownedScript,"different")&&!sdb_gui::managedWrapperOwned(ownedScript+ownedScript,"0123-abcd")&&!sdb_gui::managedWrapperOwned("// END STEAM DOWNLOAD BYPASS WRAPPER 0123-abcd\n// BEGIN STEAM DOWNLOAD BYPASS WRAPPER 0123-abcd\n","0123-abcd"),"Managed GUI synchronization accepted missing, foreign, duplicated, or malformed script ownership");
  int rejectedCore=0;for(auto bad:{J::object(),J{{"tun",J::object()}},J{{"tun",{{"route-exclude-address",J::array({false})}}}}})try{sdb_gui::managedCoreCidrs(bad);}catch(...){rejectedCore++;}require(rejectedCore==3&&sdb_gui::managedCoreCidrs({{"tun",{{"route-exclude-address",J::array()}}}}).empty(),"Managed core verification accepted absent or malformed exclusion data");
  J commit={{"phase","pending"},{"instanceId","0123-abcd"},{"expectedCidrs",{"1.1.1.1/32","2001:DB8::/32"}},{"time","test"}};require(sdb_gui::managedCommitPending(commit)&&!sdb_gui::managedCommitPending({{"phase","settled"}}),"Managed commit marker confused pending and completed Save transactions");
  int malformedMarkers=0;for(auto bad:{J::object(),J{{"phase",false}},J::array(),J{{"phase","unknown"}}})try{sdb_gui::managedCommitPending(bad);}catch(...){malformedMarkers++;}require(malformedMarkers==4,"Malformed or unknown-phase commit marker silently released the pending Save barrier");
  int foreignMarkers=0;for(auto id:{"","foreign-instance"})try{sdb_gui::managedCommitExpected(commit,id);}catch(...){foreignMarkers++;}require(foreignMarkers==2,"Managed commit recovery accepted a missing or foreign installation identity");
  int malformedTargets=0;for(auto bad:{J{{"instanceId","0123-abcd"}},J{{"instanceId","0123-abcd"},{"expectedCidrs",J::array({42})}},J{{"instanceId","0123-abcd"},{"expectedCidrs",J::array({"invalid"})}}})try{sdb_gui::managedCommitExpected(bad,"0123-abcd");}catch(...){malformedTargets++;}require(malformedTargets==3,"Managed commit recovery accepted missing, partially parsed, or invalid target CIDRs");
  require(sdb_gui::canonicalSet(sdb_gui::managedCommitExpected(commit,"0123-abcd"))==sdb_gui::canonicalSet({"1.1.1.1/32","2001:db8::/32"})&&sdb_gui::managedCommitExpected({{"instanceId","0123-abcd"},{"expectedCidrs",J::array()}},"0123-abcd").empty(),"Managed commit target verification changed CIDRs or rejected a verified empty list");
}
