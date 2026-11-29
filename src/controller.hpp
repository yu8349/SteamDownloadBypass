#pragma once

// Included after rpc(). This helper never enables a TCP controller and never
// writes the service's private runtime configuration.
#include <sddl.h>
#include <wincrypt.h>
#include <shlobj.h>

static J controllerSettings;
static fs::path controllerBase;
static std::wstring controllerCachedPipe;

static std::string currentOwnerSid() {
  Handle token;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.h))
    throw std::runtime_error("Cannot read controller owner token: " + std::to_string(GetLastError()));
  DWORD bytes = 0;
  GetTokenInformation(token.h, TokenUser, nullptr, 0, &bytes);
  if (!bytes) throw std::runtime_error("Cannot size controller owner SID");
  std::vector<unsigned char> buffer(bytes);
  if (!GetTokenInformation(token.h, TokenUser, buffer.data(), bytes, &bytes))
    throw std::runtime_error("Cannot read controller owner SID: " + std::to_string(GetLastError()));
  LPWSTR sid = nullptr;
  if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(buffer.data())->User.Sid, &sid))
    throw std::runtime_error("Cannot format controller owner SID: " + std::to_string(GetLastError()));
  std::wstring value(sid);
  LocalFree(sid);
  return utf8(value);
}

static std::string currentOwnerKey() {
  static const std::string key = [] {
    auto sid = currentOwnerSid();
    struct Provider {
      HCRYPTPROV value = 0;
      ~Provider() { if (value) CryptReleaseContext(value, 0); }
    } provider;
    struct Hash {
      HCRYPTHASH value = 0;
      ~Hash() { if (value) CryptDestroyHash(value); }
    } hash;
    if (!CryptAcquireContextW(&provider.value, nullptr, nullptr, PROV_RSA_AES, CRYPT_VERIFYCONTEXT | CRYPT_SILENT) ||
        !CryptCreateHash(provider.value, CALG_SHA_256, 0, 0, &hash.value) ||
        !CryptHashData(hash.value, reinterpret_cast<const BYTE*>(sid.data()), static_cast<DWORD>(sid.size()), 0))
      throw std::runtime_error("Cannot derive controller owner key: " + std::to_string(GetLastError()));
    std::array<BYTE, 32> digest{};
    DWORD bytes = static_cast<DWORD>(digest.size());
    if (!CryptGetHashParam(hash.value, HP_HASHVAL, digest.data(), &bytes, 0) || bytes != digest.size())
      throw std::runtime_error("Cannot finish controller owner key: " + std::to_string(GetLastError()));
    const char* hex = "0123456789abcdef";
    std::string result;
    result.reserve(64);
    for (auto b : digest) { result += hex[b >> 4]; result += hex[b & 15]; }
    return result;
  }();
  return key;
}

// Both a pipe basename and the local \\.\pipe\ form are accepted. Nothing
// resembling a remote host or another device namespace is accepted.
static std::wstring normalizedControllerPipe(std::string value, const std::string& owner) {
  value = trim(value);
  const std::string prefix = "\\\\.\\pipe\\";
  if (lower(value).rfind(prefix, 0) == 0) value.erase(0, prefix.size());
  static const std::regex localName("[A-Za-z0-9._-]+");
  if (value.empty() || value.size() > 180 ||
      !std::regex_match(value, localName))
    throw std::runtime_error("Invalid local Mihomo pipe name");
  value = lower(value);
  std::smatch match;
  static const std::regex scoped("^verge-mihomo-(production|development|sidecar-release|sidecar-dev)-([a-f0-9]{64})$");
  if (std::regex_match(value, match, scoped) && match[2].str() != owner)
    throw std::runtime_error("Mihomo pipe belongs to a different Windows account");
  return wide(value);
}

