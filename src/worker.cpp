#define _WIN32_WINNT 0x0602
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <tlhelp32.h>
#include <shellapi.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <functional>
#include <map>
#include <optional>
#include <regex>
#include <set>
#include <sstream>
#include <stdexcept>
#include <thread>
#include <vector>
#include "json.hpp"

using J=nlohmann::json; namespace fs=std::filesystem;
static std::wstring selectedPipe=L"verge-mihomo";
static std::atomic<DWORD> controllerPipeServerPID{0};
using Clock=std::chrono::system_clock;
static const long long DAY=86400000;
static std::wstring wide(const std::string&s){if(s.empty())return L"";int n=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,s.data(),(int)s.size(),nullptr,0);if(!n)throw std::runtime_error("Invalid UTF-8 path");std::wstring w(n,0);MultiByteToWideChar(CP_UTF8,0,s.data(),(int)s.size(),w.data(),n);return w;}
static std::string utf8(const std::wstring&w){if(w.empty())return "";int n=WideCharToMultiByte(CP_UTF8,0,w.data(),(int)w.size(),nullptr,0,nullptr,nullptr);std::string s(n,0);WideCharToMultiByte(CP_UTF8,0,w.data(),(int)w.size(),s.data(),n,nullptr,nullptr);return s;}
static fs::path pathOf(const std::string&s){return fs::path(wide(s));}
static long long nowMs(){return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count();}
static std::string iso(){SYSTEMTIME t;GetSystemTime(&t);char s[40];snprintf(s,sizeof(s),"%04u-%02u-%02uT%02u:%02u:%02u.%03uZ",t.wYear,t.wMonth,t.wDay,t.wHour,t.wMinute,t.wSecond,t.wMilliseconds);return s;}
static std::string lower(std::string s){std::transform(s.begin(),s.end(),s.begin(),[](unsigned char c){return (char)std::tolower(c);});return s;}
static std::string trim(std::string s){size_t a=s.find_first_not_of(" \t\r\n"),b=s.find_last_not_of(" \t\r\n");return a==std::string::npos?"":s.substr(a,b-a+1);}
static bool ends(const std::string&s,const std::string&v){return s.size()>=v.size()&&s.compare(s.size()-v.size(),v.size(),v)==0;}
static std::string text(const J&j,const char*k,const std::string&fallback=""){auto i=j.find(k);return i!=j.end()&&i->is_string()?i->get<std::string>():fallback;}
static long long number(const J&j,const char*k,long long fallback=0){auto i=j.find(k);if(i==j.end())return fallback;if(i->is_number())return i->get<long long>();if(i->is_string()){try{return std::stoll(i->get<std::string>());}catch(...){}}return fallback;}
static std::vector<std::string> strings(const J&j){std::vector<std::string> v;if(j.is_array())for(auto&x:j)if(x.is_string())v.push_back(x.get<std::string>());return v;}
static std::vector<std::string> unique(std::vector<std::string> v,bool sort=false){std::set<std::string> seen;std::vector<std::string> out;for(auto&s:v)if(seen.insert(s).second)out.push_back(s);if(sort)std::sort(out.begin(),out.end());return out;}
static std::string readFile(const fs::path&p){std::ifstream f(p,std::ios::binary);if(!f)throw std::runtime_error("Cannot read "+utf8(p.filename().wstring()));return std::string(std::istreambuf_iterator<char>(f),{});}
static J readJson(const fs::path&p){auto s=readFile(p);return J::parse(s);}
static void writeFile(const fs::path&p,const std::string&s){auto temp=p;temp+=L".native.tmp";{std::ofstream f(temp,std::ios::binary|std::ios::trunc);if(!f||!f.write(s.data(),s.size()))throw std::runtime_error("Cannot write "+utf8(p.filename().wstring()));}if(!MoveFileExW(temp.c_str(),p.c_str(),MOVEFILE_REPLACE_EXISTING|MOVEFILE_WRITE_THROUGH))throw std::runtime_error("Atomic file replacement failed: "+std::to_string(GetLastError()));}
static void writeJson(const fs::path&p,const J&j){writeFile(p,j.dump(2,' ',true)+"\n");}
static std::uint64_t stamp(const fs::path&p){WIN32_FILE_ATTRIBUTE_DATA a{};if(!GetFileAttributesExW(p.c_str(),GetFileExInfoStandard,&a))return 0;return ((std::uint64_t)a.ftLastWriteTime.dwHighDateTime<<32)|a.ftLastWriteTime.dwLowDateTime;}
static std::string ipString(const IN_ADDR&a){char b[INET_ADDRSTRLEN]{};if(!InetNtopA(AF_INET,(void*)&a,b,sizeof(b)))return "";return b;}
static bool publicIP(const std::string&s){IN_ADDR a{};if(InetPtonA(AF_INET,s.c_str(),&a)!=1||ipString(a)!=s)return false;auto b=(const unsigned char*)&a;return !(b[0]==0||b[0]==10||b[0]==127||b[0]>=224||(b[0]==100&&b[1]>=64&&b[1]<=127)||(b[0]==169&&b[1]==254)||(b[0]==172&&b[1]>=16&&b[1]<=31)||(b[0]==192&&b[1]==168)||(b[0]==192&&b[1]==0&&b[2]==0)||(b[0]==198&&(b[1]==18||b[1]==19)));}
static SOCKADDR_INET addr(const std::string&ip){SOCKADDR_INET a{};a.Ipv4.sin_family=AF_INET;if(InetPtonA(AF_INET,ip.c_str(),&a.Ipv4.sin_addr)!=1)throw std::runtime_error("Invalid IPv4");return a;}
static std::string domain(std::string s){s=lower(trim(s));if(ends(s,"."))s.pop_back();if(ends(s,".")||s.size()>253||s.find('.')==std::string::npos||ends(s,".local")||ends(s,".lan"))return "";IN_ADDR a{};if(InetPtonA(AF_INET,s.c_str(),&a)==1)return "";std::istringstream in(s);std::string label;while(std::getline(in,label,'.')){if(label.empty()||label.size()>63||!std::isalnum((unsigned char)label.front())||!std::isalnum((unsigned char)label.back()))return "";for(unsigned char c:label)if(!((c>='a'&&c<='z')||(c>='0'&&c<='9')||c=='-'))return "";}return s;}
static bool matchDomain(const std::string&host,const std::vector<std::string>&patterns){for(auto&p:patterns)if(p.rfind("+.",0)==0){auto s=p.substr(2);if(host==s||ends(host,"."+s))return true;}else if(host==p)return true;return false;}
static std::vector<std::string> parseSteamLog(const std::string&s){static const std::regex first("Created download interface of type 'CDN'.* to host ([a-zA-Z0-9.-]+)"),second("HTTP \\(CDN,[^\\r\\n]*host:\\s*([a-zA-Z0-9.-]+)");std::vector<std::string> out;std::istringstream in(s);std::string line;std::smatch m;while(std::getline(in,line))if(std::regex_search(line,m,first)||std::regex_search(line,m,second)){auto d=domain(m[1]);if(!d.empty())out.push_back(d);}return unique(out);}
static bool steamProcess(const J&m,const std::string&steamPath){auto proc=lower(text(m,"process")),p=lower(text(m,"processPath"));std::replace(p.begin(),p.end(),'\\','/');auto desired=lower(steamPath);std::replace(desired.begin(),desired.end(),'\\','/');return proc=="steam.exe"||(!p.empty()&&p==desired);}
// Steam can redirect a download to a regional CDN without logging a new interface.
// Learn this host form only from Steam's own TCP HTTP(S) connections.
static bool regionalCDN(const std::string&host){auto h=domain(host);return !h.empty()&&h.rfind("dl.steam.",0)==0&&h.substr(9).find('.')!=std::string::npos;}
static bool steamHTTP(const J&c,const std::string&steamPath){auto m=c.value("metadata",J::object());auto port=number(m,"destinationPort");auto net=text(m,"network");return steamProcess(m,steamPath)&&(net.empty()||net=="tcp")&&(port==80||port==443);}
static bool download(const J&c,const std::vector<std::string>&patterns,const std::string&steamPath){auto m=c.value("metadata",J::object());if(!steamProcess(m,steamPath))return false;auto net=text(m,"network");if(!net.empty()&&net!="tcp")return false;auto port=number(m,"destinationPort");if(port==20001)return true;auto h=domain(text(m,"host"));return (port==80||port==443)&&!h.empty()&&(matchDomain(h,patterns)||regionalCDN(h));}
static std::string connectionIP(const J&c){auto m=c.value("metadata",J::object());for(auto k:{"remoteDestination","destinationIP"}){auto s=text(m,k);if(publicIP(s))return s;}return "";}
static bool controlHost(const std::string&h){for(auto suffix:{"steamserver.net","steamcommunity.com","steampowered.com","steamconnecttest.com","lencr.org","digicert.com"})if(h==suffix||ends(h,std::string(".")+suffix))return true;return h.rfind("api.",0)==0||h.rfind("login.",0)==0||h.rfind("auth.",0)==0||h.rfind("clientconfig.",0)==0;}
static J connectionCDNs(const J&connections,const std::string&steamPath){
  struct Bulk{int streams=0;long long downloaded=0;};std::map<std::string,Bulk> bulk;std::map<std::string,std::string> found;
  for(auto&c:connections)if(steamHTTP(c,steamPath)&&!connectionIP(c).empty()){
    auto h=domain(text(c.value("metadata",J::object()),"host"));if(h.empty())continue;
    if(regionalCDN(h))found[h]="Steam regional CDN connection";
    else if(!controlHost(h)&&number(c,"download")>=262144&&number(c,"upload")*16<=number(c,"download")){bulk[h].streams++;bulk[h].downloaded+=number(c,"download");}
  }
  for(auto&[h,b]:bulk)if(b.streams>=3&&b.downloaded>=2097152)found[h]="Steam parallel bulk HTTP download";
  J out=J::array();for(auto&[h,evidence]:found)out.push_back({{"host",h},{"evidence",evidence}});return out;
}

