cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)

# tray_manager also builds against the legacy AppIndicator without activation.
if(AYATANA_FOUND)
  target_compile_definitions(${BINARY_NAME} PRIVATE DSH_AYATANA_APPINDICATOR)
  target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::AYATANA)

  add_executable(tray_activation_test EXCLUDE_FROM_ALL
    "tray_activation_test.cc" "my_application.cc")
  apply_standard_settings(tray_activation_test)
  target_compile_definitions(tray_activation_test PRIVATE DSH_AYATANA_APPINDICATOR)
  target_include_directories(tray_activation_test PRIVATE "${CMAKE_SOURCE_DIR}")
  target_link_libraries(tray_activation_test PRIVATE flutter PkgConfig::GTK PkgConfig::AYATANA)
endif()

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")
