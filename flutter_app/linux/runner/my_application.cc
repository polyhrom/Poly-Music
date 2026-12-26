#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <gio/gio.h>
#include <unistd.h>
#if defined(__has_include)
#if __has_include(<gio/gunixfdlist.h>)
#include <gio/gunixfdlist.h>
#define POLY_HAVE_GUNIXFDLIST 1
#endif
#endif
#ifndef POLY_HAVE_GUNIXFDLIST
extern "C" {
gint g_unix_fd_list_get_length(GUnixFDList* list);
gint g_unix_fd_list_get(GUnixFDList* list, gint index_, GError** error);
}
#endif
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#ifdef HAVE_APPINDICATOR
#if defined(HAVE_AYATANA_APPINDICATOR)
#include <libayatana-appindicator/app-indicator.h>
#elif defined(__has_include)
#if __has_include(<libayatana-appindicator/app-indicator.h>)
#include <libayatana-appindicator/app-indicator.h>
#elif __has_include(<libappindicator/app-indicator.h>)
#include <libappindicator/app-indicator.h>
#else
#undef HAVE_APPINDICATOR
#endif
#else
#include <libappindicator/app-indicator.h>
#endif
#endif

#include <cstdint>
#include <cstring>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr const gchar* kDefaultWindowTitle = "Poly Music";
constexpr gint kDefaultWindowWidth = 1280;
constexpr gint kDefaultWindowHeight = 820;
constexpr gint kMinWindowWidth = 920;
constexpr gint kMinWindowHeight = 600;
constexpr gint kMinMiniWidth = 260;
constexpr gint kMinMiniHeight = 68;

constexpr const gchar* kChannelName = "poly/windows";
constexpr const gchar* kPowerNetChannelName = "poly.music/power_net";

constexpr const gchar* kLogindBusName = "org.freedesktop.login1";
constexpr const gchar* kLogindObjectPath = "/org/freedesktop/login1";
constexpr const gchar* kLogindManagerInterface = "org.freedesktop.login1.Manager";

constexpr const gchar* kMprisBusName = "org.mpris.MediaPlayer2.PolyMusic";
constexpr const gchar* kMprisObjectPath = "/org/mpris/MediaPlayer2";
constexpr const gchar* kMprisRootInterface = "org.mpris.MediaPlayer2";
constexpr const gchar* kMprisPlayerInterface = "org.mpris.MediaPlayer2.Player";
constexpr const gchar* kMprisNoTrackPath =
    "/org/mpris/MediaPlayer2/TrackList/NoTrack";
constexpr const gchar* kMprisCurrentTrackPath =
    "/com/polyhrom/poly_music/track/current";

constexpr const gchar* kSystemIconFallbackPath =
    "/usr/share/icons/hicolor/256x256/apps/com.polyhrom.poly_music.png";

constexpr const gchar* kMprisIntrospectionXml =
    "<node>"
    "  <interface name='org.mpris.MediaPlayer2'>"
    "    <method name='Raise'/>"
    "    <method name='Quit'/>"
    "    <property name='CanQuit' type='b' access='read'/>"
    "    <property name='CanRaise' type='b' access='read'/>"
    "    <property name='HasTrackList' type='b' access='read'/>"
    "    <property name='Identity' type='s' access='read'/>"
    "    <property name='DesktopEntry' type='s' access='read'/>"
    "    <property name='SupportedUriSchemes' type='as' access='read'/>"
    "    <property name='SupportedMimeTypes' type='as' access='read'/>"
    "  </interface>"
    "  <interface name='org.mpris.MediaPlayer2.Player'>"
    "    <method name='Next'/>"
    "    <method name='Previous'/>"
    "    <method name='Pause'/>"
    "    <method name='PlayPause'/>"
    "    <method name='Stop'/>"
    "    <method name='Play'/>"
    "    <property name='PlaybackStatus' type='s' access='read'/>"
    "    <property name='Rate' type='d' access='read'/>"
    "    <property name='Metadata' type='a{sv}' access='read'/>"
    "    <property name='Volume' type='d' access='readwrite'/>"
    "    <property name='Position' type='x' access='read'/>"
    "    <property name='MinimumRate' type='d' access='read'/>"
    "    <property name='MaximumRate' type='d' access='read'/>"
    "    <property name='CanGoNext' type='b' access='read'/>"
    "    <property name='CanGoPrevious' type='b' access='read'/>"
    "    <property name='CanPlay' type='b' access='read'/>"
    "    <property name='CanPause' type='b' access='read'/>"
    "    <property name='CanSeek' type='b' access='read'/>"
    "    <property name='CanControl' type='b' access='read'/>"
    "  </interface>"
    "</node>";

}  // namespace

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;

  GtkWindow* main_window;
  FlView* fl_view;
  FlMethodChannel* windows_channel;
  FlMethodChannel* power_net_channel;

  GDBusConnection* system_bus;
  guint logind_prepare_sleep_sub_id;
  gint sleep_inhibit_fd;
  gboolean want_sleep_inhibit;
  gboolean inhibit_call_in_flight;
  gboolean system_bus_connecting;
  GCancellable* power_net_cancellable;

  gboolean close_to_tray;
  gboolean close_to_mini_player;
  gboolean mini_player_active;
  gint saved_normal_width;
  gint saved_normal_height;
  gboolean saved_normal_maximized;
  gboolean tray_added;
  gboolean tray_initialized;
  gboolean hotkeys_enabled;
  gboolean quitting;

  gboolean window_maximized;
  gboolean window_minimized;
  gboolean window_focused;
  gboolean has_emitted_state;
  gboolean last_emitted_maximized;
  gboolean last_emitted_minimized;
  gboolean last_emitted_focused;

  gchar* tray_tooltip;
  gchar* current_title;
  gchar* current_artist;
  gboolean is_playing;

  GPtrArray* pending_deep_links;

#ifdef HAVE_APPINDICATOR
  AppIndicator* indicator;
#else
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  GtkStatusIcon* status_icon;
G_GNUC_END_IGNORE_DEPRECATIONS
#endif
  GtkWidget* tray_menu;

  guint mpris_owner_id;
  guint mpris_root_reg_id;
  guint mpris_player_reg_id;
  GDBusConnection* mpris_bus;
  GDBusNodeInfo* mpris_node_info;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Forward declarations.
static void show_and_focus_window(MyApplication* self);
static void hide_to_tray(MyApplication* self);
static void quit_application(MyApplication* self);
static void register_mpris(MyApplication* self, gboolean enabled);
static void unregister_mpris(MyApplication* self);
static void emit_mpris_properties_changed(MyApplication* self);
static void init_logind_power_net(MyApplication* self);
static void set_playback_locks(MyApplication* self, gboolean active);
static void cleanup_power_net(MyApplication* self);

static void invoke_channel_method(MyApplication* self,
                                  const gchar* method,
                                  FlValue* args) {
  if (self == nullptr || self->windows_channel == nullptr || self->quitting) {
    return;
  }
  fl_method_channel_invoke_method(self->windows_channel, method, args, nullptr,
                                  nullptr, nullptr);
}

static void emit_media_action(MyApplication* self, const gchar* action) {
  if (action == nullptr) {
    return;
  }
  g_autoptr(FlValue) arg = fl_value_new_string(action);
  invoke_channel_method(self, "onMediaAction", arg);
}

static gboolean is_deep_link_arg(const gchar* arg) {
  if (arg == nullptr || arg[0] == '\0') {
    return FALSE;
  }
  constexpr gsize kMaxDeepLinkLen = 2048;
  gsize len = 0;
  for (const unsigned char* p = reinterpret_cast<const unsigned char*>(arg);
       *p != '\0'; ++p) {
    if (*p <= 0x20 || *p == 0x7F || ++len > kMaxDeepLinkLen) {
      return FALSE;
    }
  }
  constexpr gsize kPolyPrefixLen = sizeof("polymusic://") - 1;
  constexpr gsize kHttpsPrefixLen =
      sizeof("https://music.polyhrome.online/") - 1;

  return g_ascii_strncasecmp(arg, "polymusic://", kPolyPrefixLen) == 0 ||
         g_ascii_strncasecmp(arg, "https://music.polyhrome.online/",
                             kHttpsPrefixLen) == 0;
}