struct Handle{HANDLE h=INVALID_HANDLE_VALUE;Handle()=default;explicit Handle(HANDLE v):h(v){}~Handle(){if(h&&h!=INVALID_HANDLE_VALUE)CloseHandle(h);}Handle(const Handle&)=delete;Handle&operator=(const Handle&)=delete;};
static DWORD pipeIO(HANDLE pipe,void*buf,DWORD size,bool writing,DWORD timeoutMs=6000){Handle e(CreateEventW(nullptr,TRUE,FALSE,nullptr));OVERLAPPED ov{};ov.hEvent=e.h;DWORD n=0;BOOL ok=writing?WriteFile(pipe,buf,size,&n,&ov):ReadFile(pipe,buf,size,&n,&ov);if(!ok){auto err=GetLastError();if(err==ERROR_BROKEN_PIPE&&!writing)return 0;if(err==ERROR_MORE_DATA&&!writing)return n;if(err!=ERROR_IO_PENDING)throw std::runtime_error("Mihomo pipe IO failed: "+std::to_string(err));if(WaitForSingleObject(e.h,timeoutMs)!=WAIT_OBJECT_0){CancelIoEx(pipe,&ov);WaitForSingleObject(e.h,INFINITE);throw std::runtime_error("Mihomo API timeout");}if(!GetOverlappedResult(pipe,&ov,&n,FALSE)){err=GetLastError();if(err==ERROR_BROKEN_PIPE&&!writing)return 0;if(err==ERROR_MORE_DATA&&!writing)return n;throw std::runtime_error("Mihomo pipe response failed: "+std::to_string(err));}}return n;}
struct RpcOptions {
  DWORD ioTimeoutMs=6000;
  DWORD connectTimeoutMs=6000;
  ULONGLONG deadline=0;
  J* diagnostic=nullptr;
};
#ifdef SDB_TEST_BUILD
static std::function<J(const std::string&,const std::string&,const J&,const RpcOptions&)> testRpcHook;
#endif
static J rpc(const std::string&url,const std::string&method="GET",const J&body=nullptr,const RpcOptions&options={}){
#ifdef SDB_TEST_BUILD
  if(testRpcHook)return testRpcHook(url,method,body,options);
#endif
  const auto started=GetTickCount64();std::string phase="connecting";size_t received=0;int status=0;
  auto observe=[&]{if(options.diagnostic){auto&d=*options.diagnostic;d["endpoint"]=url;d["method"]=method;d["phase"]=phase;d["elapsedMs"]=GetTickCount64()-started;d["bytesReceived"]=received;d["httpStatus"]=status;d["ioTimeoutMs"]=options.ioTimeoutMs;if(options.deadline)d["totalBudgetMs"]=options.deadline>started?options.deadline-started:0;}};
  auto waitBudget=[&](){if(!options.deadline)return options.ioTimeoutMs;auto now=GetTickCount64();if(now>=options.deadline)throw std::runtime_error("Mihomo API total deadline exceeded");return (DWORD)std::min<ULONGLONG>(options.ioTimeoutMs,options.deadline-now);};
  try {
  auto pipePath=std::wstring(L"\\\\.\\pipe\\")+selectedPipe;const wchar_t*name=pipePath.c_str();
  HANDLE rawPipe=INVALID_HANDLE_VALUE;auto connectStart=GetTickCount64();for(;;){(void)waitBudget();rawPipe=CreateFileW(name,GENERIC_READ|GENERIC_WRITE,0,nullptr,OPEN_EXISTING,FILE_FLAG_OVERLAPPED,nullptr);if(rawPipe!=INVALID_HANDLE_VALUE)break;auto error=GetLastError();if(error!=ERROR_PIPE_BUSY)throw std::runtime_error("Mihomo pipe unavailable: "+std::to_string(error));if(GetTickCount64()-connectStart>=options.connectTimeoutMs)throw std::runtime_error("Mihomo pipe connection timeout");WaitNamedPipeW(name,std::min<DWORD>(100,waitBudget()));}Handle p(rawPipe);DWORD serverPID=0;if(GetNamedPipeServerProcessId(rawPipe,&serverPID))controllerPipeServerPID.store(serverPID);
  if(p.h==INVALID_HANDLE_VALUE)throw std::runtime_error("Mihomo pipe unavailable: "+std::to_string(GetLastError()));
  phase="sending";observe();
  auto payload=body.is_null()?"":body.dump();auto request=method+" "+url+" HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: "+std::to_string(payload.size())+"\r\n\r\n"+payload;
  size_t sent=0;while(sent<request.size())sent+=pipeIO(p.h,request.data()+sent,(DWORD)(request.size()-sent),true,waitBudget());
  phase="waiting-response";observe();
  std::string response;std::array<char,16384> buf{};for(;;){auto n=pipeIO(p.h,buf.data(),buf.size(),false,waitBudget());if(!n)break;if(!received&&options.diagnostic)(*options.diagnostic)["firstByteMs"]=GetTickCount64()-started;response.append(buf.data(),n);received=response.size();if(!status&&response.find("\r\n\r\n")!=std::string::npos){std::istringstream h(response);std::string http;h>>http>>status;phase="reading-response";}observe();if(response.size()>16*1024*1024)throw std::runtime_error("Mihomo response exceeded limit");}
  phase="parsing-response";observe();
  auto pos=response.find("\r\n\r\n");if(pos==std::string::npos)throw std::runtime_error("Invalid HTTP response");auto headers=response.substr(0,pos);auto data=response.substr(pos+4);int code=0;std::istringstream hs(headers);std::string http;hs>>http>>code;status=code;
  if(lower(headers).find("transfer-encoding: chunked")!=std::string::npos){std::string decoded;size_t offset=0;for(;;){auto line=data.find("\r\n",offset);if(line==std::string::npos)throw std::runtime_error("Invalid chunk header");size_t n=std::stoul(data.substr(offset,line-offset),nullptr,16);offset=line+2;if(!n)break;if(n>data.size()-offset)throw std::runtime_error("Invalid chunk length");decoded+=data.substr(offset,n);offset+=n+2;}data=std::move(decoded);}
  if(code<200||code>=300){auto message=std::string("Mihomo HTTP ")+std::to_string(code);if(options.diagnostic){auto error=J::parse(data,nullptr,false);if(error.is_object()){auto detail=text(error,"message",text(error,"error"));if(!detail.empty())message+=": "+detail.substr(0,2048);}}throw std::runtime_error(message);}
  auto result=trim(data).empty()?J::object():J::parse(data);phase="completed";observe();return result;
  }catch(const std::exception&e){observe();if(options.diagnostic){(*options.diagnostic)["error"]=e.what();throw std::runtime_error(std::string(e.what())+" ["+method+" "+url+", phase="+phase+", elapsedMs="+std::to_string(GetTickCount64()-started)+", bytesReceived="+std::to_string(received)+", httpStatus="+std::to_string(status)+"]");}throw;}
}
#include "controller.hpp"
static J reloadConfiguration(const fs::path&dir,bool removing=false,const J*restore=nullptr);
static void check(DWORD code,const char*what){if(code)throw std::runtime_error(std::string(what)+": "+std::to_string(code));}
struct Iface{ULONG index=0,metric=0;bool physical=false,virtualAdapter=false,connected=false;std::string name;};
struct Net{virtual ~Net()=default;virtual std::map<ULONG,Iface> interfaces()=0;virtual std::vector<MIB_IPFORWARD_ROW2> routes()=0;virtual void create(MIB_IPFORWARD_ROW2 row)=0;virtual void update(MIB_IPFORWARD_ROW2 row)=0;virtual void remove(MIB_IPFORWARD_ROW2 row)=0;virtual std::optional<MIB_IPFORWARD_ROW2> best(const std::string&ip)=0;};
struct WinNet:Net{
  std::map<ULONG,Iface> interfaces()override{PMIB_IF_TABLE2 p=nullptr;check(GetIfTable2(&p),"GetIfTable2");std::map<ULONG,Iface> out;for(ULONG i=0;i<p->NumEntries;i++){auto&r=p->Table[i];MIB_IPINTERFACE_ROW ip{};ip.Family=AF_INET;ip.InterfaceIndex=r.InterfaceIndex;if(GetIpInterfaceEntry(&ip))continue;Iface f;f.index=r.InterfaceIndex;f.metric=ip.Metric;f.physical=r.InterfaceAndOperStatusFlags.HardwareInterface;f.virtualAdapter=!f.physical;f.connected=r.OperStatus==IfOperStatusUp;f.name=utf8(r.Alias);out[f.index]=f;}FreeMibTable(p);return out;}
  std::vector<MIB_IPFORWARD_ROW2> routes()override{PMIB_IPFORWARD_TABLE2 p=nullptr;check(GetIpForwardTable2(AF_INET,&p),"GetIpForwardTable2");std::vector<MIB_IPFORWARD_ROW2> out(p->Table,p->Table+p->NumEntries);FreeMibTable(p);return out;}
  void create(MIB_IPFORWARD_ROW2 row)override{check(CreateIpForwardEntry2(&row),"CreateIpForwardEntry2");}
  void update(MIB_IPFORWARD_ROW2 row)override{check(SetIpForwardEntry2(&row),"SetIpForwardEntry2");}
  void remove(MIB_IPFORWARD_ROW2 row)override{check(DeleteIpForwardEntry2(&row),"DeleteIpForwardEntry2");}
  std::optional<MIB_IPFORWARD_ROW2> best(const std::string&ip)override{auto a=addr(ip);MIB_IPFORWARD_ROW2 r{};SOCKADDR_INET source{};auto e=GetBestRoute2(nullptr,0,nullptr,&a,0,&r,&source);if(e)return {};return r;}
};
static std::string prefix(const MIB_IPFORWARD_ROW2&r){return ipString(r.DestinationPrefix.Prefix.Ipv4.sin_addr)+"/"+std::to_string(r.DestinationPrefix.PrefixLength);}
static std::string hop(const MIB_IPFORWARD_ROW2&r){return ipString(r.NextHop.Ipv4.sin_addr);}
static std::string routeId(const std::string&p,ULONG index,const std::string&h){return p+"|"+std::to_string(index)+"|"+h;}
static std::string routeId(const MIB_IPFORWARD_ROW2&r){return routeId(prefix(r),r.InterfaceIndex,hop(r));}
static std::string routeId(const J&r){return routeId(text(r,"prefix"),(ULONG)number(r,"index"),text(r,"nextHop"));}
static J routeRecord(const MIB_IPFORWARD_ROW2&r){return {{"prefix",prefix(r)},{"index",r.InterfaceIndex},{"nextHop",hop(r)},{"metric",r.Metric}};}
static std::vector<std::string> activeCIDRs(const J&ips,long long now,long long retention){std::vector<std::string> out;for(auto it=ips.begin();it!=ips.end();++it)if(publicIP(it.key())&&now-number(it.value(),"lastSeen")<=retention)out.push_back(it.key()+"/32");return unique(out,true);}
static MIB_IPFORWARD_ROW2 newRoute(const std::string&ip,ULONG index,const std::string&gateway){MIB_IPFORWARD_ROW2 r;InitializeIpForwardEntry(&r);r.InterfaceIndex=index;r.DestinationPrefix.Prefix=addr(ip);r.DestinationPrefix.PrefixLength=32;r.NextHop=addr(gateway);r.SitePrefixLength=0;r.Metric=17;r.Protocol=(NL_ROUTE_PROTOCOL)MIB_IPPROTO_NETMGMT;r.ValidLifetime=180;r.PreferredLifetime=180;r.Immortal=FALSE;return r;}
static J maintainRoutes(const J&request,Net&net){
  auto cidrs=strings(request.value("cidrs",J::array()));if(cidrs.size()>1024)throw std::runtime_error("Address safety limit exceeded");std::set<std::string> wanted;
  for(auto&c:cidrs){if(!ends(c,"/32")||!publicIP(c.substr(0,c.size()-3)))throw std::runtime_error("Only public IPv4 /32 routes are allowed");wanted.insert(c);}
  auto interfaces=net.interfaces();auto rows=net.routes();std::optional<MIB_IPFORWARD_ROW2> gateway;ULONG tun=0;
  for(auto&[i,f]:interfaces)if(f.name==text(request,"tunDevice")&&f.virtualAdapter)tun=i;
  for(auto&r:rows)if(r.DestinationPrefix.PrefixLength==0&&interfaces.count(r.InterfaceIndex)&&interfaces[r.InterfaceIndex].physical&&interfaces[r.InterfaceIndex].connected&&hop(r)!="0.0.0.0")if(!gateway||r.Metric+interfaces[r.InterfaceIndex].metric<gateway->Metric+interfaces[gateway->InterfaceIndex].metric)gateway=r;
  if(!gateway)throw std::runtime_error("No connected physical IPv4 default gateway");auto gw=*gateway;auto physicalMetric=interfaces[gw.InterfaceIndex].metric;
  std::set<std::string> owned;for(auto&r:request.value("ownedRoutes",J::array()))if(r.is_object()&&ends(text(r,"prefix"),"/32")&&publicIP(text(r,"prefix").substr(0,text(r,"prefix").size()-3))&&number(r,"metric")==17)owned.insert(routeId(r));
  std::map<std::string,J> prior,adjustedNext;for(auto&r:request.value("adjustedTunRoutes",J::array()))if(r.is_object()&&ends(text(r,"prefix"),"/32")&&publicIP(text(r,"prefix").substr(0,text(r,"prefix").size()-3))&&number(r,"metric",-1)>=0&&number(r,"metric")<=65535&&number(r,"originalMetric",-1)>=0&&number(r,"originalMetric")<=65535)prior[routeId(r)]=r;
  J next=J::array(),verified=J::array(),blocked=J::array();int created=0,renewed=0,released=0,adjusted=0,restored=0;
  for(auto&cidr:wanted){std::vector<MIB_IPFORWARD_ROW2> existing,tunHosts;bool conflict=false;
    for(auto&r:rows)if(prefix(r)==cidr){if(r.InterfaceIndex==gw.InterfaceIndex&&hop(r)==hop(gw))existing.push_back(r);else if(!owned.count(routeId(r))){if(tun&&r.InterfaceIndex==tun){auto p=prior.find(routeId(r));if(p!=prior.end()&&r.Metric!=number(p->second,"metric")&&r.Metric!=number(p->second,"originalMetric"))conflict=true;else tunHosts.push_back(r);}else conflict=true;}}
    if(conflict){blocked.push_back(cidr);continue;}
    ULONG metric=17;
    if(!existing.empty()){auto r=*std::min_element(existing.begin(),existing.end(),[](auto&a,auto&b){return a.Metric<b.Metric;});metric=r.Metric;if(owned.count(routeId(r))&&r.Metric==17){r.ValidLifetime=180;r.PreferredLifetime=180;r.Immortal=FALSE;net.update(r);next.push_back(routeRecord(r));renewed++;}}
    else{auto r=newRoute(cidr.substr(0,cidr.size()-3),gw.InterfaceIndex,hop(gw));net.create(r);next.push_back(routeRecord(r));created++;}
    for(auto r:tunHosts){auto id=routeId(r);auto p=prior.find(id);if(r.Metric+interfaces[r.InterfaceIndex].metric<=metric+physicalMetric){auto overrideMetric=metric+physicalMetric+100;if(overrideMetric>65535)throw std::runtime_error("Interface metric too large for safe preference");auto original=(p!=prior.end()&&r.Metric==number(p->second,"metric"))?(ULONG)number(p->second,"originalMetric"):r.Metric;r.Metric=overrideMetric;net.update(r);auto record=routeRecord(r);record["originalMetric"]=original;adjustedNext[id]=record;adjusted++;}else if(p!=prior.end()&&r.Metric==number(p->second,"metric"))adjustedNext[id]=p->second;}
    auto ip=cidr.substr(0,cidr.size()-3);auto chosen=net.best(ip);if(chosen&&chosen->InterfaceIndex==gw.InterfaceIndex&&hop(*chosen)==hop(gw))verified.push_back(ip);else blocked.push_back(cidr);
  }
  for(auto&r:rows)if(owned.count(routeId(r))&&r.Metric==17&&!(wanted.count(prefix(r))&&r.InterfaceIndex==gw.InterfaceIndex&&hop(r)==hop(gw))){net.remove(r);released++;}
  for(auto&[id,previous]:prior)if(!adjustedNext.count(id))for(auto r:rows)if(routeId(r)==id&&r.Metric==number(previous,"metric")){r.Metric=(ULONG)number(previous,"originalMetric");net.update(r);restored++;}
  J adjustedRecords=J::array();for(auto&[id,v]:adjustedNext)adjustedRecords.push_back(v);
  return {{"ok",true},{"gateway",{{"index",gw.InterfaceIndex},{"name",interfaces[gw.InterfaceIndex].name},{"nextHop",hop(gw)}}},{"created",created},{"renewed",renewed},{"released",released},{"adjusted",adjusted},{"restored",restored},{"verifiedIPs",verified},{"ownedRoutes",next},{"adjustedTunRoutes",adjustedRecords},{"conflicts",blocked}};
}