static std::optional<std::string> declaredControllerPipe(const fs::path& path) {
  if (!fs::exists(path)) return {};
  std::istringstream input(readFile(path));
  std::string line;
  while (std::getline(input, line)) {
    const std::string label = "external-controller-pipe:";
    if (line.rfind(label, 0) != 0) continue;
    auto value = trim(line.substr(label.size()));
    if (value.empty() || value == "null" || value == "~" || value[0] == '#') return {};
    if (value[0] == '\"') {
      // JSON-compatible double-quoted YAML is emitted by supported versions.
      auto end = value.find_last_of('\"');
      if (!end) throw std::runtime_error("Invalid quoted controller pipe in Clash configuration");
      return J::parse(value.substr(0, end + 1)).get<std::string>();
    }
    if (value[0] == '\'') {
      auto end = value.find_last_of('\'');
      if (!end) throw std::runtime_error("Invalid quoted controller pipe in Clash configuration");
      value = value.substr(1, end - 1);
      size_t offset = 0;
      while ((offset = value.find("''", offset)) != std::string::npos) { value.replace(offset, 2, "'"); ++offset; }
      return value;
    }
    auto comment = value.find(" #");
    if (comment != std::string::npos) value.resize(comment);
    return trim(value);
  }
  return {};
}

static void configureController(const J& settings) {
  auto owner = text(settings, "ownerSid");
  if (!owner.empty() && owner != currentOwnerSid())
    throw std::runtime_error("Controller settings belong to a different Windows account");
  controllerBase = pathOf(text(settings, "base"));
  if (controllerBase.empty() || !controllerBase.is_absolute())
    throw std::runtime_error("An absolute Clash configuration directory is required");
  controllerSettings = settings;
  controllerCachedPipe.clear();
  auto configured = trim(text(settings, "pipeName", "auto"));
  if (!configured.empty() && lower(configured) != "auto")
    normalizedControllerPipe(configured, currentOwnerKey());
}

static std::vector<std::wstring> controllerCandidates() {
  auto owner = currentOwnerKey();
  auto configured = trim(text(controllerSettings, "pipeName", "auto"));
  std::wstring chosen;
  if (!configured.empty() && lower(configured) != "auto") chosen = normalizedControllerPipe(configured, owner);
  // Legacy installers wrote the old default as though it were explicit. Treat
  // only that legacy value as automatic; real custom pipes remain exclusive.
  if (!chosen.empty() && chosen != L"verge-mihomo") return {chosen};
  std::vector<std::wstring> out;
  auto add = [&](const std::string& value) {
    auto name = normalizedControllerPipe(value, owner);
    if (std::find(out.begin(), out.end(), name) == out.end()) out.push_back(name);
  };
  const bool development = ends(lower(utf8(controllerBase.filename().wstring())), ".dev");
  add(std::string("verge-mihomo-") + (development ? "development-" : "production-") + owner);
  add(std::string("verge-mihomo-sidecar-") + (development ? "dev-" : "release-") + owner);
  for (auto file : {L"clash-verge.yaml", L"config.yaml"})
    if (auto declared = declaredControllerPipe(controllerBase / file)) add(*declared);
  add("verge-mihomo");
  return out;
}

static J readController(const RpcOptions& options = {}) {
  std::string errors;
  auto probe = [&]() -> J {
    auto version = rpc("/version", "GET", nullptr, options);
    if (!version.is_object() || text(version, "version").empty())
      throw std::runtime_error("Controller /version returned an invalid object");
    auto configs = rpc("/configs", "GET", nullptr, options);
    if (!configs.is_object()) throw std::runtime_error("Controller /configs returned an invalid object");
    auto connections = rpc("/connections", "GET", nullptr, options);
    if (!connections.is_object() || !connections.contains("connections"))
      throw std::runtime_error("Controller /connections returned an invalid object");
    // Mihomo serializes its nil Go slice as null when there are no connections.
    if (connections["connections"].is_null()) connections["connections"] = J::array();
    if (!connections["connections"].is_array())
      throw std::runtime_error("Controller /connections returned an invalid connection list");
    return {{"configs", std::move(configs)}, {"connections", std::move(connections)}, {"version", std::move(version)}};
  };
  const auto previous = controllerCachedPipe;
  if (!previous.empty()) {
    selectedPipe = previous;
    try {
      return probe();
    } catch (const std::exception& error) {
      errors = utf8(previous) + ": " + error.what();
    }
  }
  controllerCachedPipe.clear();
  for (auto& candidate : controllerCandidates()) {
    if (candidate == previous) continue;
    selectedPipe = candidate;
    try {
      auto result = probe();
      controllerCachedPipe = candidate;
      return result;
    } catch (const std::exception& error) {
      if (!errors.empty()) errors += "; ";
      errors += utf8(candidate) + ": " + error.what();
    }
  }
  throw std::runtime_error("No usable local Mihomo controller. " + errors);
}