static void dispatch_or_queue_deep_link(MyApplication* self, const gchar* uri) {
  if (self == nullptr || uri == nullptr || uri[0] == '\0') {
    return;
  }
  if (self->tray_initialized && self->windows_channel != nullptr) {
    g_autoptr(FlValue) arg = fl_value_new_string(uri);
    invoke_channel_method(self, "onDeepLink", arg);
    return;
  }
  if (self->pending_deep_links == nullptr) {
    self->pending_deep_links = g_ptr_array_new_with_free_func(g_free);
  }
  g_ptr_array_add(self->pending_deep_links, g_strdup(uri));
}

static void flush_pending_deep_links(MyApplication* self) {
  if (self == nullptr || !self->tray_initialized ||
      self->windows_channel == nullptr || self->pending_deep_links == nullptr) {
    return;
  }
  for (guint i = 0; i < self->pending_deep_links->len; ++i) {
    const gchar* link =
        static_cast<const gchar*>(g_ptr_array_index(self->pending_deep_links, i));
    if (link != nullptr && link[0] != '\0') {
      g_autoptr(FlValue) arg = fl_value_new_string(link);
      invoke_channel_method(self, "onDeepLink", arg);
    }
  }
  g_ptr_array_set_size(self->pending_deep_links, 0);
}

static gchar* get_executable_dir() {
  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  if (exe_path == nullptr) {
    return nullptr;
  }
  return g_path_get_dirname(exe_path);
}

static gchar* resolve_app_icons_dir() {
  const char* candidates[] = {"poly_app_icon.png", "a_violet.png"};
  g_autofree gchar* exe_dir = get_executable_dir();
  if (exe_dir != nullptr) {
    g_autofree gchar* bundled_dir = g_build_filename(
        exe_dir, "data", "flutter_assets", "assets", "icons", nullptr);
    for (const char* name : candidates) {
      g_autofree gchar* icon = g_build_filename(bundled_dir, name, nullptr);
      if (g_file_test(icon, G_FILE_TEST_EXISTS)) {
        return g_strdup(bundled_dir);
      }
    }
  }

  g_autofree gchar* rel_dir =
      g_build_filename("data", "flutter_assets", "assets", "icons", nullptr);
  for (const char* name : candidates) {
    g_autofree gchar* icon = g_build_filename(rel_dir, name, nullptr);
    if (g_file_test(icon, G_FILE_TEST_EXISTS)) {
      return g_strdup(rel_dir);
    }
  }

  return nullptr;
}

static gchar* resolve_app_icon_path() {
  const char* candidates[] = {"poly_app_icon.png", "a_violet.png"};
  g_autofree gchar* icons_dir = resolve_app_icons_dir();
  if (icons_dir != nullptr) {
    for (const char* name : candidates) {
      gchar* icon_path = g_build_filename(icons_dir, name, nullptr);
      if (g_file_test(icon_path, G_FILE_TEST_EXISTS)) {
        return icon_path;
      }
      g_free(icon_path);
    }
  }
  if (g_file_test(kSystemIconFallbackPath, G_FILE_TEST_EXISTS)) {
    return g_strdup(kSystemIconFallbackPath);
  }
  return nullptr;
}

static void refresh_window_state_from_gtk(MyApplication* self) {
  if (self == nullptr || self->main_window == nullptr) {
    return;
  }
  GtkWidget* widget = GTK_WIDGET(self->main_window);
  gboolean maximized = gtk_window_is_maximized(self->main_window);
  gboolean minimized = self->window_minimized;

  GdkWindow* gdk_window = gtk_widget_get_window(widget);
  if (gdk_window != nullptr) {
    const GdkWindowState state = gdk_window_get_state(gdk_window);
    maximized = (state & GDK_WINDOW_STATE_MAXIMIZED) != 0;
    minimized = (state & GDK_WINDOW_STATE_ICONIFIED) != 0;
  }

  const gboolean visible = gtk_widget_get_visible(widget);
  const gboolean focused =
      visible && !minimized && gtk_window_is_active(self->main_window);

  self->window_maximized = maximized;
  self->window_minimized = minimized;
  self->window_focused = focused;
}

static void emit_window_state_changed(MyApplication* self,
                                      gboolean force_emit) {
  if (self == nullptr || self->windows_channel == nullptr || self->quitting) {
    return;
  }
  if (!force_emit && self->has_emitted_state &&
      self->last_emitted_maximized == self->window_maximized &&
      self->last_emitted_minimized == self->window_minimized &&
      self->last_emitted_focused == self->window_focused) {
    return;
  }

  self->has_emitted_state = TRUE;
  self->last_emitted_maximized = self->window_maximized;
  self->last_emitted_minimized = self->window_minimized;
  self->last_emitted_focused = self->window_focused;

  g_autoptr(FlValue) payload = fl_value_new_map();
  fl_value_set_string_take(payload, "maximized",
                           fl_value_new_bool(self->window_maximized));
  fl_value_set_string_take(payload, "minimized",
                           fl_value_new_bool(self->window_minimized));
  fl_value_set_string_take(payload, "focused",
                           fl_value_new_bool(self->window_focused));
  invoke_channel_method(self, "onWindowStateChanged", payload);
}

static gboolean get_pointer_root_position(GtkWindow* window,
                                          gint* out_x,
                                          gint* out_y) {
  if (window == nullptr || out_x == nullptr || out_y == nullptr) {
    return FALSE;
  }
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  if (display == nullptr) {
    display = gdk_display_get_default();
  }
  if (display == nullptr) {
    return FALSE;
  }
  GdkSeat* seat = gdk_display_get_default_seat(display);
  if (seat == nullptr) {
    return FALSE;
  }
  GdkDevice* pointer = gdk_seat_get_pointer(seat);
  if (pointer == nullptr) {
    return FALSE;
  }
  gdk_device_get_position(pointer, nullptr, out_x, out_y);
  return TRUE;
}

static gboolean get_bool_arg(FlValue* args,
                             const gchar* key,
                             gboolean* out_val) {
  if (args == nullptr || out_val == nullptr) {
    return FALSE;
  }
  const FlValueType type = fl_value_get_type(args);
  if (type == FL_VALUE_TYPE_BOOL) {
    *out_val = fl_value_get_bool(args) ? TRUE : FALSE;
    return TRUE;
  }
  if (type == FL_VALUE_TYPE_MAP && key != nullptr) {
    FlValue* val = fl_value_lookup_string(args, key);
    if (val != nullptr && fl_value_get_type(val) == FL_VALUE_TYPE_BOOL) {
      *out_val = fl_value_get_bool(val) ? TRUE : FALSE;
      return TRUE;
    }
  }
  return FALSE;
}

static const gchar* get_string_arg(FlValue* args, const gchar* key) {
  if (args == nullptr) {
    return nullptr;
  }
  const FlValueType type = fl_value_get_type(args);
  if (type == FL_VALUE_TYPE_STRING) {
    return fl_value_get_string(args);
  }
  if (type == FL_VALUE_TYPE_MAP && key != nullptr) {
    FlValue* val = fl_value_lookup_string(args, key);
    if (val != nullptr && fl_value_get_type(val) == FL_VALUE_TYPE_STRING) {
      return fl_value_get_string(val);
    }
  }
  return nullptr;
}

static gboolean get_double_arg(FlValue* args,
                               const gchar* key,
                               gdouble* out_val) {
  if (args == nullptr || out_val == nullptr) {
    return FALSE;
  }
  const FlValueType type = fl_value_get_type(args);
  if (type == FL_VALUE_TYPE_FLOAT) {
    *out_val = fl_value_get_float(args);
    return TRUE;
  }
  if (type == FL_VALUE_TYPE_INT) {
    *out_val = static_cast<gdouble>(fl_value_get_int(args));
    return TRUE;
  }
  if (type == FL_VALUE_TYPE_MAP && key != nullptr) {
    FlValue* val = fl_value_lookup_string(args, key);
    if (val != nullptr) {
      if (fl_value_get_type(val) == FL_VALUE_TYPE_FLOAT) {
        *out_val = fl_value_get_float(val);
        return TRUE;
      }
      if (fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
        *out_val = static_cast<gdouble>(fl_value_get_int(val));
        return TRUE;
      }
    }
  }
  return FALSE;
}

