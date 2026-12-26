// Flutter's runner normally builds with STL exceptions disabled. C++/WinRT
// reports HRESULTs as exceptions, caught at this translation unit's boundary.
#ifdef _HAS_EXCEPTIONS
#undef _HAS_EXCEPTIONS
#endif
#define _HAS_EXCEPTIONS 1

#include "stellar_toast.h"

#include <mmsystem.h>
#include <roapi.h>
#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.UI.Notifications.h>

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#ifdef STELLAR_TOAST_TESTING
#include <cstdio>
#endif
#include <deque>
#include <functional>
#include <mutex>
#include <thread>

namespace {
using namespace std::chrono_literals;
using winrt::Windows::Data::Xml::Dom::XmlDocument;
using winrt::Windows::Foundation::DateTime;
using WinObject = winrt::Windows::Foundation::IInspectable;
using winrt::Windows::Foundation::IReference;
using winrt::Windows::UI::Notifications::NotificationSetting;
using winrt::Windows::UI::Notifications::ToastActivatedEventArgs;
using winrt::Windows::UI::Notifications::ToastNotification;
using winrt::Windows::UI::Notifications::ToastNotificationManager;
using winrt::Windows::UI::Notifications::ToastNotifier;
using Action = std::pair<std::string, std::wstring>;
using Activation = std::function<void(const std::wstring&)>;

constexpr wchar_t kAppId[] = L"IWorks.StellarECC";
constexpr UINT kActivation = WM_APP + 35;
constexpr auto kCallLimit = 45s;
constexpr size_t kMessageLimit = 20;

// The installer sets the same ID on the Start menu shortcut. Also give
// unpackaged per-user installs an identity without registering an external
// URI handler or accepting launch arguments as call commands.
void RegisterIdentity() {
  constexpr wchar_t key[] =
      L"Software\\Classes\\AppUserModelId\\IWorks.StellarECC";
  constexpr wchar_t name[] = L"Stellar";
  RegSetKeyValueW(HKEY_CURRENT_USER, key, L"DisplayName", REG_SZ, name,
                  static_cast<DWORD>(sizeof(name)));
}

// Queue only verbs associated with a live toast. The call ID comes from the
// authenticated in-memory call, never from XML, a URI, or window arguments.
struct Activations {
  std::mutex lock;
  HWND target = nullptr;
  uint64_t epoch = 0;
  uint64_t generation = 0;
  std::wstring call;
  std::chrono::steady_clock::time_point until{};
  bool decided = false;
  std::deque<Action> pending;

  void ChangeCall(const std::wstring& id) {
    std::lock_guard<std::mutex> guard(lock);
    ++generation;
    call = id;
    decided = false;
    until = std::chrono::steady_clock::now() + kCallLimit;
    pending.erase(std::remove_if(pending.begin(), pending.end(),
                                 [](const Action& item) {
                                   return !item.second.empty();
                                 }),
                  pending.end());
  }

  void Dispatch(uint64_t session, uint64_t ring, bool incoming,
                const std::wstring& verb) {
    std::lock_guard<std::mutex> guard(lock);
    if (!target || session != epoch) return;
    Action event;
    if (incoming) {
      if (ring != generation || call.empty() || decided ||
          std::chrono::steady_clock::now() >= until) return;
      if (verb == L"answer") event.first = "answer";
      else if (verb == L"reject") event.first = "reject";
      else if (verb == L"show" || verb.empty()) event.first = "show";
      else return;
      event.second = call;
    } else {
      if (verb != L"open" && !verb.empty()) return;
      event.first = "open";
    }
    const bool terminal = incoming && event.first != "show";
    pending.push_back(std::move(event));
    if (!PostMessageW(target, kActivation, 0, 0)) {
      pending.pop_back();
      return;
    }
    if (terminal) decided = true;
  }
};

Activation Bind(const std::shared_ptr<Activations>& queue, bool incoming) {
  std::lock_guard<std::mutex> guard(queue->lock);
  return [weak = std::weak_ptr<Activations>(queue), session = queue->epoch,
          ring = queue->generation, incoming](const std::wstring& verb) {
    if (const auto active = weak.lock()) {
      active->Dispatch(session, ring, incoming, verb);
    }
  };
}

// Use the user's Windows call sound. If the call event is not configured,
// repeat the user's system notification sound with a gap between alerts.
// Independent of Action Center availability, with a hard ringing deadline.
class Ring {
 public:
  ~Ring() { Stop(); }

