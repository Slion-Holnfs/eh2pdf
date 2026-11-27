#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <gio/gio.h>
#include <webkit2/webkit2.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

// 应用窗口图标:从 bundle 的 flutter_assets 加载 assets/icons/app.svg。
static void set_window_icon(GtkWindow* window) {
  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  if (exe_path == nullptr) {
    return;
  }
  g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
  g_autofree gchar* icon_path = g_build_filename(
      exe_dir, "data", "flutter_assets", "assets", "icons", "app.svg",
      nullptr);
  GError* error = nullptr;
  // Keep the X11 _NET_WM_ICON property within the server's request limit.
  g_autoptr(GdkPixbuf) icon =
      gdk_pixbuf_new_from_file_at_scale(icon_path, 128, 128, TRUE, &error);
  if (icon == nullptr) {
    g_warning("Failed to load app icon %s: %s", icon_path,
              error != nullptr ? error->message : "unknown");
    g_clear_error(&error);
    return;
  }
  gtk_window_set_icon(window, icon);
}

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static guint64 network_generation = 0;

static void network_changed(GNetworkMonitor*, gboolean, gpointer) {
  ++network_generation;
}

static void lookup_system_route(FlMethodChannel*, FlMethodCall* call, gpointer) {
  if (g_strcmp0(fl_method_call_get_name(call), "route") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(call);
  if (fl_value_get_type(args) != FL_VALUE_TYPE_STRING) {
    fl_method_call_respond_error(call, "invalid_origin", nullptr, nullptr, nullptr);
    return;
  }
  g_proxy_resolver_lookup_async(g_proxy_resolver_get_default(),
      fl_value_get_string(args), nullptr,
      [](GObject* resolver, GAsyncResult* result, gpointer data) {
        g_autoptr(FlMethodCall) pending = FL_METHOD_CALL(data);
        g_autoptr(GError) error = nullptr;
        g_auto(GStrv) proxies = g_proxy_resolver_lookup_finish(
            G_PROXY_RESOLVER(resolver), result, &error);
        if (error != nullptr) {
          fl_method_call_respond_error(pending, "proxy_lookup", nullptr, nullptr, nullptr);
          return;
        }
        g_autoptr(FlValue) route = fl_value_new_map();
        fl_value_set_string_take(route, "network", fl_value_new_int(network_generation));
        for (gchar** p = proxies; p && *p; ++p) {
          if (g_str_has_prefix(*p, "direct:")) break;
          if (g_str_has_prefix(*p, "http://") || g_str_has_prefix(*p, "https://") ||
              g_str_has_prefix(*p, "socks5://") || g_str_has_prefix(*p, "socks://")) {
            fl_value_set_string_take(route, "proxy", fl_value_new_string(*p));
            break;
          }
        }
        fl_method_call_respond_success(pending, route, nullptr);
      }, g_object_ref(call));
}

// Wait for WebKit's clear operation before opening the next account's window.
static void reset_login_browser(FlMethodChannel*, FlMethodCall* call, gpointer) {
  if (g_strcmp0(fl_method_call_get_name(call), "reset") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  // A WebView must initialize and own WebKit's network session while clearing.
  auto* view = WEBKIT_WEB_VIEW(g_object_ref_sink(webkit_web_view_new()));
  g_object_set_data_full(G_OBJECT(call), "login-reset-view", view, g_object_unref);
  auto* manager = webkit_web_context_get_website_data_manager(
      webkit_web_view_get_context(view));
  webkit_website_data_manager_clear(
      manager, WEBKIT_WEBSITE_DATA_ALL, 0, nullptr,
      [](GObject* object, GAsyncResult* result, gpointer data) {
        g_autoptr(FlMethodCall) pending = FL_METHOD_CALL(data);
        g_autoptr(GError) error = nullptr;
        if (webkit_website_data_manager_clear_finish(
                WEBKIT_WEBSITE_DATA_MANAGER(object), result, &error)) {
          fl_method_call_respond_success(pending, nullptr, nullptr);
        } else {
          fl_method_call_respond_error(pending, "web_storage",
                                       error->message, nullptr, nullptr);
        }
      },
      g_object_ref(call));
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  set_window_icon(window);

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "EH To PDF");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "EH To PDF");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_autoptr(FlStandardMethodCodec) login_codec = fl_standard_method_codec_new();
  g_signal_connect_object(g_network_monitor_get_default(), "network-changed",
                          G_CALLBACK(network_changed), self, static_cast<GConnectFlags>(0));
  g_autoptr(FlMethodChannel) network_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "org.slion.eh2pdf/network", FL_METHOD_CODEC(login_codec));
  fl_method_channel_set_method_call_handler(network_channel, lookup_system_route, nullptr, nullptr);
  g_autoptr(FlMethodChannel) login_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "org.slion.eh2pdf/login_browser", FL_METHOD_CODEC(login_codec));
  fl_method_channel_set_method_call_handler(login_channel, reset_login_browser,
                                           nullptr, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
