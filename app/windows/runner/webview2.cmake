# Only the Windows runner needs WebView2. Link Microsoft's loader statically;
# the browser runtime itself is the Evergreen installation on the user's PC.
include(FetchContent)
if(POLICY CMP0135)
  cmake_policy(SET CMP0135 NEW)
endif()
set(webview2_version "1.0.4258.31")
FetchContent_Declare(dsh_webview2
  URL "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/${webview2_version}/microsoft.web.webview2.${webview2_version}.nupkg"
  DOWNLOAD_NAME "webview2.zip"
  URL_HASH SHA256=56f7f4b8bf9aee4b8efefbbdd4f67d5f74ebd1b100ed0806da71bf76af481aa9
  TLS_VERIFY ON
)
FetchContent_MakeAvailable(dsh_webview2)
string(TOLOWER "${CMAKE_VS_PLATFORM_NAME}" webview2_arch)
if(NOT webview2_arch)
  string(TOLOWER "${MSVC_CXX_ARCHITECTURE_ID}" webview2_arch)
endif()
set(webview2_root "${dsh_webview2_SOURCE_DIR}/build/native")
target_include_directories(${BINARY_NAME} SYSTEM PRIVATE "${webview2_root}/include")
target_link_libraries(${BINARY_NAME} PRIVATE "${webview2_root}/${webview2_arch}/WebView2LoaderStatic.lib" version)
