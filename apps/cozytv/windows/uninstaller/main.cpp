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
const wchar_t kCompanyDirectory[] = L"app.cozytv";
const wchar_t kCozyDataDirectory[] = L"CozyTV";
const wchar_t kLogName[] = L"cozytv-uninstall.log";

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

std::wstring AppDataDirectory() {
  std::wstring value = EnvValue(L"APPDATA");
  if (!value.empty()) return FullPath(value);
  return FullPath(KnownFolder(FOLDERID_RoamingAppData));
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
  swprintf_s(prefix, L"%04d-%02d-%02d %02d:%02d:%02d ", now.wYear, now.wMonth,
             now.wDay, now.wHour, now.wMinute, now.wSecond);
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
  const ULONGLONG deadline = GetTickCount64() +
                              static_cast<ULONGLONG>(seconds) * 1000ULL;
  while (GetTickCount64() < deadline) {
    if (!IsProcessRunning(exeName)) return true;
    Sleep(250);
  }
  return !IsProcessRunning(exeName);
}

void CollectLinks(const std::wstring& directory,
                  std::vector<std::wstring>& links, int depth) {
  if (directory.empty() || depth > 4) return;
  WIN32_FIND_DATAW entry{};
  HANDLE find = FindFirstFileW(JoinPath(directory, L"*").c_str(), &entry);
  if (find == INVALID_HANDLE_VALUE) return;
  do {
    if (wcscmp(entry.cFileName, L".") == 0 ||
        wcscmp(entry.cFileName, L"..") == 0) {
      continue;
    }
    const std::wstring path = JoinPath(directory, entry.cFileName);
    if ((entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      if ((entry.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0) {
        CollectLinks(path, links, depth + 1);
      }
      continue;
    }
    const std::wstring name = entry.cFileName;
    if (name.size() >= 4 &&
        EqualsIgnoreCase(name.substr(name.size() - 4), L".lnk")) {
      links.push_back(path);
    }
  } while (FindNextFileW(find, &entry));
  FindClose(find);
}

void RemoveShortcutsFor(const std::wstring& exePath) {
  std::vector<std::wstring> links;
  CollectLinks(KnownFolder(FOLDERID_Desktop), links, 0);
  CollectLinks(KnownFolder(FOLDERID_PublicDesktop), links, 0);
  CollectLinks(KnownFolder(FOLDERID_StartMenu), links, 0);
  CollectLinks(KnownFolder(FOLDERID_CommonStartMenu), links, 0);
  if (links.empty()) return;
  const std::wstring target = Lower(FullPath(exePath));
  const HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  if (FAILED(init)) return;
  for (const auto& linkPath : links) {
    IShellLinkW* shellLink = nullptr;
    if (FAILED(CoCreateInstance(CLSID_ShellLink, nullptr,
                                CLSCTX_INPROC_SERVER, IID_IShellLinkW,
                                reinterpret_cast<void**>(&shellLink))) ||
        shellLink == nullptr) {
      continue;
    }
    IPersistFile* persist = nullptr;
    if (SUCCEEDED(shellLink->QueryInterface(
            IID_IPersistFile, reinterpret_cast<void**>(&persist))) &&
        persist != nullptr) {
      if (SUCCEEDED(persist->Load(linkPath.c_str(), STGM_READ))) {
        wchar_t resolved[32768];
        if (SUCCEEDED(shellLink->GetPath(resolved, 32768, nullptr, 0))) {
          if (resolved[0] != L'\0' && Lower(FullPath(resolved)) == target) {
            if (DeleteFileW(linkPath.c_str())) {
              WriteLog(L"已删除快捷方式：" + linkPath);
            }
          }
        }
      }
      persist->Release();
    }
    shellLink->Release();
  }
  CoUninitialize();
}

void CleanupTemp(const std::wstring& selfPath, const std::wstring& logPath) {
  const std::wstring temp = TempDirectory();
  if (temp.empty()) return;
  std::vector<std::wstring> targets;
  WIN32_FIND_DATAW entry{};
  HANDLE find = FindFirstFileW(JoinPath(temp, L"*").c_str(), &entry);
  if (find == INVALID_HANDLE_VALUE) return;
  do {
    if (wcscmp(entry.cFileName, L".") == 0 ||
        wcscmp(entry.cFileName, L"..") == 0) {
      continue;
    }
    const std::wstring name = entry.cFileName;
    const std::wstring full = JoinPath(temp, name);
    if (EqualsIgnoreCase(full, selfPath) ||
        EqualsIgnoreCase(full, logPath)) {
      continue;
    }
    bool match = _wcsnicmp(name.c_str(), L"cozytv-", 7) == 0;
    if (!match && name.size() > 7 &&
        _wcsnicmp(name.c_str(), L"cozytv.", 7) == 0) {
      const std::wstring lower = Lower(name);
      if (lower.rfind(L"cozytv.quark.temp", 0) == 0 &&
          lower.size() >= 5 &&
          lower.compare(lower.size() - 5, 5, L".lock") == 0) {
        match = true;
      }
    }
    if (match) targets.push_back(full);
  } while (FindNextFileW(find, &entry));
  FindClose(find);
  for (const auto& target : targets) {
    if (!RemoveTree(target)) WriteLog(L"临时残留未能删除：" + target);
  }
}

void ScheduleSelfDelete(const std::wstring& selfPath) {
  const std::wstring systemRoot = EnvValue(L"SystemRoot");
  const std::wstring cmd = systemRoot.empty()
                               ? std::wstring(L"cmd.exe")
                               : JoinPath(systemRoot, L"System32\\cmd.exe");
  std::wstring commandLine = L"\"" + cmd +
                             L"\" /d /c ping -n 2 127.0.0.1 >nul & del /f /q \"" +
                             selfPath + L"\"";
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
  wchar_t name[64];
  swprintf_s(name, L"cozytv-uninstall-%lu.exe",
             static_cast<unsigned long>(GetCurrentProcessId()));
  workerPath = JoinPath(temp, name);
  DeleteFileW(workerPath.c_str());
  return CopyFileW(selfPath.c_str(), workerPath.c_str(), FALSE) != 0;
}

std::wstring RemainingText(const std::wstring& installDir,
                           const std::wstring& dataDir) {
  std::wstring left;
  if (IsDirectory(installDir)) left += L"\n" + installDir;
  if (!dataDir.empty() && IsDirectory(dataDir)) {
    left += L"\n" + dataDir;
  }
  return left;
}

int RunWorker(const std::wstring& rawInstallDir, bool silent) {
  const std::wstring selfPath = FullPath(ModulePath());
  const std::wstring log = LogPath();
  WriteLog(L"开始卸载");
  const std::wstring installDir = FullPath(rawInstallDir);
  if (installDir.empty()) {
    ShowMessage(L"安装目录为空，已取消卸载。\n日志：" + log, silent,
                MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  if (IsDriveRoot(installDir) || IsForbiddenLocation(installDir)) {
    ShowMessage(L"安装目录位于系统关键位置，已取消卸载：\n" + installDir, silent,
                MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  const std::wstring exe = JoinPath(installDir, kCozyExecutable);
  if (!IsFile(exe)) {
    ShowMessage(L"安装目录中没有 CozyTV.exe，已取消卸载：\n" + installDir,
                silent, MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  if (!IsDirectory(JoinPath(installDir, L"data"))) {
    ShowMessage(
        L"安装目录缺少 data 子目录，不像完整的 CozyTV 安装，已取消卸载：\n" +
            installDir,
        silent, MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  if (!IsFile(JoinPath(installDir, kUninstallerName))) {
    ShowMessage(L"安装目录中找不到 uninstall.exe，已取消卸载：\n" + installDir,
                silent, MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  if (!HasProductName(exe, L"CozyTV")) {
    ShowMessage(L"CozyTV.exe 的产品名不是 CozyTV，已取消卸载。", silent,
                MB_OK | MB_ICONERROR);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  if (!WaitForExit(kCozyExecutable, 30)) {
    ShowMessage(L"CozyTV 仍在运行，请先关闭应用，然后重新运行卸载。", silent,
                MB_OK | MB_ICONWARNING);
    ScheduleSelfDelete(selfPath);
    return 1;
  }
  WriteLog(L"CozyTV 已退出，开始删除文件");
  RemoveShortcutsFor(exe);

  bool ok = true;
  if (!RemoveTree(installDir)) {
    WriteLog(L"安装目录未能删除：" + installDir);
    ok = false;
  }

  const std::wstring appData = AppDataDirectory();
  std::wstring companyDir;
  std::wstring dataDir;
  if (!appData.empty()) {
    companyDir = JoinPath(appData, kCompanyDirectory);
    dataDir = JoinPath(companyDir, kCozyDataDirectory);
    if (IsDirectory(dataDir)) {
      const bool expectedLocation =
          EqualsIgnoreCase(LeafName(dataDir), kCozyDataDirectory) &&
          EqualsIgnoreCase(ParentPath(dataDir), companyDir) &&
          EqualsIgnoreCase(LeafName(companyDir), kCompanyDirectory) &&
          EqualsIgnoreCase(ParentPath(companyDir), appData) &&
          !IsForbiddenLocation(dataDir);
      if (expectedLocation) {
        if (!RemoveTree(dataDir)) {
          WriteLog(L"数据目录未能删除：" + dataDir);
          ok = false;
        } else {
          RemoveDirectoryW(companyDir.c_str());
        }
      } else {
        WriteLog(L"数据目录位置不符合预期，跳过：" + dataDir);
      }
    }
  }

  CleanupTemp(selfPath, log);

  if (ok && IsDirectory(installDir)) ok = false;
  if (ok && !dataDir.empty() && IsDirectory(dataDir)) ok = false;

  if (ok) {
    DeleteFileW(log.c_str());
    if (!silent) {
      MessageBoxW(nullptr, L"CozyTV 及其全部数据已卸载。", L"CozyTV",
                  MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
    }
    ScheduleSelfDelete(selfPath);
    return 0;
  }

  const std::wstring message =
      L"卸载未完成，以下内容仍然存在：" +
      RemainingText(installDir, dataDir) +
      L"\n日志：" + log +
      L"\n\n若提示权限不足，请关闭本窗口后右键 uninstall.exe 选择「以管理员身份运行」，"
      L"或按提示手动删除以上路径。";
  ShowMessage(message, silent, MB_OK | MB_ICONERROR);
  ScheduleSelfDelete(selfPath);
  return 1;
}

int RunOriginal(const std::wstring& rawInstallDir, bool silent) {
  const std::wstring selfPath = FullPath(ModulePath());
  const std::wstring installDir = rawInstallDir.empty()
                                      ? ParentPath(selfPath)
                                      : FullPath(rawInstallDir);
  if (!silent) {
    const int answer = MessageBoxW(
        nullptr,
        L"将删除 CozyTV 程序目录，以及保存在本机的设置、观看历史、搜索历史和网盘账号令牌，"
        L"并移除指向 CozyTV 的桌面和开始菜单快捷方式。此操作无法撤销。\n\n是否继续卸载？",
        L"卸载 CozyTV", MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2);
    if (answer != IDYES) return 0;
  }
  std::wstring workerPath;
  if (!CopySelfToTemp(selfPath, workerPath)) {
    ShowMessage(L"无法创建卸载程序副本，请手动删除安装目录与 "
                L"%APPDATA%\\app.cozytv\\CozyTV。",
                silent, MB_OK | MB_ICONERROR);
    return 1;
  }
  std::wstring commandLine = L"\"" + workerPath +
                             L"\" --worker --install-dir \"" + installDir +
                             L"\"";
  if (silent) commandLine += L" --silent";
  std::vector<wchar_t> writable(commandLine.begin(), commandLine.end());
  writable.push_back(L'\0');
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process{};
  if (!CreateProcessW(workerPath.c_str(), writable.data(), nullptr, nullptr,
                      FALSE, 0, nullptr, nullptr, &startup, &process)) {
    DeleteFileW(workerPath.c_str());
    ShowMessage(L"无法启动卸载程序，请手动删除安装目录与 "
                L"%APPDATA%\\app.cozytv\\CozyTV。",
                silent, MB_OK | MB_ICONERROR);
    return 1;
  }
  CloseHandle(process.hThread);
  CloseHandle(process.hProcess);
  return 0;
}

}  // namespace

int APIENTRY wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR command,
                      int show) {
  int argc = 0;
  LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  bool worker = false;
  bool silent = false;
  std::wstring installDir;
  if (argv != nullptr) {
    for (int i = 1; i < argc; ++i) {
      if (_wcsicmp(argv[i], L"--worker") == 0) {
        worker = true;
      } else if (_wcsicmp(argv[i], L"--silent") == 0) {
        silent = true;
      } else if (_wcsicmp(argv[i], L"--install-dir") == 0 && i + 1 < argc) {
        installDir = argv[++i];
      }
    }
    LocalFree(argv);
  }
  return worker ? RunWorker(installDir, silent)
                : RunOriginal(installDir, silent);
}