  void Start() {
    Stop();
    stopped_ = false;
    worker_ = std::thread([this] {
      std::unique_lock<std::mutex> guard(lock_);
      if (stopped_) return;
      const auto until = std::chrono::steady_clock::now() + kCallLimit;
      constexpr DWORD flags = SND_ALIAS | SND_ASYNC | SND_NODEFAULT;
      if (PlaySoundW(L"Notification.Looping.Call", nullptr, flags | SND_LOOP)) {
        wake_.wait_until(guard, until, [this] { return stopped_; });
        PlaySoundW(nullptr, nullptr, 0);
      } else {
        while (!stopped_ && std::chrono::steady_clock::now() < until) {
          MessageBeep(MB_ICONASTERISK);
          wake_.wait_for(guard, 3s, [this] { return stopped_; });
        }
      }
    });
  }

  void Stop() {
    if (!worker_.joinable()) return;
    {
      std::lock_guard<std::mutex> guard(lock_);
      stopped_ = true;
    }
    wake_.notify_one();
    worker_.join();
  }

 private:
  std::mutex lock_;
  std::condition_variable wake_;
  bool stopped_ = true;
  std::thread worker_;
};

}  // namespace

struct StellarToast::Impl {
  explicit Impl(HWND window) {
    queue->target = window;
    const HRESULT hr = RoInitialize(RO_INIT_SINGLETHREADED);
    initialized = SUCCEEDED(hr);
    if (!initialized && hr != RPC_E_CHANGED_MODE) return;
    RegisterIdentity();
    try {
      notifier = ToastNotificationManager::CreateToastNotifier(kAppId);
    } catch (const winrt::hresult_error& error) {
#ifdef STELLAR_TOAST_TESTING
      std::printf("Toast notifier initialization HRESULT=0x%08X\n", static_cast<unsigned>(error.code().value));
#else
      (void)error;
#endif
      // Shell-less sessions and notification-disabled installs use the tray.
    }
  }

  ~Impl() {
    {
      std::lock_guard<std::mutex> guard(queue->lock);
      queue->target = nullptr;
    }
    notifier = nullptr;
    if (initialized) RoUninitialize();
  }

  void Hide(ToastNotification& toast) {
    if (!toast) return;
    try {
      if (notifier) notifier.Hide(toast);
    } catch (const winrt::hresult_error&) {
      // Already dismissed or the shell has restarted.
    }
    toast = nullptr;
  }

