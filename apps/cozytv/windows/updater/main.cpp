#include <windows.h>
#include <knownfolders.h>
#include <objbase.h>
#include <shellapi.h>
#include <shlobj.h>
#include <tlhelp32.h>
#include <winver.h>

#include <cstdio>
#include <cwchar>
#include <cwctype>
#include <string>
#include <vector>

namespace {

const wchar_t kCozyExecutable[] = L"CozyTV.exe";
const wchar_t kUninstallerName[] = L"uninstall.exe";
const wchar_t kUpdaterName[] = L"updater.exe";
const wchar_t kLogName[] = L"cozytv-update.log";

struct Options {
  bool applyUpdate = false;
  bool worker = false;
  bool noRelaunch = false;
  bool silent = false;
  bool wait = false;
  DWORD pid = 0;
  std::wstring installDir;
  std::wstring staging;
  std::wstring version;
};

std::wstring Lower(std::wstring value) {
  for (auto& ch : value) {
    ch = static_cast<wchar_t>(towlower(ch));
  }
  return value;
}

bool EqualsIgnoreCase(const std::wstring& a, const std::wstring& b) {
  return _wcsicmp(a.c_str(), b.c_str()) == 0;
}

std::wstring FullPath(const std::wstring& input) {
  if (input.empty()) return {};
  DWORD needed = GetFullPathNameW(input.c_str(), 0, nullptr, nullptr);
  if (needed == 0) return input;
  std::wstring buffer(needed, L'\0');
  DWORD written =
      GetFullPathNameW(input.c_str(), needed, buffer.data(), nullptr);
  if (written == 0 || written >= needed) return input;
  buffer.resize(written);
  // Expand 8.3 short names (for example RUNNER~1) so paths from different
  // APIs compare consistently.
  const DWORD longNeeded = GetLongPathNameW(buffer.c_str(), nullptr, 0);
  if (longNeeded > 0) {
    std::wstring longBuffer(longNeeded, L'\0');
    const DWORD longWritten =
        GetLongPathNameW(buffer.c_str(), longBuffer.data(), longNeeded);
    if (longWritten > 0 && longWritten < longNeeded) {
      longBuffer.resize(longWritten);
      buffer = longBuffer;
    }
  }
  while (buffer.size() > 1 &&
         (buffer.back() == L'\\' || buffer.back() == L'/')) {
    if (buffer.size() == 3 && buffer[1] == L':') break;
    buffer.pop_back();
  }
  return buffer;
}

std::wstring JoinPath(const std::wstring& base, const std::wstring& leaf) {
  if (base.empty()) return leaf;
  if (base.back() == L'\\' || base.back() == L'/') return base + leaf;
  return base + L"\\" + leaf;
}

std::wstring LeafName(const std::wstring& path) {
  const size_t pos = path.find_last_of(L"\\/");
  return pos == std::wstring::npos ? path : path.substr(pos + 1);
}

std::wstring ParentPath(const std::wstring& path) {
  const size_t pos = path.find_last_of(L"\\/");
  if (pos == std::wstring::npos) return {};
  if (pos == 2 && path[1] == L':') return path.substr(0, 3);
  return path.substr(0, pos);
}

std::wstring ModulePath() {
  std::vector<wchar_t> buffer(1024);
  for (;;) {
    DWORD length = GetModuleFileNameW(
        nullptr, buffer.data(), static_cast<DWORD>(buffer.size()));
    if (length == 0) return {};
    if (length < static_cast<DWORD>(buffer.size())) {
      return std::wstring(buffer.data(), length);
    }
    buffer.resize(buffer.size() * 2);
  }
}

std::wstring KnownFolder(const KNOWNFOLDERID& id) {
  PWSTR raw = nullptr;
  if (FAILED(SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, nullptr, &raw)) ||
      raw == nullptr) {
    return {};
  }
  std::wstring result(raw);
  CoTaskMemFree(raw);
  return result;
}

std::wstring EnvValue(const wchar_t* name) {
  DWORD needed = GetEnvironmentVariableW(name, nullptr, 0);
  if (needed == 0) return {};
  std::wstring value(needed, L'\0');
  DWORD written = GetEnvironmentVariableW(name, value.data(), needed);
  if (written == 0 || written >= needed) return {};
  value.resize(written);
  return value;
}

