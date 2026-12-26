// Windows-only smoke test. No live identity, remote peer or media is used.
#include "../runner/stellar_toast.h"
#include "../runner/stellar_desktop.h"

#include <cassert>
#include <cstdio>
#include <shobjidl.h>
#include <shlobj.h>
#include <propkey.h>
#include <propvarutil.h>
#include <wrl/client.h>

// Mirror the installer's Start-menu identity on this disposable test VM.
// A loose executable with no AUMID shortcut can get ERROR_NOT_FOUND.
std::wstring InstallTestShortcut() {
  using Microsoft::WRL::ComPtr;
  wchar_t programs[MAX_PATH]{};
  wchar_t executable[MAX_PATH]{};
  assert(SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_PROGRAMS | CSIDL_FLAG_CREATE,
                                  nullptr, 0, programs)));
  assert(GetModuleFileNameW(nullptr, executable, MAX_PATH));
  const auto path = std::wstring(programs) + L"\\Stellar toast test.lnk";
  assert(GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES);
  ComPtr<IShellLinkW> shortcut;
  assert(SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                    IID_PPV_ARGS(&shortcut))));
  assert(SUCCEEDED(shortcut->SetPath(executable)));
  ComPtr<IPropertyStore> properties;
  assert(SUCCEEDED(shortcut.As(&properties)));
  PROPVARIANT value{};
  assert(SUCCEEDED(InitPropVariantFromString(L"IWorks.StellarECC", &value)));
  assert(SUCCEEDED(properties->SetValue(PKEY_AppUserModel_ID, value)));
  PropVariantClear(&value);
  assert(SUCCEEDED(properties->Commit()));
  ComPtr<IPersistFile> file;
  assert(SUCCEEDED(shortcut.As(&file)));
  assert(SUCCEEDED(file->Save(path.c_str(), TRUE)));
  SHChangeNotify(SHCNE_CREATE, SHCNF_PATHW | SHCNF_FLUSH, path.c_str(), nullptr);
  return path;
}

int main() {
  // Only run on disposable CI runners. The app defaults to no login entry.
  wchar_t actions[8]{};
  if (!GetEnvironmentVariableW(L"GITHUB_ACTIONS", actions, 8) ||
      wcscmp(actions, L"true") != 0) return 2;
  assert(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
  const auto shortcut = InstallTestShortcut();
  Sleep(3000);
  assert(SUCCEEDED(SetCurrentProcessExplicitAppUserModelID(L"IWorks.StellarECC")));
  assert(!stellar::StartsAtLogin());
  assert(stellar::SetStartsAtLogin(true));
  assert(stellar::StartsAtLogin());
  assert(stellar::SetStartsAtLogin(false));
  assert(!stellar::StartsAtLogin());
  std::puts("PASS opt-in and opt-out at login");
  HWND window = CreateWindowExW(0, L"STATIC", L"Stellar test", 0, 0, 0, 0, 0,
                                nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  if (!window) return 1;
  stellar::Tray tray;
  tray.Attach(window);
  const bool shell = FindWindowW(L"Shell_TrayWnd", nullptr) != nullptr;
  const bool messageBalloon = tray.Balloon(L"Stellar", L"Notification", false);
  const bool callBalloon = tray.Balloon(L"Stellar", L"Call", true);
  std::printf("Explorer tray=%d fallback message=%d call=%d\n",
      shell ? 1 : 0, messageBalloon ? 1 : 0, callBalloon ? 1 : 0);
  if (shell) assert(messageBalloon && callBalloon);
  if (callBalloon) {
    assert(tray.IsCallBalloon());
    assert(!tray.Balloon(L"Stellar", L"Notification", false));
    tray.ClearBalloon();
    assert(!tray.IsCallBalloon());
  }
  tray.Detach();
  std::function<void(const std::wstring&)> stale;
  {
    StellarToast alerts(window);
    const bool message = alerts.Message(L"Stellar", L"Message <test> & notification");
    const bool call = alerts.Call(L"first", L"Stellar", L"Voice call", L"Yes", L"No");
    std::printf("Notification service accepted message=%d incoming=%d\n",
                message ? 1 : 0, call ? 1 : 0);
    if (shell) assert(message && call);
    stale = alerts.TestCallActivation();
    stale(L"answer");
    alerts.Call(L"next", L"Stellar", L"Video call", L"Answer", L"Decline");
    alerts.Stop(L"first");
    stale(L"reject");
    assert(alerts.TakeAction().first.empty());
    const auto activate = alerts.TestCallActivation();
    activate(L"other");
    assert(alerts.TakeAction().first.empty());
    activate(L"show");
    const auto shown = alerts.TakeAction();
    assert(shown.first == "show" && shown.second == L"next");
    activate(L"answer");
    activate(L"reject");
    const auto accepted = alerts.TakeAction();
    assert(accepted.first == "answer" && accepted.second == L"next");
    assert(alerts.TakeAction().first.empty());
    alerts.Call(L"third", L"Stellar", L"Voice", L"Answer", L"Decline");
    alerts.TestCallActivation()(L"reject");
    const auto declined = alerts.TakeAction();
    assert(declined.first == "reject" && declined.second == L"third");
    alerts.Call(L"last", L"Stellar", L"Voice", L"Answer", L"Decline");
    stale = alerts.TestCallActivation();
    alerts.Clear();
    stale(L"answer");
    assert(alerts.TakeAction().first.empty());
    MSG event{};
    assert(PeekMessageW(&event, window, WM_APP + 35, WM_APP + 35, PM_REMOVE));
    assert(!event.wParam && !event.lParam);
  }
  stale(L"answer");
  DestroyWindow(window);
  assert(DeleteFileW(shortcut.c_str()));
  CoUninitialize();
  std::puts("PASS native toast routing, duplicate and stale actions, shutdown");
  return 0;
}