static gboolean get_int_arg(FlValue* args, const gchar* key, gint64* out_val) {
  if (args == nullptr || out_val == nullptr) {
    return FALSE;
  }
  const FlValueType type = fl_value_get_type(args);
  if (type == FL_VALUE_TYPE_INT) {
    *out_val = fl_value_get_int(args);
    return TRUE;
  }
  if (type == FL_VALUE_TYPE_MAP && key != nullptr) {
    FlValue* val = fl_value_lookup_string(args, key);
    if (val != nullptr && fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
      *out_val = fl_value_get_int(val);
      return TRUE;
    }
  }
  return FALSE;
}

// === Tray Icon & Menu ===

static void on_tray_menu_show(MyApplication* self, GtkMenuItem* /*item*/) {
  show_and_focus_window(self);
}

static void on_tray_menu_mini_player(MyApplication* self,
                                     GtkMenuItem* /*item*/) {
  emit_media_action(self, "toggleMiniPlayer");
}

static void on_tray_menu_play_pause(MyApplication* self,
                                    GtkMenuItem* /*item*/) {
  emit_media_action(self, "playPause");
}

static void on_tray_menu_next(MyApplication* self, GtkMenuItem* /*item*/) {
  emit_media_action(self, "next");
}

static void on_tray_menu_quit(MyApplication* self, GtkMenuItem* /*item*/) {
  quit_application(self);
}

#ifndef HAVE_APPINDICATOR
G_GNUC_BEGIN_IGNORE_DEPRECATIONS
static void on_status_icon_activate(GtkStatusIcon* status_icon,
                                    gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  show_and_focus_window(self);
}

static void on_status_icon_popup_menu(GtkStatusIcon* status_icon,
                                      guint button,
                                      guint activate_time,
                                      gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->tray_menu != nullptr) {
    gtk_menu_popup_at_pointer(GTK_MENU(self->tray_menu), nullptr);
  }
}
G_GNUC_END_IGNORE_DEPRECATIONS
#endif

static void ensure_tray_menu(MyApplication* self) {
  if (self->tray_menu != nullptr) {
    return;
  }
  GtkWidget* menu = gtk_menu_new();
  GtkWidget* show_item = gtk_menu_item_new_with_label("Открыть Poly Music");
  GtkWidget* mini_item = gtk_menu_item_new_with_label("Мини-плеер");
  GtkWidget* sep1 = gtk_separator_menu_item_new();
  GtkWidget* play_pause_item = gtk_menu_item_new_with_label("Пуск / Пауза");
  GtkWidget* next_item = gtk_menu_item_new_with_label("Следующий трек");
  GtkWidget* sep2 = gtk_separator_menu_item_new();
  GtkWidget* quit_item = gtk_menu_item_new_with_label("Выход");

  g_signal_connect_swapped(show_item, "activate",
                           G_CALLBACK(on_tray_menu_show), self);
  g_signal_connect_swapped(mini_item, "activate",
                           G_CALLBACK(on_tray_menu_mini_player), self);
  g_signal_connect_swapped(play_pause_item, "activate",
                           G_CALLBACK(on_tray_menu_play_pause), self);
  g_signal_connect_swapped(next_item, "activate",
                           G_CALLBACK(on_tray_menu_next), self);
  g_signal_connect_swapped(quit_item, "activate",
                           G_CALLBACK(on_tray_menu_quit), self);

  gtk_menu_shell_append(GTK_MENU_SHELL(menu), show_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), mini_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), sep1);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), play_pause_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), next_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), sep2);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), quit_item);
  gtk_widget_show_all(menu);

  self->tray_menu = GTK_WIDGET(g_object_ref_sink(menu));
}

