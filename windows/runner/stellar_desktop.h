#ifndef RUNNER_STELLAR_DESKTOP_H_
#define RUNNER_STELLAR_DESKTOP_H_

#include <windows.h>
#include <string>

namespace stellar {
constexpr UINT kTray = WM_APP + 32;
constexpr UINT kOpen = WM_APP + 33;
constexpr UINT kExit = WM_APP + 34;
constexpr UINT kToast = WM_APP + 35;
constexpr wchar_t kPrimary[] = L"IWorks.StellarECC.PrimaryWindow";

// Keep the database and relay owned by one instance in this logon session.
class Instance {
 public:
  Instance();
  ~Instance();
  bool RedirectIfRunning(bool background);
  Instance(const Instance&) = delete;
  Instance& operator=(const Instance&) = delete;
 private:
  HANDLE mutex_ = nullptr;
  bool primary_ = false;
};

bool StartsAtLogin();
bool SetStartsAtLogin(bool enable);

class Tray {
 public:
  void Attach(HWND window);
  void Detach();
  void Menu();
  bool Balloon(const std::wstring& title, const std::wstring& body, bool call);
  void ClearBalloon();
  bool IsCallBalloon() const { return call_balloon_; }
 private:
  HWND window_ = nullptr;
  bool added_ = false;
  bool call_balloon_ = false;
};
}  // namespace stellar
#endif
