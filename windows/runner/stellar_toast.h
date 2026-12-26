#ifndef RUNNER_STELLAR_TOAST_H_
#define RUNNER_STELLAR_TOAST_H_

#include <windows.h>

#include <memory>
#include <string>
#include <utility>
#ifdef STELLAR_TOAST_TESTING
#include <functional>
#endif

// UI-thread owner. The window receives WM_APP + 35 with no external payload.
// TakeAction consumes a validated in-process activation, or an empty pair.
class StellarToast {
 public:
  explicit StellarToast(HWND window);
  ~StellarToast();
  StellarToast(const StellarToast&) = delete;
  StellarToast& operator=(const StellarToast&) = delete;

  bool Message(const std::wstring& title, const std::wstring& body);
  bool Call(const std::wstring& call_id, const std::wstring& title,
            const std::wstring& body, const std::wstring& answer,
            const std::wstring& decline);
  void Stop(const std::wstring& call_id);
  void Clear();
  std::pair<std::string, std::wstring> TakeAction();

#ifdef STELLAR_TOAST_TESTING
  std::function<void(const std::wstring&)> TestCallActivation() const;
#endif

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_STELLAR_TOAST_H_