  bool Show(bool incoming, const std::wstring& title,
            const std::wstring& body, const std::wstring& answer,
            const std::wstring& decline) {
    try {
      XmlDocument xml;
      // Only localized generic strings enter the DOM. InnerText and
      // SetAttribute handle XML escaping for all UI languages.
      if (incoming) {
        xml.LoadXml(
            LR"(<toast scenario="incomingCall" duration="long" launch="show">)"
            LR"(<visual><binding template="ToastGeneric"><text/><text/></binding></visual>)"
            LR"(<actions><action content="Answer" arguments="answer"/>)"
            LR"(<action content="Decline" arguments="reject"/></actions>)"
            LR"(<audio silent="true"/></toast>)");
        const auto buttons = xml.GetElementsByTagName(L"action");
        using winrt::Windows::Data::Xml::Dom::XmlElement;
        buttons.Item(0).as<XmlElement>().SetAttribute(L"content", answer);
        buttons.Item(1).as<XmlElement>().SetAttribute(L"content", decline);
      } else {
        xml.LoadXml(
            LR"(<toast launch="open"><visual><binding template="ToastGeneric">)"
            LR"(<text/><text/></binding></visual></toast>)");
      }
      const auto texts = xml.GetElementsByTagName(L"text");
      texts.Item(0).InnerText(title);
      texts.Item(1).InnerText(body);
#ifdef STELLAR_TOAST_TESTING
      std::printf("Toast XML parsed for %s\n", incoming ? "incoming" : "message");
#endif
      if (!notifier) return false;
      const auto setting = notifier.Setting();
#ifdef STELLAR_TOAST_TESTING
      std::puts("Toast settings accessible");
#endif
      if (setting != NotificationSetting::Enabled) {
#ifdef STELLAR_TOAST_TESTING
        std::printf("NotificationSetting=%d\n", static_cast<int>(setting));
#endif
        return false;
      }
      ToastNotification toast{xml};
      const auto expiry = winrt::clock::now() + (incoming ? kCallLimit : 5min);
      toast.ExpirationTime(winrt::box_value(expiry).as<IReference<DateTime>>());
      (void)toast.Activated([dispatch = Bind(queue, incoming)](
                          const ToastNotification&, const WinObject& args) noexcept {
        try {
          const auto activated = args.try_as<ToastActivatedEventArgs>();
          dispatch(activated ? std::wstring(activated.Arguments().c_str())
                             : std::wstring());
        } catch (...) {
          // An invalid callback cannot trigger a call command.
        }
      });
      notifier.Show(toast);
      if (incoming) {
        call_toast = toast;
      } else {
        if (messages.size() >= kMessageLimit) {
          Hide(messages.front());
          messages.pop_front();
        }
        messages.push_back(toast);
      }
      return true;
    } catch (const winrt::hresult_error& error) {
#ifdef STELLAR_TOAST_TESTING
      std::printf("Toast creation or delivery HRESULT=0x%08X\n", static_cast<unsigned>(error.code().value));
#else
      (void)error;
#endif
      return false;
    }
  }

  std::shared_ptr<Activations> queue = std::make_shared<Activations>();
  bool initialized = false;
  ToastNotifier notifier{nullptr};
  ToastNotification call_toast{nullptr};
  std::deque<ToastNotification> messages;
  std::wstring active_id;
  Ring ring;
};

StellarToast::StellarToast(HWND window) : impl_(std::make_unique<Impl>(window)) {}
StellarToast::~StellarToast() { Clear(); }

bool StellarToast::Message(const std::wstring& title, const std::wstring& body) {
  return impl_->Show(false, title, body, L"", L"");
}

bool StellarToast::Call(const std::wstring& call_id, const std::wstring& title,
                        const std::wstring& body, const std::wstring& answer,
                        const std::wstring& decline) {
  if (call_id.empty()) return false;
  if (call_id == impl_->active_id) return impl_->call_toast != nullptr;
  Stop(impl_->active_id);
  impl_->active_id = call_id;
  impl_->queue->ChangeCall(call_id);
  try {
    impl_->ring.Start();
  } catch (const std::system_error&) {
    MessageBeep(MB_ICONASTERISK);
  }
  return impl_->Show(true, title, body, answer, decline);
}

void StellarToast::Stop(const std::wstring& call_id) {
  if (call_id.empty() || call_id != impl_->active_id) return;
  impl_->queue->ChangeCall(L"");
  impl_->ring.Stop();
  impl_->Hide(impl_->call_toast);
  impl_->active_id.clear();
}

void StellarToast::Clear() {
  Stop(impl_->active_id);
  {
    std::lock_guard<std::mutex> guard(impl_->queue->lock);
    ++impl_->queue->epoch;
    impl_->queue->pending.clear();
  }
  for (auto& item : impl_->messages) impl_->Hide(item);
  impl_->messages.clear();
}

std::pair<std::string, std::wstring> StellarToast::TakeAction() {
  Action action;
  {
    std::lock_guard<std::mutex> guard(impl_->queue->lock);
    auto& items = impl_->queue->pending;
    if (items.empty()) return {};
    action = std::move(items.front());
    items.pop_front();
    if (!action.second.empty() &&
        (action.second != impl_->queue->call ||
         std::chrono::steady_clock::now() >= impl_->queue->until)) {
      return {};
    }
  }
  if (action.first == "answer" || action.first == "reject") Stop(action.second);
  return action;
}

#ifdef STELLAR_TOAST_TESTING
std::function<void(const std::wstring&)> StellarToast::TestCallActivation() const {
  return Bind(impl_->queue, true);
}
#endif
