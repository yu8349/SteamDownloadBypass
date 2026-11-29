// Updates only this tool's DNS filter and TUN exclusion entries.  Service mode
// rewrites provider/key paths, so its runtime YAML must remain the source.
static std::string patchTunEnabled(const std::string& source, bool enabled) {
  auto rows = lines(source);
  if (std::find(rows.begin(), rows.end(), "tun:") == rows.end())
    throw std::runtime_error("Runtime YAML has no TUN mapping");
  auto [start, stop] = section(rows, "tun");
  auto value = std::string("  enable: ") + (enabled ? "true" : "false");
  for (size_t i = start + 1; i < stop; ++i) {
    if (rows[i].rfind("  enable:", 0) == 0) {
      rows[i] = value;
      return joinLines(rows);
    }
  }
  rows.insert(rows.begin() + start + 1, value);
  return joinLines(rows);
}

static void requireBlacklist(const std::string& yaml) {
  for (auto& row : lines(yaml)) {
    if (row.rfind("  fake-ip-filter-mode:", 0) != 0) continue;
    auto value = trim(row.substr(22));
    auto comment = value.find('#');
    if (comment != std::string::npos) value = trim(value.substr(0, comment));
    if (value == "blacklist" || value == "'blacklist'" || value == "\"blacklist\"") return;
    throw std::runtime_error("Steam bypass requires blacklist fake-ip-filter mode");
  }
}

static std::vector<std::string> withoutOwned(std::vector<std::string> values,
    const std::vector<std::string>& owned, const std::vector<std::string>& baseline) {
  std::set<std::string> remove(owned.begin(), owned.end()), keep(baseline.begin(), baseline.end());
  values.erase(std::remove_if(values.begin(), values.end(), [&](const auto& value) {
    return remove.count(value) && !keep.count(value);
  }), values.end());
  return unique(values);
}

static std::vector<std::string> together(std::vector<std::string> a,
    const std::vector<std::string>& b) {
  a.insert(a.end(), b.begin(), b.end());
  return unique(a);
}

struct LiveSyncResult { bool dnsReloaded = false, tunUpdated = false; };

// Cache belongs to a single worker.  A new server PID or a changed service YAML
// invalidates it, including a GUI reload that overwrites an in-memory filter.
struct LiveSyncCache {
  fs::path source;
  std::uint64_t sourceStamp = 0, sourceBytes = 0;
  DWORD serverPID = 0;
  std::vector<std::string> domains,cidrs,verifiedExclusions;
  std::uint64_t ownershipStamp=0,ownershipBytes=0;
  bool initialized = false,enabled=false;
};

static J liveInputs(const fs::path& data);

static J captureLiveOwnership(const J& settings, const fs::path& data,
    const fs::path& sourcePath, const std::string& source, const J& currentTun) {
  auto file = data / L"live-ownership.json";
  if (fs::exists(file)) {
    auto existing=readJson(file);
    if(!existing.is_object()||!existing.contains("version")||!existing["version"].is_number_integer()||existing["version"]!=1 ||
      (existing.contains("instanceId")&&(!existing["instanceId"].is_string()||existing["instanceId"]!=text(settings,"instanceId"))))
      throw std::runtime_error("Live ownership record belongs to an unsupported or different installation");
    for(auto key:{"baselineFilters","baselineExclusions","ownedDomains","ownedCidrs"}){
      if(!existing.contains(key)||!existing[key].is_array())throw std::runtime_error("Malformed live ownership list");
      for(const auto&value:existing[key])if(!value.is_string())throw std::runtime_error("Malformed live ownership item");
    }
    return existing;
  }
  auto original = readJson(data / L"baseline.json");
  auto previous = liveInputs(data);
  auto priorDomains = strings(previous.value("historicalDomains",previous["domains"])), priorCidrs = strings(previous.value("historicalCidrs",previous["cidrs"]));
  priorDomains=together(priorDomains,{"*.lan","*.local","*.arpa","*.msftncsi.com","www.msftconnecttest.com"});
  const auto originalFilters = readList(text(original, "live"), "dns", "fake-ip-filter");
  const auto originalExclusions = together(readList(text(original, "base"), "tun", "route-exclude-address"),
    readList(text(original, "live"), "tun", "route-exclude-address"));
  // An upgrade may already have the old worker's entries in the live API.
  // They must not become permanent user-owned baseline entries.
  const auto baselineFilters = together(originalFilters, withoutOwned(
    readList(source, "dns", "fake-ip-filter"), priorDomains, originalFilters));
  const auto baselineExclusions = together(originalExclusions, withoutOwned(together(
    readList(source, "tun", "route-exclude-address"),
    strings(currentTun.value("route-exclude-address", J::array()))), priorCidrs, originalExclusions));
  J result = {{"version", 1}, {"instanceId",text(settings,"instanceId")},
    {"baselineFilters", baselineFilters}, {"baselineExclusions", baselineExclusions},
    {"ownedDomains", priorDomains}, {"ownedCidrs", priorCidrs}};
  writeJson(file, result);
  return result;
}