std::wstring TempDirectory() {
  wchar_t buffer[MAX_PATH];
  DWORD length = GetTempPathW(MAX_PATH, buffer);
  if (length == 0 || length >= MAX_PATH) return {};
  return FullPath(std::wstring(buffer, length));
}

std::wstring LogPath() {
  const std::wstring temp = TempDirectory();
  return temp.empty() ? std::wstring() : JoinPath(temp, kLogName);
}

void WriteLog(const std::wstring& message) {
  const std::wstring log = LogPath();
  if (log.empty()) return;
  HANDLE file = CreateFileW(log.c_str(), FILE_APPEND_DATA,
                            FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                            OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  SYSTEMTIME now{};
  GetLocalTime(&now);
  wchar_t prefix[64];
  swprintf_s(prefix, L"%04d-%02d-%02d %02d:%02d:%02d ", now.wYear,
             now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond);
  const std::wstring line = std::wstring(prefix) + message + L"\r\n";
  const int bytes = WideCharToMultiByte(
      CP_UTF8, 0, line.c_str(), static_cast<int>(line.size()), nullptr, 0,
      nullptr, nullptr);
  if (bytes > 0) {
    std::string utf8(static_cast<size_t>(bytes), '\0');
    WideCharToMultiByte(CP_UTF8, 0, line.c_str(),
                        static_cast<int>(line.size()), utf8.data(), bytes,
                        nullptr, nullptr);
    DWORD written = 0;
    WriteFile(file, utf8.data(), static_cast<DWORD>(utf8.size()), &written,
              nullptr);
  }
  CloseHandle(file);
}

void ShowMessage(const std::wstring& text, bool silent, UINT flags) {
  WriteLog(text);
  if (silent) return;
  MessageBoxW(nullptr, text.c_str(), L"CozyTV", flags | MB_SETFOREGROUND);
}

bool IsDirectory(const std::wstring& path) {
  const DWORD attrs = GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

bool IsFile(const std::wstring& path) {
  const DWORD attrs = GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

bool IsReparsePoint(const std::wstring& path) {
  const DWORD attrs = GetFileAttributesW(path.c_str());
  return attrs != INVALID_FILE_ATTRIBUTES &&
         (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
}

bool IsDriveRoot(const std::wstring& path) {
  return path.size() == 3 && path[1] == L':' &&
         (path[2] == L'\\' || path[2] == L'/');
}

bool IsForbiddenLocation(const std::wstring& rawPath) {
  const std::wstring path = Lower(FullPath(rawPath));
  if (path.empty()) return true;
  if (IsDriveRoot(FullPath(rawPath))) return true;
  std::vector<std::wstring> protectedPaths = {
      EnvValue(L"WINDIR"),
      EnvValue(L"ProgramFiles"),
      EnvValue(L"ProgramFiles(x86)"),
      EnvValue(L"ProgramData"),
      EnvValue(L"APPDATA"),
      EnvValue(L"LOCALAPPDATA"),
      EnvValue(L"USERPROFILE"),
      KnownFolder(FOLDERID_Desktop),
      KnownFolder(FOLDERID_PublicDesktop),
      KnownFolder(FOLDERID_Documents),
      KnownFolder(FOLDERID_Profile),
      KnownFolder(FOLDERID_RoamingAppData),
      KnownFolder(FOLDERID_LocalAppData),
      KnownFolder(FOLDERID_ProgramFiles),
      KnownFolder(FOLDERID_ProgramFilesX86),
  };
  for (const auto& candidate : protectedPaths) {
    if (candidate.empty()) continue;
    const std::wstring normalized = Lower(FullPath(candidate));
    if (!normalized.empty() && normalized == path) return true;
  }
  const std::wstring windows = Lower(FullPath(EnvValue(L"WINDIR")));
  if (!windows.empty() && path.size() > windows.size() &&
      path.compare(0, windows.size(), windows) == 0 &&
      path[windows.size()] == L'\\') {
    return true;
  }
  return false;
}

bool IsWithin(const std::wstring& path, const std::wstring& parent) {
  const std::wstring child = Lower(FullPath(path));
  const std::wstring base = Lower(FullPath(parent));
  if (child.empty() || base.empty() || child.size() <= base.size()) {
    return false;
  }
  if (child.compare(0, base.size(), base) != 0) return false;
  return child[base.size()] == L'\\';
}

bool HasProductName(const std::wstring& exePath, const wchar_t* expected) {
  DWORD dummy = 0;
  const DWORD size = GetFileVersionInfoSizeW(exePath.c_str(), &dummy);
  if (size == 0) return false;
  std::vector<BYTE> data(size);
  if (!GetFileVersionInfoW(exePath.c_str(), 0, size, data.data())) return false;
  struct Translation {
    WORD language;
    WORD codePage;
  };
  Translation* translations = nullptr;
  UINT translationBytes = 0;
  if (!VerQueryValueW(data.data(), L"\\VarFileInfo\\Translation",
                      reinterpret_cast<LPVOID*>(&translations),
                      &translationBytes) ||
      translationBytes < sizeof(Translation) || translations == nullptr) {
    return false;
  }
  const size_t count = translationBytes / sizeof(Translation);
  const std::wstring needle = Lower(expected);
  for (size_t i = 0; i < count; ++i) {
    wchar_t query[128];
    swprintf_s(query, L"\\StringFileInfo\\%04x%04x\\ProductName",
               translations[i].language, translations[i].codePage);
    wchar_t* value = nullptr;
    UINT valueChars = 0;
    if (!VerQueryValueW(data.data(), query,
                        reinterpret_cast<LPVOID*>(&value), &valueChars) ||
        value == nullptr || valueChars == 0) {
      continue;
    }
    std::wstring product(value, valueChars);
    while (!product.empty() && product.back() == L'\0') product.pop_back();
    if (Lower(product).find(needle) != std::wstring::npos) return true;
  }
  return false;
}

bool ParseVersion(const std::wstring& text, int& major, int& minor,
                  int& patch) {
  std::wstring value = text;
  if (!value.empty() && (value[0] == L'v' || value[0] == L'V')) {
    value.erase(0, 1);
  }
  int parts[3] = {0, 0, 0};
  size_t index = 0;
  for (int part = 0; part < 3; ++part) {
    if (index >= value.size()) return false;
    int number = 0;
    size_t digits = 0;
    while (index < value.size() && value[index] >= L'0' &&
           value[index] <= L'9') {
      if (digits >= 5) return false;
      number = number * 10 + static_cast<int>(value[index] - L'0');
      ++index;
      ++digits;
    }
    if (digits == 0) return false;
    parts[part] = number;
    if (part < 2) {
      if (index >= value.size() || value[index] != L'.') return false;
      ++index;
    }
  }
  if (index != value.size()) return false;
  major = parts[0];
  minor = parts[1];
  patch = parts[2];
  return true;
}

bool MatchesProductVersion(const std::wstring& exePath,
                           const std::wstring& expected) {
  int major = 0;
  int minor = 0;
  int patch = 0;
  if (!ParseVersion(expected, major, minor, patch)) return false;
  DWORD dummy = 0;
  const DWORD size = GetFileVersionInfoSizeW(exePath.c_str(), &dummy);
  if (size == 0) return false;
  std::vector<BYTE> data(size);
  if (!GetFileVersionInfoW(exePath.c_str(), 0, size, data.data())) return false;
  VS_FIXEDFILEINFO* info = nullptr;
  UINT infoBytes = 0;
  if (!VerQueryValueW(data.data(), L"\\", reinterpret_cast<LPVOID*>(&info),
                      &infoBytes) ||
      info == nullptr || infoBytes < sizeof(VS_FIXEDFILEINFO) ||
      info->dwSignature != 0xFEEF04BDU) {
    return false;
  }
  const int fileMajor = static_cast<int>(HIWORD(info->dwProductVersionMS));
  const int fileMinor = static_cast<int>(LOWORD(info->dwProductVersionMS));
  const int filePatch = static_cast<int>(HIWORD(info->dwProductVersionLS));
  return fileMajor == major && fileMinor == minor && filePatch == patch;
}

bool RemoveTreeOnce(const std::wstring& path) {
  const DWORD attrs = GetFileAttributesW(path.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES) return true;
  if ((attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      return RemoveDirectoryW(path.c_str()) != 0 ||
             GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES;
    }
    SetFileAttributesW(path.c_str(), FILE_ATTRIBUTE_NORMAL);
    return DeleteFileW(path.c_str()) != 0 ||
           GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES;
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    SetFileAttributesW(path.c_str(), FILE_ATTRIBUTE_NORMAL);
    return DeleteFileW(path.c_str()) != 0 ||
           GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES;
  }
  bool ok = true;
  WIN32_FIND_DATAW entry{};
  HANDLE find = FindFirstFileW(JoinPath(path, L"*").c_str(), &entry);
  if (find != INVALID_HANDLE_VALUE) {
    do {
      if (wcscmp(entry.cFileName, L".") == 0 ||
          wcscmp(entry.cFileName, L"..") == 0) {
        continue;
      }
      if (!RemoveTreeOnce(JoinPath(path, entry.cFileName))) ok = false;
    } while (FindNextFileW(find, &entry));
    FindClose(find);
  } else {
    const DWORD error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) {
      ok = false;
    }
  }
  if (ok) {
    SetFileAttributesW(path.c_str(), FILE_ATTRIBUTE_NORMAL);
    if (!RemoveDirectoryW(path.c_str()) &&
        GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES) {
      ok = false;
    }
  }
  return ok;
}

bool RemoveTree(const std::wstring& path) {
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (RemoveTreeOnce(path)) return true;
    if (GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return true;
    Sleep(1000);
  }
  return false;
}

bool CopyTree(const std::wstring& source, const std::wstring& destination) {
  const DWORD sourceAttrs = GetFileAttributesW(source.c_str());
  if (sourceAttrs == INVALID_FILE_ATTRIBUTES ||
      (sourceAttrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    return false;
  }
  if ((sourceAttrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    if (!CreateDirectoryW(destination.c_str(), nullptr) &&
        GetLastError() != ERROR_ALREADY_EXISTS) {
      return false;
    }
    WIN32_FIND_DATAW entry{};
    HANDLE find = FindFirstFileW(JoinPath(source, L"*").c_str(), &entry);
    if (find == INVALID_HANDLE_VALUE) {
      const DWORD error = GetLastError();
      return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
    }
    bool ok = true;
    do {
      if (wcscmp(entry.cFileName, L".") == 0 ||
          wcscmp(entry.cFileName, L"..") == 0) {
        continue;
      }
      if (!CopyTree(JoinPath(source, entry.cFileName),
                    JoinPath(destination, entry.cFileName))) {
        ok = false;
        break;
      }
    } while (FindNextFileW(find, &entry));
    FindClose(find);
    return ok;
  }
  if (IsDirectory(destination)) return false;
  if (GetFileAttributesW(destination.c_str()) != INVALID_FILE_ATTRIBUTES) {
    SetFileAttributesW(destination.c_str(), FILE_ATTRIBUTE_NORMAL);
  }
  return CopyFileW(source.c_str(), destination.c_str(), FALSE) != 0;
}

bool SyncTree(const std::wstring& source, const std::wstring& destination) {
  const DWORD sourceAttrs = GetFileAttributesW(source.c_str());
  if (sourceAttrs == INVALID_FILE_ATTRIBUTES ||
      (sourceAttrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    return false;
  }
  if ((sourceAttrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    const DWORD destAttrs = GetFileAttributesW(destination.c_str());
    if (destAttrs != INVALID_FILE_ATTRIBUTES &&
        ((destAttrs & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
         (destAttrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0)) {
      if (!RemoveTree(destination)) return false;
    }
    if (!IsDirectory(destination) &&
        !CreateDirectoryW(destination.c_str(), nullptr) &&
        GetLastError() != ERROR_ALREADY_EXISTS) {
      return false;
    }
    WIN32_FIND_DATAW entry{};
    HANDLE find = FindFirstFileW(JoinPath(source, L"*").c_str(), &entry);
    if (find == INVALID_HANDLE_VALUE) {
      const DWORD error = GetLastError();
      return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
    }
    bool ok = true;
    do {
      if (wcscmp(entry.cFileName, L".") == 0 ||
          wcscmp(entry.cFileName, L"..") == 0) {
        continue;
      }
      if (!SyncTree(JoinPath(source, entry.cFileName),
                    JoinPath(destination, entry.cFileName))) {
        ok = false;
        break;
      }
    } while (FindNextFileW(find, &entry));
    FindClose(find);
    return ok;
  }
  if (IsDirectory(destination) || IsReparsePoint(destination)) {
    if (!RemoveTree(destination)) return false;
  }
  if (GetFileAttributesW(destination.c_str()) != INVALID_FILE_ATTRIBUTES) {
    SetFileAttributesW(destination.c_str(), FILE_ATTRIBUTE_NORMAL);
  }
  return CopyFileW(source.c_str(), destination.c_str(), FALSE) != 0;
}

bool RemoveExtraneous(const std::wstring& source,
                      const std::wstring& destination) {
  if (!IsDirectory(destination) || IsReparsePoint(destination)) return false;
  WIN32_FIND_DATAW entry{};
  HANDLE find = FindFirstFileW(JoinPath(destination, L"*").c_str(), &entry);
  if (find == INVALID_HANDLE_VALUE) {
    const DWORD error = GetLastError();
    return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
  }
  std::vector<std::wstring> children;
  do {
    if (wcscmp(entry.cFileName, L".") == 0 ||
        wcscmp(entry.cFileName, L"..") == 0) {
      continue;
    }
    children.push_back(entry.cFileName);
  } while (FindNextFileW(find, &entry));
  FindClose(find);
  bool ok = true;
  for (const auto& name : children) {
    const std::wstring sourcePath = JoinPath(source, name);
    const std::wstring destinationPath = JoinPath(destination, name);
    if (GetFileAttributesW(sourcePath.c_str()) == INVALID_FILE_ATTRIBUTES) {
      if (!RemoveTree(destinationPath)) ok = false;
      continue;
    }
    if (IsReparsePoint(destinationPath)) {
      if (!RemoveTree(destinationPath)) ok = false;
      continue;
    }
    if (IsDirectory(destinationPath) && IsDirectory(sourcePath)) {
      if (!RemoveExtraneous(sourcePath, destinationPath)) ok = false;
    }
  }
  return ok;
}

bool ProbeWritable(const std::wstring& directory) {
  wchar_t name[80];
  swprintf_s(name, L"cozytv-update-probe-%lu.tmp",
             static_cast<unsigned long>(GetCurrentProcessId()));
  const std::wstring probe = JoinPath(directory, name);
  HANDLE file = CreateFileW(probe.c_str(), GENERIC_WRITE, 0, nullptr,
                            CREATE_ALWAYS, FILE_ATTRIBUTE_TEMPORARY, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  CloseHandle(file);
  return DeleteFileW(probe.c_str()) != 0 ||
         GetFileAttributesW(probe.c_str()) == INVALID_FILE_ATTRIBUTES;
}

bool IsProcessRunning(const wchar_t* exeName) {
  HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snapshot == INVALID_HANDLE_VALUE) return false;
  PROCESSENTRY32W entry{};
  entry.dwSize = sizeof(entry);
  bool found = false;
  if (Process32FirstW(snapshot, &entry)) {
    do {
      if (_wcsicmp(entry.szExeFile, exeName) == 0) {
        found = true;
        break;
      }
    } while (Process32NextW(snapshot, &entry));
  }
  CloseHandle(snapshot);
  return found;
}

bool WaitForExit(const wchar_t* exeName, DWORD seconds) {
  const ULONGLONG deadline =
      GetTickCount64() + static_cast<ULONGLONG>(seconds) * 1000ULL;
  while (GetTickCount64() < deadline) {
    if (!IsProcessRunning(exeName)) return true;
    Sleep(250);
  }
  return !IsProcessRunning(exeName);
}

bool WaitForPid(DWORD pid, DWORD seconds) {
  if (pid == 0) return true;
  HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, pid);
  if (process == nullptr) {
    return GetLastError() != ERROR_ACCESS_DENIED;
  }
  const DWORD result = WaitForSingleObject(process, seconds * 1000UL);
  CloseHandle(process);
  return result == WAIT_OBJECT_0 || result == WAIT_FAILED;
}

bool IsValidStagingPath(const std::wstring& staging,
                        std::wstring& jobDirectory) {
  const std::wstring temp = TempDirectory();
  const std::wstring full = FullPath(staging);
  if (temp.empty() || full.empty()) return false;
  if (!EqualsIgnoreCase(LeafName(full), L"staging")) return false;
  const std::wstring parent = ParentPath(full);
  if (!EqualsIgnoreCase(ParentPath(parent), temp)) return false;
  const std::wstring job = LeafName(parent);
  if (job.size() <= 14 || _wcsnicmp(job.c_str(), L"cozytv-update-", 14) != 0) {
    return false;
  }
  jobDirectory = parent;
  return true;
}

bool ValidateStaging(const std::wstring& staging,
                     const std::wstring& version) {
  if (!IsDirectory(staging)) return false;
  for (const wchar_t* name :
       {kCozyExecutable, kUninstallerName, kUpdaterName}) {
    if (!IsFile(JoinPath(staging, name))) return false;
  }
  const std::wstring data = JoinPath(staging, L"data");
  if (!IsDirectory(data)) return false;
  for (const wchar_t* name : {L"app.so", L"icudtl.dat"}) {
    if (!IsFile(JoinPath(data, name))) return false;
  }
  if (!IsDirectory(JoinPath(data, L"flutter_assets"))) return false;
  const std::wstring exe = JoinPath(staging, kCozyExecutable);
  return HasProductName(exe, L"CozyTV") &&
         MatchesProductVersion(exe, version);
}

bool ValidateInstall(const std::wstring& installDir) {
  if (!IsDirectory(installDir)) return false;
  if (!IsFile(JoinPath(installDir, kCozyExecutable)) ||
      !IsFile(JoinPath(installDir, kUninstallerName)) ||
      !IsDirectory(JoinPath(installDir, L"data"))) {
    return false;
  }
  return HasProductName(JoinPath(installDir, kCozyExecutable), L"CozyTV");
}

void RefreshShellIcon(const std::wstring& installDir) {
  const std::wstring exe = JoinPath(installDir, kCozyExecutable);
  SHChangeNotify(SHCNE_UPDATEITEM, SHCNF_PATHW, exe.c_str(), nullptr);
  SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nullptr, nullptr);
}

bool LaunchInstalledApp(const std::wstring& installDir) {
  const std::wstring exe = JoinPath(installDir, kCozyExecutable);
  if (!IsFile(exe)) return false;
  std::wstring commandLine = L"\"" + exe + L"\"";
  std::vector<wchar_t> writable(commandLine.begin(), commandLine.end());
  writable.push_back(L'\0');
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (!CreateProcessW(exe.c_str(), writable.data(), nullptr, nullptr, FALSE, 0,
                      nullptr, installDir.c_str(), &startup, &process)) {
    return false;
  }
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
  return true;
}

void ScheduleSelfDelete(const std::wstring& selfPath) {
  const std::wstring systemRoot = EnvValue(L"SystemRoot");
  const std::wstring cmd = systemRoot.empty()
                               ? std::wstring(L"cmd.exe")
                               : JoinPath(systemRoot, L"System32\\cmd.exe");
  std::wstring commandLine =
      L"\"" + cmd +
      L"\" /d /c ping -n 2 127.0.0.1 >nul & del /f /q \"" + selfPath + L"\"";
  std::vector<wchar_t> writable(commandLine.begin(), commandLine.end());
  writable.push_back(L'\0');
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (CreateProcessW(cmd.c_str(), writable.data(), nullptr, nullptr, FALSE,
                     CREATE_NO_WINDOW, nullptr, nullptr, &startup, &process)) {
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    return;
  }
  MoveFileExW(selfPath.c_str(), nullptr, MOVEFILE_DELAY_UNTIL_REBOOT);
}

bool CopySelfToTemp(const std::wstring& selfPath, std::wstring& workerPath) {
  const std::wstring temp = TempDirectory();
  if (temp.empty()) return false;
  wchar_t name[80];
  swprintf_s(name, L"cozytv-update-worker-%lu.exe",
             static_cast<unsigned long>(GetCurrentProcessId()));
  workerPath = JoinPath(temp, name);
  DeleteFileW(workerPath.c_str());
  return CopyFileW(selfPath.c_str(), workerPath.c_str(), FALSE) != 0;
}

int RunWorker(const Options& options) {
  const std::wstring selfPath = FullPath(ModulePath());
  const std::wstring log = LogPath();
  const bool quiet = options.silent || options.noRelaunch;
  WriteLog(L"开始更新");
  std::wstring jobDir;
  bool jobKnown = false;
  const auto failBeforeChange = [&](const std::wstring& message) {
    if (jobKnown && !jobDir.empty()) RemoveTree(jobDir);
    ShowMessage(message + L"\n日志：" + log, quiet, MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  };
  const std::wstring installDir = FullPath(options.installDir);
  if (installDir.empty() || IsDriveRoot(installDir) ||
      IsForbiddenLocation(installDir)) {
    return failBeforeChange(L"程序目录无效或位于系统关键位置，已取消更新。");
  }
  if (!IsValidStagingPath(options.staging, jobDir)) {
    return failBeforeChange(L"临时安装目录位置不符合预期，已取消更新。");
  }
  jobKnown = true;
  const std::wstring stagingDir = JoinPath(jobDir, L"staging");
  if (EqualsIgnoreCase(installDir, jobDir) ||
      IsWithin(installDir, jobDir) || IsWithin(jobDir, installDir)) {
    return failBeforeChange(L"临时安装目录与程序目录重叠，已取消更新。");
  }
  if (!ValidateInstall(installDir)) {
    return failBeforeChange(L"程序目录不像完整的 CozyTV 安装，已取消更新：\n" +
                            installDir);
  }
  if (!ValidateStaging(stagingDir, options.version)) {
    return failBeforeChange(L"更新包内容不完整或版本不匹配，已取消更新。");
  }
  if (!WaitForPid(options.pid, 30)) {
    return failBeforeChange(L"CozyTV 未能在规定时间内退出，已取消更新。");
  }
  if (!WaitForExit(kCozyExecutable, 10)) {
    return failBeforeChange(L"仍有其他 CozyTV 窗口在运行，请全部关闭后重新更新。");
  }
  if (!ProbeWritable(installDir)) {
    return failBeforeChange(
        L"程序目录不可写，请把 CozyTV 移到有写入权限的文件夹，或以管理员身份运行。\n"
        L"程序目录：" + installDir);
  }
  WriteLog(L"CozyTV 已退出，开始备份");
  const std::wstring backupDir = JoinPath(jobDir, L"backup");
  if (!CreateDirectoryW(backupDir.c_str(), nullptr) ||
      !CopyTree(installDir, backupDir)) {
    RemoveTree(jobDir);
    return failBeforeChange(L"备份旧版本失败，未修改程序目录。");
  }
  WriteLog(L"开始替换程序文件");
  bool applied = SyncTree(stagingDir, installDir) &&
                 RemoveExtraneous(stagingDir, installDir) &&
                 ValidateStaging(installDir, options.version);
  if (!applied) {
    WriteLog(L"替换失败，开始恢复旧版本");
    const bool restored = RemoveTree(installDir) &&
                          CopyTree(backupDir, installDir) &&
                          ValidateInstall(installDir);
    if (!restored) {
      ShowMessage(
          L"更新失败，且旧版本恢复未完成。\n请手动重新解压发行包。\n"
          L"备份目录：" + backupDir + L"\n日志：" + log,
          quiet, MB_OK | MB_ICONERROR);
      ScheduleSelfDelete(selfPath);
      return 1;
    }
    RemoveTree(jobDir);
    ShowMessage(L"更新失败，已恢复旧版本。\n日志：" + log, quiet,
                MB_OK | MB_ICONERROR);
    if (!options.noRelaunch) LaunchInstalledApp(installDir);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  RefreshShellIcon(installDir);
  if (!RemoveTree(jobDir)) {
    WriteLog(L"临时更新目录未能完全清理：" + jobDir);
  }
  bool relaunched = true;
  if (!options.noRelaunch) {
    relaunched = LaunchInstalledApp(installDir);
    if (!relaunched) {
      ShowMessage(
          L"更新已完成，但未能自动启动。请手动运行：\n" +
              JoinPath(installDir, kCozyExecutable) + L"\n日志：" + log,
          quiet, MB_OK | MB_ICONWARNING);
    }
  }
  WriteLog(L"更新完成");
  if (relaunched && log.size() > 0) DeleteFileW(log.c_str());
  ScheduleSelfDelete(selfPath);
  return 0;
}

int RunOriginal(const Options& options) {
  const std::wstring selfPath = FullPath(ModulePath());
  const bool quiet = options.silent || options.noRelaunch;
  if (!options.applyUpdate) {
    ShowMessage(
        L"此程序由 CozyTV 在应用内更新时自动调用，用于下载完成后的文件替换与重启。",
        quiet, MB_OK | MB_ICONINFORMATION);
    return 0;
  }
  if (options.installDir.empty() || options.staging.empty() ||
      options.version.empty()) {
    ShowMessage(L"更新程序缺少必要参数，已取消更新。", quiet,
                MB_OK | MB_ICONERROR);
    return 1;
  }
  std::wstring workerPath;
  if (!CopySelfToTemp(selfPath, workerPath)) {
    ShowMessage(L"无法创建更新辅助进程，请重试或手动下载新版 ZIP。", quiet,
                MB_OK | MB_ICONERROR);
    return 1;
  }
  std::wstring commandLine =
      L"\"" + workerPath + L"\" --worker --install-dir \"" +
      FullPath(options.installDir) + L"\" --staging \"" +
      FullPath(options.staging) + L"\" --pid " +
      std::to_wstring(options.pid) + L" --version \"" + options.version + L"\"";
  if (options.noRelaunch) commandLine += L" --no-relaunch";
  if (options.silent) commandLine += L" --silent";
  std::vector<wchar_t> writable(commandLine.begin(), commandLine.end());
  writable.push_back(L'\0');
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (!CreateProcessW(workerPath.c_str(), writable.data(), nullptr, nullptr,
                      FALSE, 0, nullptr, nullptr, &startup, &process)) {
    DeleteFileW(workerPath.c_str());
    ShowMessage(L"无法启动更新辅助进程，请重试或手动下载新版 ZIP。", quiet,
                MB_OK | MB_ICONERROR);
    return 1;
  }
  CloseHandle(process.hThread);
  int exitCode = 0;
  if (options.wait) {
    WaitForSingleObject(process.hProcess, INFINITE);
    DWORD code = 0;
    if (GetExitCodeProcess(process.hProcess, &code)) {
      exitCode = static_cast<int>(code);
    }
  }
  CloseHandle(process.hProcess);
  return exitCode;
}

void ParseOptions(int argc, LPWSTR* argv, Options& options) {
  if (argv == nullptr) return;
  for (int i = 1; i < argc; ++i) {
    if (_wcsicmp(argv[i], L"--apply-update") == 0) {
      options.applyUpdate = true;
    } else if (_wcsicmp(argv[i], L"--worker") == 0) {
      options.worker = true;
    } else if (_wcsicmp(argv[i], L"--no-relaunch") == 0) {
      options.noRelaunch = true;
    } else if (_wcsicmp(argv[i], L"--silent") == 0) {
      options.silent = true;
    } else if (_wcsicmp(argv[i], L"--wait") == 0) {
      options.wait = true;
    } else if (_wcsicmp(argv[i], L"--install-dir") == 0 && i + 1 < argc) {
      options.installDir = argv[++i];
    } else if (_wcsicmp(argv[i], L"--staging") == 0 && i + 1 < argc) {
      options.staging = argv[++i];
    } else if (_wcsicmp(argv[i], L"--version") == 0 && i + 1 < argc) {
      options.version = argv[++i];
    } else if (_wcsicmp(argv[i], L"--pid") == 0 && i + 1 < argc) {
      options.pid = wcstoul(argv[++i], nullptr, 10);
    }
  }
}

}  // namespace

int APIENTRY wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR command,
                      int show) {
  Options options;
  int argc = 0;
  LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (argv != nullptr) {
    ParseOptions(argc, argv, options);
    LocalFree(argv);
  }
  return options.worker ? RunWorker(options) : RunOriginal(options);
}