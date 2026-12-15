#include "flutter_window.h"

#include <commctrl.h>
#include <propkey.h>
#include <propvarutil.h>
#include <shobjidl.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.System.Profile.h>

#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "mpv/display_mode_manager.h"
#include "mpv/mpv_plugin.h"

static constexpr wchar_t kWindowPlacementKey[] = L"Software\\TTPlay";
static constexpr wchar_t kWindowPlacementValue[] = L"WindowPlacement";

static UINT_PTR g_saveTimerId = 0;
static HWND g_mainHwnd = nullptr;
// When true, WM_WINDOWPOSCHANGED should not persist placement. Used while a
// native fullscreen toggle is in flux so we don't record the fullscreen rect
// as the user's last "normal" placement.
static bool g_suppressPlacementSave = false;

// Work around Flutter Windows accessibility crashes in flutter_windows.dll
// (flutter/flutter#195653, #198220, #198221, #175041): any background UIA/MSAA
// client (screenshot tools, IM clients, input helpers) sending WM_GETOBJECT
// permanently activates AccessibilityBridge for the session, exposing release
// null-dereference and use-after-free faults in HitTestSync / GetParent /
// AXNodeData. Pass WM_GETOBJECT through to Flutter only when explicitly opted
// in via TTPLAY_ENABLE_WINDOWS_A11Y=1 or when Windows reports an active screen
// reader.
static constexpr UINT_PTR kFlutterViewAccessibilitySubclassId = 0x54544131;  // "TTA1"
static constexpr DWORD kUiaRootObjectId = 0xFFFFFFE7u;  // UiaRootObjectId ((int)-25)

static bool ShouldAllowFlutterAccessibilityTree() {
  static const bool env_opted_in = []() {
    wchar_t buf[8]{};
    const DWORD len = ::GetEnvironmentVariableW(
        L"TTPLAY_ENABLE_WINDOWS_A11Y", buf, static_cast<DWORD>(sizeof(buf) / sizeof(buf[0])));
    return len == 1 && buf[0] == L'1';
  }();
  if (env_opted_in) {
    return true;
  }
  BOOL screen_reader_active = FALSE;
  if (::SystemParametersInfoW(SPI_GETSCREENREADER, 0, &screen_reader_active, 0) && screen_reader_active) {
    return true;
  }
  return false;
}

static LRESULT CALLBACK FlutterViewAccessibilitySubclassProc(
    HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam, UINT_PTR subclass_id, DWORD_PTR /*ref_data*/) {
  if (message == WM_NCDESTROY) {
    ::RemoveWindowSubclass(hwnd, FlutterViewAccessibilitySubclassProc, subclass_id);
    return ::DefSubclassProc(hwnd, message, wparam, lparam);
  }
  if (message == WM_GETOBJECT) {
    // Mirror FlutterWindow::OnGetObject: only the lower 32 bits carry the
    // object ID (lparam may be sign- or zero-extended on x64).
    const DWORD obj_id = static_cast<DWORD>(static_cast<DWORD_PTR>(lparam));
    const bool is_client_or_uia =
        obj_id == static_cast<DWORD>(OBJID_CLIENT) || obj_id == kUiaRootObjectId;
    if (is_client_or_uia && !ShouldAllowFlutterAccessibilityTree()) {
      // Bypass Flutter's WndProc and return the default Win32 HWND proxy
      // result (0) so AccessibilityBridge is never activated.
      return ::DefWindowProcW(hwnd, message, wparam, lparam);
    }
  }
  return ::DefSubclassProc(hwnd, message, wparam, lparam);
}

static void SaveWindowPlacement(HWND hwnd);

static void CALLBACK SaveTimerProc(HWND, UINT, UINT_PTR, DWORD) {
  if (g_mainHwnd) SaveWindowPlacement(g_mainHwnd);
  KillTimer(nullptr, g_saveTimerId);
  g_saveTimerId = 0;
}

