#include "stellar_desktop.h"

#include <shellapi.h>
#include <strsafe.h>
#include "resource.h"

namespace stellar {
namespace {
constexpr wchar_t kRun[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kEntry[] = L"Stellar";

BOOL CALLBACK FindPrimary(HWND window, LPARAM output) {
  if (!GetPropW(window, kPrimary)) return TRUE;
  *reinterpret_cast<HWND*>(output) = window;
  return FALSE;
}

std::wstring StartupCommand() {
  wchar_t path[MAX_PATH] = {};
  DWORD len = GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (!len || len >= MAX_PATH) return {};
  const std::wstring command = L"\"" + std::wstring(path, len) + L"\" --startup";
  return command.size() < MAX_PATH ? command : std::wstring();
}

NOTIFYICONDATAW Icon(HWND window) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = 1;
  return data;
}

struct MenuLabels {
  const wchar_t* open;
  const wchar_t* exit;
};
MenuLabels Labels() {
  switch (PRIMARYLANGID(GetUserDefaultUILanguage())) {
    case LANG_MACEDONIAN: return {L"Отвори Stellar", L"Излез"};
    case LANG_ALBANIAN: return {L"Hap Stellar", L"Dil"};
    case LANG_RUSSIAN: return {L"Открыть Stellar", L"Выход"};
    default: return {L"Open Stellar", L"Exit"};
  }
}
}  // namespace

Instance::Instance() {
  mutex_ = CreateMutexW(nullptr, TRUE, L"Local\\IWorks.StellarECC.Desktop");
  primary_ = mutex_ && GetLastError() != ERROR_ALREADY_EXISTS;
}

Instance::~Instance() {
  if (primary_) ReleaseMutex(mutex_);
  if (mutex_) CloseHandle(mutex_);
}

bool Instance::RedirectIfRunning(bool background) {
  if (primary_) return false;
  if (!mutex_) return true;
  // The first process might still be creating its Flutter window.
  for (int i = 0; i < 120; ++i) {
    HWND window = nullptr;
    EnumWindows(FindPrimary, reinterpret_cast<LPARAM>(&window));
    if (window) {
      if (!background) {
        DWORD pid = 0;
        GetWindowThreadProcessId(window, &pid);
        if (pid) AllowSetForegroundWindow(pid);
        PostMessageW(window, kOpen, 0, 0);
      }
      return true;
    }
    const auto wait = WaitForSingleObject(mutex_, 50);
    if (wait == WAIT_OBJECT_0 || wait == WAIT_ABANDONED) {
      primary_ = true;
      return false;
    }
  }
  return true;
}

bool StartsAtLogin() {
  const auto expected = StartupCommand();
  wchar_t current[MAX_PATH] = {};
  DWORD size = sizeof(current);
  return !expected.empty() &&
      RegGetValueW(HKEY_CURRENT_USER, kRun, kEntry, RRF_RT_REG_SZ, nullptr,
                   current, &size) == ERROR_SUCCESS &&
      _wcsicmp(current, expected.c_str()) == 0;
}

bool SetStartsAtLogin(bool enable) {
  const auto command = StartupCommand();
  if (command.empty()) return false;
  if (StartsAtLogin() == enable) return true;
  if (enable) {
    DWORD size = 0;
    const auto status = RegGetValueW(HKEY_CURRENT_USER, kRun, kEntry,
                                     RRF_RT_ANY, nullptr, nullptr, &size);
    if (status != ERROR_FILE_NOT_FOUND && status != ERROR_PATH_NOT_FOUND) {
      return false;  // Never overwrite a different application's entry.
    }
    if (RegSetKeyValueW(HKEY_CURRENT_USER, kRun, kEntry, REG_SZ, command.c_str(),
            static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) != ERROR_SUCCESS) {
      return false;
    }
  } else if (RegDeleteKeyValueW(HKEY_CURRENT_USER, kRun, kEntry) != ERROR_SUCCESS) {
    return false;
  }
  return StartsAtLogin() == enable;
}

void Tray::Attach(HWND window) {
  window_ = window;
  auto data = Icon(window_);
  data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
  data.uCallbackMessage = kTray;
  data.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  if (!data.hIcon) data.hIcon = LoadIconW(nullptr, IDI_APPLICATION);
  StringCchCopyW(data.szTip, ARRAYSIZE(data.szTip), L"Stellar");
  added_ = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  if (added_) {
    data.uVersion = NOTIFYICON_VERSION_4;
    Shell_NotifyIconW(NIM_SETVERSION, &data);
  }
}

void Tray::Detach() {
  if (added_) {
    auto data = Icon(window_);
    Shell_NotifyIconW(NIM_DELETE, &data);
  }
  added_ = false;
  window_ = nullptr;
  call_balloon_ = false;
}

void Tray::Menu() {
  const auto labels = Labels();
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  AppendMenuW(menu, MF_STRING, kOpen, labels.open);
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kExit, labels.exit);
  SetMenuDefaultItem(menu, kOpen, FALSE);
  POINT point{};
  GetCursorPos(&point);
  SetForegroundWindow(window_);
  int command = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
                               point.x, point.y, 0, window_, nullptr);
  DestroyMenu(menu);
  PostMessageW(window_, WM_NULL, 0, 0);
  if (command == static_cast<int>(kOpen) || command == static_cast<int>(kExit)) {
    PostMessageW(window_, static_cast<UINT>(command), 0, 0);
  }
}

bool Tray::Balloon(const std::wstring& title, const std::wstring& body, bool call) {
  if (!added_ || (!call && call_balloon_)) return false;
  auto data = Icon(window_);
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_INFO | (call ? NIIF_NOSOUND : 0);
  StringCchCopyW(data.szInfoTitle, ARRAYSIZE(data.szInfoTitle), title.c_str());
  StringCchCopyW(data.szInfo, ARRAYSIZE(data.szInfo), body.c_str());
  if (!Shell_NotifyIconW(NIM_MODIFY, &data)) return false;
  call_balloon_ = call;
  return true;
}

void Tray::ClearBalloon() {
  if (!call_balloon_) return;
  call_balloon_ = false;
  if (!added_) return;
  auto data = Icon(window_);
  data.uFlags = NIF_INFO;
  Shell_NotifyIconW(NIM_MODIFY, &data);
}
}  // namespace stellar