static std::vector<std::string> lines(const std::string&s){std::vector<std::string> out;size_t a=0;for(;;){auto b=s.find('\n',a);auto row=s.substr(a,b==std::string::npos?b:b-a);if(!row.empty()&&row.back()=='\r')row.pop_back();out.push_back(row);if(b==std::string::npos)break;a=b+1;}return out;}
static std::string joinLines(const std::vector<std::string>&v){std::string out;for(size_t i=0;i<v.size();i++){if(i)out+="\r\n";out+=v[i];}return out;}
static std::pair<size_t,size_t> section(const std::vector<std::string>&v,const std::string&s){auto i=std::find(v.begin(),v.end(),s+":");if(i==v.end())throw std::runtime_error("Missing YAML section: "+s);size_t start=i-v.begin(),end=start+1;for(;end<v.size();end++)if(!v[end].empty()&&!std::isspace((unsigned char)v[end][0])&&v[end][0]!='#')break;return {start,end};}
static size_t listField(const std::vector<std::string>&v,size_t start,size_t end,const std::string&field){auto label="  "+field+":";for(size_t i=start+1;i<end;i++)if(v[i].rfind(label,0)==0){auto t=trim(v[i].substr(label.size()));if(!t.empty()&&t!="[]")throw std::runtime_error("Unsupported inline YAML list: "+field);return i;}return end;}
static std::vector<std::string> readList(const std::string&s,const std::string&sec,const std::string&field){auto v=lines(s);if(std::find(v.begin(),v.end(),sec+":")==v.end())return {};auto [start,end]=section(v,sec);auto i=listField(v,start,end,field);std::vector<std::string> out;static const std::regex item("^\\s{2,}-\\s+(.+?)\\s*$");std::smatch m;for(i++;i<end&&std::regex_match(v[i],m,item);i++){auto value=m[1].str();if(value.front()=='\''){if(value.back()!='\'')throw std::runtime_error("Unsupported quoted YAML item");value=value.substr(1,value.size()-2);size_t p=0;while((p=value.find("''",p))!=std::string::npos){value.replace(p,2,"'");p++;}}else if(value.front()=='"')value=J::parse(value).get<std::string>();out.push_back(value);}return out;}
static std::string patchList(const std::string&s,const std::string&sec,const std::string&field,std::vector<std::string> values){auto v=lines(s);if(std::find(v.begin(),v.end(),sec+":")==v.end()){if(!v.empty()&&v.back().empty())v.pop_back();v.push_back(sec+":");v.push_back("");}auto [start,end]=section(v,sec);auto index=listField(v,start,end,field);static const std::regex item("^\\s{2,}-\\s.*");if(index<end){auto stop=index+1;while(stop<end&&std::regex_match(v[stop],item))stop++;v.erase(v.begin()+index,v.begin()+stop);}std::vector<std::string> add{"  "+field+(values.empty()?": []":":")};for(auto&value:unique(values)){std::string quoted;for(char c:value){quoted+=c;if(c=='\'')quoted+='\'';}add.push_back("  - '"+quoted+"'");}v.insert(v.begin()+start+1,add.begin(),add.end());return joinLines(v);}
static std::string managedBlock(const std::vector<std::string>&domains,const std::vector<std::string>&cidrs){auto data=J{{"domains",domains},{"cidrs",cidrs}}.dump(4,' ',true);return "    // BEGIN STEAM DOWNLOAD BYPASS DATA - maintained by Steam TUN Bypass Auto Update.\n    const steamTunBypass = "+data+";\n    config.tun = config.tun || {};\n    config.tun['route-exclude-address'] = [...new Set([...(config.tun['route-exclude-address'] || []), ...steamTunBypass.cidrs])];\n    config.dns = config.dns || {};\n    if ((config.dns['fake-ip-filter-mode'] || 'blacklist') !== 'blacklist') throw new Error('Steam TUN bypass requires blacklist fake-ip-filter mode');\n    config.dns['fake-ip-filter'] = [...new Set([...(config.dns['fake-ip-filter'] || ['*.lan', '*.local', '*.arpa', '*.msftncsi.com', 'www.msftconnecttest.com']), ...steamTunBypass.domains])];\n    // END STEAM DOWNLOAD BYPASS DATA\n";}
static J project(const J&inputs,const std::vector<std::string>&domains,const std::vector<std::string>&cidrs,const std::vector<std::string>&previous){auto script=text(inputs,"script");static const std::regex marker("    // BEGIN STEAM DOWNLOAD BYPASS DATA[\\s\\S]*?    // END STEAM DOWNLOAD BYPASS DATA\\r?\\n");auto count=std::distance(std::sregex_iterator(script.begin(),script.end(),marker),std::sregex_iterator());if(count!=1)throw std::runtime_error("Managed block missing or duplicated; preserving user edits");std::smatch m;std::regex_search(script,m,marker);script.replace(m.position(),m.length(),managedBlock(domains,cidrs));auto exclusions=readList(text(inputs,"base"),"tun","route-exclude-address");std::set<std::string> old(previous.begin(),previous.end());exclusions.erase(std::remove_if(exclusions.begin(),exclusions.end(),[&](auto&s){return old.count(s);}),exclusions.end());exclusions.insert(exclusions.end(),cidrs.begin(),cidrs.end());auto live=text(inputs,"live");for(auto&line:lines(live))if(line.rfind("  fake-ip-filter-mode:",0)==0){auto mode=trim(line.substr(22));auto comment=mode.find('#');if(comment!=std::string::npos)mode=trim(mode.substr(0,comment));mode.erase(std::remove_if(mode.begin(),mode.end(),[](char c){return c=='\''||c=='"';}),mode.end());if(mode!="blacklist")throw std::runtime_error("DNS filter mode changed; manual review required");}auto filters=readList(live,"dns","fake-ip-filter");bool changed=false;for(auto&d:domains)if(std::find(filters.begin(),filters.end(),d)==filters.end()){filters.push_back(d);changed=true;}return {{"script",script},{"base",patchList(text(inputs,"base"),"tun","route-exclude-address",exclusions)},{"live",changed?patchList(live,"dns","fake-ip-filter",filters):live},{"dnsChanged",changed}};}

