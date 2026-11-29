#pragma once

// This helper runs only during removal.  It submits the exclusion list through
// Clash Verge's own TUN editor so Config::clash and Config::runtime are updated
// together with the files and core.  There is no process injection, developer
// endpoint, background UI watcher, or private application protocol here.
#include <uiautomation.h>
#include <oleauto.h>
#include <shlobj.h>
#include <cwctype>
#include <memory>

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
  if(!IsWindowVisible(hwnd)||GetWindow(hwnd,GW_OWNER))return TRUE;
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
  HWND window=nullptr;
  bool opened=false;
  SaveState saveState;
  std::vector<int>openedId;
  ULONGLONG started=GetTickCount64(),deadline=started+OPERATION_MS,stageStarted=started;
  std::string stage="initializing",lastObservation="not observed";
  void setStage(const std::string&name){stage=name;stageStarted=GetTickCount64();}
  void refreshRoot(){hr(automation->ElementFromHandle(window,root.out()),"cannot refresh Clash accessibility tree");}
  bool offscreen(IUIAutomationElement*element){BOOL hidden=FALSE;hr(element->get_CurrentIsOffscreen(&hidden),"cannot read control visibility");return hidden!=FALSE;}
  std::vector<Com<IUIAutomationElement>>find(IUIAutomationElement*scope,CONTROLTYPEID type,const std::wstring&label=L""){
    VARIANT v;VariantInit(&v);v.vt=VT_I4;v.lVal=type;Com<IUIAutomationCondition>condition;hr(automation->CreatePropertyCondition(UIA_ControlTypePropertyId,v,condition.out()),"cannot search controls");
    Com<IUIAutomationElementArray>all;hr(scope->FindAll(TreeScope_Descendants,condition.p,all.out()),"cannot enumerate controls");int count=0;hr(all->get_Length(&count),"cannot count controls");if(count>10000)throw std::runtime_error("Clash UI synchronization: too many controls");
    std::vector<Com<IUIAutomationElement>>out;for(int i=0;i<count;i++){Com<IUIAutomationElement>e;hr(all->GetElement(i,e.out()),"cannot access control");if(label.empty()||normName(name(e.p))==normName(label))out.push_back(std::move(e));}return out;
  }
  Com<IUIAutomationElement>button(const std::wstring&label,IUIAutomationElement*scope=nullptr){auto all=find(scope?scope:root.p,UIA_ButtonControlTypeId,label);if(all.size()!=1)throw std::runtime_error("Clash UI synchronization: required button missing or ambiguous");return std::move(all[0]);}
  bool hasButton(const std::wstring&label,IUIAutomationElement*scope=nullptr){try{return find(scope?scope:root.p,UIA_ButtonControlTypeId,label).size()==1;}catch(...){return false;}}
  bool visibleButton(const std::wstring&label,IUIAutomationElement*scope){auto all=find(scope,UIA_ButtonControlTypeId,label);size_t count=0;for(auto&e:all)if(!offscreen(e.p))count++;return count==1;}
  void invoke(IUIAutomationElement*e){
    if(GetTickCount64()>=deadline)throw std::runtime_error("Clash UI synchronization: total GUI synchronization budget exhausted before an action");
    BOOL enabled=FALSE;hr(e->get_CurrentIsEnabled(&enabled),"cannot read enabled state");if(!enabled)throw std::runtime_error("Clash UI synchronization: required control disabled");
    Com<IUIAutomationInvokePattern>p;hr(e->GetCurrentPatternAs(UIA_InvokePatternId,IID_IUIAutomationInvokePattern,(void**)p.out()),"official control cannot be invoked safely");hr(p->Invoke(),"official control invocation failed");
  }
  template<class Predicate>void wait(Predicate predicate,const char*error,ULONGLONG timeout=NAVIGATION_MS){
    const auto end=std::min(deadline,GetTickCount64()+timeout);
    while(GetTickCount64()<end){if(!IsWindow(window))throw std::runtime_error("Clash UI synchronization: Clash closed during removal");try{if(predicate())return;}catch(const std::exception&e){lastObservation=e.what();}Sleep(100);}
    throw std::runtime_error(std::string("Clash UI synchronization: ")+error+"; completion unconfirmed");
  }
  ModalObservation observeDialog(){
    ModalObservation result;
    try {
    if(!IsWindow(window)||!IsWindowVisible(window)||IsIconic(window)){result.detail="Clash window is closed, hidden or minimized";return result;}
    refreshRoot();
    // The settings page behind the modal has the same title.  Search every
    // matching heading, but never accept the application root/background as
    // the editor's scope merely because it also contains the modal.
    auto titles=find(root.p,UIA_TextControlTypeId,L"虚拟网卡模式");Com<IUIAutomationTreeWalker>walker;hr(automation->get_ControlViewWalker(walker.out()),"cannot locate TUN dialog");std::vector<Com<IUIAutomationElement>>candidates;ModalFacts facts;
    for(auto&title:titles){if(offscreen(title.p))continue;bool partialTitle=false,foundTitle=false;Com<IUIAutomationElement>node=std::move(title);for(int i=0;i<10;i++){
      Com<IUIAutomationElement>parent;hr(walker->GetParentElement(node.p,parent.out()),"cannot locate TUN dialog parent");if(!parent)break;node=std::move(parent);BOOL isRoot=FALSE;hr(automation->CompareElements(node.p,root.p,&isRoot),"cannot check dialog scope");if(isRoot||hasButton(L"设置",node.p))break;
      auto exclude=visibleButton(L"排除自定义网段",node.p),save=visibleButton(L"保存",node.p),cancel=visibleButton(L"取消",node.p);
      if(exclude&&save&&cancel){bool duplicate=false;for(auto&candidate:candidates){BOOL same=FALSE;hr(automation->CompareElements(node.p,candidate.p,&same),"cannot compare dialog scopes");if(same)duplicate=true;}if(!duplicate)candidates.push_back(std::move(node));foundTitle=true;break;}
      // A partial tree or transition is not evidence that a dialog has closed.
      if(exclude||save||cancel)partialTitle=true;
    }if(partialTitle&&!foundTitle)facts.incompleteScope=true;}
    facts.visibleScopes=(int)candidates.size();
    facts.recognizedBackground=visibleButton(L"设置",root.p)&&find(root.p,UIA_ButtonControlTypeId,L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理").size()==1;
    auto windows=find(root.p,UIA_WindowControlTypeId);for(auto&e:windows)if(!offscreen(e.p))facts.otherVisibleDialog=true;
    result.state=classifyModal(facts);
    if(result.state==ModalState::Open){result.element=std::move(candidates[0]);result.runtimeId=runtimeId(result.element.p);result.detail="one visible scoped TUN dialog";}
    else if(result.state==ModalState::Closed)result.detail="recognized settings page with no visible TUN dialog";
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
public:
  Editor(){
    WindowSearch search;EnumWindows(collect,(LPARAM)&search);if(search.windows.size()!=1)throw std::runtime_error("Clash UI synchronization: show the current user's single Clash Verge main window first");window=search.windows[0];
    if(IsIconic(window))throw std::runtime_error("Clash UI synchronization: restore the Clash main window before uninstalling");
    hr(CoCreateInstance(CLSID_CUIAutomation,nullptr,CLSCTX_INPROC_SERVER,IID_IUIAutomation,(void**)automation.out()),"Windows UI Automation unavailable");hr(automation->ElementFromHandle(window,root.out()),"cannot access Clash window");
    // Any modal may contain unsaved edits or block the requested controls.
    // In WebView2 an ARIA dialog is exposed as a descendant Window control.
    // Native owned popups are checked as well.  Never dismiss either for users.
    auto popup=GetLastActivePopup(window);bool visibleModal=popup&&popup!=window&&IsWindowVisible(popup);
    auto windows=find(root.p,UIA_WindowControlTypeId);for(auto&e:windows)if(!offscreen(e.p))visibleModal=true;
    auto exclusions=find(root.p,UIA_ButtonControlTypeId,L"排除自定义网段");for(auto&e:exclusions)if(!offscreen(e.p))visibleModal=true;
    if(visibleModal)throw std::runtime_error("Clash UI synchronization: close existing Clash dialogs before uninstalling");
    auto settings=find(root.p,UIA_ButtonControlTypeId,L"设置");if(settings.size()!=1||offscreen(settings[0].p))throw std::runtime_error("Clash UI synchronization: Clash's main navigation is not available");
  }
  std::string describe(const std::string&message)const{return message+"; stage="+stage+"; stageElapsedMs="+std::to_string(GetTickCount64()-stageStarted)+"; totalElapsedMs="+std::to_string(GetTickCount64()-started)+"; saveInvoked="+(saveState.invoked?"true":"false")+"; savePending="+(saveState.pending?"true":"false")+"; lastObservation="+lastObservation;}
  void open(){
    openedId.clear();setStage("opening-settings");refreshRoot();
    if(!hasButton(L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理")){auto settings=button(L"设置");invoke(settings.p);wait([&]{refreshRoot();return hasButton(L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理");},"settings did not open");}
    setStage("opening-tun-editor");auto gear=button(L"TUN（虚拟网卡）模式接管系统所有流量，启用时无须打开系统代理");invoke(gear.p);opened=true;wait([&]{auto observed=observeDialog();if(observed.state!=ModalState::Open)return false;openedId=observed.runtimeId;return true;},"TUN editor did not open");auto d=dialog();auto toggle=button(L"排除自定义网段",d.p);invoke(toggle.p);setStage("opening-bulk-editor");wait([&]{auto d=dialog();auto field=exclusionField(d.p);return bool(field);},"bulk exclusion editor did not open");
  }
  std::vector<std::string>read(){auto d=dialog();auto field=exclusionField(d.p);std::vector<std::string>out;if(!parse(value(field.p),out))throw std::runtime_error("Clash UI synchronization: malformed GUI exclusion list");return out;}
  void save(const std::vector<std::string>&before,const std::vector<std::string>&target){
    setStage("preparing-official-save");
    if(canonicalSet(read())!=canonicalSet(before))throw std::runtime_error("Clash UI synchronization: exclusion list changed concurrently; no Save was submitted");
    auto d=dialog();auto field=exclusionField(d.p);Com<IUIAutomationValuePattern>p;hr(field->GetCurrentPatternAs(UIA_ValuePatternId,IID_IUIAutomationValuePattern,(void**)p.out()),"exclusion editor is not editable");auto text=wide(listText(target));BSTR replacement=SysAllocStringLen(text.data(),(UINT)text.size());if(!replacement)throw std::runtime_error("Clash UI synchronization: cannot allocate exclusion text");auto changed=p->SetValue(replacement);SysFreeString(replacement);hr(changed,"cannot set exclusion list");
    if(canonicalSet(read())!=canonicalSet(target))throw std::runtime_error("Clash UI synchronization: exclusion editor rejected updated list");auto saveButton=button(L"保存",d.p);
    // Invoke can report a transport failure after the app accepted the Save.
    // Never cancel this editor while an asynchronous Save might still commit.
    saveState.requested();setStage("waiting-official-save");invoke(saveButton.p);wait([&]{return observedClosed();},"timed out waiting for official TUN Save confirmation; the save may still be running",SAVE_COMPLETION_MS);opened=false;openedId.clear();
  }
  void cancel(){if(opened){if(!saveState.mayCancel())throw std::runtime_error("Clash UI synchronization: Save is still unconfirmed; editor left untouched");setStage("closing-readback-editor");auto d=dialog();auto cancelButton=button(L"取消",d.p);invoke(cancelButton.p);wait([&]{return observedClosed();},"readback TUN editor did not close");opened=false;openedId.clear();}}
  ~Editor(){if(opened&&saveState.mayCancel())try{cancel();}catch(...){}}
};
struct Apartment{bool release=false;Apartment(){auto result=CoInitializeEx(nullptr,COINIT_MULTITHREADED);if(result==RPC_E_CHANGED_MODE)throw std::runtime_error("Clash UI synchronization requires a separate native helper process");hr(result,"cannot initialize COM");release=true;}~Apartment(){if(release)CoUninitialize();}};
}