static LiveSyncResult syncLiveConfiguration(const J& settings, const fs::path& data,
    const std::vector<std::string>& domains, const std::vector<std::string>& cidrs,
    const J& observedConfig, bool removing, bool force, LiveSyncCache& cache,
    const RpcOptions& configurationOptions = {}, bool flushDns = true) {
  auto reads=configurationOptions;reads.ioTimeoutMs=6000;reads.connectTimeoutMs=6000;reads.diagnostic=nullptr;
  const auto sourcePath = runtimeConfigPath();
  const auto fileStamp = stamp(sourcePath);
  const auto fileBytes = fs::file_size(sourcePath);
  const auto ownershipPath = data / L"live-ownership.json";
  std::uint64_t ownershipStamp=0,ownershipBytes=0;
  if(fs::is_regular_file(ownershipPath)){ownershipStamp=stamp(ownershipPath);ownershipBytes=fs::file_size(ownershipPath);}
  // Only reuse a previously verified result. The caller has just read the live
  // controller, and every metadata/input/core change falls through to full
  // ownership, source, concurrency and post-write verification below.
  if(!force&&!removing&&cache.initialized&&fileStamp&&ownershipStamp&&cache.source==sourcePath&&
     cache.sourceStamp==fileStamp&&cache.sourceBytes==fileBytes&&cache.ownershipStamp==ownershipStamp&&cache.ownershipBytes==ownershipBytes&&
     cache.serverPID==controllerPipeServerPID&&cache.domains==domains&&cache.cidrs==cidrs&&observedConfig.contains("tun")&&observedConfig["tun"].is_object()){
    const auto&observedTun=observedConfig["tun"];
    if(observedTun.contains("enable")&&observedTun["enable"].is_boolean()&&observedTun["enable"]==cache.enabled&&
       observedTun.contains("route-exclude-address")&&observedTun["route-exclude-address"].is_array()){
      const auto&values=observedTun["route-exclude-address"];bool same=values.size()==cache.verifiedExclusions.size();
      for(size_t i=0;same&&i<values.size();++i)same=values[i].is_string()&&values[i].get_ref<const std::string&>()==cache.verifiedExclusions[i];
      if(same)return {};
    }
  }
  const auto source = readFile(sourcePath);
  if(stamp(sourcePath)!=fileStamp||fs::file_size(sourcePath)!=fileBytes)throw std::runtime_error("Runtime configuration edited while reading; retrying next cycle");
  requireBlacklist(source);
  auto config = rpc("/configs", "GET", nullptr, reads);
  if (!config.contains("tun") || !config["tun"].is_object() ||
      !config["tun"].contains("enable") || !config["tun"]["enable"].is_boolean())
    throw std::runtime_error("Mihomo /configs has no boolean tun.enable");
  const auto currentTun = config["tun"];
  const bool enabled = currentTun["enable"].get<bool>();
  J ownership;
  ownership = captureLiveOwnership(settings, data, sourcePath, source, currentTun);
  const auto priorOwnership = ownership;
  const auto ownedDomains = together(strings(ownership["ownedDomains"]), domains);
  const auto ownedCidrs = together(strings(ownership["ownedCidrs"]), cidrs);
  const auto filters = together(withoutOwned(readList(source, "dns", "fake-ip-filter"),
    ownedDomains, strings(ownership["baselineFilters"])), removing ? std::vector<std::string>{} : domains);
  const auto exclusions = together(withoutOwned(together(
      readList(source, "tun", "route-exclude-address"),
      strings(currentTun.value("route-exclude-address", J::array()))),
    ownedCidrs, strings(ownership["baselineExclusions"])), removing ? std::vector<std::string>{} : cidrs);

  // Save ownership before the first API write so rollback can always remove it.
  ownership["ownedDomains"] = ownedDomains;
  ownership["ownedCidrs"] = ownedCidrs;
  ownership["instanceId"] = text(settings,"instanceId");
  ownership["runtimeConfigPath"] = utf8(sourcePath.wstring());
  if (ownership != priorOwnership) {
    if(readJson(ownershipPath)!=priorOwnership)throw std::runtime_error("Live ownership changed concurrently before configuration update");
    writeJson(ownershipPath, ownership);
  }
  const bool needsDNS = force || !cache.initialized || cache.source != sourcePath ||
    cache.sourceStamp != fileStamp || cache.sourceBytes != fileBytes || cache.serverPID != controllerPipeServerPID || cache.domains != domains;
  LiveSyncResult result;
  auto verifiedExclusions=strings(currentTun.value("route-exclude-address",J::array()));
  auto assertUnchanged = [&] {
    if (readFile(sourcePath) != source)
      throw std::runtime_error("Runtime configuration changed concurrently; retrying next cycle");
    auto actual = rpc("/configs", "GET", nullptr, reads).value("tun", J::object());
    if (!actual.contains("enable") || actual["enable"] != enabled)
      throw std::runtime_error("TUN state changed concurrently; retrying next cycle");
  };
  if (needsDNS) {
    auto payload = patchList(source, "dns", "fake-ip-filter", filters);
    payload = patchList(payload, "tun", "route-exclude-address", exclusions);
    payload = patchTunEnabled(payload, enabled);
    // Relative providers and SSH key aliases are unchanged and still resolved
    // under the same core home directory.  No SAFE_PATHS change is needed.
    assertUnchanged();
    rpc("/configs", "PUT", {{"payload", payload}}, configurationOptions);
    result.dnsReloaded = true;
  } else if (unique(strings(currentTun.value("route-exclude-address", J::array())), true) !=
             unique(exclusions, true)) {
    // enable is not optional in mihomo's PATCH schema.  Omitting it disables TUN.
    assertUnchanged();
    rpc("/configs", "PATCH", {{"tun", {{"enable", enabled}, {"route-exclude-address", exclusions}}}}, configurationOptions);
    result.tunUpdated = true;
  }
  if (result.dnsReloaded || result.tunUpdated) {
    auto actual = rpc("/configs", "GET", nullptr, reads).value("tun", J::object());
    if (!actual.contains("enable") || actual["enable"] != enabled ||
        unique(strings(actual.value("route-exclude-address", J::array())), true) != unique(exclusions, true))
      throw std::runtime_error("Mihomo did not apply the expected TUN exclusion list");
    verifiedExclusions=strings(actual.value("route-exclude-address",J::array()));
  }
  if (result.dnsReloaded && flushDns) {
    try { rpc("/cache/dns/flush", "POST"); } catch (...) {}
    // Steam must not reconnect using an old fake-IP cached by Windows.
    // Isolated API fixtures disable this without changing normal installation.
    if (settings.value("flushSystemDns", true)) {
      auto dll = LoadLibraryW(L"dnsapi.dll");
      if (dll) {
        auto flush = reinterpret_cast<BOOL(WINAPI*)()>(GetProcAddress(dll, "DnsFlushResolverCache"));
        if (flush) flush();
        FreeLibrary(dll);
      }
    }
  }
  auto savedOwnershipStamp=stamp(ownershipPath),savedOwnershipBytes=fs::file_size(ownershipPath);
  if(readJson(ownershipPath)!=ownership||stamp(ownershipPath)!=savedOwnershipStamp||fs::file_size(ownershipPath)!=savedOwnershipBytes)
    throw std::runtime_error("Live ownership changed during configuration verification");
  cache.source=sourcePath;cache.sourceStamp=fileStamp;cache.sourceBytes=fileBytes;cache.serverPID=controllerPipeServerPID;
  cache.domains=domains;cache.cidrs=cidrs;cache.verifiedExclusions=std::move(verifiedExclusions);cache.enabled=enabled;
  cache.ownershipStamp=savedOwnershipStamp;cache.ownershipBytes=savedOwnershipBytes;cache.initialized=true;
  return result;
}