// A destination learned by this worker may already have belonged to the user.
// Keep those baseline entries when an address expires or the tool is removed.
static std::vector<std::string> ownedPrevious(const J&state,const J&baseline){auto original=readList(text(baseline,"base"),"tun","route-exclude-address"),runtime=readList(text(baseline,"live"),"tun","route-exclude-address");original.insert(original.end(),runtime.begin(),runtime.end());std::set<std::string> keep(original.begin(),original.end());auto previous=strings(state.value("managedCidrs",J::array()));previous.erase(std::remove_if(previous.begin(),previous.end(),[&](auto&s){return keep.count(s);}),previous.end());return previous;}
static void rememberOwnership(J&state,const std::vector<std::string>&domains,const std::vector<std::string>&cidrs){auto history=strings(state.value("managedCidrsHistory",J::array()));history.insert(history.end(),cidrs.begin(),cidrs.end());state["managedCidrsHistory"]=unique(history,true);auto names=strings(state.value("managedDomainsHistory",J::array()));names.insert(names.end(),domains.begin(),domains.end());state["managedDomainsHistory"]=unique(names,true);}

static DWORD steamPID(const std::string&desired){Handle snap(CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS,0));if(snap.h==INVALID_HANDLE_VALUE)return 0;PROCESSENTRY32W e{};e.dwSize=sizeof(e);if(Process32FirstW(snap.h,&e))do{if(_wcsicmp(e.szExeFile,L"steam.exe"))continue;Handle p(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,FALSE,e.th32ProcessID));if(p.h){wchar_t path[32768];DWORD size=32768;if(QueryFullProcessImageNameW(p.h,0,path,&size)&&lower(utf8(std::wstring(path,size)))==lower(desired))return e.th32ProcessID;}}while(Process32NextW(snap.h,&e));return 0;}
struct Tcp{std::string ip;unsigned short port;};
static std::vector<Tcp> nativeConnections(DWORD pid){std::vector<Tcp> out;if(!pid)return out;ULONG size=0;GetExtendedTcpTable(nullptr,&size,FALSE,AF_INET,TCP_TABLE_OWNER_PID_ALL,0);if(size>16*1024*1024)throw std::runtime_error("TCP table exceeded safety limit");std::vector<unsigned char> memory(size);auto error=GetExtendedTcpTable(memory.data(),&size,FALSE,AF_INET,TCP_TABLE_OWNER_PID_ALL,0);if(error==ERROR_INSUFFICIENT_BUFFER){memory.resize(size);error=GetExtendedTcpTable(memory.data(),&size,FALSE,AF_INET,TCP_TABLE_OWNER_PID_ALL,0);}check(error,"GetExtendedTcpTable");auto table=(PMIB_TCPTABLE_OWNER_PID)memory.data();for(DWORD i=0;i<table->dwNumEntries;i++){auto&r=table->table[i];if(r.dwOwningPid!=pid||r.dwState!=MIB_TCP_STATE_ESTAB)continue;IN_ADDR a;a.S_un.S_addr=r.dwRemoteAddr;auto ip=ipString(a);if(publicIP(ip))out.push_back({ip,ntohs((unsigned short)r.dwRemotePort)});}return out;}
static void runValidator(const fs::path&exe,const fs::path&base,const fs::path&candidate){std::wstring command=L"\""+exe.wstring()+L"\" -t -d \""+base.wstring()+L"\" -f \""+candidate.wstring()+L"\"";STARTUPINFOW si{};si.cb=sizeof(si);PROCESS_INFORMATION pi{};if(!CreateProcessW(exe.c_str(),command.data(),nullptr,nullptr,FALSE,CREATE_NO_WINDOW,nullptr,base.c_str(),&si,&pi))throw std::runtime_error("Cannot launch configuration validator");Handle process(pi.hProcess),thread(pi.hThread);if(WaitForSingleObject(process.h,30000)!=WAIT_OBJECT_0){TerminateProcess(process.h,1);throw std::runtime_error("Configuration validator timed out");}DWORD code=1;GetExitCodeProcess(process.h,&code);if(code)throw std::runtime_error("Mihomo configuration validation failed");}

