#ifndef RUNNER_WINDOWS_DSH_WEB_H_
#define RUNNER_WINDOWS_DSH_WEB_H_

#include <functional>
#include <string>

namespace desktop_web {

void Open(int port, std::wstring cookie_name, std::wstring cookie_value,
          std::wstring bridge, std::wstring target,
          std::function<void(bool)> done);
void Close();

}  // namespace desktop_web
#endif
