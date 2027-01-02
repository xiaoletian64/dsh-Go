// Run tray_activation_test in a GTK session. The primary window already
// exists, so restoring it must not initialize a second Flutter engine.
#include "my_application.h"

#include <libayatana-appindicator/app-indicator.h>

#include "flutter/generated_plugin_registrant.h"

void fl_register_plugins(FlPluginRegistry*) {
  g_error("Tray activation created another Flutter window");
}

int main() {
  g_autoptr(MyApplication) app = my_application_new();
  g_application_set_flags(G_APPLICATION(app), G_APPLICATION_NON_UNIQUE);
  g_assert_true(g_application_register(G_APPLICATION(app), nullptr, nullptr));

  GtkWidget* window = gtk_application_window_new(GTK_APPLICATION(app));
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  auto* tray = app_indicator_new("tray_test", "application-x-executable",
                                 APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
  G_GNUC_END_IGNORE_DEPRECATIONS
  if (!g_signal_lookup("activate", APP_INDICATOR_TYPE)) {
    g_object_unref(tray);
    return 77;
  }
  app_indicator_set_menu(tray, GTK_MENU(gtk_menu_new()));
  app_indicator_set_status(tray, APP_INDICATOR_STATUS_ACTIVE);
  for (int i = 0; i < 2; i++) {
    gtk_widget_hide(window);
    g_assert_false(gtk_widget_get_visible(window));
    g_signal_emit_by_name(tray, "activate", 0, 0);
    g_assert_true(gtk_widget_get_visible(window));
  }
  g_object_unref(tray);
  gtk_widget_destroy(window);
  return 0;
}