static void WriteWindowPlacement(const WINDOWPLACEMENT& wp) {
  HKEY hKey;
  if (RegCreateKeyExW(
          HKEY_CURRENT_USER, kWindowPlacementKey, 0, nullptr, REG_OPTION_NON_VOLATILE, KEY_WRITE, nullptr, &hKey,
          nullptr) == ERROR_SUCCESS) {
    RegSetValueExW(hKey, kWindowPlacementValue, 0, REG_BINARY, reinterpret_cast<const BYTE*>(&wp), sizeof(wp));
    RegCloseKey(hKey);
  }
}

// GetWindowPlacement with Aero Snap folded in. A snapped window is "arranged":
// Windows keeps the pre-snap rect in rcNormalPosition and still reports
// SW_SHOWNORMAL, so persisting the raw placement restores the window where it
// was *before* the snap. Substitute the on-screen rect instead; there is no
// API to re-enter the snapped state, so relaunch lands a normal window on the
// same rect. IsWindowArranged is exported by user32 since Windows 10 1903 but
// has no header/import-lib declaration; older builds fall through unchanged.
static bool QueryWindowPlacement(HWND hwnd, WINDOWPLACEMENT* wp) {
  wp->length = sizeof(*wp);
  if (!GetWindowPlacement(hwnd, wp)) return false;

  using IsWindowArrangedFn = BOOL(WINAPI*)(HWND);
  static const IsWindowArrangedFn is_window_arranged =
      reinterpret_cast<IsWindowArrangedFn>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "IsWindowArranged"));
  if (!is_window_arranged || IsIconic(hwnd) || IsZoomed(hwnd) || !is_window_arranged(hwnd)) return true;

  // rcNormalPosition uses the window monitor's workspace inset, not the
  // primary work area's screen origin. LoadWindowPlacement reverses this.
  RECT rect{};
  if (!GetWindowRect(hwnd, &rect)) return true;
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi)) return true;
  OffsetRect(&rect, mi.rcMonitor.left - mi.rcWork.left, mi.rcMonitor.top - mi.rcWork.top);
  wp->rcNormalPosition = rect;
  return true;
}

static void SaveWindowPlacement(HWND hwnd) {
  // Never persist a hidden window: the exit path hides the window before its
  // multi-second teardown, and a save landing in that gap would record
  // SW_HIDE over the user's real show state.
  if (!IsWindowVisible(hwnd)) return;
  WINDOWPLACEMENT wp{};
  if (!QueryWindowPlacement(hwnd, &wp)) return;
  WriteWindowPlacement(wp);
}

// Loads the saved WINDOWPLACEMENT and applies it while keeping the window
// hidden; the first-frame callback in OnCreate performs the single show.
// Returns whether the window should be shown maximized.
static bool LoadWindowPlacement(HWND hwnd) {
  HKEY hKey;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kWindowPlacementKey, 0, KEY_READ, &hKey) != ERROR_SUCCESS) return false;

  WINDOWPLACEMENT wp{};
  wp.length = sizeof(wp);
  DWORD size = sizeof(wp);
  bool wasMaximized = false;

  if (RegQueryValueExW(hKey, kWindowPlacementValue, nullptr, nullptr, reinterpret_cast<BYTE*>(&wp), &size) ==
          ERROR_SUCCESS &&
      size == sizeof(wp)) {
    // A window minimized away from the maximized state stores SW_SHOWMINIMIZED
    // plus WPF_RESTORETOMAXIMIZED; both spellings mean "maximized" on relaunch.
    wasMaximized = wp.showCmd == SW_SHOWMAXIMIZED || (wp.flags & WPF_RESTORETOMAXIMIZED) != 0;

    // The saved monitor may be gone (undocked laptop, powered-off TV).
    // Resolve the saved rect's monitor before reversing its workspace inset.
    // On a miss, keep the size but fall back to the default creation position
    // so the window never restores invisible.
    RECT screenRect = wp.rcNormalPosition;
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    bool on_screen = false;
    if (GetMonitorInfoW(MonitorFromRect(&screenRect, MONITOR_DEFAULTTONEAREST), &mi)) {
      OffsetRect(&screenRect, mi.rcWork.left - mi.rcMonitor.left, mi.rcWork.top - mi.rcMonitor.top);
      on_screen = MonitorFromRect(&screenRect, MONITOR_DEFAULTTONULL) != nullptr;
    }
    if (!on_screen) {
      // GetWindowPlacement already expresses the creation rect in its own
      // monitor's workspace, including when the default monitor has an inset.
      WINDOWPLACEMENT current{};
      current.length = sizeof(current);
      if (!GetWindowPlacement(hwnd, &current)) {
        RegCloseKey(hKey);
        return false;
      }
      const LONG width = wp.rcNormalPosition.right - wp.rcNormalPosition.left;
      const LONG height = wp.rcNormalPosition.bottom - wp.rcNormalPosition.top;
      wp.rcNormalPosition.left = current.rcNormalPosition.left;
      wp.rcNormalPosition.top = current.rcNormalPosition.top;
      wp.rcNormalPosition.right = wp.rcNormalPosition.left + width;
      wp.rcNormalPosition.bottom = wp.rcNormalPosition.top + height;
    }

    // Apply hidden. A visible showCmd here would display a blank window at
    // the restored spot before Flutter has rendered anything.
    wp.showCmd = SW_HIDE;
    SetWindowPlacement(hwnd, &wp);
  }

  RegCloseKey(hKey);
  return wasMaximized;
}

