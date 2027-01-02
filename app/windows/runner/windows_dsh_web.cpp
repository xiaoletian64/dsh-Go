#include "windows_dsh_web.h"

#include <windows.h>
#include <shlobj.h>
#include <wrl.h>
#include <WebView2.h>
#include <WebView2EnvironmentOptions.h>

#include <memory>
#include <utility>

#include "windows_dsh_web_policy.h"

namespace desktop_web {
namespace {
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Make;

class Window;
std::shared_ptr<Window> active;

// The runner and all WebView2 callbacks run on the same STA. Async callbacks
// hold only weak references so a host switch retires a pending launch too.
class Window : public std::enable_shared_from_this<Window> {
 public:
  Window(int port, std::wstring name, std::wstring value,
         std::wstring bridge, std::wstring target, std::function<void(bool)> done)
      : origin_(port), name_(std::move(name)), value_(std::move(value)),
        scripts_{std::move(bridge), std::move(target)},
        done_(std::move(done)) {}

  bool Start() {
    WNDCLASSW wc{};
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpfnWndProc = Handle;
    wc.lpszClassName = L"DshGoWebView";
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    if (!RegisterClassW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
    hwnd_ = CreateWindowW(wc.lpszClassName, L"DSH Web", WS_OVERLAPPEDWINDOW,
                          CW_USEDEFAULT, CW_USEDEFAULT, 1180, 820, nullptr,
                          nullptr, wc.hInstance, nullptr);
    if (!hwnd_) return false;

    PWSTR path = nullptr;
    if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &path))) return false;
    // WebView2 environments sharing a data directory must agree on network
    // options. Keep this isolated from Edge and from other engine ports.
    const auto folder = std::wstring(path) + L"\\DSH Go\\WebView2\\" +
                        origin_.port_number;
    CoTaskMemFree(path);
    auto options = Make<CoreWebView2EnvironmentOptions>();
    if (!options || FAILED(options->put_AdditionalBrowserArguments(
                        origin_.NetworkOptions().c_str()))) return false;
    auto ready = Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
        [weak = weak_from_this()](HRESULT hr, ICoreWebView2Environment* env) {
          if (auto self = weak.lock()) {
            if (FAILED(hr) || !env || !self->CreateController(env)) self->Fail();
          }
          return S_OK;
        });
    return SUCCEEDED(CreateCoreWebView2EnvironmentWithOptions(
        nullptr, folder.c_str(), options.Get(), ready.Get()));
  }

  bool Visible() const { return hwnd_ && IsWindowVisible(hwnd_); }

  void Destroy(bool shown) {
    auto pending = std::exchange(done_, {});
    if (controller_) controller_->Close();
    if (hwnd_) DestroyWindow(hwnd_);
    if (pending) pending(shown);
  }

  bool Reopen(int port, std::wstring bridge, std::wstring target,
              std::function<void(bool)>& done) {
    if (!loaded_ || origin_.port_number != std::to_wstring(port)) return false;
    scripts_.Reopen(std::move(bridge), std::move(target));
    ShowWindow(hwnd_, IsIconic(hwnd_) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(hwnd_);
    if (navigation_.loading()) {
      // Deliver only the latest request, to the document that will survive.
      auto prior = std::exchange(done_, std::move(done));
      if (prior) prior(false);
      return true;
    }
    if (!SendTarget()) return false;
    done(true);
    return true;
  }

 private:
  static LRESULT CALLBACK Handle(HWND hwnd, UINT msg, WPARAM w, LPARAM l) {
    const auto self = active;
    if (self && self->hwnd_ == hwnd) {
      if (msg == WM_CLOSE) {
        RetireWindow(active, true);
        return 0;
      }
      if (msg == WM_SIZE) self->Resize();
      if (msg == WM_SETFOCUS && self->controller_) {
        self->controller_->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
      }
    }
    return DefWindowProcW(hwnd, msg, w, l);
  }

  void Resize() {
    RECT bounds{};
    if (controller_ && GetClientRect(hwnd_, &bounds)) controller_->put_Bounds(bounds);
  }

  void Complete(bool ok) {
    if (done_) std::exchange(done_, {})(ok);
  }

  void Fail() {
    PostMessageW(hwnd_, WM_CLOSE, 0, 0);
    Complete(false);
  }

  bool CreateController(ICoreWebView2Environment* env) {
    environment_ = env;
    ComPtr<ICoreWebView2Environment10> private_env;
    ComPtr<ICoreWebView2ControllerOptions> options;
    if (FAILED(environment_.As(&private_env)) ||
        FAILED(private_env->CreateCoreWebView2ControllerOptions(&options)) ||
        FAILED(options->put_IsInPrivateModeEnabled(TRUE))) return false;
    auto ready = Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
        [weak = weak_from_this()](HRESULT hr, ICoreWebView2Controller* controller) {
          if (auto self = weak.lock()) {
            if (FAILED(hr) || !controller || !self->Navigate(controller)) self->Fail();
          }
          return S_OK;
        });
    return SUCCEEDED(private_env->CreateCoreWebView2ControllerWithOptions(
        hwnd_, options.Get(), ready.Get()));
  }

  bool RestrictRequests() {
    // Cookies have no port scope. Stop other loopback origins, including
    // frame loads and worker requests, before installing the session cookie.
    EventRegistrationToken token{};
    auto allowed = [origin = origin_](ICoreWebView2NavigationStartingEventArgs* args) {
      LPWSTR url = nullptr;
      const bool allow = SUCCEEDED(args->get_Uri(&url)) && url && origin.Contains(url);
      CoTaskMemFree(url);
      return allow;
    };
    auto navigation = Callback<ICoreWebView2NavigationStartingEventHandler>(
        [allowed, weak = weak_from_this()](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) {
          if (!allowed(args)) return args->put_Cancel(TRUE);
          UINT64 id = 0;
          if (FAILED(args->get_NavigationId(&id))) return args->put_Cancel(TRUE);
          if (auto self = weak.lock()) self->navigation_.Start(id);
          return S_OK;
        });
    auto frame = Callback<ICoreWebView2NavigationStartingEventHandler>(
        [allowed](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) {
          return args->put_Cancel(!allowed(args));
        });
    auto popup = Callback<ICoreWebView2NewWindowRequestedEventHandler>(
        [](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) {
          return args->put_Handled(TRUE);
        });
    ComPtr<ICoreWebView2_22> filters;
    ComPtr<ICoreWebView2WebResourceResponse> denied;
    if (FAILED(web_.As(&filters)) ||
        FAILED(filters->AddWebResourceRequestedFilterWithRequestSourceKinds(
            L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
            COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL)) ||
        FAILED(environment_->CreateWebResourceResponse(
            nullptr, 403, L"Forbidden", L"", &denied))) return false;
    auto requests = Callback<ICoreWebView2WebResourceRequestedEventHandler>(
        [origin = origin_, denied](ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs* args) {
          ComPtr<ICoreWebView2WebResourceRequest> request;
          LPWSTR url = nullptr;
          const bool allow = SUCCEEDED(args->get_Request(&request)) &&
                             SUCCEEDED(request->get_Uri(&url)) && url &&
                             origin.AllowsResource(url);
          CoTaskMemFree(url);
          return allow ? S_OK : args->put_Response(denied.Get());
        });
    return SUCCEEDED(web_->add_NavigationStarting(navigation.Get(), &token)) &&
           SUCCEEDED(web_->add_FrameNavigationStarting(frame.Get(), &token)) &&
           SUCCEEDED(web_->add_NewWindowRequested(popup.Get(), &token)) &&
           SUCCEEDED(web_->add_WebResourceRequested(requests.Get(), &token));
  }

  bool Navigate(ICoreWebView2Controller* controller) {
    controller_ = controller;
    Resize();
    ComPtr<ICoreWebView2> view;
    ComPtr<ICoreWebView2CookieManager> cookies;
    ComPtr<ICoreWebView2Cookie> cookie;
    if (FAILED(controller_->get_CoreWebView2(&view)) || FAILED(view.As(&web_)) ||
        !RestrictRequests() ||
        FAILED(web_->get_CookieManager(&cookies)) ||
        FAILED(cookies->CreateCookie(name_.c_str(), value_.c_str(), L"127.0.0.1", L"/", &cookie)) ||
        FAILED(cookie->put_IsHttpOnly(TRUE)) || FAILED(cookie->put_Expires(-1.0)) ||
        FAILED(cookie->put_SameSite(COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT)) ||
        FAILED(cookies->AddOrUpdateCookie(cookie.Get()))) return false;
    value_.clear();
    auto ready = Callback<ICoreWebView2NavigationCompletedEventHandler>(
        [weak = weak_from_this()](ICoreWebView2*, ICoreWebView2NavigationCompletedEventArgs* args) {
          if (auto self = weak.lock()) {
            UINT64 id = 0;
            if (FAILED(args->get_NavigationId(&id)) || !self->navigation_.Finish(id)) return S_OK;
            BOOL ok = FALSE;
            if (SUCCEEDED(args->get_IsSuccess(&ok)) && ok && self->SendTarget()) {
              self->loaded_ = true;
              self->Complete(true);
            } else if (!self->loaded_) {
              self->Fail();
            } else {
              self->scripts_.target.clear();
              self->Complete(false);
            }
          }
          return S_OK;
        });
    EventRegistrationToken token{};
    if (FAILED(web_->add_NavigationCompleted(ready.Get(), &token)) ||
        FAILED(web_->Navigate(origin_.root.c_str()))) return false;
    ShowWindow(hwnd_, SW_SHOW);
    return true;
  }

  bool SendTarget() {
    LPWSTR url = nullptr;
    const bool trusted = SUCCEEDED(web_->get_Source(&url)) && url && origin_.Contains(url);
    CoTaskMemFree(url);
    if (!trusted) return false;
    const auto script = scripts_.Take();
    return script.empty() || SUCCEEDED(web_->ExecuteScript(script.c_str(), nullptr));
  }

  const Origin origin_;
  std::wstring name_, value_;
  PageScripts scripts_;
  std::function<void(bool)> done_;
  HWND hwnd_ = nullptr;
  Navigation navigation_;
  bool loaded_ = false;
  ComPtr<ICoreWebView2Environment> environment_;
  ComPtr<ICoreWebView2Controller> controller_;
  ComPtr<ICoreWebView2_2> web_;
};
}  // namespace

void Close() {
  RetireWindow(active);
}

void Open(int port, std::wstring cookie_name, std::wstring cookie_value,
          std::wstring bridge, std::wstring target, std::function<void(bool)> done) {
  if (active && active->Reopen(port, bridge, target, done)) return;
  ReplaceWindow(active, std::make_shared<Window>(
      port, std::move(cookie_name), std::move(cookie_value), std::move(bridge),
      std::move(target), std::move(done)));
}
}  // namespace desktop_web
