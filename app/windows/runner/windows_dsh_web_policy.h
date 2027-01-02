#ifndef RUNNER_WINDOWS_DSH_WEB_POLICY_H_
#define RUNNER_WINDOWS_DSH_WEB_POLICY_H_

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

namespace desktop_web {

// Detach before resolving a pending launch: its reply may open another window.
// A user dismissing an already visible page has seen the WebView, even when
// navigation is still in progress. App shutdown and replacement are failures.
template <typename Window>
void RetireWindow(std::shared_ptr<Window>& active, bool dismissed = false) {
  if (auto window = std::exchange(active, {})) {
    window->Destroy(dismissed && window->Visible());
  }
}

// Publish the replacement before replying to the previous launch. A nested
// open or close can then retire this request before it creates a native window.
template <typename Window>
void ReplaceWindow(std::shared_ptr<Window>& active, std::shared_ptr<Window> next) {
  auto previous = std::exchange(active, next);
  RetireWindow(previous);
  if (active != next) return;
  if (!next->Start() && active == next) RetireWindow(active);
}

// A document hop needs the bridge again, but a request acts just once.
struct PageScripts {
  std::wstring bridge;
  std::wstring target;

  void Reopen(std::wstring next_bridge, std::wstring next_target) {
    if (next_bridge.empty() && !bridge.empty()) {
      // Home supersedes a plugin still waiting for the list to load.
      // Keep the bridge for a pending navigation into a fresh document.
      target = L"window.__dshAppOpen && window.__dshAppOpen({});";
      return;
    }
    bridge = std::move(next_bridge);
    target = std::move(next_target);
  }

  std::wstring Take() {
    if (bridge.empty()) return {};
    return bridge + L"\n" + std::exchange(target, {});
  }
};

// A DSH session hop replaces the top-level document. WebView2 can finish
// the old navigation after a newer one has already started.
class Navigation {
 public:
  void Start(std::uint64_t id) { loading_ = id; }
  bool loading() const { return loading_.has_value(); }

  bool Finish(std::uint64_t id) {
    if (loading_ != id) return false;
    loading_.reset();
    return true;
  }

 private:
  std::optional<std::uint64_t> loading_;
};

// WebView2 supplies absolute URLs. Keep the trailing slash so neither a
// different port nor a userinfo lookalike can match the engine origin.
struct Origin {
  explicit Origin(int port)
      : port_number(std::to_wstring(port)),
        authority(L"127.0.0.1:" + port_number),
        root(L"http://" + authority + L"/"),
        socket_root(L"ws://" + authority + L"/") {}

  bool Contains(std::wstring_view url) const {
    return url.substr(0, root.size()) == root;
  }

  bool AllowsResource(std::wstring_view url) const {
    return Contains(url) || url.substr(0, socket_root.size()) == socket_root;
  }

  // Browsers normally bypass proxies for *all* loopback ports. Restrict
  // direct connections to our engine, including WebSocket handshakes (which
  // WebResourceRequested doesn't reliably see). No proxy server is started.
  std::wstring NetworkOptions() const {
    return L"--proxy-server=http://blocked.invalid:1 "
           L"--proxy-bypass-list=<-loopback>;" + authority +
           L" --host-resolver-rules=\"MAP blocked.invalid ~NOTFOUND\"";
  }

  const std::wstring port_number;
  const std::wstring authority;
  const std::wstring root;
  const std::wstring socket_root;
};

}  // namespace desktop_web
#endif