static void DebounceSaveWindowPlacement(HWND hwnd) {
  g_mainHwnd = hwnd;
  if (g_saveTimerId) KillTimer(nullptr, g_saveTimerId);
  g_saveTimerId = SetTimer(nullptr, 0, 500, SaveTimerProc);
}

static void ConfigureLauncherTaskbarProperties(HWND hwnd) {
  DWORD required = ::GetEnvironmentVariableW(L"TTPLAY_LAUNCHER_EXE", nullptr, 0);
  if (required == 0) {
    return;
  }
  std::vector<wchar_t> buffer(required, L'\0');
  DWORD written = ::GetEnvironmentVariableW(L"TTPLAY_LAUNCHER_EXE", buffer.data(), required);
  if (written == 0 || written >= required) {
    return;
  }
  const std::wstring launcher_exe(buffer.data(), written);
  if (launcher_exe.empty()) {
    return;
  }

  IPropertyStore* store = nullptr;
  if (FAILED(::SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&store))) || !store) {
    return;
  }

  auto set_string_prop = [store](const PROPERTYKEY& key, const std::wstring& value) {
    PROPVARIANT pv;
    PropVariantInit(&pv);
    if (SUCCEEDED(::InitPropVariantFromString(value.c_str(), &pv))) {
      store->SetValue(key, pv);
      ::PropVariantClear(&pv);
    }
  };

  set_string_prop(PKEY_AppUserModel_ID, L"com.ttainet.TTPlay");
  set_string_prop(PKEY_AppUserModel_RelaunchCommand, L"\"" + launcher_exe + L"\"");
  set_string_prop(PKEY_AppUserModel_RelaunchDisplayNameResource, L"TTPlay");
  set_string_prop(PKEY_AppUserModel_RelaunchIconResource, launcher_exe + L",0");

  store->Commit();
  store->Release();
}

FlutterWindow::FlutterWindow(const flutter::DartProject& project) : project_(project) {}