static J liveInputs(const fs::path& data) {
  auto manifest = readJson(data / L"manifest.json");
  if (!fs::exists(data / L"state.json")) return manifest;
  auto state = readJson(data / L"state.json");
  auto domains = strings(state.value("seedDomains", J::array()));
  auto learned = state.value("learnedDomains", J::object());
  for (auto i = learned.begin(); i != learned.end(); ++i) domains.push_back(i.key());
  auto activeCidrs=state.value("managedCidrs",manifest["cidrs"]);
  auto domainHistory=together(together(strings(manifest.value("domains",J::array())),domains),strings(state.value("managedDomainsHistory",J::array())));
  auto cidrHistory=together(together(strings(manifest.value("cidrs",J::array())),strings(activeCidrs)),strings(state.value("managedCidrsHistory",J::array())));
  return {{"domains", unique(domains)}, {"cidrs", activeCidrs},{"historicalDomains",domainHistory},{"historicalCidrs",cidrHistory}};
}

static J snapshotLiveConfiguration(const J& settings) {
  configureController(settings);
  auto controller = readController();
  auto source = readFile(runtimeConfigPath());
  requireBlacklist(source);
  auto tun = controller["configs"].value("tun", J::object());
  if (!tun.contains("enable") || !tun["enable"].is_boolean())
    throw std::runtime_error("Mihomo TUN API is incompatible");
  auto inputs = liveInputs(pathOf(text(settings, "work")));
  return {{"version", 1}, {"settings", settings},
    {"filters", readList(source, "dns", "fake-ip-filter")},
    {"exclusions", strings(tun.value("route-exclude-address", J::array()))},
    {"managedDomains", inputs["domains"]}, {"managedCidrs", inputs["cidrs"]},
    {"capturedAt", iso()}};
}