static void validateOfficialGuiProfile(const J&request){
  // A single visible window does not prove which portable profile it uses.
  // Automatic editing is limited to the current user's official default
  // profile; portable/custom profiles are unsupported by this version.
  wchar_t roaming[MAX_PATH]{};sdb_gui::hr(SHGetFolderPathW(nullptr,CSIDL_APPDATA,nullptr,SHGFP_TYPE_CURRENT,roaming),"cannot locate current user's Clash profile");auto expected=fs::weakly_canonical(fs::path(roaming)/L"io.github.clash-verge-rev.clash-verge-rev");auto supplied=text(request,"base");if(supplied.empty()||CompareStringOrdinal(fs::weakly_canonical(pathOf(supplied)).c_str(),-1,expected.c_str(),-1,TRUE)!=CSTR_EQUAL)throw std::runtime_error("Clash UI synchronization: custom or portable profiles are unsupported by this version");
}
static J checkOfficialTunGUI(const J&request){validateOfficialGuiProfile(request);sdb_gui::Apartment com;sdb_gui::Editor editor;return {{"ready",true},{"method","official-tun-editor-save"}};}
static J syncOfficialTunGUI(const J&request){
  auto owned=strings(request.value("managedCidrs",J::array())),protect=strings(request.value("baselineCidrs",J::array()));validateOfficialGuiProfile(request);
  sdb_gui::canonicalSet(owned);sdb_gui::canonicalSet(protect);sdb_gui::Apartment com;sdb_gui::Editor editor;try{editor.open();auto before=editor.read(),target=sdb_gui::filtered(before,owned,protect);
  // Even an unchanged list is submitted through Save: previous file-only
  // cleanup may have left an otherwise identical cached runtime projection.
  editor.save(before,target);editor.open();auto verified=editor.read();if(sdb_gui::canonicalSet(verified)!=sdb_gui::canonicalSet(target))throw std::runtime_error("Clash UI synchronization: official editor still contains stale exclusions");editor.cancel();
  std::set<std::string>keep=sdb_gui::canonicalSet(target);std::vector<std::string>removed;for(auto&s:before)if(!keep.count(sdb_gui::canonical(s)))removed.push_back(s);
  return {{"synchronized",true},{"beforeCidrs",before},{"expectedCidrs",verified},{"removedCidrs",removed},{"method","official-tun-editor-save"}};
  }catch(const std::exception&e){throw std::runtime_error(editor.describe(e.what()));}
}