FlutterWindow::~FlutterWindow() {
  // Clear the controller before destroying its child HWND can re-enter the
  // window procedure. Implicit member destruction leaves it visible there.
  Destroy();
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ =
      std::make_unique<flutter::FlutterViewController>(frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }

  HWND flutter_view_hwnd = flutter_controller_->view()->GetNativeWindow();
  if (flutter_view_hwnd != nullptr &&
      ::SetWindowSubclass(
          flutter_view_hwnd, FlutterViewAccessibilitySubclassProc, kFlutterViewAccessibilitySubclassId, 0)) {
    flutter_view_hwnd_ = flutter_view_hwnd;
  }

  RegisterPlugins(flutter_controller_->engine());

  MpvPlayerPluginRegisterWithRegistrar(flutter_controller_->engine()->GetRegistrarForPlugin("MpvPlayerPlugin"));
  MpvAudioPlayerPluginRegisterWithRegistrar(
      flutter_controller_->engine()->GetRegistrarForPlugin("MpvAudioPlayerPlugin"));

  RegisterWindowChannel();
  RegisterDeviceChannel();

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  HWND hwnd = GetHandle();
  ConfigureLauncherTaskbarProperties(hwnd);
  bool maximized = LoadWindowPlacement(hwnd);

  flutter_controller_->engine()->SetNextFrameCallback(
      [this, maximized]() { ::ShowWindow(this->GetHandle(), maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL); });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // Cancel any pending save timer and save immediately
  if (g_saveTimerId) {
    KillTimer(nullptr, g_saveTimerId);
    g_saveTimerId = 0;
  }
  g_mainHwnd = nullptr;
  // If still fullscreen at shutdown, persist the pre-fullscreen placement
  // rather than the fullscreen rect so the next launch restores correctly.
  if (is_fullscreen_ && placement_before_fullscreen_.length != 0) {
    WriteWindowPlacement(placement_before_fullscreen_);
  } else {
    SaveWindowPlacement(GetHandle());
  }

  window_channel_ = nullptr;
  device_channel_ = nullptr;

  if (flutter_view_hwnd_ != nullptr) {
    if (::IsWindow(flutter_view_hwnd_)) {
      ::RemoveWindowSubclass(
          flutter_view_hwnd_, FlutterViewAccessibilitySubclassProc, kFlutterViewAccessibilitySubclassId);
    }
    flutter_view_hwnd_ = nullptr;
  }

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message, WPARAM const wparam, LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result = flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam, lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_DISPLAYCHANGE:
      // One bounded, serialized retry for a display that may have reconnected.
      mpv::DisplayModeManager::RecoverIfNeeded();
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_WINDOWPOSCHANGED:
      // Don't persist placement while fullscreen, mid-toggle, or hidden — the
      // rect would overwrite the user's real window position or show state.
      if (flutter_controller_ && !is_fullscreen_ && !g_suppressPlacementSave && IsWindowVisible(hwnd)) {
        DebounceSaveWindowPlacement(hwnd);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

// ---------------------------------------------------------------------------
// Native fullscreen (com.ttai.ttplay/window method channel)
//
// Works around window_manager 0.5.1's multi-monitor fullscreen bug where the
// window ends up on the wrong monitor and renders only a fragment of the
// Flutter surface. We:
//   1) Resolve the target monitor by the current window's center point
//      (robust across DPI and restore transitions).
//   2) Save WINDOWPLACEMENT + styles once.
//   3) Strip WS_OVERLAPPEDWINDOW and move+size in a single SetWindowPos so
//      Flutter only relayouts once, at the final DPI/size.
//   4) On exit, restore styles and WINDOWPLACEMENT, re-maximizing if needed.
//
// The channel also carries setDarkMode, the app's frame theme: window_manager's
// setBrightness cannot make the caption darker than the OS app theme.
// ---------------------------------------------------------------------------
void FlutterWindow::RegisterWindowChannel() {
  auto messenger = flutter_controller_->engine()->messenger();
  window_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.ttai.ttplay/window", &flutter::StandardMethodCodec::GetInstance());

  window_channel_->SetMethodCallHandler([this](
                                            const flutter::MethodCall<flutter::EncodableValue>& call,
                                            std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    const std::string& name = call.method_name();
    if (name == "setFullScreen") {
      bool value = false;
      if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto it = args->find(flutter::EncodableValue("isFullScreen"));
        if (it != args->end()) {
          if (const bool* b = std::get_if<bool>(&it->second)) value = *b;
        }
      }
      SetNativeFullScreen(value);
      result->Success();
    } else if (name == "isFullScreen") {
      result->Success(flutter::EncodableValue(is_fullscreen_));
    } else if (name == "setDarkMode") {
      const bool* dark = std::get_if<bool>(call.arguments());
      if (dark == nullptr) {
        result->Error("invalid_arguments", "setDarkMode expects a bool");
        return;
      }
      SetDarkMode(*dark);
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
}

void FlutterWindow::RegisterDeviceChannel() {
  device_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "com.ttai.ttplay/device",
      &flutter::StandardMethodCodec::GetInstance());
  device_channel_->SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "getPublisherSystemId") {
      result->NotImplemented();
      return;
    }
    try {
      using namespace winrt::Windows::System::Profile;
      const auto info = SystemIdentification::GetSystemIdForPublisher();
      if (info.Source() == SystemIdentificationSource::None) {
        result->Success();
        return;
      }
      const auto buffer = info.Id();
      std::vector<uint8_t> bytes(buffer.Length());
      winrt::Windows::Storage::Streams::DataReader::FromBuffer(buffer).ReadBytes(bytes);
      result->Success(flutter::EncodableValue(std::move(bytes)));
    } catch (const winrt::hresult_error&) {
      result->Error("system_id_unavailable", "Windows could not read the publisher system ID");
    }
  });
}