static void restoreLiveConfiguration(const J& snapshot,const RpcOptions& configurationOptions = {},bool flushDns = true) {
  if (number(snapshot, "version") != 1) throw std::runtime_error("Unsupported live snapshot");
  const auto settings = snapshot.at("settings");
  configureController(settings);
  auto reads=configurationOptions;reads.ioTimeoutMs=6000;reads.connectTimeoutMs=6000;reads.diagnostic=nullptr;
  auto controller = readController(reads);
  auto sourcePath = runtimeConfigPath();
  auto source = readFile(sourcePath);
  requireBlacklist(source);
  auto tun = controller["configs"].value("tun", J::object());
  if (!tun.contains("enable") || !tun["enable"].is_boolean())
    throw std::runtime_error("Mihomo TUN API is incompatible");
  const bool enabled = tun["enable"].get<bool>();
  const auto filters = together(withoutOwned(readList(source, "dns", "fake-ip-filter"),
    strings(snapshot["managedDomains"]), strings(snapshot["filters"])), strings(snapshot["filters"]));
  const auto exclusions = together(withoutOwned(together(readList(source, "tun", "route-exclude-address"),
    strings(tun.value("route-exclude-address", J::array()))), strings(snapshot["managedCidrs"]),
    strings(snapshot["exclusions"])), strings(snapshot["exclusions"]));
  auto payload = patchTunEnabled(patchList(patchList(source, "dns", "fake-ip-filter", filters),
    "tun", "route-exclude-address", exclusions), enabled);
  if (readFile(sourcePath) != source || rpc("/configs", "GET", nullptr, reads).value("tun", J::object()).value("enable", !enabled) != enabled)
    throw std::runtime_error("Configuration changed while restoring upgrade snapshot");
  rpc("/configs", "PUT", {{"payload", payload}}, configurationOptions);
  auto actual = rpc("/configs", "GET", nullptr, reads).value("tun", J::object());
  if (actual.value("enable", !enabled) != enabled ||
      unique(strings(actual.value("route-exclude-address", J::array())), true) != unique(exclusions, true))
    throw std::runtime_error("Upgrade live snapshot could not be verified");
  if(flushDns)try { rpc("/cache/dns/flush", "POST"); } catch (...) {}
  if (flushDns&&settings.value("flushSystemDns", true)) {
    auto dll = LoadLibraryW(L"dnsapi.dll");
    if (dll) {
      auto flush = reinterpret_cast<BOOL(WINAPI*)()>(GetProcAddress(dll, "DnsFlushResolverCache"));
      if (flush) flush();
      FreeLibrary(dll);
    }
  }
}