#include "live_controller.hpp"

// Lifecycle writes share a total 120-second configuration budget. Polling and
// resident reconciliation continue using the ordinary six-second policy.
static J reloadConfiguration(const fs::path&dir,bool removing,const J*restore){
  const auto started=GetTickCount64();J record={{"engine","4.2.0"},{"pid",GetCurrentProcessId()},{"startedAt",iso()},{"operation",restore?"restore-live":removing?"remove-live":"reload"},{"configurationApplied",false},{"configurationVerified",false},{"dnsFlushed",false},{"configurationBudgetMs",120000},{"dnsBudgetMs",6000}};std::string phase="reading-settings";J trace;
  auto save=[&](const char*event){record["event"]=event;record["phase"]=phase;record["time"]=iso();record["elapsedMs"]=GetTickCount64()-started;
    try {auto journal=dir/L"reload-events.log";std::error_code ec;auto size=fs::file_size(journal,ec);if(!ec&&size>512*1024){auto previous=dir/L"reload-events.log.1";fs::remove(previous,ec);ec.clear();fs::rename(journal,previous,ec);if(ec)throw std::runtime_error("Cannot rotate reload-events.log: "+ec.message());}std::ofstream out(journal,std::ios::binary|std::ios::app);auto line=record.dump(-1,' ',true)+"\n";if(!out||!out.write(line.data(),line.size()))throw std::runtime_error("Cannot append reload-events.log");}catch(const std::exception&e){record["diagnosticWriteError"]=e.what();}
    try{writeJson(dir/L"reload-latest.json",record);}catch(const std::exception&e){record["diagnosticWriteError"]=e.what();}
  };
  save("reload-started");
  try{
    auto settings=restore?restore->at("settings"):readJson(dir/L"settings.json");configureController(settings);
    RpcOptions full;full.ioTimeoutMs=120000;full.connectTimeoutMs=120000;full.deadline=started+120000;full.diagnostic=&trace;
    auto reads=full;reads.ioTimeoutMs=6000;reads.connectTimeoutMs=6000;reads.diagnostic=nullptr;
    phase="controller-discovery";auto controller=readController(reads);record["pipeName"]=utf8(selectedPipe);record["controllerServerPid"]=controllerPipeServerPID.load();record["runtimeConfigPath"]=utf8(runtimeConfigPath().wstring());
    phase="configuration";save("configuration-request-started");
    if(restore)restoreLiveConfiguration(*restore,full,false);
    else{auto inputs=liveInputs(dir);LiveSyncCache cache;auto result=syncLiveConfiguration(settings,dir,strings(inputs["domains"]),strings(inputs["cidrs"]),controller["configs"],removing,true,cache,full,false);record["dnsReloaded"]=result.dnsReloaded;record["tunUpdated"]=result.tunUpdated;}
    record["configurationRPC"]=trace;record["configurationApplied"]=true;record["configurationVerified"]=true;save("configuration-request-completed");
    phase="dns-flush";save("dns-flush-started");trace=J::object();RpcOptions dns;dns.deadline=GetTickCount64()+6000;dns.diagnostic=&trace;
    try{rpc("/cache/dns/flush","POST",nullptr,dns);record["dnsFlushed"]=true;record["dnsRPC"]=trace;save("dns-flush-completed");}catch(const std::exception&e){record["dnsRPC"]=trace;record["warning"]=e.what();save("dns-flush-warning");}
    if(settings.value("flushSystemDns",true)){auto dll=LoadLibraryW(L"dnsapi.dll");if(dll){auto flush=(BOOL(WINAPI*)())GetProcAddress(dll,"DnsFlushResolverCache");if(flush)flush();FreeLibrary(dll);}}
    phase="completed";record["reloaded"]=true;save("reload-completed");return record;
  }catch(const std::exception&e){if(phase=="configuration"){record["configurationRPC"]=trace;if(text(trace,"phase")=="completed"&&number(trace,"httpStatus")>=200&&number(trace,"httpStatus")<300)record["configurationApplied"]=true;}record["reloaded"]=false;record["error"]=e.what();save("reload-failed");throw std::runtime_error(std::string(e.what())+"; reload phase="+phase+"; elapsedMs="+std::to_string(GetTickCount64()-started)+"; diagnostic="+utf8((dir/L"reload-latest.json").wstring()));}
}

#include "gui_sync.hpp"
#include "sync_projection.hpp"

static sdb_auto::FileSignature configSignature(const fs::path&file){WIN32_FILE_ATTRIBUTE_DATA a{};if(!GetFileAttributesExW(file.c_str(),GetFileExInfoStandard,&a)||a.dwFileAttributes&FILE_ATTRIBUTE_DIRECTORY)return {};return {((std::uint64_t)a.ftLastWriteTime.dwHighDateTime<<32)|a.ftLastWriteTime.dwLowDateTime,((std::uint64_t)a.nFileSizeHigh<<32)|a.nFileSizeLow,true};}
#include "auto_sync.hpp"

