#pragma once
#ifndef SDB_TEST_BUILD
#error Integration regressions require SDB_TEST_BUILD.
#endif

// Pure projections only: never instantiate UIA, contact a controller or touch routes.
static int integrationBoundaryTest(){
  int count=0;auto check=[&](bool ok,const char*message){require(ok,message);++count;};
  auto rejects=[&](auto action){try{action();return false;}catch(const std::exception&){return true;}};
  const std::string instance="01234567-89ab-cdef-0123-456789abcdef";
  std::vector<std::string>before{"1.1.1.1/32","8.8.8.8/32","9.9.9.9/32"},target{"1.1.1.1/32","4.2.2.2/32","9.9.9.9/32"},owned{"8.8.8.8/32","4.2.2.2/32"},protect{"1.1.1.1/32"};
  check(guiRestorationAllowed(before,target,owned,protect),"Rollback rejected a change limited to known owned CIDRs");
  auto extra=before;extra.push_back("208.67.222.222/32");check(!guiRestorationAllowed(extra,target,owned,protect),"Rollback would overwrite a later unrelated GUI exclusion");
  auto missing=target;missing.erase(missing.begin());check(!guiRestorationAllowed(before,missing,owned,protect),"Rollback would remove a protected original exclusion");
  check(!guiRestorationAllowed({"1.1.1.1/32","9.9.9.9/32"},{"1.1.1.1/32"},{"9.9.9.9/32"},{"9.9.9.9/32"}),"Rollback treated a protected core-only baseline as removable owned history");
  check(guiRestorationAllowed({"2001:db8::/32"},{"2001:DB8::/32"},{},{}),"Rollback rejected equivalent IPv6 spelling");
  J files={{"script","function main(c){return c;}\n"},{"base","tun:\n  route-exclude-address:\n    - 1.1.1.1/32\n"},{"live","tun:\n  route-exclude-address:\n    - 1.1.1.1/32\ndns:\n  fake-ip-filter:\n    - keep.example\n"}};
  J restore={{"expectedInputs",files},{"expectedCidrs",{"1.1.1.1/32"}}};validateGuiRestoreInputs(restore,files);check(true,"Valid exact rollback input was rejected");
  auto changed=files;changed["script"]="// concurrent user edit\n";check(rejects([&]{validateGuiRestoreInputs(restore,changed);}),"Rollback accepted a concurrent script edit");
  auto invalid=restore;invalid["expectedInputs"]["live"]=123;check(rejects([&]{validateGuiRestoreInputs(invalid,files);}),"Rollback accepted nonstring file evidence");
  invalid=restore;invalid["expectedCidrs"]={"8.8.8.8/32"};check(rejects([&]{validateGuiRestoreInputs(invalid,files);}),"Rollback accepted a target unlike restored files");
  invalid=restore;invalid["expectedCidrs"]={42};check(rejects([&]{validateGuiRestoreInputs(invalid,files);}),"Rollback accepted a malformed target array");
  invalid=restore;invalid.erase("expectedInputs");check(rejects([&]{validateGuiRestoreInputs(invalid,files);}),"Rollback accepted missing file evidence");
  auto original=managedProtectedCidrs(files,J::object(),instance);check(original==std::vector<std::string>{"1.1.1.1/32"},"No-ownership baseline changed");
  J ownership={{"version",1},{"baselineExclusions",{"9.9.9.9/32"}},{"baselineFilters",{"core-user.example"}},{"ownedCidrs",{"8.8.8.8/32"}},{"ownedDomains",{"+.steamcontent.com"}}};
  auto protectedAll=managedProtectedCidrs(files,ownership,instance);check(protectedAll==std::vector<std::string>({"1.1.1.1/32","9.9.9.9/32"}),"Legacy live baseline was not preserved");
  ownership["instanceId"]=instance;check(managedProtectedCidrs(files,ownership,instance)==protectedAll,"Current live ownership identity was rejected");
  auto badOwnership=ownership;badOwnership["instanceId"]="foreign";check(rejects([&]{managedProtectedCidrs(files,badOwnership,instance);}),"Foreign live baseline identity was accepted");
  badOwnership=ownership;badOwnership["version"]=1.5;check(rejects([&]{managedProtectedCidrs(files,badOwnership,instance);}),"Noninteger live baseline version was accepted");
  badOwnership=ownership;badOwnership["baselineExclusions"]={false};check(rejects([&]{managedProtectedCidrs(files,badOwnership,instance);}),"Malformed live baseline CIDRs were accepted");
  check(rejects([&]{managedProtectedCidrs(files,J::array(),instance);}),"Nonobject live ownership was accepted");
  J active=files;active["base"]=patchList(text(files,"base"),"tun","route-exclude-address",{"1.1.1.1/32","9.9.9.9/32","8.8.8.8/32","208.67.222.222/32"});active["live"]=patchList(text(files,"live"),"tun","route-exclude-address",{"1.1.1.1/32","9.9.9.9/32","8.8.8.8/32","208.67.222.222/32"});active["live"]=patchList(text(active,"live"),"dns","fake-ip-filter",{"keep.example","core-user.example","+.steamcontent.com"});
  J request={{"instanceId",instance},{"inputs",active},{"baseline",files},{"liveOwnership",ownership},{"managedCidrs",{"8.8.8.8/32","9.9.9.9/32"}},{"managedDomains",{"+.steamcontent.com","core-user.example"}}};
  auto removed=removalProjection(request);auto wanted=std::vector<std::string>{"1.1.1.1/32","9.9.9.9/32","208.67.222.222/32"};check(readList(text(removed,"base"),"tun","route-exclude-address")==wanted&&readList(text(removed,"live"),"tun","route-exclude-address")==wanted,"Removal lost core baseline or later user exclusions");
  check(readList(text(removed,"live"),"dns","fake-ip-filter")==std::vector<std::string>({"keep.example","core-user.example"}),"Removal lost the core-only DNS baseline");
  check(strings(removed["baselineCidrs"])==protectedAll,"Removal omitted live baseline from GUI protection");
  verifyRemovedRuntime(request,text(removed,"live"));check(true,"Clean service YAML was rejected");
  check(rejects([&]{verifyRemovedRuntime(request,text(active,"live"));}),"Owned entries in service YAML were not detected");
  invalid=request;invalid["liveOwnership"]["baselineFilters"]={42};check(rejects([&]{removalProjection(invalid);}),"Malformed service DNS baseline was accepted");
  return count;
}