static void init_tray(MyApplication* self, const gchar* tooltip) {
  if (self == nullptr) {
    return;
  }

  const gchar* effective_tooltip =
      (tooltip != nullptr && tooltip[0] != '\0') ? tooltip
                                                 : kDefaultWindowTitle;
  g_free(self->tray_tooltip);
  self->tray_tooltip = g_strdup(effective_tooltip);

  ensure_tray_menu(self);

#ifdef HAVE_APPINDICATOR
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  if (self->indicator == nullptr) {
    g_autofree gchar* icons_dir = resolve_app_icons_dir();
    if (icons_dir != nullptr) {
      g_autofree gchar* crisp_path =
          g_build_filename(icons_dir, "poly_app_icon.png", nullptr);
      const gchar* icon_name =
          g_file_test(crisp_path, G_FILE_TEST_EXISTS) ? "poly_app_icon"
                                                      : "a_violet";
      self->indicator = app_indicator_new_with_path(
          APPLICATION_ID, icon_name, APP_INDICATOR_CATEGORY_APPLICATION_STATUS,
          icons_dir);
      app_indicator_set_icon_full(self->indicator, icon_name,
                                  kDefaultWindowTitle);
    } else if (g_file_test(kSystemIconFallbackPath, G_FILE_TEST_EXISTS)) {
      self->indicator = app_indicator_new(
          APPLICATION_ID, "com.polyhrom.poly_music",
          APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
      app_indicator_set_icon_full(self->indicator, "com.polyhrom.poly_music",
                                  kDefaultWindowTitle);
    } else {
      self->indicator = app_indicator_new(
          APPLICATION_ID, "audio-x-generic",
          APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
      app_indicator_set_icon_full(self->indicator, "audio-x-generic",
                                  kDefaultWindowTitle);
    }
    app_indicator_set_menu(self->indicator, GTK_MENU(self->tray_menu));
  }
  app_indicator_set_status(self->indicator, APP_INDICATOR_STATUS_ACTIVE);
  app_indicator_set_title(self->indicator, self->tray_tooltip);
  G_GNUC_END_IGNORE_DEPRECATIONS
  self->tray_added = TRUE;
#else
#ifdef GDK_WINDOWING_X11
  GdkDisplay* display = gdk_display_get_default();
  if (display != nullptr && GDK_IS_X11_DISPLAY(display)) {
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    if (self->status_icon == nullptr) {
      g_autofree gchar* icon_path = resolve_app_icon_path();
      if (icon_path != nullptr) {
        self->status_icon = gtk_status_icon_new_from_file(icon_path);
      } else {
        self->status_icon =
            gtk_status_icon_new_from_icon_name("audio-x-generic");
      }
      if (self->status_icon != nullptr) {
        g_signal_connect(self->status_icon, "activate",
                         G_CALLBACK(on_status_icon_activate), self);
        g_signal_connect(self->status_icon, "popup-menu",
                         G_CALLBACK(on_status_icon_popup_menu), self);
      }
    }
    if (self->status_icon != nullptr) {
      gtk_status_icon_set_tooltip_text(self->status_icon, self->tray_tooltip);
      gtk_status_icon_set_visible(self->status_icon, TRUE);
      self->tray_added = TRUE;
    }
    G_GNUC_END_IGNORE_DEPRECATIONS
  }
#endif
#endif
}

static void update_tray_tooltip(MyApplication* self, const gchar* tooltip) {
  if (self == nullptr) {
    return;
  }
  const gchar* effective_tooltip =
      (tooltip != nullptr && tooltip[0] != '\0') ? tooltip
                                                 : kDefaultWindowTitle;
  g_free(self->tray_tooltip);
  self->tray_tooltip = g_strdup(effective_tooltip);

  if (!self->tray_added) {
    return;
  }

#ifdef HAVE_APPINDICATOR
  if (self->indicator != nullptr) {
    app_indicator_set_title(self->indicator, self->tray_tooltip);
  }
#else
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  if (self->status_icon != nullptr) {
    gtk_status_icon_set_tooltip_text(self->status_icon, self->tray_tooltip);
  }
  G_GNUC_END_IGNORE_DEPRECATIONS
#endif
}

static void cleanup_tray(MyApplication* self) {
  if (self == nullptr) {
    return;
  }
#ifdef HAVE_APPINDICATOR
  if (self->indicator != nullptr) {
    app_indicator_set_status(self->indicator, APP_INDICATOR_STATUS_PASSIVE);
    g_clear_object(&self->indicator);
  }
#else
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  if (self->status_icon != nullptr) {
    gtk_status_icon_set_visible(self->status_icon, FALSE);
    g_clear_object(&self->status_icon);
  }
  G_GNUC_END_IGNORE_DEPRECATIONS
#endif
  if (self->tray_menu != nullptr) {
    gtk_widget_destroy(self->tray_menu);
    g_clear_object(&self->tray_menu);
  }
  self->tray_added = FALSE;
}

// === MPRIS2 D-Bus Integration ===

static const gchar* get_mpris_playback_status(MyApplication* self) {
  if (self->is_playing) {
    return "Playing";
  }
  if ((self->current_title != nullptr && self->current_title[0] != '\0') ||
      (self->current_artist != nullptr && self->current_artist[0] != '\0')) {
    return "Paused";
  }
  return "Stopped";
}

static GVariant* build_mpris_metadata_floating(MyApplication* self) {
  GVariantBuilder meta;
  g_variant_builder_init(&meta, G_VARIANT_TYPE("a{sv}"));

  const gboolean has_track =
      (self->current_title != nullptr && self->current_title[0] != '\0') ||
      (self->current_artist != nullptr && self->current_artist[0] != '\0');
  g_variant_builder_add(
      &meta, "{sv}", "mpris:trackid",
      g_variant_new_object_path(has_track ? kMprisCurrentTrackPath
                                          : kMprisNoTrackPath));

  if (self->current_title != nullptr && self->current_title[0] != '\0' &&
      g_utf8_validate(self->current_title, -1, nullptr)) {
    g_variant_builder_add(&meta, "{sv}", "xesam:title",
                          g_variant_new_string(self->current_title));
  }
  if (self->current_artist != nullptr && self->current_artist[0] != '\0' &&
      g_utf8_validate(self->current_artist, -1, nullptr)) {
    GVariantBuilder artists;
    g_variant_builder_init(&artists, G_VARIANT_TYPE("as"));
    g_variant_builder_add(&artists, "s", self->current_artist);
    g_variant_builder_add(&meta, "{sv}", "xesam:artist",
                          g_variant_builder_end(&artists));
  }

  return g_variant_builder_end(&meta);
}

static void emit_mpris_properties_changed(MyApplication* self) {
  if (self == nullptr || !self->hotkeys_enabled || self->mpris_bus == nullptr ||
      self->mpris_player_reg_id == 0) {
    return;
  }

  GVariantBuilder changed;
  g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&changed, "{sv}", "PlaybackStatus",
                        g_variant_new_string(get_mpris_playback_status(self)));
  g_variant_builder_add(&changed, "{sv}", "Metadata",
                        build_mpris_metadata_floating(self));

  GVariantBuilder invalidated;
  g_variant_builder_init(&invalidated, G_VARIANT_TYPE("as"));

  g_autoptr(GError) error = nullptr;
  if (!g_dbus_connection_emit_signal(
          self->mpris_bus, nullptr, kMprisObjectPath,
          "org.freedesktop.DBus.Properties", "PropertiesChanged",
          g_variant_new("(sa{sv}as)", kMprisPlayerInterface, &changed,
                        &invalidated),
          &error)) {
    g_warning("Failed to emit MPRIS2 PropertiesChanged: %s",
              error ? error->message : "unknown error");
  }
}

static void mpris_root_method_call(GDBusConnection* connection,
                                   const gchar* sender,
                                   const gchar* object_path,
                                   const gchar* interface_name,
                                   const gchar* method_name,
                                   GVariant* parameters,
                                   GDBusMethodInvocation* invocation,
                                   gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (g_strcmp0(method_name, "Raise") == 0) {
    show_and_focus_window(self);
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }
  if (g_strcmp0(method_name, "Quit") == 0) {
    g_dbus_method_invocation_return_value(invocation, nullptr);
    quit_application(self);
    return;
  }
  g_dbus_method_invocation_return_dbus_error(
      invocation, "org.freedesktop.DBus.Error.UnknownMethod",
      "Unknown method on org.mpris.MediaPlayer2");
}

static GVariant* mpris_root_get_property(GDBusConnection* connection,
                                         const gchar* sender,
                                         const gchar* object_path,
                                         const gchar* interface_name,
                                         const gchar* property_name,
                                         GError** error,
                                         gpointer user_data) {
  if (g_strcmp0(property_name, "CanQuit") == 0) {
    return g_variant_ref_sink(g_variant_new_boolean(TRUE));
  }
  if (g_strcmp0(property_name, "CanRaise") == 0) {
    return g_variant_ref_sink(g_variant_new_boolean(TRUE));
  }
  if (g_strcmp0(property_name, "HasTrackList") == 0) {
    return g_variant_ref_sink(g_variant_new_boolean(FALSE));
  }
  if (g_strcmp0(property_name, "Identity") == 0) {
    return g_variant_ref_sink(g_variant_new_string(kDefaultWindowTitle));
  }
  if (g_strcmp0(property_name, "DesktopEntry") == 0) {
    return g_variant_ref_sink(g_variant_new_string(APPLICATION_ID));
  }
  if (g_strcmp0(property_name, "SupportedUriSchemes") == 0) {
    GVariantBuilder schemes;
    g_variant_builder_init(&schemes, G_VARIANT_TYPE("as"));
    g_variant_builder_add(&schemes, "s", "polymusic");
    return g_variant_ref_sink(g_variant_builder_end(&schemes));
  }
  if (g_strcmp0(property_name, "SupportedMimeTypes") == 0) {
    GVariantBuilder mimes;
    g_variant_builder_init(&mimes, G_VARIANT_TYPE("as"));
    return g_variant_ref_sink(g_variant_builder_end(&mimes));
  }

  g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
              "Unknown property %s", property_name);
  return nullptr;
}

static void mpris_player_method_call(GDBusConnection* connection,
                                     const gchar* sender,
                                     const gchar* object_path,
                                     const gchar* interface_name,
                                     const gchar* method_name,
                                     GVariant* parameters,
                                     GDBusMethodInvocation* invocation,
                                     gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);

  if (g_strcmp0(method_name, "PlayPause") == 0) {
    emit_media_action(self, "playPause");
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }
  if (g_strcmp0(method_name, "Play") == 0) {
    if (!self->is_playing) {
      emit_media_action(self, "playPause");
    }
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }
  if (g_strcmp0(method_name, "Pause") == 0) {
    if (self->is_playing) {
      emit_media_action(self, "playPause");
    }
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }
  if (g_strcmp0(method_name, "Next") == 0) {
    emit_media_action(self, "next");
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }
  if (g_strcmp0(method_name, "Previous") == 0) {
    emit_media_action(self, "previous");
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }
  if (g_strcmp0(method_name, "Stop") == 0) {
    emit_media_action(self, "stop");
    g_dbus_method_invocation_return_value(invocation, nullptr);
    return;
  }

  g_dbus_method_invocation_return_dbus_error(
      invocation, "org.freedesktop.DBus.Error.UnknownMethod",
      "Unknown method on org.mpris.MediaPlayer2.Player");
}

