#include "flutter_window.h"

#include <shellapi.h>
#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "stellar_toast.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;

std::wstring Field(const Value* arguments, const char* name) {
  const auto* fields = arguments ? std::get_if<Map>(arguments) : nullptr;
  if (!fields) return {};
  const auto item = fields->find(Value(name));
  if (item == fields->end()) return {};
  const auto* input = std::get_if<std::string>(&item->second);
  if (!input || input->empty() || input->size() > 1024) return {};
  wchar_t output[1024]{};
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input->data(),
      static_cast<int>(input->size()), output, 1024);
  return std::wstring(output, size);
}

bool ValidId(const std::wstring& id) {
  return id.size() == 32 && id.find_first_not_of(L"0123456789abcdefABCDEF") ==
      std::wstring::npos;
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project, bool background)
    : project_(project), background_(background) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) return false;
  RECT frame = GetClientArea();
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) return false;
  RegisterPlugins(flutter_controller_->engine());
  SetPropW(GetHandle(), stellar::kPrimary, GetHandle());
  taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
  tray_.Attach(GetHandle());
  toast_ = std::make_unique<StellarToast>(GetHandle());
  window_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(),
      "ecc.stellar.app/windows_window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        const auto& method = call.method_name();
        if (method == "isFullScreen") {
          result->Success(Value(IsFullScreen()));
        } else if (method == "toggleFullScreen") {
          SetFullScreen(!IsFullScreen());
          result->Success(Value(IsFullScreen()));
        } else if (method == "isInTray") {
          result->Success(Value(background_));
        } else if (method == "getStartAtLogin") {
          result->Success(Value(stellar::StartsAtLogin()));
        } else if (method == "setStartAtLogin") {
          const auto* enabled = call.arguments()
              ? std::get_if<bool>(call.arguments()) : nullptr;
          if (enabled && stellar::SetStartsAtLogin(*enabled)) {
            result->Success(Value(stellar::StartsAtLogin()));
          } else {
            result->Error("STARTUP_FAILED", "Could not change the Windows login preference");
          }
        } else if (method == "notifyMessage") {
          const bool active = IsWindowVisible(GetHandle()) && !IsIconic(GetHandle()) &&
                              GetForegroundWindow() == GetHandle();
          const auto title = Field(call.arguments(), "title");
          const auto body = Field(call.arguments(), "body");
          result->Success(Value(!active && !body.empty() &&
              (toast_->Message(title, body) || tray_.Balloon(title, body, false))));
        } else if (method == "notifyCall") {
          const auto id = Field(call.arguments(), "callId");
          if (!ValidId(id) || call_id_ == id) {
            result->Success(Value(false));
            return;
          }
          StopCall(call_id_);
          call_id_ = id;
          const auto title = Field(call.arguments(), "title");
          const auto body = Field(call.arguments(), "body");
          const bool shown = toast_->Call(id, title, body,
              Field(call.arguments(), "answer"), Field(call.arguments(), "decline"));
          result->Success(Value(shown || tray_.Balloon(title, body, true)));
        } else if (method == "stopCall") {
          StopCall(Field(call.arguments(), "callId"));
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (!background_) Show();
  });
  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::StopCall(const std::wstring& id) {
  if (id.empty() || id != call_id_) return;
  toast_->Stop(id);
  tray_.ClearBalloon();
  call_id_.clear();
}

void FlutterWindow::ResumeRelay(bool power) {
  if (!window_channel_) return;
  window_channel_->InvokeMethod("resumeRelay", std::make_unique<Value>(
      Map{{Value("powerResume"), Value(power)}}));
}

void FlutterWindow::Restore(bool request_sync) {
  background_ = false;
  HWND hwnd = GetHandle();
  ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(hwnd);
  if (request_sync) ResumeRelay(false);
}

void FlutterWindow::DispatchAction(const std::string& action, const std::wstring& id) {
  if (action == "open") {
    Restore(true);
    return;
  }
  if (!window_channel_ || id.empty() || id != call_id_) return;
  if (action != "show" && action != "answer" && action != "reject") return;
  if (action != "reject") Restore(false);
  // Only a validated hex ID crosses the channel. Dart checks the live offer.
  std::string ascii;
  for (const wchar_t ch : id) ascii.push_back(static_cast<char>(ch));
  window_channel_->InvokeMethod("callAction", std::make_unique<Value>(
      Map{{Value("action"), Value(action)}, {Value("callId"), Value(ascii)}}));
}

void FlutterWindow::OnDestroy() {
  tray_.Detach();
  toast_.reset();
  window_channel_.reset();
  flutter_controller_.reset();
  Win32Window::OnDestroy();
}

LRESULT FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (taskbar_created_ && message == taskbar_created_) {
    tray_.Attach(hwnd);
    return 0;
  }
  switch (message) {
    case WM_CLOSE:
      background_ = true;
      ShowWindow(hwnd, SW_HIDE);
      return 0;
    case WM_SIZE:
      if (wparam == SIZE_MINIMIZED) {
        background_ = true;
        ShowWindow(hwnd, SW_HIDE);
      }
      break;
    case stellar::kOpen:
      Restore(true);
      return 0;
    case stellar::kExit:
      DestroyWindow(hwnd);
      return 0;
    case WM_DESTROY:
      RemovePropW(hwnd, stellar::kPrimary);
      break;
    case stellar::kToast:
      if (toast_) {
        const auto event = toast_->TakeAction();
        DispatchAction(event.first, event.second);
      }
      return 0;
    case stellar::kTray:
      switch (LOWORD(lparam)) {
        case NIN_SELECT:
        case NIN_KEYSELECT:
        case WM_LBUTTONDBLCLK:
          Restore(true);
          break;
        case NIN_BALLOONUSERCLICK:
          if (tray_.IsCallBalloon()) DispatchAction("show", call_id_);
          else Restore(true);
          break;
        case WM_CONTEXTMENU:
        case WM_RBUTTONUP:
          tray_.Menu();
          break;
      }
      return 0;
    case WM_POWERBROADCAST:
      if (wparam == PBT_APMRESUMEAUTOMATIC || wparam == PBT_APMRESUMESUSPEND) {
        const ULONGLONG now = GetTickCount64();
        if (!last_resume_ || now - last_resume_ > 2500) {
          last_resume_ = now;
          ResumeRelay(true);
        }
      }
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_) flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }
  if (flutter_controller_) {
    const auto result = flutter_controller_->HandleTopLevelWindowProc(
        hwnd, message, wparam, lparam);
    if (result) return *result;
  }
  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
