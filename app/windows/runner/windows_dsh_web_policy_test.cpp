// Standalone, no Windows SDK or live WebView needed.
#include "windows_dsh_web_policy.h"

#include <cassert>
#include <functional>

struct PendingWindow {
  bool visible = false;
  int starts = 0;
  bool can_start = true;
  std::function<void(bool)> reply;
  bool Start() { ++starts; return can_start; }
  bool Visible() const { return visible; }
  void Destroy(bool shown) { reply(shown); }
};

int main() {
  for (bool visible : {false, true}) {
    for (bool dismissed : {false, true}) {
      auto active = std::make_shared<PendingWindow>();
      auto next = std::make_shared<PendingWindow>();
      active->visible = visible;
      int replies = 0;
      active->reply = [&](bool shown) {
        ++replies;
        assert(shown == (visible && dismissed));
        assert(!active);
        active = next;
      };
      desktop_web::RetireWindow(active, dismissed);
      assert(replies == 1);
      assert(active == next);
    }
  }

  // Closing the first pending launch synchronously opens a third. Only
  // the superseded launch gets the second failure, never the third window.
  {
    auto active = std::make_shared<PendingWindow>();
    auto second = std::make_shared<PendingWindow>();
    auto third = std::make_shared<PendingWindow>();
    int first_replies = 0, second_replies = 0, third_replies = 0;
    active->reply = [&](bool ok) {
      assert(!ok);
      ++first_replies;
      desktop_web::ReplaceWindow(active, third);
    };
    second->reply = [&](bool ok) { assert(!ok); ++second_replies; };
    third->reply = [&](bool ok) { assert(ok); ++third_replies; };
    desktop_web::ReplaceWindow(active, second);
    assert(active == third && third->starts == 1 && second->starts == 0);
    assert(first_replies == 1 && second_replies == 1 && third_replies == 0);
    third->visible = true;
    desktop_web::RetireWindow(active, true);
    assert(!active && third_replies == 1);
  }

  {
    std::shared_ptr<PendingWindow> active;
    auto pending = std::make_shared<PendingWindow>();
    int failures = 0;
    pending->reply = [&](bool ok) { assert(!ok); ++failures; };
    desktop_web::ReplaceWindow(active, pending);
    assert(active == pending && pending->starts == 1);
    auto broken = std::make_shared<PendingWindow>();
    broken->can_start = false;
    broken->reply = pending->reply;
    desktop_web::ReplaceWindow(active, broken);
    assert(!active && broken->starts == 1 && failures == 2);
  }

  desktop_web::PageScripts scripts;
  assert(scripts.Take().empty());  // First visit to home needs no bridge.
  scripts.Reopen({}, {});
  assert(scripts.Take().empty());
  scripts.Reopen(L"bridge", L"open plugin");
  assert(scripts.Take() == L"bridge\nopen plugin");
  scripts.Reopen({}, {});
  assert(scripts.Take() == L"bridge\nwindow.__dshAppOpen && window.__dshAppOpen({});");
  assert(scripts.Take() == L"bridge\n");  // No replay after a document hop.

  desktop_web::Navigation page;
  assert(!page.loading());
  page.Start(20);
  scripts.Reopen(L"bridge", L"opening");
  page.Start(21);
  scripts.Reopen({}, {});
  page.Start(21);  // same navigation, redirect
  assert(!page.Finish(20));
  assert(page.loading());
  assert(page.Finish(21));
  assert(scripts.Take() == L"bridge\nwindow.__dshAppOpen && window.__dshAppOpen({});");
  assert(!page.loading());
  assert(!page.Finish(21));
  assert(!page.Finish(20));

  const desktop_web::Origin engine(4312);
  assert(engine.root == L"http://127.0.0.1:4312/");
  assert(engine.Contains(L"http://127.0.0.1:4312/?x=1"));
  assert(engine.AllowsResource(L"http://127.0.0.1:4312/assets/main.js"));
  assert(engine.AllowsResource(L"ws://127.0.0.1:4312/socket"));
  assert(!engine.Contains(L"ws://127.0.0.1:4312/socket"));
  for (const auto* url : {L"http://127.0.0.1:43120/",
                          L"http://127.0.0.1:4312@example.org/",
                          L"http://127.0.0.1:4312.evil.invalid/",
                          L"http://localhost:4312/",
                          L"ws://127.0.0.1:4313/",
                          L"https://example.org/",
                          L"file:///C:/private.txt"}) {
    assert(!engine.Contains(url));
    assert(!engine.AllowsResource(url));
  }
  assert(engine.NetworkOptions().find(L"<-loopback>;127.0.0.1:4312 ") !=
         std::wstring::npos);
}