struct Worker{
  fs::path dir,base,work;J settings,state,status,baseline;WinNet net;LiveSyncCache liveCache;sdb_auto::Child uiSync;sdb_auto::SyncProjection syncProjection;sdb_auto::CanonicalList coreExclusions;DWORD steam=0;long long lastPID=0,lastSave=0;bool routesInitialized=false,protectedKnown=false;std::set<std::string> verified,protectedCidrsSet;std::map<std::string,sdb_auto::FileSignature> configStamps;sdb_auto::FileSignature liveOwnershipSignature;std::uint64_t logStamp=0;std::string lastError;std::vector<std::string> lastPatterns,lastCidrs,lastRoutedCidrs,protectedCidrs;int tickCount=0;DWORD lastClashPid=0;long long lastClashCheck=0;bool baseProjectionKnown=false;std::set<std::string> lastBaseProjection;
  explicit Worker(fs::path d):dir(std::move(d)),uiSync(dir){settings=readJson(dir/L"settings.json");uiSync.instanceId=text(settings,"instanceId");configureController(settings);base=pathOf(text(settings,"base"));work=pathOf(text(settings,"work"));baseline=readJson(dir/L"baseline.json");auto m=readJson(work/L"manifest.json");if(fs::exists(dir/L"state.json"))state=readJson(dir/L"state.json");else{state={{"version",1},{"ips",J::object()},{"learnedDomains",J::object()},{"seedDomains",m["domains"]},{"managedCidrs",m["cidrs"]},{"ownedRoutes",J::array()},{"lastDns",0},{"lastRoutes",0}};for(auto&c:strings(m["cidrs"]))if(ends(c,"/32")&&publicIP(c.substr(0,c.size()-3)))state["ips"][c.substr(0,c.size()-3)]={{"firstSeen",nowMs()},{"lastSeen",nowMs()},{"source","initial verified list"}};}if(!state.contains("adjustedTunRoutes"))state["adjustedTunRoutes"]=J::array();if(!state["ips"].is_object()||!state["learnedDomains"].is_object())throw std::runtime_error("Invalid updater state");rememberOwnership(state,patterns(),strings(state.value("managedCidrs",J::array())));rememberOwnership(state,strings(m.value("domains",J::array())),strings(m.value("cidrs",J::array())));}
  const std::vector<std::string>& originals(){
    auto file=dir/L"live-ownership.json";auto signature=configSignature(file);bool exists=fs::exists(file);
    if(exists&&!signature.valid)throw std::runtime_error("Cannot inspect live ownership baseline");
    if(!protectedKnown||signature!=liveOwnershipSignature){
      auto ownership=exists?readJson(file):J::object();if(configSignature(file)!=signature)throw std::runtime_error("Live ownership baseline edited concurrently");
      auto next=managedProtectedCidrs(baseline,ownership,text(settings,"instanceId"));
      if(protectedKnown&&next!=protectedCidrs){syncProjection=sdb_auto::SyncProjection{};uiSync.policy.verifiedOnce=false;}
      protectedCidrs=std::move(next);protectedCidrsSet=std::set<std::string>(protectedCidrs.begin(),protectedCidrs.end());protectedKnown=true;liveOwnershipSignature=signature;
    }
    return protectedCidrs;
  }
  void log(const std::string&event,J info=J::object()){auto p=dir/L"events.log";if(fs::exists(p)&&fs::file_size(p)>1048576){auto old=readFile(p);auto start=old.size()-524288;auto line=old.find('\n',start);writeFile(p,line==std::string::npos?"":old.substr(line+1));}info["time"]=iso();info["event"]=event;std::ofstream f(p,std::ios::binary|std::ios::app);f<<info.dump(-1,' ',true)<<'\n';}
  bool remember(const std::string&ip,const std::string&source,long long now){if(!publicIP(ip))return false;bool exists=state["ips"].contains(ip);if(!exists&&state["ips"].size()>=(size_t)number(settings,"maxIPs",1024))throw std::runtime_error("IP limit reached; manual review required");auto first=exists?number(state["ips"][ip],"firstSeen",now):now;state["ips"][ip]={{"firstSeen",first},{"lastSeen",now},{"source",source}};return !exists;}
  std::vector<std::string> patterns(){auto p=strings(state["seedDomains"]);for(auto it=state["learnedDomains"].begin();it!=state["learnedDomains"].end();++it)p.push_back(it.key());return unique(p,true);}
  std::vector<std::string> cidrs(long long now){return activeCIDRs(state["ips"],now,number(settings,"retainDays",7)*DAY);}
  bool persist(const std::vector<std::string>&p,const std::vector<std::string>&c,bool api){std::map<std::string,fs::path> files{{"script",base/L"profiles"/L"Script.js"},{"base",base/L"config.yaml"},{"live",base/L"clash-verge.yaml"}};std::map<std::string,sdb_auto::FileSignature> observed;bool dirty=p!=lastPatterns||c!=lastCidrs||configStamps.empty();for(auto&[key,file]:files){observed[key]=configSignature(file);dirty=dirty||configStamps[key]!=observed[key];}if(!dirty)return false;J inputs=J::object();for(auto&[key,file]:files){inputs[key]=readFile(file);if(!observed[key].valid||configSignature(file)!=observed[key])throw std::runtime_error("Configuration edited while reading; retrying next cycle");}auto inputBase=sdb_gui::canonicalSet(readList(text(inputs,"base"),"tun","route-exclude-address"));if(baseProjectionKnown&&inputBase!=lastBaseProjection)uiSync.policy.verifiedOnce=false;originals();auto previous=strings(state.value("managedCidrs",J::array()));previous.erase(std::remove_if(previous.begin(),previous.end(),[&](auto&s){return protectedCidrsSet.count(s);}),previous.end());auto out=project(inputs,p,c,previous);rememberOwnership(state,{},strings(state.value("managedCidrs",J::array())));rememberOwnership(state,p,c);writeJson(dir/L"state.json",state);std::vector<std::string> changed;for(auto&[key,file]:files)if(out[key]!=inputs[key])changed.push_back(key);if(!changed.empty()){
      auto candidate=dir/L"candidate";fs::create_directories(candidate);for(auto&key:changed)writeFile(candidate/files[key].filename(),out[key]);for(auto&[key,file]:files)if(readFile(file)!=inputs[key])throw std::runtime_error("Configuration edited concurrently; retrying next cycle");fs::create_directories(dir/L"last-good");for(auto&key:changed)writeFile(dir/L"last-good"/files[key].filename(),inputs[key]);std::vector<std::string> written;
      try{for(auto&key:changed){writeFile(files[key],out[key]);written.push_back(key);}}
      catch(...){for(auto i=written.rbegin();i!=written.rend();++i)if(readFile(files[*i])==out[*i])writeFile(files[*i],inputs[*i]);throw;}
      auto manifest=readJson(work/L"manifest.json");manifest["domains"]=p;manifest["cidrs"]=c;manifest["autoUpdatedAt"]=iso();writeJson(work/L"manifest.json",manifest);log("configuration-saved",{{"ips",c.size()},{"domains",p.size()},{"dnsReloaded",false}});
    }
    // Seed only verified committed content. A later external edit carries a new
    // signature and must be reread even when our desired addresses are unchanged.
    for(auto&key:changed){auto before=configSignature(files[key]);auto content=readFile(files[key]);if(!before.valid||configSignature(files[key])!=before||content!=out[key])throw std::runtime_error("Configuration changed after commit; retrying next cycle");observed[key]=before;}
    auto baseCidrs=readList(text(out,"base"),"tun","route-exclude-address"),liveCidrs=readList(text(out,"live"),"tun","route-exclude-address");lastBaseProjection=sdb_gui::canonicalSet(baseCidrs);baseProjectionKnown=true;state["managedCidrs"]=c;lastPatterns=p;lastCidrs=c;configStamps=std::move(observed);syncProjection.base.seed(configStamps.at("base"),std::move(baseCidrs));syncProjection.live.seed(configStamps.at("live"),std::move(liveCidrs));return !changed.empty();}
  J tick(bool dry=false){auto now=nowMs();int addedIPs=0,addedDomains=0,dnsQueries=0,dnsFailures=0;auto retention=number(settings,"retainDays",7)*DAY;for(auto it=state["ips"].begin();it!=state["ips"].end();)if(now-number(it.value(),"lastSeen")>retention)it=state["ips"].erase(it);else ++it;bool api=false;J config=J::object(),connections=J::array();std::string apiError;try{auto controller=readController();config=controller["configs"];connections=controller["connections"]["connections"];api=true;}catch(const std::exception&e){apiError=e.what();}
    auto logfile=pathOf(text(settings,"steamLog"));auto changedLog=stamp(logfile);if(changedLog&&changedLog!=logStamp){try{std::ifstream f(logfile,std::ios::binary);f.seekg(0,std::ios::end);auto size=(std::streamoff)f.tellg();f.seekg(std::max<std::streamoff>(0,size-262144));std::string tail(std::istreambuf_iterator<char>(f),{});for(auto&d:parseSteamLog(tail)){if(matchDomain(d,strings(state["seedDomains"])))continue;if(state["learnedDomains"].contains(d))state["learnedDomains"][d]["lastSeen"]=now;else if(state["learnedDomains"].size()<64){state["learnedDomains"][d]={{"firstSeen",now},{"lastSeen",now},{"source","Steam CDN log"}};addedDomains++;}}logStamp=changedLog;}catch(...){}}
    for(auto it=state["learnedDomains"].begin();it!=state["learnedDomains"].end();)if(now-number(it.value(),"lastSeen")>30*DAY)it=state["learnedDomains"].erase(it);else ++it;
    for(auto&candidate:connectionCDNs(connections,text(settings,"steam"))){auto h=text(candidate,"host");if(!matchDomain(h,strings(state["seedDomains"]))){if(state["learnedDomains"].contains(h))state["learnedDomains"][h]["lastSeen"]=now;else if(state["learnedDomains"].size()<64){state["learnedDomains"][h]={{"firstSeen",now},{"lastSeen",now},{"source",candidate["evidence"]}};addedDomains++;}}}
    auto p=patterns();std::vector<J> downloads;int unclassifiedHTTP=0;std::vector<std::string> unclassifiedHosts;for(auto&c:connections){if(download(c,p,text(settings,"steam"))){downloads.push_back(c);auto ip=connectionIP(c);if(!ip.empty()&&remember(ip,"Steam download connection",now))addedIPs++;}else if(steamHTTP(c,text(settings,"steam"))){unclassifiedHTTP++;auto host=domain(text(c.value("metadata",J::object()),"host"));if(!host.empty())unclassifiedHosts.push_back(host);}}unclassifiedHosts=unique(unclassifiedHosts,true);if(unclassifiedHosts.size()>16)unclassifiedHosts.resize(16);
    if(now-lastPID>15000){steam=steamPID(text(settings,"steam"));lastPID=now;}auto native=nativeConnections(steam);int nativeCount=0;for(auto&r:native)if(r.port==20001||state["ips"].contains(r.ip)){nativeCount++;if(remember(r.ip,"Steam native download connection",now))addedIPs++;}
    if(api&&(now-number(state,"lastDns")>1000*(steam?number(settings,"dnsRefreshSeconds",60):number(settings,"idleDnsRefreshSeconds",600))||addedDomains)){
      std::vector<std::string> domains;for(auto&d:p)if(d.rfind("+.",0)!=0&&domains.size()<64)domains.push_back(d);for(size_t i=0;i<domains.size();i+=3){std::vector<std::future<std::pair<std::string,J>>> jobs;for(size_t j=i;j<std::min(i+3,domains.size());j++)jobs.push_back(std::async(std::launch::async,[d=domains[j]](){try{return std::make_pair(d,rpc("/dns/query?name="+d+"&type=A"));}catch(const std::exception&e){return std::make_pair(d,J{{"error",e.what()}});}}));for(auto&job:jobs){auto [d,result]=job.get();dnsQueries++;if(result.contains("error")){dnsFailures++;if(!dry)log("dns-query-skipped",{{"domain",d},{"error",result["error"]}});continue;}for(auto&a:result.value("Answer",J::array()))if(number(a,"type")==1&&remember(text(a,"data"),"DNS "+d,now))addedIPs++;}}state["lastDns"]=now;
    }
    auto c=cidrs(now);auto tunConfig=config.value("tun",J::object());bool tun=tunConfig.value("enable",false);int intercepted=0;for(auto&d:downloads)if(text(d.value("metadata",J::object()),"type")=="Tun")intercepted++;
    status={{"engine","4.2.0"},{"apiAvailable",api},{"tunEnabled",tun},{"steamPid",steam?J(steam):J(nullptr)},{"knownIPs",c.size()},{"knownDomains",p.size()},{"newIPs",addedIPs},{"newDomains",addedDomains},{"dnsQueries",dnsQueries},{"dnsFailures",dnsFailures},{"interceptedDownloadConnections",intercepted},{"unclassifiedSteamHTTPConnections",unclassifiedHTTP},{"unclassifiedSteamHTTPHosts",unclassifiedHosts},{"nativeDownloadConnections",nativeCount}};if(dry){status["dryRun"]=true;return status;}
    if(api&&(!routesInitialized||now-number(state,"lastRoutes")>60000||addedIPs||state.value("lastTun",!tun)!=tun||lastRoutedCidrs!=c)){
      auto result=maintainRoutes({{"cidrs",tun?J(c):J::array()},{"ownedRoutes",state["ownedRoutes"]},{"adjustedTunRoutes",state["adjustedTunRoutes"]},{"tunDevice",text(tunConfig,"device")}},net);state["ownedRoutes"]=result["ownedRoutes"];state["adjustedTunRoutes"]=result["adjustedTunRoutes"];state["lastRoutes"]=now;state["routePolicyVersion"]=3;verified.clear();for(auto&ip:strings(result["verifiedIPs"]))verified.insert(ip);routesInitialized=true;lastRoutedCidrs=c;
      if(number(result,"created")||number(result,"released")||number(result,"adjusted")||number(result,"restored")||!result["conflicts"].empty())log("routes-updated",{{"created",result["created"]},{"released",result["released"]},{"adjusted",result["adjusted"]},{"restored",result["restored"]},{"verifiedIPs",verified.size()},{"conflicts",result["conflicts"]},{"gateway",result["gateway"]["name"]}});
      writeJson(dir/L"route-response.json",result);writeJson(dir/L"state.json",state);
    }
    if(now-lastClashCheck>=30000){sdb_gui::WindowSearch windows;EnumWindows(sdb_gui::collect,(LPARAM)&windows);DWORD pid=0;if(windows.windows.size()==1)GetWindowThreadProcessId(windows.windows[0],&pid);if(pid!=lastClashPid)uiSync.policy.verifiedOnce=false;lastClashPid=pid;lastClashCheck=now;}
    if(auto result=uiSync.poll()){auto event=text(*result,"event");result->erase("event");log(event,*result);}
    // Never rewrite configuration while Clash is saving an earlier generation.
    // Newly observed IPs still receive routes immediately and are queued below.
    if(api&&!uiSync.active()&&!uiSync.stopping()&&!uiSync.blocked()&&!fs::exists(dir/L"live-ownership.json")){
      auto sourcePath=runtimeConfigPath();auto source=readFile(sourcePath);requireBlacklist(source);captureLiveOwnership(settings,dir,sourcePath,source,tunConfig);
    }
    bool changed=!uiSync.active()&&!uiSync.stopping()&&!uiSync.blocked()?persist(p,c,api):false;
    if(api&&!uiSync.active()&&!uiSync.stopping()&&!uiSync.blocked()){
      auto sync=syncLiveConfiguration(settings,dir,p,c,config,false,false,liveCache);
      if(sync.dnsReloaded||sync.tunUpdated){log("live-configuration-applied",{{"dnsReloaded",sync.dnsReloaded},{"tunUpdated",sync.tunUpdated}});config=rpc("/configs");tunConfig=config.value("tun",J::object());tun=tunConfig.value("enable",false);status["tunEnabled"]=tun;}
      status["liveConfigurationApplied"]=true;
    }
    if(api){status["pipeName"]=utf8(selectedPipe);status["runtimeConfigPath"]=utf8(runtimeConfigPath().wstring());status["controllerServerPid"]=controllerPipeServerPID.load();}
    if(!uiSync.active()&&!uiSync.stopping()){
      try {
        auto& protectedCidrs=originals();
        auto history=strings(state.value("managedCidrsHistory",J::array()));auto syncCidrs=uiSync.blocked()?strings(state.value("managedCidrs",J::array())):c;
        auto refresh=[&](sdb_auto::ExclusionFile&cache,const fs::path&file){cache.refresh([&]{return configSignature(file);},[&]{return readList(readFile(file),"tun","route-exclude-address");});};refresh(syncProjection.base,base/L"config.yaml");refresh(syncProjection.live,base/L"clash-verge.yaml");
        auto&target=syncProjection.update(history,syncCidrs,[&](const auto&baseCidrs,const auto&liveCidrs){auto desired=sdb_gui::filtered(baseCidrs,history,protectedCidrs),runtime=sdb_gui::filtered(liveCidrs,history,protectedCidrs);desired.insert(desired.end(),runtime.begin(),runtime.end());desired.insert(desired.end(),syncCidrs.begin(),syncCidrs.end());return unique(desired,true);},sdb_gui::canonicalSet);
        auto&core=coreExclusions.get(strings(tunConfig.value("route-exclude-address",J::array())),sdb_gui::canonicalSet);uiSync.wanted=uiSync.blocked()||uiSync.policy.pendingCanonical(syncProjection.targetSet,core);
        if(uiSync.policy.ready(now,uiSync.wanted,false,api,uiSync.stopping())){
          // Ownership is already persisted by persist(), before a child can Save.
          writeJson(dir/L"state.json",state);
          J request={{"base",utf8(base.wstring())},{"pipeName",utf8(selectedPipe)},{"dataRoot",utf8(dir.wstring())},{"instanceId",text(settings,"instanceId")},{"managedCidrs",state["managedCidrs"]},{"managedCidrsHistory",history},{"baselineCidrs",protectedCidrs}};
          uiSync.launch(request,target);log("ui-synchronization-started",{{"expectedCount",target.size()}});
        }
      }catch(const std::exception&e){if(uiSync.lastError!=e.what())log("ui-synchronization-deferred",{{"error",e.what()}});uiSync.lastError=e.what();uiSync.wanted=true;uiSync.policy.failed(now);}
    }else uiSync.wanted=true;
    status.update(uiSync.status());state["lastTun"]=tun;int reconnected=0;if(api&&tun)for(auto&d:downloads)if(text(d.value("metadata",J::object()),"type")=="Tun"&&verified.count(connectionIP(d))){auto id=text(d,"id");if(!id.empty()){rpc("/connections/"+id,"DELETE");reconnected++;}}
    if(addedIPs||addedDomains||reconnected)log("download-addresses-maintained",{{"newIPs",addedIPs},{"newDomains",addedDomains},{"reconnected",reconnected}});
    if(now-lastSave>30000||changed||addedIPs||addedDomains){writeJson(dir/L"state.json",state);lastSave=now;}
    status["checkedAt"]=iso();status["workerPid"]=GetCurrentProcessId();status["reconnected"]=reconnected;status["configurationChanged"]=changed;status["ownedTemporaryRoutes"]=state["ownedRoutes"].size();status["lastError"]=api?J(nullptr):J(apiError);writeJson(dir/L"status.json",status);if(!api&&lastError!=apiError)log("mihomo-unavailable",{{"error",apiError}});lastError=api?"":apiError;tickCount++;return status;
  }
};