static GVariant* mpris_player_get_property(GDBusConnection* connection,
                                           const gchar* sender,
                                           const gchar* object_path,
                                           const gchar* interface_name,
                                           const gchar* property_name,
                                           GError** error,
                                           gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);

  if (g_strcmp0(property_name, "PlaybackStatus") == 0) {
    return g_variant_ref_sink(
        g_variant_new_string(get_mpris_playback_status(self)));
  }
  if (g_strcmp0(property_name, "Rate") == 0 ||
      g_strcmp0(property_name, "Volume") == 0 ||
      g_strcmp0(property_name, "MinimumRate") == 0 ||
      g_strcmp0(property_name, "MaximumRate") == 0) {
    return g_variant_ref_sink(g_variant_new_double(1.0));
  }
  if (g_strcmp0(property_name, "Metadata") == 0) {
    return g_variant_ref_sink(build_mpris_metadata_floating(self));
  }
  if (g_strcmp0(property_name, "Position") == 0) {
    return g_variant_ref_sink(g_variant_new_int64(0));
  }
  if (g_strcmp0(property_name, "CanGoNext") == 0 ||
      g_strcmp0(property_name, "CanGoPrevious") == 0 ||
      g_strcmp0(property_name, "CanPlay") == 0 ||
      g_strcmp0(property_name, "CanPause") == 0 ||
      g_strcmp0(property_name, "CanControl") == 0) {
    return g_variant_ref_sink(g_variant_new_boolean(TRUE));
  }
  if (g_strcmp0(property_name, "CanSeek") == 0) {
    return g_variant_ref_sink(g_variant_new_boolean(FALSE));
  }

  g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
              "Unknown property %s", property_name);
  return nullptr;
}

static gboolean mpris_player_set_property(GDBusConnection* connection,
                                          const gchar* sender,
                                          const gchar* object_path,
                                          const gchar* interface_name,
                                          const gchar* property_name,
                                          GVariant* value,
                                          GError** error,
                                          gpointer user_data) {
  if (g_strcmp0(property_name, "Volume") == 0) {
    return TRUE;
  }
  g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_PROPERTY_READ_ONLY,
              "Property %s is read-only", property_name);
  return FALSE;
}

static const GDBusInterfaceVTable kMprisRootVTable = {
    mpris_root_method_call,
    mpris_root_get_property,
    nullptr,
    {nullptr},
};

static const GDBusInterfaceVTable kMprisPlayerVTable = {
    mpris_player_method_call,
    mpris_player_get_property,
    mpris_player_set_property,
    {nullptr},
};

static void on_mpris_bus_acquired(GDBusConnection* connection,
                                  const gchar* name,
                                  gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self->hotkeys_enabled || self->quitting) {
    return;
  }
  if (self->mpris_node_info == nullptr) {
    g_autoptr(GError) parse_error = nullptr;
    self->mpris_node_info =
        g_dbus_node_info_new_for_xml(kMprisIntrospectionXml, &parse_error);
    if (self->mpris_node_info == nullptr) {
      g_warning("Failed to parse MPRIS2 introspection XML: %s",
                parse_error ? parse_error->message : "unknown error");
      return;
    }
  }

  GDBusInterfaceInfo* root_iface =
      g_dbus_node_info_lookup_interface(self->mpris_node_info,
                                        kMprisRootInterface);
  if (root_iface != nullptr) {
    g_autoptr(GError) root_err = nullptr;
    self->mpris_root_reg_id = g_dbus_connection_register_object(
        connection, kMprisObjectPath, root_iface, &kMprisRootVTable,
        g_object_ref(self), g_object_unref, &root_err);
    if (self->mpris_root_reg_id == 0 && root_err != nullptr) {
      g_warning("Failed to register %s: %s", kMprisRootInterface,
                root_err->message);
    }
  }

  GDBusInterfaceInfo* player_iface =
      g_dbus_node_info_lookup_interface(self->mpris_node_info,
                                        kMprisPlayerInterface);
  if (player_iface != nullptr) {
    g_autoptr(GError) player_err = nullptr;
    self->mpris_player_reg_id = g_dbus_connection_register_object(
        connection, kMprisObjectPath, player_iface, &kMprisPlayerVTable,
        g_object_ref(self), g_object_unref, &player_err);
    if (self->mpris_player_reg_id == 0 && player_err != nullptr) {
      g_warning("Failed to register %s: %s", kMprisPlayerInterface,
                player_err->message);
    }
  }

  g_clear_object(&self->mpris_bus);
  self->mpris_bus = G_DBUS_CONNECTION(g_object_ref(connection));
  emit_mpris_properties_changed(self);
}

static void on_mpris_name_lost(GDBusConnection* connection,
                               const gchar* name,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (connection != nullptr) {
    if (self->mpris_root_reg_id != 0) {
      g_dbus_connection_unregister_object(connection, self->mpris_root_reg_id);
      self->mpris_root_reg_id = 0;
    }
    if (self->mpris_player_reg_id != 0) {
      g_dbus_connection_unregister_object(connection,
                                          self->mpris_player_reg_id);
      self->mpris_player_reg_id = 0;
    }
  } else {
    self->mpris_root_reg_id = 0;
    self->mpris_player_reg_id = 0;
  }
  g_clear_object(&self->mpris_bus);
}

static void unregister_mpris(MyApplication* self) {
  if (self == nullptr) {
    return;
  }
  if (self->mpris_bus != nullptr) {
    if (self->mpris_root_reg_id != 0) {
      g_dbus_connection_unregister_object(self->mpris_bus,
                                          self->mpris_root_reg_id);
      self->mpris_root_reg_id = 0;
    }
    if (self->mpris_player_reg_id != 0) {
      g_dbus_connection_unregister_object(self->mpris_bus,
                                          self->mpris_player_reg_id);
      self->mpris_player_reg_id = 0;
    }
    g_clear_object(&self->mpris_bus);
  }
  if (self->mpris_owner_id != 0) {
    g_bus_unown_name(self->mpris_owner_id);
    self->mpris_owner_id = 0;
  }
}

static void register_mpris(MyApplication* self, gboolean enabled) {
  if (self == nullptr) {
    return;
  }
  self->hotkeys_enabled = enabled;
  if (!enabled) {
    unregister_mpris(self);
    return;
  }
  if (self->mpris_owner_id != 0) {
    emit_mpris_properties_changed(self);
    return;
  }
  self->mpris_owner_id = g_bus_own_name(
      G_BUS_TYPE_SESSION, kMprisBusName, G_BUS_NAME_OWNER_FLAGS_NONE,
      on_mpris_bus_acquired, nullptr, on_mpris_name_lost, g_object_ref(self),
      g_object_unref);
}

// === Window Actions ===

static void apply_mini_player_mode(MyApplication* self,
                                   gboolean enabled,
                                   gboolean always_on_top,
                                   gdouble opacity,
                                   gint width,
                                   gint height) {
  if (self == nullptr || self->main_window == nullptr) {
    return;
  }
  GtkWindow* win = self->main_window;
  GtkWidget* widget = GTK_WIDGET(win);
  if (enabled) {
    if (!self->mini_player_active) {
      self->saved_normal_maximized = gtk_window_is_maximized(win);
      gtk_window_get_size(win, &self->saved_normal_width,
                          &self->saved_normal_height);
      if (self->saved_normal_maximized) {
        gtk_window_unmaximize(win);
      }
    }
    self->mini_player_active = TRUE;
    GdkGeometry geom{};
    geom.min_width = kMinMiniWidth;
    geom.min_height = kMinMiniHeight;
    gtk_window_set_geometry_hints(win, nullptr, &geom, GDK_HINT_MIN_SIZE);
    gint w = width < kMinMiniWidth ? kMinMiniWidth : width;
    gint h = height < kMinMiniHeight ? kMinMiniHeight : height;
    gtk_window_resize(win, w, h);
    gtk_window_set_keep_above(win, always_on_top);
    gdouble op = opacity < 0.35 ? 0.35 : (opacity > 1.0 ? 1.0 : opacity);
    gtk_widget_set_opacity(widget, op);
    if (!gtk_widget_get_visible(widget)) {
      gtk_widget_show(widget);
    }
  } else {
    const gboolean was_mini = self->mini_player_active;
    self->mini_player_active = FALSE;
    gtk_window_set_keep_above(win, FALSE);
    gtk_widget_set_opacity(widget, 1.0);
    GdkGeometry geom{};
    geom.min_width = kMinWindowWidth;
    geom.min_height = kMinWindowHeight;
    gtk_window_set_geometry_hints(win, nullptr, &geom, GDK_HINT_MIN_SIZE);
    gint w = self->saved_normal_width >= kMinWindowWidth
                 ? self->saved_normal_width
                 : kDefaultWindowWidth;
    gint h = self->saved_normal_height >= kMinWindowHeight
                 ? self->saved_normal_height
                 : kDefaultWindowHeight;
    gtk_window_resize(win, w, h);
    if (self->saved_normal_maximized) {
      gtk_window_maximize(win);
    }
    if (was_mini) {
      g_autoptr(FlValue) arg = fl_value_new_bool(FALSE);
      invoke_channel_method(self, "onMiniPlayerChanged", arg);
    }
  }
}

