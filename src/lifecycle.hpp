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
static J removalProjection(const J&request){
  auto input=request.at("inputs"),baseline=request.at("baseline");auto id=text(request,"instanceId");auto script=text(input,"script");auto begin=WRAP_BEGIN+id+"\n",end=WRAP_END+id+"\n";auto start=script.find(begin),finish=script.find(end);
  if(start!=std::string::npos){if(finish==std::string::npos||finish<start||script.find(begin,start+1)!=std::string::npos)throw std::runtime_error("The managed wrapper was edited; preserve files for manual recovery");auto originalStart=script.find(ORIGINAL_BEGIN,start),originalEnd=script.find(ORIGINAL_END,originalStart==std::string::npos?start:originalStart);if(originalStart==std::string::npos||originalEnd==std::string::npos||originalEnd>finish)throw std::runtime_error("Cannot safely extract the original global script");originalStart+=ORIGINAL_BEGIN.size();auto original=script.substr(originalStart,originalEnd-originalStart);auto saved=text(baseline,"script");auto normalized=trim(saved).empty()?"function main(config) { return config; }\n":saved;if(original==normalized+"\n")original=saved;else if(!original.empty()&&original.back()=='\n')original.pop_back();script=script.substr(0,start)+original+script.substr(finish+end.size());}
  auto addresses=strings(request.value("managedCidrs",J::array()));std::set<std::string> managed(addresses.begin(),addresses.end());auto filters=strings(request.value("managedDomains",J::array()));filters.insert(filters.end(),{"*.lan","*.local","*.arpa","*.msftncsi.com","www.msftconnecttest.com"});std::set<std::string> managedFilters(filters.begin(),filters.end());
  auto base=restoreList(text(input,"base"),text(baseline,"base"),"tun","route-exclude-address",managed);auto live=restoreList(text(input,"live"),text(baseline,"live"),"tun","route-exclude-address",managed);live=restoreList(live,text(baseline,"live"),"dns","fake-ip-filter",managedFilters);
  return {{"script",script},{"base",base},{"live",live}};
}
static J releaseOwned(const J&state,Net&net){auto rows=net.routes();int released=0,restored=0;for(auto&entry:state.value("ownedRoutes",J::array())){auto p=text(entry,"prefix");if(!ends(p,"/32")||!publicIP(p.substr(0,p.size()-3))||number(entry,"metric")!=17)continue;for(auto row:rows)if(routeId(row)==routeId(entry)&&row.Metric==17){net.remove(row);released++;}}for(auto&entry:state.value("adjustedTunRoutes",J::array())){auto p=text(entry,"prefix");if(!ends(p,"/32")||!publicIP(p.substr(0,p.size()-3))||number(entry,"originalMetric",-1)<0||number(entry,"originalMetric")>65535)continue;for(auto row:rows)if(routeId(row)==routeId(entry)&&row.Metric==number(entry,"metric")){row.Metric=(ULONG)number(entry,"originalMetric");net.update(row);restored++;}}return {{"released",released},{"restored",restored}};}
static void lifecycleTest(){
  J inputs={{"script","const prefix='user';\nconst main = c => { c.keep=prefix; return c; };\n"},{"base","mode: rule\n"},{"live","rules:\n- MATCH,DIRECT\n"}};auto id="01234567-89ab-cdef-0123-456789abcdef";J req={{"inputs",inputs},{"domains",{"+.steamcontent.com"}},{"instanceId",id}};auto installed=bootstrapProjection(req);require(text(installed,"script").find(text(inputs,"script"))!=std::string::npos,"Original script lost");auto base=text(installed,"base");base+="\r\nuser-setting: true\r\n";installed["base"]=base;auto removed=removalProjection({{"inputs",installed},{"baseline",inputs},{"instanceId",id},{"managedCidrs",J::array()},{"managedDomains",{"+.steamcontent.com"}}});require(text(removed,"script")==text(inputs,"script"),"Original script not restored");require(text(removed,"base").find("user-setting: true")!=std::string::npos,"Later user changes lost");
  auto missingMain=inputs;missingMain["script"]="const something=1;";bool refused=false;try{bootstrapProjection({{"inputs",missingMain},{"domains",J::array()},{"instanceId",id}});}catch(...){refused=true;}require(refused,"Unsupported script was accepted");
  FakeNet fake;auto own=newRoute("1.1.1.1",14,"10.0.0.1");fake.rows={own};auto released=releaseOwned({{"ownedRoutes",{routeRecord(own)}},{"adjustedTunRoutes",J::array()}},fake);require(number(released,"released")==1&&fake.rows.empty(),"Offline route release failed");
}