#include "lifecycle.hpp"
static J runManagedRequest(const J&request){
  try {
    auto id=text(request,"instanceId");if(id.empty()||id.size()>80||id.find_first_not_of("0123456789abcdef-")!=std::string::npos)throw std::runtime_error("Invalid synchronization installation identity");
    auto name=wide("Local\\SteamDownloadBypass-UI-"+id);Handle exclusive(CreateMutexW(nullptr,TRUE,name.c_str()));auto error=GetLastError();
    if(!exclusive.h||exclusive.h==INVALID_HANDLE_VALUE||error==ERROR_ALREADY_EXISTS)throw std::runtime_error("Another settings synchronization is already running");
    ensureControllerForRequest(request);auto result=syncManagedTunGUI(request);result["syncToken"]=text(request,"syncToken");return result;
  }catch(const std::exception&e){return {{"synchronized",false},{"guiStatePreserved",false},{"syncToken",text(request,"syncToken")},{"error",e.what()}};}
}
#ifdef SDB_TEST_BUILD
#include "test_support.hpp"
#include "../tests/native-tests.hpp"
#include "../tests/test-integration-boundaries.hpp"
#endif
int WINAPI wWinMain(HINSTANCE,HINSTANCE,PWSTR,int){WSADATA ws{};WSAStartup(MAKEWORD(2,2),&ws);int argc=0;auto argv=CommandLineToArgvW(GetCommandLineW(),&argc);fs::path exe=argv[0],dir=exe.parent_path();bool workerInvocation=false;auto output=[&](const J&j){auto s=j.dump(2,' ',true);auto out=GetStdHandle(STD_OUTPUT_HANDLE);if(out&&out!=INVALID_HANDLE_VALUE){DWORD written;WriteFile(out,s.data(),(DWORD)s.size(),&written,nullptr);}};try{
  const auto command=argc>1?std::wstring(argv[1]):std::wstring();
#ifdef SDB_TEST_BUILD
  if(argc==2&&command==L"--self-test"){selfTest();lifecycleTest();guiProjectionTest();sdb_auto::selfTest();auto offlineChecks=offlineUninstallTest();auto cacheChecks=syncCachePolicyTest();controllerSelfTest();auto compatibilityChecks=controllerCompatibilityTest();auto boundaryChecks=integrationBoundaryTest();output({{"result","passed"},{"legacyGroups",86},{"offlineChecks",offlineChecks},{"syncPolicyChecks",cacheChecks},{"controllerChecks",compatibilityChecks},{"integrationBoundaryChecks",boundaryChecks}});return 0;}
  if(argc==4&&command==L"--project"){auto input=readJson(fs::path(argv[2]));writeJson(fs::path(argv[3]),project(input["inputs"],strings(input["domains"]),strings(input["cidrs"]),strings(input["previousCidrs"])));return 0;}
  if(argc==4&&command==L"--verify-background-save"){auto result=verifyBackgroundSave(readJson(fs::path(argv[2])));writeJson(fs::path(argv[3]),result);return result.value("passed",false)?0:1;}
  if(argc==4&&command==L"--apply-managed-ui"){auto result=runManagedRequest(readJson(fs::path(argv[2])));writeJson(fs::path(argv[3]),result);return result.value("synchronized",false)?0:1;}
#endif
  if(argc==4&&(command==L"--setup-config"||command==L"--remove-config")){auto request=readJson(fs::path(argv[2]));writeJson(fs::path(argv[3]),command==L"--setup-config"?bootstrapProjection(request):removalProjection(request));return 0;}
  if(argc==4&&command==L"--verify-uninstall"){writeJson(fs::path(argv[3]),verifyUninstall(readJson(fs::path(argv[2]))));return 0;}
  if(argc==4&&command==L"--verify-uninstall-offline"){writeJson(fs::path(argv[3]),verifyUninstallOffline(readJson(fs::path(argv[2]))));return 0;}
  if(argc==4&&command==L"--sync-clash-ui"){writeJson(fs::path(argv[3]),syncOfficialTunGUI(readJson(fs::path(argv[2]))));return 0;}
  if(argc==4&&command==L"--restore-clash-ui"){writeJson(fs::path(argv[3]),restoreOfficialTunGUI(readJson(fs::path(argv[2]))));return 0;}
  if(argc==4&&command==L"--check-clash-ui"){writeJson(fs::path(argv[3]),checkOfficialTunGUI(readJson(fs::path(argv[2]))));return 0;}
  if(argc==4&&command==L"--sync-managed-ui"&&std::wstring(argv[2])==L"--dir"){auto data=fs::path(argv[3]);auto request=readJson(data/L"ui-sync-input.json");if(fs::weakly_canonical(pathOf(text(request,"dataRoot")))!=fs::weakly_canonical(data))throw std::runtime_error("Synchronization data directory does not match its request");auto result=runManagedRequest(request);writeJson(data/L"ui-sync-output.json",result);return result.value("synchronized",false)?0:1;}
  if(argc==4&&command==L"--release-routes"&&std::wstring(argv[2])==L"--dir"){auto stateFile=fs::path(argv[3])/L"state.json";if(fs::exists(stateFile)){WinNet network;output(releaseOwned(readJson(stateFile),network));}return 0;}
  if(argc==4&&(command==L"--reload"||command==L"--remove-live")&&std::wstring(argv[2])==L"--dir"){output(reloadConfiguration(fs::path(argv[3]),command==L"--remove-live"));return 0;}
  if(argc==4&&command==L"--snapshot-live"){auto snapshot=snapshotLiveConfiguration(readJson(fs::path(argv[2])));writeJson(fs::path(argv[3]),snapshot);output({{"captured",true}});return 0;}
  if(argc==3&&command==L"--restore-live"){auto snapshot=readJson(fs::path(argv[2]));auto data=pathOf(text(snapshot.at("settings"),"work"));if(data.empty()||!data.is_absolute())throw std::runtime_error("Restore data directory must be absolute");output(reloadConfiguration(data,false,&snapshot));return 0;}
  if(argc==4&&command==L"--probe-controller"){auto settings=readJson(fs::path(argv[2]));configureController(settings);auto controller=readController();auto runtime=runtimeConfigPath();auto source=readFile(runtime);requireBlacklist(source);readList(source,"dns","fake-ip-filter");readList(source,"tun","route-exclude-address");auto tun=controller["configs"].value("tun",J::object());if(!tun.contains("enable")||!tun["enable"].is_boolean())throw std::runtime_error("Mihomo TUN API is incompatible");auto result=J{{"apiAvailable",true},{"pipeName",utf8(selectedPipe)},{"runtimeConfigPath",utf8(runtime.wstring())},{"controllerServerPid",controllerPipeServerPID.load()},{"version",controller["version"]},{"tunEnabled",tun["enable"]}};writeJson(fs::path(argv[3]),result);output(result);return 0;}
  if(argc==4&&command==L"--capture-live"&&std::wstring(argv[2])==L"--dir"){auto data=fs::path(argv[3]);auto settings=readJson(data/L"settings.json");configureController(settings);auto controller=readController();auto sourcePath=runtimeConfigPath();auto source=readFile(sourcePath);requireBlacklist(source);captureLiveOwnership(settings,data,sourcePath,source,controller["configs"].value("tun",J::object()));output({{"captured",true}});return 0;}
  bool forceDNS=command==L"--dns-test",dry=forceDNS||command==L"--dry-run";
  if(argc==3&&command==L"--dir")dir=fs::path(argv[2]);
  else if(dry&&argc==4&&std::wstring(argv[2])==L"--dir")dir=fs::path(argv[3]);
  else if(!(argc==1||(dry&&argc==2)))throw std::runtime_error("Unsupported command or invalid argument count");
  if(dir.empty())throw std::runtime_error("Data directory must not be empty");workerInvocation=!dry;
  Worker worker(dir);if(dry){if(forceDNS)worker.state["lastDns"]=0;output(worker.tick(true));return 0;}
  auto instance=wide(text(worker.settings,"instanceId"));if(instance.empty())throw std::runtime_error("Installation identity is missing");auto mutexName=std::wstring(L"Local\\SteamDownloadBypass-")+instance;HANDLE rawMutex=CreateMutexW(nullptr,TRUE,mutexName.c_str());auto err=GetLastError();Handle mutex(rawMutex);if(!rawMutex||err==ERROR_ALREADY_EXISTS)throw std::runtime_error("Updater already running");
  if(worker.uiSync.stopping())throw std::runtime_error("Updater is stopped for configuration cleanup");
  writeJson(dir/L"worker-control.json",{{"protocol",1},{"pid",GetCurrentProcessId()},{"instanceId",utf8(instance)}});
  writeFile(dir/L"worker.lock",std::to_string(GetCurrentProcessId()));worker.log("worker-started",{{"pid",GetCurrentProcessId()},{"engine","4.2.0"}});
  for(;;){
    if(worker.uiSync.stopping()){
      worker.log("worker-stopping",{{"guiSyncInProgress",worker.uiSync.active()}});
      // Do not interrupt an official Save already submitted to Clash. The
      // manager waits for this worker and the helper before removing anything.
      while(worker.uiSync.active()){if(auto result=worker.uiSync.poll()){auto event=text(*result,"event");result->erase("event");worker.log(event,*result);}if(worker.uiSync.active())Sleep(200);}
      writeJson(dir/L"worker-control.json",{{"protocol",1},{"pid",GetCurrentProcessId()},{"instanceId",utf8(instance)},{"stopped",true}});worker.log("worker-stopped");return 0;
    }
    try{worker.tick();}catch(const std::exception&e){if(worker.lastError!=e.what()){worker.log("update-failed",{{"error",e.what()}});worker.lastError=e.what();}worker.status["engine"]="4.2.0";worker.status["checkedAt"]=iso();worker.status["workerPid"]=GetCurrentProcessId();worker.status["lastError"]=e.what();worker.status.update(worker.uiSync.status());writeJson(dir/L"status.json",worker.status);}
    auto sleepEnd=GetTickCount64()+std::clamp<long long>(number(worker.settings,"pollSeconds",5),1,300)*1000;while(GetTickCount64()<sleepEnd&&!worker.uiSync.stopping())Sleep(200);
  }
}catch(const std::exception&e){if(workerInvocation)try{writeJson(dir/L"native-error.json",{{"time",iso()},{"error",e.what()}});}catch(...){}output({{"error",e.what()}});return 1;} }