static void show_and_focus_window(MyApplication* self) {
  if (self == nullptr || self->main_window == nullptr) {
    return;
  }
  if (self->mini_player_active) {
    apply_mini_player_mode(self, FALSE, FALSE, 1.0, kDefaultWindowWidth,
                           kDefaultWindowHeight);
  }
  GtkWidget* widget = GTK_WIDGET(self->main_window);
  if (!gtk_widget_get_visible(widget)) {
    gtk_widget_show(widget);
  }
  gtk_window_deiconify(self->main_window);
  gtk_window_present(self->main_window);
  if (self->fl_view != nullptr) {
    gtk_widget_grab_focus(GTK_WIDGET(self->fl_view));
  }

  refresh_window_state_from_gtk(self);
  self->window_minimized = FALSE;
  self->window_focused = TRUE;
  emit_window_state_changed(self, TRUE);
  invoke_channel_method(self, "onTrayShow", nullptr);
}

static void hide_to_tray(MyApplication* self) {
  if (self == nullptr || self->main_window == nullptr) {
    return;
  }
  if (!self->tray_added) {
    init_tray(self, self->tray_tooltip);
  }
  gtk_widget_hide(GTK_WIDGET(self->main_window));
  self->window_focused = FALSE;
  emit_window_state_changed(self, FALSE);
  invoke_channel_method(self, "onHiddenToTray", nullptr);
}

static void quit_application(MyApplication* self) {
  if (self == nullptr) {
    return;
  }
  self->quitting = TRUE;
  cleanup_power_net(self);
  unregister_mpris(self);
  cleanup_tray(self);
  if (self->main_window != nullptr) {
    gtk_widget_destroy(GTK_WIDGET(self->main_window));
  }
  g_application_quit(G_APPLICATION(self));
}

// === systemd-logind Power & Sleep/Resume Integration ===

static void release_sleep_inhibit(MyApplication* self) {
  if (self == nullptr) {
    return;
  }
  if (self->sleep_inhibit_fd >= 0) {
    close(self->sleep_inhibit_fd);
    self->sleep_inhibit_fd = -1;
  }
}

static void on_logind_inhibit_done(GObject* source_object,
                                   GAsyncResult* res,
                                   gpointer user_data) {
  g_autoptr(MyApplication) self = MY_APPLICATION(user_data);
  GDBusConnection* bus = G_DBUS_CONNECTION(source_object);
  if (self->system_bus == bus) {
    self->inhibit_call_in_flight = FALSE;
  }

  g_autoptr(GError) error = nullptr;
  GUnixFDList* fd_list = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_with_unix_fd_list_finish(
      bus, &fd_list, res, &error);
  if (reply == nullptr) {
    if (fd_list != nullptr) {
      g_object_unref(fd_list);
    }
    return;
  }

  gint32 fd_idx = -1;
  if (g_variant_is_of_type(reply, G_VARIANT_TYPE("(h)"))) {
    g_variant_get(reply, "(h)", &fd_idx);
  }

  gint fd = -1;
  if (fd_list != nullptr && fd_idx >= 0 &&
      fd_idx < g_unix_fd_list_get_length(fd_list)) {
    g_autoptr(GError) fd_err = nullptr;
    fd = g_unix_fd_list_get(fd_list, fd_idx, &fd_err);
  }
  if (fd_list != nullptr) {
    g_object_unref(fd_list);
  }

  if (fd >= 0) {
    if (self->quitting || !self->want_sleep_inhibit ||
        self->system_bus != bus || self->sleep_inhibit_fd >= 0) {
      close(fd);
    } else {
      self->sleep_inhibit_fd = fd;
    }
  }
}

static void request_sleep_inhibit(MyApplication* self) {
  if (self == nullptr || self->quitting || !self->want_sleep_inhibit ||
      self->sleep_inhibit_fd >= 0 || self->inhibit_call_in_flight ||
      self->system_bus == nullptr) {
    return;
  }
  self->inhibit_call_in_flight = TRUE;
  g_dbus_connection_call_with_unix_fd_list(
      self->system_bus, kLogindBusName, kLogindObjectPath,
      kLogindManagerInterface, "Inhibit",
      g_variant_new("(ssss)", "sleep", "Poly Music", "Audio playback", "block"),
      G_VARIANT_TYPE("(h)"), G_DBUS_CALL_FLAGS_NONE, 3000, nullptr,
      self->power_net_cancellable, on_logind_inhibit_done, g_object_ref(self));
}

static void on_logind_prepare_for_sleep(GDBusConnection* /*connection*/,
                                        const gchar* /*sender_name*/,
                                        const gchar* /*object_path*/,
                                        const gchar* /*interface_name*/,
                                        const gchar* /*signal_name*/,
                                        GVariant* parameters,
                                        gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self == nullptr || self->quitting ||
      self->power_net_channel == nullptr || parameters == nullptr) {
    return;
  }
  if (!g_variant_is_of_type(parameters, G_VARIANT_TYPE("(b)"))) {
    return;
  }
  gboolean going_to_sleep = TRUE;
  g_variant_get(parameters, "(b)", &going_to_sleep);
  if (!going_to_sleep) {
    g_autoptr(FlValue) payload = fl_value_new_map();
    fl_value_set_string_take(
        payload, "reason", fl_value_new_string("prepare_for_sleep_false"));
    fl_method_channel_invoke_method(self->power_net_channel, "onSystemResume",
                                    payload, nullptr, nullptr, nullptr);
  }
}

static void on_system_bus_ready(GObject* /*source_object*/,
                                GAsyncResult* res,
                                gpointer user_data) {
  g_autoptr(MyApplication) self = MY_APPLICATION(user_data);
  self->system_bus_connecting = FALSE;

  g_autoptr(GError) error = nullptr;
  GDBusConnection* bus = g_bus_get_finish(res, &error);
  if (bus == nullptr) {
    return;
  }
  if (self->quitting || self->power_net_channel == nullptr) {
    g_object_unref(bus);
    return;
  }

  g_clear_object(&self->system_bus);
  self->system_bus = bus;
  self->logind_prepare_sleep_sub_id = g_dbus_connection_signal_subscribe(
      self->system_bus, kLogindBusName, kLogindManagerInterface,
      "PrepareForSleep", kLogindObjectPath, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
      on_logind_prepare_for_sleep, self, nullptr);

  if (self->want_sleep_inhibit) {
    request_sleep_inhibit(self);
  }
}

static void init_logind_power_net(MyApplication* self) {
  if (self == nullptr || self->quitting || self->system_bus != nullptr ||
      self->system_bus_connecting) {
    return;
  }
  if (self->power_net_cancellable == nullptr) {
    self->power_net_cancellable = g_cancellable_new();
  }
  self->system_bus_connecting = TRUE;
  g_bus_get(G_BUS_TYPE_SYSTEM, self->power_net_cancellable, on_system_bus_ready,
            g_object_ref(self));
}

static void set_playback_locks(MyApplication* self, gboolean active) {
  if (self == nullptr) {
    return;
  }
  self->want_sleep_inhibit = active ? TRUE : FALSE;
  if (active) {
    if (self->system_bus == nullptr) {
      init_logind_power_net(self);
    } else {
      request_sleep_inhibit(self);
    }
  } else {
    release_sleep_inhibit(self);
  }
}

static void cleanup_power_net(MyApplication* self) {
  if (self == nullptr) {
    return;
  }
  self->want_sleep_inhibit = FALSE;
  self->inhibit_call_in_flight = FALSE;
  self->system_bus_connecting = FALSE;
  release_sleep_inhibit(self);

  if (self->power_net_cancellable != nullptr) {
    g_cancellable_cancel(self->power_net_cancellable);
    g_clear_object(&self->power_net_cancellable);
  }
  if (self->system_bus != nullptr) {
    if (self->logind_prepare_sleep_sub_id != 0) {
      g_dbus_connection_signal_unsubscribe(self->system_bus,
                                           self->logind_prepare_sleep_sub_id);
      self->logind_prepare_sleep_sub_id = 0;
    }
    g_clear_object(&self->system_bus);
  } else {
    self->logind_prepare_sleep_sub_id = 0;
  }
  if (self->power_net_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->power_net_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->power_net_channel);
  }
}