static void guiProjectionTest(){
  std::vector<std::string>parsed;require(sdb_gui::parse("1.1.1.1/32, 2001:DB8::/32",parsed)&&parsed.size()==2,"GUI CIDR parser rejected IPv4/IPv6");require(!sdb_gui::parse("1.1.1.1/32,not-a-cidr",parsed)&&!sdb_gui::parse("1.1.1.1/32,",parsed),"GUI CIDR parser accepted partial input");
  auto out=sdb_gui::filtered({"1.1.1.1/32","8.8.8.8/32","9.9.9.9/32"},{"1.1.1.1/32","8.8.8.8/32"},{"1.1.1.1/32"});require(out==std::vector<std::string>({"1.1.1.1/32","9.9.9.9/32"}),"GUI removal changed baseline or unrelated exclusion");
  sdb_gui::ModalFacts facts;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Blank UIA tree was treated as a closed dialog");facts.recognizedBackground=true;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Closed,"Hidden retained controls prevented positive closed-page recognition");facts.visibleScopes=2;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Ambiguous dialogs were treated as closed");facts.visibleScopes=0;facts.providerReady=false;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"UIA lookup failure was treated as closed");facts.providerReady=true;facts.incompleteScope=true;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Incomplete dialog scope was treated as closed");facts.incompleteScope=false;facts.windowUsable=false;require(sdb_gui::classifyModal(facts)==sdb_gui::ModalState::Unknown,"Minimized window was treated as closed");
  for(int completedAt:{8000,13000}){sdb_gui::SaveState state;state.requested();bool completed=false;for(ULONGLONG elapsed=0;elapsed<=sdb_gui::SAVE_COMPLETION_MS;elapsed+=100){auto observed=elapsed>=(ULONGLONG)completedAt?sdb_gui::ModalState::Closed:sdb_gui::ModalState::Open;if(state.observe(observed)){completed=true;break;}}require(completed&&state.mayCancel(),"A slow successful Save was rejected by the extended completion budget");}
  sdb_gui::SaveState uncertain;uncertain.requested();for(ULONGLONG elapsed=0;elapsed<=sdb_gui::SAVE_COMPLETION_MS;elapsed+=100)require(!uncertain.observe(sdb_gui::ModalState::Unknown),"Unknown UIA state confirmed Save");require(!uncertain.mayCancel(),"Unconfirmed asynchronous Save allowed destructor cancellation");
}
