// Installation and removal projections. These functions never write the user's files.
static const std::string WRAP_BEGIN="// BEGIN STEAM DOWNLOAD BYPASS WRAPPER ";
static const std::string WRAP_END="// END STEAM DOWNLOAD BYPASS WRAPPER ";
static const std::string ORIGINAL_BEGIN="// BEGIN STEAM DOWNLOAD BYPASS ORIGINAL\n";
static const std::string ORIGINAL_END="// END STEAM DOWNLOAD BYPASS ORIGINAL\n";
static std::string bootstrapScript(std::string original,const std::vector<std::string>&domains,const std::string&id){
  if(original.find("BEGIN STEAM TUN BYPASS")!=std::string::npos||original.find("BEGIN STEAM DOWNLOAD BYPASS")!=std::string::npos)throw std::runtime_error("Another Steam bypass already manages this configuration");
  if(trim(original).empty())original="function main(config) { return config; }\n";
  static const std::regex entry("(?:function\\s+main\\s*\\(|(?:const|let|var)\\s+main\\s*=)");
  if(!std::regex_search(original,entry))throw std::runtime_error("The global script has no supported main function");
  return WRAP_BEGIN+id+"\nconst __sdbUserMain = (() => {\n"+ORIGINAL_BEGIN+original+"\n"+ORIGINAL_END+"return main;\n})();\nfunction main(config, ...args) {\n    const result = __sdbUserMain(config, ...args);\n    if (result && typeof result === 'object') config = result;\n"+managedBlock(domains,{})+"    return config;\n}\n"+WRAP_END+id+"\n";
}
static bool hasSection(const std::string&s,const std::string&sec){auto v=lines(s);return std::find(v.begin(),v.end(),sec+":")!=v.end();}
static bool hasList(const std::string&s,const std::string&sec,const std::string&field){if(!hasSection(s,sec))return false;auto v=lines(s);auto [a,b]=section(v,sec);return listField(v,a,b,field)<b;}
static std::string removeList(const std::string&s,const std::string&sec,const std::string&field,bool dropEmptySection){
  if(!hasSection(s,sec))return s;auto v=lines(s);auto [a,b]=section(v,sec);auto i=listField(v,a,b,field);if(i==b)return s;auto stop=i+1;static const std::regex item("^\\s{2,}-\\s.*");while(stop<b&&std::regex_match(v[stop],item))stop++;v.erase(v.begin()+i,v.begin()+stop);
  if(dropEmptySection){auto bounds=section(v,sec);bool empty=true;for(auto k=bounds.first+1;k<bounds.second;k++)if(!trim(v[k]).empty())empty=false;if(empty)v.erase(v.begin()+bounds.first,v.begin()+bounds.second);}
  return joinLines(v);
}
static std::string restoreList(const std::string&current,const std::string&baseline,const std::string&sec,const std::string&field,const std::set<std::string>&managed){
  if(!hasSection(current,sec))return current;auto old=readList(baseline,sec,field),live=readList(current,sec,field);std::set<std::string> keep(old.begin(),old.end());std::vector<std::string> out;for(auto&s:live)if(!managed.count(s)||keep.count(s))out.push_back(s);
  if(out.empty()&&!hasList(baseline,sec,field))return removeList(current,sec,field,!hasSection(baseline,sec));if(out==live)return current;return patchList(current,sec,field,out);
}
static J bootstrapProjection(const J&request){
  auto input=request.at("inputs");auto domains=strings(request.at("domains"));auto id=text(request,"instanceId");if(id.empty()||id.find_first_not_of("0123456789abcdef-")!=std::string::npos)throw std::runtime_error("Invalid installation identity");
  input["script"]=bootstrapScript(text(input,"script"),domains,id);return project(input,domains,{},{});
}
static J removalBaseline(const J&request){
  auto baseline=request.at("baseline");auto ownership=request.value("liveOwnership",J::object());auto protectedCidrs=managedProtectedCidrs(baseline,ownership,text(request,"instanceId"));
  if(!ownership.empty()){
    for(auto key:{"base","live"})baseline[key]=patchList(text(baseline,key),"tun","route-exclude-address",protectedCidrs);
    const auto&filters=ownership.at("baselineFilters");if(!filters.is_array()||!std::all_of(filters.begin(),filters.end(),[](const J&v){return v.is_string();}))throw std::runtime_error("Live DNS baseline is incomplete");
    auto retained=readList(text(baseline,"live"),"dns","fake-ip-filter"),extra=strings(filters);retained.insert(retained.end(),extra.begin(),extra.end());baseline["live"]=patchList(text(baseline,"live"),"dns","fake-ip-filter",unique(retained));
  }
  return baseline;
}
static J removalProjection(const J&request){
  auto input=request.at("inputs"),baseline=removalBaseline(request);auto id=text(request,"instanceId");auto script=text(input,"script");auto begin=WRAP_BEGIN+id+"\n",end=WRAP_END+id+"\n";auto start=script.find(begin),finish=script.find(end);
  if(start!=std::string::npos){if(finish==std::string::npos||finish<start||script.find(begin,start+1)!=std::string::npos)throw std::runtime_error("The managed wrapper was edited; preserve files for manual recovery");auto originalStart=script.find(ORIGINAL_BEGIN,start),originalEnd=script.find(ORIGINAL_END,originalStart==std::string::npos?start:originalStart);if(originalStart==std::string::npos||originalEnd==std::string::npos||originalEnd>finish)throw std::runtime_error("Cannot safely extract the original global script");originalStart+=ORIGINAL_BEGIN.size();auto original=script.substr(originalStart,originalEnd-originalStart);auto saved=text(baseline,"script");auto normalized=trim(saved).empty()?"function main(config) { return config; }\n":saved;if(original==normalized+"\n")original=saved;else if(!original.empty()&&original.back()=='\n')original.pop_back();script=script.substr(0,start)+original+script.substr(finish+end.size());}
  auto addresses=strings(request.value("managedCidrs",J::array()));std::set<std::string> managed(addresses.begin(),addresses.end());auto filters=strings(request.value("managedDomains",J::array()));filters.insert(filters.end(),{"*.lan","*.local","*.arpa","*.msftncsi.com","www.msftconnecttest.com"});std::set<std::string> managedFilters(filters.begin(),filters.end());
  auto base=restoreList(text(input,"base"),text(baseline,"base"),"tun","route-exclude-address",managed);auto live=restoreList(text(input,"live"),text(baseline,"live"),"tun","route-exclude-address",managed);live=restoreList(live,text(baseline,"live"),"dns","fake-ip-filter",managedFilters);
  auto originalCidrs=readList(text(baseline,"base"),"tun","route-exclude-address");auto originalRuntimeCidrs=readList(text(baseline,"live"),"tun","route-exclude-address");originalCidrs.insert(originalCidrs.end(),originalRuntimeCidrs.begin(),originalRuntimeCidrs.end());
  return {{"script",script},{"base",base},{"live",live},{"baselineCidrs",unique(originalCidrs,true)}};
}
static J releaseOwned(const J&state,Net&net){auto rows=net.routes();int released=0,restored=0;for(auto&entry:state.value("ownedRoutes",J::array())){auto p=text(entry,"prefix");if(!ends(p,"/32")||!publicIP(p.substr(0,p.size()-3))||number(entry,"metric")!=17)continue;for(auto row:rows)if(routeId(row)==routeId(entry)&&row.Metric==17){net.remove(row);released++;}}for(auto&entry:state.value("adjustedTunRoutes",J::array())){auto p=text(entry,"prefix");if(!ends(p,"/32")||!publicIP(p.substr(0,p.size()-3))||number(entry,"originalMetric",-1)<0||number(entry,"originalMetric")>65535)continue;for(auto row:rows)if(routeId(row)==routeId(entry)&&row.Metric==number(entry,"metric")){row.Metric=(ULONG)number(entry,"originalMetric");net.update(row);restored++;}}return {{"released",released},{"restored",restored}};}
static J uninstallFiles(const J&request){auto base=pathOf(text(request,"base"));return {{"script",readFile(base/L"profiles"/L"Script.js")},{"base",readFile(base/L"config.yaml")},{"live",readFile(base/L"clash-verge.yaml")}};}
static void verifyRemovedFiles(const J&request,const J&inputs){auto check=request;check["inputs"]=inputs;auto projected=removalProjection(check);for(auto key:{"script","base","live"})if(projected[key]!=inputs[key])throw std::runtime_error("Owned configuration remains after removal");}
static void verifyRemovedRuntime(const J&request,const std::string&runtime){auto check=request;check["inputs"]={{"script",text(request.at("baseline"),"script")},{"base",text(request.at("baseline"),"base")},{"live",runtime}};auto expected=removalProjection(check);if(text(expected,"live")!=runtime)throw std::runtime_error("Owned configuration remains in the active service YAML");}
static void verifyReleasedRoutes(const J&request,Net&net){
  if(!request.contains("routeState"))return;
  auto rows=net.routes();auto state=request.at("routeState");for(auto&entry:state.value("ownedRoutes",J::array()))for(auto&row:rows)if(number(entry,"metric")==17&&routeId(row)==routeId(entry)&&row.Metric==17)throw std::runtime_error("An owned temporary route remains");for(auto&entry:state.value("adjustedTunRoutes",J::array()))for(auto&row:rows)if(routeId(row)==routeId(entry)&&row.Metric==number(entry,"metric")&&number(entry,"metric")!=number(entry,"originalMetric"))throw std::runtime_error("An adjusted TUN route has not been restored");
}
static J verifyOfflineInputs(const J&request,const J&inputs,Net&net){
  if(!request.contains("expectedInputs")||!request.at("expectedInputs").is_object())throw std::runtime_error("Offline verification requires exact expected file contents");
  const auto&expected=request.at("expectedInputs");for(auto key:{"script","base","live"}){if(!expected.contains(key)||!expected.at(key).is_string())throw std::runtime_error("Offline verification requires three expected configuration strings");if(inputs.at(key)!=expected.at(key))throw std::runtime_error(std::string("Configuration changed during offline removal: ")+key);}
  if(!request.contains("routeState")||!request.at("routeState").is_object())throw std::runtime_error("Offline verification requires route ownership state");
  verifyRemovedFiles(request,inputs);verifyReleasedRoutes(request,net);
  return {{"verified",true},{"mode","offline"},{"apiAvailable",false},{"baseCidrs",readList(text(inputs,"base"),"tun","route-exclude-address").size()},{"runtimeCidrs",readList(text(inputs,"live"),"tun","route-exclude-address").size()},{"checkedAt",iso()}};
}
static J verifyUninstallOffline(const J&request){auto inputs=uninstallFiles(request);WinNet net;return verifyOfflineInputs(request,inputs,net);}
static J verifyUninstallOnce(const J&request){
  auto inputs=uninstallFiles(request);verifyRemovedFiles(request,inputs);
  auto expected=unique(strings(request.at("expectedCidrs")),true);auto expectedSet=sdb_gui::canonicalSet(expected);if(sdb_gui::canonicalSet(readList(text(inputs,"base"),"tun","route-exclude-address"))!=expectedSet||sdb_gui::canonicalSet(readList(text(inputs,"live"),"tun","route-exclude-address"))!=expectedSet)throw std::runtime_error("Clash settings and generated configuration do not match the confirmed GUI list");ensureControllerForRequest(request);auto actual=rpc("/configs");auto tun=actual.value("tun",J::object());if(sdb_gui::canonicalSet(strings(tun.value("route-exclude-address",J::array())))!=expectedSet)throw std::runtime_error("The running mihomo exclusion list does not match Clash settings");auto runtime=readFile(runtimeConfigPath());verifyRemovedRuntime(request,runtime);if(sdb_gui::canonicalSet(readList(runtime,"tun","route-exclude-address"))!=expectedSet)throw std::runtime_error("The active service YAML exclusions do not match Clash settings");
  if(request.contains("routeState")){WinNet net;verifyReleasedRoutes(request,net);}
  return {{"verified",true},{"expectedCidrs",expected},{"apiAvailable",true},{"guiAcknowledged",request.value("guiAcknowledged",false)},{"checkedAt",iso()}};
}
static J verifyUninstall(const J&request){std::string error;for(int attempt=0;attempt<3;attempt++){try{return verifyUninstallOnce(request);}catch(const std::exception&e){error=e.what();if(attempt<2)Sleep(250);}}throw std::runtime_error(error);}