static void handle_power_net_method_call(FlMethodChannel* /*channel*/,
                                         FlMethodCall* method_call,
                                         gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (g_strcmp0(method, "setPlaybackLocks") == 0) {
    gboolean active = FALSE;
    get_bool_arg(args, "active", &active);
    set_playback_locks(self, active);
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    fl_method_call_respond_success(method_call, ok, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

// === FlMethodChannel('poly/windows') ===

static void handle_method_call(FlMethodChannel* channel,
                               FlMethodCall* method_call,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (g_strcmp0(method, "initTray") == 0) {
    const gchar* tooltip = get_string_arg(args, "tooltip");
    init_tray(self, tooltip);
    self->tray_initialized = TRUE;
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    flush_pending_deep_links(self);
    return;
  }

  if (g_strcmp0(method, "setCloseToTray") == 0) {
    gboolean enabled = FALSE;
    if (!get_bool_arg(args, "enabled", &enabled)) {
      fl_method_call_respond_error(method_call, "invalid_args",
                                   "Expected boolean 'enabled'", nullptr,
                                   nullptr);
      return;
    }
    self->close_to_tray = enabled;
    if (enabled) {
      self->close_to_mini_player = FALSE;
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "setCloseAction") == 0) {
    const gchar* action = get_string_arg(args, "action");
    if (g_strcmp0(action, "miniPlayer") == 0) {
      self->close_to_mini_player = TRUE;
      self->close_to_tray = TRUE;
    } else if (g_strcmp0(action, "tray") == 0) {
      self->close_to_mini_player = FALSE;
      self->close_to_tray = TRUE;
    } else if (g_strcmp0(action, "quit") == 0) {
      self->close_to_mini_player = FALSE;
      self->close_to_tray = FALSE;
    } else {
      fl_method_call_respond_error(method_call, "invalid_args",
                                   "Expected action: tray|miniPlayer|quit",
                                   nullptr, nullptr);
      return;
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "setMiniPlayerMode") == 0) {
    gboolean enabled = FALSE;
    gboolean always_on_top = TRUE;
    gdouble opacity = 1.0;
    gint64 width = 360;
    gint64 height = 104;
    get_bool_arg(args, "enabled", &enabled);
    get_bool_arg(args, "alwaysOnTop", &always_on_top);
    get_double_arg(args, "opacity", &opacity);
    get_int_arg(args, "width", &width);
    get_int_arg(args, "height", &height);
    apply_mini_player_mode(self, enabled, always_on_top, opacity,
                           static_cast<gint>(width), static_cast<gint>(height));
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "showWindow") == 0 ||
      g_strcmp0(method, "showMainWindow") == 0) {
    show_and_focus_window(self);
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "hideToTray") == 0) {
    hide_to_tray(self);
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "quitApp") == 0) {
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    quit_application(self);
    return;
  }

  if (g_strcmp0(method, "updateTrayState") == 0) {
    const gchar* title = get_string_arg(args, "title");
    const gchar* artist = get_string_arg(args, "artist");
    gboolean playing = FALSE;
    get_bool_arg(args, "playing", &playing);

    g_free(self->current_title);
    self->current_title = g_strdup(title != nullptr ? title : "");
    g_free(self->current_artist);
    self->current_artist = g_strdup(artist != nullptr ? artist : "");
    self->is_playing = playing;

    g_autofree gchar* display = nullptr;
    if (self->current_title[0] != '\0') {
      if (self->current_artist[0] != '\0') {
        display = g_strdup_printf("%s \xE2\x80\x94 %s - %s",
                                  kDefaultWindowTitle, self->current_artist,
                                  self->current_title);
      } else {
        display = g_strdup_printf("%s \xE2\x80\x94 %s", kDefaultWindowTitle,
                                  self->current_title);
      }
    } else {
      display = g_strdup(kDefaultWindowTitle);
    }

    if (self->main_window != nullptr) {
      gtk_window_set_title(self->main_window, display);
    }
    update_tray_tooltip(self, display);
    emit_mpris_properties_changed(self);
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "registerHotkeys") == 0) {
    gboolean enabled = FALSE;
    if (!get_bool_arg(args, "enabled", &enabled)) {
      fl_method_call_respond_error(method_call, "invalid_args",
                                   "Expected boolean 'enabled'", nullptr,
                                   nullptr);
      return;
    }
    register_mpris(self, enabled);
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "startWindowDrag") == 0) {
    if (self->main_window != nullptr) {
      gint root_x = 0;
      gint root_y = 0;
      if (get_pointer_root_position(self->main_window, &root_x, &root_y)) {
        gtk_window_begin_move_drag(self->main_window, 1, root_x, root_y,
                                   gtk_get_current_event_time());
      }
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "startWindowResize") == 0) {
    gint64 ht = 0;
    if (!get_int_arg(args, "ht", &ht) || ht < 10 || ht > 17) {
      fl_method_call_respond_error(method_call, "invalid_args",
                                   "Expected int 'ht' in 10..17", nullptr,
                                   nullptr);
      return;
    }
    if (self->main_window != nullptr &&
        !gtk_window_is_maximized(self->main_window)) {
      GdkWindowEdge edge = GDK_WINDOW_EDGE_SOUTH_EAST;
      switch (ht) {
        case 10:
          edge = GDK_WINDOW_EDGE_WEST;
          break;
        case 11:
          edge = GDK_WINDOW_EDGE_EAST;
          break;
        case 12:
          edge = GDK_WINDOW_EDGE_NORTH;
          break;
        case 13:
          edge = GDK_WINDOW_EDGE_NORTH_WEST;
          break;
        case 14:
          edge = GDK_WINDOW_EDGE_NORTH_EAST;
          break;
        case 15:
          edge = GDK_WINDOW_EDGE_SOUTH;
          break;
        case 16:
          edge = GDK_WINDOW_EDGE_SOUTH_WEST;
          break;
        case 17:
          edge = GDK_WINDOW_EDGE_SOUTH_EAST;
          break;
        default:
          break;
      }
      gint root_x = 0;
      gint root_y = 0;
      if (get_pointer_root_position(self->main_window, &root_x, &root_y)) {
        gtk_window_begin_resize_drag(self->main_window, edge, 1, root_x, root_y,
                                     gtk_get_current_event_time());
      }
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "minimizeWindow") == 0) {
    if (self->main_window != nullptr) {
      gtk_window_iconify(self->main_window);
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "toggleMaximizeWindow") == 0) {
    if (self->main_window != nullptr) {
      if (gtk_window_is_maximized(self->main_window)) {
        gtk_window_unmaximize(self->main_window);
      } else {
        gtk_window_maximize(self->main_window);
      }
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "closeWindow") == 0) {
    if (self->main_window != nullptr) {
      gtk_window_close(self->main_window);
    }
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  if (g_strcmp0(method, "isWindowMaximized") == 0) {
    const gboolean maximized =
        self->main_window != nullptr &&
        gtk_window_is_maximized(self->main_window);
    g_autoptr(FlValue) result = fl_value_new_bool(maximized);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "getWindowState") == 0) {
    refresh_window_state_from_gtk(self);
    g_autoptr(FlValue) state = fl_value_new_map();
    fl_value_set_string_take(state, "maximized",
                             fl_value_new_bool(self->window_maximized));
    fl_value_set_string_take(state, "minimized",
                             fl_value_new_bool(self->window_minimized));
    fl_value_set_string_take(state, "focused",
                             fl_value_new_bool(self->window_focused));
    fl_method_call_respond_success(method_call, state, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

// === GTK Window & Flutter View Callbacks ===

static void first_frame_cb(MyApplication* self, FlView* view) {
  GtkWidget* window = gtk_widget_get_toplevel(GTK_WIDGET(view));
  if (window != nullptr && GTK_IS_WINDOW(window)) {
    gtk_widget_show(window);
  }
  refresh_window_state_from_gtk(self);
  emit_window_state_changed(self, TRUE);
}

static gboolean on_window_delete_event(GtkWidget* widget,
                                       GdkEvent* event,
                                       gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self->quitting) {
    if (self->close_to_mini_player && !self->mini_player_active) {
      invoke_channel_method(self, "onCloseToMiniPlayer", nullptr);
      return TRUE;
    }
    if (self->close_to_tray && self->tray_added) {
      hide_to_tray(self);
      return TRUE;
    }
  }
  return FALSE;
}

static gboolean on_window_state_event(GtkWidget* widget,
                                      GdkEventWindowState* event,
                                      gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (event != nullptr) {
    self->window_maximized =
        (event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0;
    self->window_minimized =
        (event->new_window_state & GDK_WINDOW_STATE_ICONIFIED) != 0;
  }
  if (self->main_window != nullptr) {
    self->window_focused =
        gtk_widget_get_visible(GTK_WIDGET(self->main_window)) &&
        !self->window_minimized && gtk_window_is_active(self->main_window);
  } else {
    self->window_focused = FALSE;
  }
  emit_window_state_changed(self, FALSE);
  return FALSE;
}

static void on_window_active_changed(GObject* object,
                                     GParamSpec* pspec,
                                     gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  refresh_window_state_from_gtk(self);
  emit_window_state_changed(self, FALSE);
}

static void on_window_destroy(GtkWidget* widget, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  cleanup_power_net(self);
  unregister_mpris(self);
  cleanup_tray(self);
  if (self->windows_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->windows_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->windows_channel);
  }
  self->fl_view = nullptr;
  self->main_window = nullptr;
}

// === GApplication Overrides ===

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->main_window != nullptr) {
    show_and_focus_window(self);
    return;
  }

  GtkSettings* settings = gtk_settings_get_default();
  if (settings != nullptr) {
    g_object_set(settings, "gtk-application-prefer-dark-theme", TRUE, nullptr);
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->main_window = window;

  gtk_window_set_title(window, kDefaultWindowTitle);
  gtk_window_set_icon_name(window, APPLICATION_ID);
  gtk_window_set_decorated(window, FALSE);
  gtk_window_set_default_size(window, kDefaultWindowWidth, kDefaultWindowHeight);
  gtk_window_set_position(window, GTK_WIN_POS_CENTER);

  GdkGeometry geometry = {};
  geometry.min_width = kMinWindowWidth;
  geometry.min_height = kMinWindowHeight;
  gtk_window_set_geometry_hints(window, nullptr, &geometry, GDK_HINT_MIN_SIZE);

  g_autofree gchar* icon_path = resolve_app_icon_path();
  if (icon_path != nullptr) {
    g_autoptr(GError) icon_error = nullptr;
    g_autoptr(GdkPixbuf) base_pixbuf =
        gdk_pixbuf_new_from_file(icon_path, &icon_error);
    if (base_pixbuf != nullptr) {
      GList* icon_list = nullptr;
      const gint sizes[] = {256, 128, 64, 48, 32, 16};
      for (gint sz : sizes) {
        GdkPixbuf* scaled =
            gdk_pixbuf_scale_simple(base_pixbuf, sz, sz, GDK_INTERP_BILINEAR);
        if (scaled != nullptr) {
          icon_list = g_list_append(icon_list, scaled);
        }
      }
      if (icon_list != nullptr) {
        gtk_window_set_icon_list(window, icon_list);
        g_list_free_full(icon_list, g_object_unref);
      } else {
        gtk_window_set_icon(window, base_pixbuf);
      }
    } else {
      g_warning("Failed to load window icon from %s: %s", icon_path,
                icon_error ? icon_error->message : "unknown error");
    }
  }

  g_signal_connect(window, "delete-event", G_CALLBACK(on_window_delete_event),
                   self);
  g_signal_connect(window, "window-state-event",
                   G_CALLBACK(on_window_state_event), self);
  g_signal_connect(window, "notify::is-active",
                   G_CALLBACK(on_window_active_changed), self);
  g_signal_connect(window, "destroy", G_CALLBACK(on_window_destroy), self);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  // Impeller OpenGLESSDF on Flutter Linux defaults to 0x MSAA and exhibits
  // jagged vector tessellation and frame-pacing hitches on high-Hz X11/Wayland
  // displays; prefer Skia OpenGL unless explicitly requested.
  const gchar* force_impeller = g_getenv("POLY_ENABLE_IMPELLER");
  if (force_impeller == nullptr || g_strcmp0(force_impeller, "1") != 0) {
    fl_dart_project_set_enable_impeller(project, FALSE);
  }
  // Keep Dart UI & VSync timer on Flutter's dedicated fml::MessageLoop
  // (nanosecond timerfd) instead of merging onto GLib's g_timeout_add(+1ms)
  // platform runner, which serializes UI builds behind X11 glTexImage2D
  // frame uploads and introduces 40-55 FPS frame-pacing judder on 180Hz monitors.
  const gchar* merge_ui = g_getenv("POLY_MERGE_UI_THREAD");
  if (merge_ui == nullptr || g_strcmp0(merge_ui, "1") != 0) {
    fl_dart_project_set_ui_thread_policy(
        project, FL_UI_THREAD_POLICY_RUN_ON_SEPARATE_THREAD);
  }
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  self->fl_view = view;

  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#141318");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  FlEngine* engine = fl_view_get_engine(view);
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->windows_channel = fl_method_channel_new(messenger, kChannelName,
                                                FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->windows_channel, handle_method_call, self, nullptr);

  self->power_net_channel = fl_method_channel_new(
      messenger, kPowerNetChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->power_net_channel, handle_power_net_method_call, self, nullptr);
  init_logind_power_net(self);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::command_line (single-instance + deep-link handoff).
static gint my_application_command_line(GApplication* application,
                                        GApplicationCommandLine* command_line) {
  MyApplication* self = MY_APPLICATION(application);

  gint argc = 0;
  g_auto(GStrv) argv =
      g_application_command_line_get_arguments(command_line, &argc);

  const gboolean first_launch = (self->main_window == nullptr);
  if (first_launch) {
    g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
    if (argc > 1 && argv != nullptr) {
      self->dart_entrypoint_arguments = g_strdupv(argv + 1);
    }
    g_application_activate(application);
  } else {
    show_and_focus_window(self);
  }

  for (gint i = 1; i < argc && argv != nullptr; ++i) {
    if (is_deep_link_arg(argv[i])) {
      dispatch_or_queue_deep_link(self, argv[i]);
    }
  }

  g_application_command_line_set_exit_status(command_line, 0);
  return 0;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);

  gdk_set_program_class(APPLICATION_ID);
  gtk_window_set_default_icon_name(APPLICATION_ID);

  GtkSettings* settings = gtk_settings_get_default();
  if (settings != nullptr) {
    g_object_set(settings, "gtk-application-prefer-dark-theme", TRUE, nullptr);
  }
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  cleanup_power_net(self);
  unregister_mpris(self);
  cleanup_tray(self);
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  cleanup_power_net(self);
  unregister_mpris(self);
  cleanup_tray(self);
  if (self->windows_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->windows_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->windows_channel);
  }
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_pointer(&self->tray_tooltip, g_free);
  g_clear_pointer(&self->current_title, g_free);
  g_clear_pointer(&self->current_artist, g_free);
  g_clear_pointer(&self->pending_deep_links, g_ptr_array_unref);
  g_clear_pointer(&self->mpris_node_info, g_dbus_node_info_unref);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->close_to_tray = TRUE;
  self->sleep_inhibit_fd = -1;
  self->tray_tooltip = g_strdup(kDefaultWindowTitle);
  self->current_title = g_strdup("");
  self->current_artist = g_strdup("");
  self->window_focused = TRUE;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);
  g_set_application_name(kDefaultWindowTitle);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_COMMAND_LINE,
                                     nullptr));
}