void FlutterWindow::NotifyFullScreenChanged() {
  if (!window_channel_) return;
  window_channel_->InvokeMethod("onFullScreenChanged", std::make_unique<flutter::EncodableValue>(is_fullscreen_));
}

void FlutterWindow::SetNativeFullScreen(bool fullscreen) {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  if (fullscreen == is_fullscreen_) return;

  g_suppressPlacementSave = true;
  // Also cancel any pending save so a WM_WINDOWPOSCHANGED just before the
  // toggle doesn't fire SaveTimerProc mid-transition.
  if (g_saveTimerId) {
    KillTimer(nullptr, g_saveTimerId);
    g_saveTimerId = 0;
  }

  if (fullscreen) {
    // Resolve target monitor first — if this fails we bail before mutating
    // any saved state, so a subsequent exit call has nothing stale to act on.
    RECT wr{};
    ::GetWindowRect(hwnd, &wr);
    // Center point is stable across maximize/straddle cases where
    // MonitorFromWindow would resolve to the neighbor monitor.
    POINT center{(wr.left + wr.right) / 2, (wr.top + wr.bottom) / 2};
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (!::GetMonitorInfoW(::MonitorFromPoint(center, MONITOR_DEFAULTTONEAREST), &mi)) {
      g_suppressPlacementSave = false;
      return;
    }

    // Save pre-fullscreen state (showCmd inside the placement carries the
    // maximize bit, so no separate flag is needed).
    QueryWindowPlacement(hwnd, &placement_before_fullscreen_);
    style_before_fullscreen_ = ::GetWindowLongPtr(hwnd, GWL_STYLE);
    ex_style_before_fullscreen_ = ::GetWindowLongPtr(hwnd, GWL_EXSTYLE);

    // Strip frame/caption. Stripping WS_OVERLAPPEDWINDOW alone is enough to
    // make the following SetWindowPos use the given rect exactly — no need
    // to ShowWindow(SW_SHOWNORMAL) first (would cause a second relayout).
    ::SetWindowLongPtr(hwnd, GWL_STYLE, style_before_fullscreen_ & ~WS_OVERLAPPEDWINDOW);
    ::SetWindowLongPtr(
        hwnd, GWL_EXSTYLE,
        ex_style_before_fullscreen_ & ~(WS_EX_DLGMODALFRAME | WS_EX_WINDOWEDGE | WS_EX_CLIENTEDGE | WS_EX_STATICEDGE));

    const RECT& r = mi.rcMonitor;
    ::SetWindowPos(
        hwnd, HWND_TOP, r.left, r.top, r.right - r.left, r.bottom - r.top,
        SWP_FRAMECHANGED | SWP_NOZORDER | SWP_NOACTIVATE);

    is_fullscreen_ = true;
  } else {
    if (style_before_fullscreen_ != 0) {
      ::SetWindowLongPtr(hwnd, GWL_STYLE, style_before_fullscreen_);
      ::SetWindowLongPtr(hwnd, GWL_EXSTYLE, ex_style_before_fullscreen_);
    }

    if (placement_before_fullscreen_.length == sizeof(WINDOWPLACEMENT)) {
      WINDOWPLACEMENT wp = placement_before_fullscreen_;
      if (wp.showCmd == SW_SHOWMINIMIZED) wp.showCmd = SW_SHOWNORMAL;
      ::SetWindowPlacement(hwnd, &wp);
    }

    // Force a frame refresh so restored chrome paints.
    ::SetWindowPos(
        hwnd, nullptr, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);

    is_fullscreen_ = false;
    placement_before_fullscreen_ = {};
    style_before_fullscreen_ = 0;
    ex_style_before_fullscreen_ = 0;
  }

  g_suppressPlacementSave = false;
  NotifyFullScreenChanged();
}