static void rejectControllerReparsePath(const fs::path& path) {
  auto cursor = path;
  while (!cursor.empty()) {
    auto attributes = GetFileAttributesW(cursor.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES)
      throw std::runtime_error("Cannot read active Mihomo configuration path: " + std::to_string(GetLastError()));
    if (attributes & FILE_ATTRIBUTE_REPARSE_POINT)
      throw std::runtime_error("Active Mihomo configuration path crosses a link or directory junction");
    auto parent = cursor.parent_path();
    if (parent == cursor) break;
    cursor = std::move(parent);
  }
}

static fs::path runtimeConfigPath() {
  auto owner = currentOwnerKey();
  const auto production = wide("verge-mihomo-production-" + owner);
  const auto development = wide("verge-mihomo-development-" + owner);
  fs::path result;
  if (selectedPipe == production || selectedPipe == development) {
    wchar_t common[MAX_PATH]{};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr, SHGFP_TYPE_CURRENT, common)))
      throw std::runtime_error("Cannot locate the Windows ProgramData directory");
    result = fs::path(common) / (selectedPipe == production ? L"clash-verge-service" : L"clash-verge-service-dev") /
      L"users" / wide(owner) / L"runtime" / L"config.yaml";
  } else {
    result = controllerBase / L"clash-verge.yaml";
  }
  rejectControllerReparsePath(result);
  if (!fs::is_regular_file(result)) throw std::runtime_error("Active Mihomo configuration is not a regular file");
  return result;
}

static J ensureControllerForRequest(const J& request) {
  J settings;
  auto data = text(request, "dataRoot");
  if (!data.empty()) settings = readJson(pathOf(data) / L"settings.json");
  else settings = {{"base", text(request,"base")}, {"pipeName",text(request,"pipeName","auto")}};
  if (!text(request,"base").empty() && fs::weakly_canonical(pathOf(text(settings,"base"))) != fs::weakly_canonical(pathOf(text(request,"base"))))
    throw std::runtime_error("Controller request and installation profile do not match");
  // A selected pipe captured by the worker is preferred, while account scope
  // and discovery still remain independently checked by configureController.
  if (!text(request,"pipeName").empty()) settings["pipeName"]=text(request,"pipeName");
  configureController(settings);
  return readController();
}

#ifdef SDB_TEST_BUILD
static void controllerSelfTest() {
  const std::string owner(64, 'a'), other(64, 'b');
  if (normalizedControllerPipe("\\\\.\\pipe\\verge-mihomo", owner) != L"verge-mihomo")
    throw std::runtime_error("Local controller path normalization failed");
  if (normalizedControllerPipe("verge-mihomo-production-" + owner, owner) != wide("verge-mihomo-production-" + owner))
    throw std::runtime_error("Current-account controller was rejected");
  for (auto value : std::vector<std::string>{"\\\\remote\\pipe\\verge-mihomo", "verge-mihomo/../other", "verge-mihomo-production-" + other}) {
    bool refused = false;
    try { normalizedControllerPipe(value, owner); } catch (...) { refused = true; }
    if (!refused) throw std::runtime_error("Unsafe or foreign-account controller accepted");
  }
}
#endif
