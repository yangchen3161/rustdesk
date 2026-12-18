#include "flutter_window.h"

#include <desktop_drop/desktop_drop_plugin.h>
#include <desktop_multi_window/desktop_multi_window_plugin.h>
#include <texture_rgba_renderer/texture_rgba_renderer_plugin_c_api.h>
#include <flutter_gpu_texture_renderer/flutter_gpu_texture_renderer_plugin_c_api.h>

#include "flutter/generated_plugin_registrant.h"

#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <windows.h>

#include <optional>
#include <memory>

#include "win32_desktop.h"

namespace {

// If the window is resized between the creation of the Flutter surface and the
// present of the first frame - which is what the PowerToys FancyZones option
// "Move newly created windows to their last known zone" does - the embedder's
// resize synchronization enters kResizeStarted and from then on only presents
// frames that match the new size. A frame already generated for the old size
// is rejected, nothing schedules a matching one, and the window stays white
// until a real resize re-enters OnWindowSizeChanged, which resets the resize
// target and resends the window metrics. That is why minimize/restore heals
// it; ForceChildRefresh() below does the same programmatically.
// https://github.com/rustdesk/rustdesk/issues/6756
// https://github.com/flutter/flutter/issues/159630
//
// The timer below drives that recovery. Two subtleties, verified against the
// embedder sources (identical in 3.24.5 and 3.44.0):
// - FlutterViewController::ForceRedraw() only schedules a frame when NO resize
//   is pending (resize_status_ == kDone), so it cannot heal the wedge above.
//   It is kept as a cheap first kick for the case it was designed for: a
//   window created hidden and shown later, with nothing scheduling a frame.
// - The SetNextFrameCallback used to detect the first frame fires when a frame
//   is GENERATED (raster thread), even if the resize gate then rejects its
//   present. So it must not be the only stop condition: one final
//   ForceChildRefresh() is issued to guarantee a present at the current size.
//   Note this premise is not load-bearing, and the redundancy is deliberate:
//   if the callback in fact only fired on a successful present, then
//   first_frame_rendered_ would stay false and the timer below would keep
//   nudging until it healed.
// This also relies on HandleTopLevelWindowProc not consuming WM_TIMER (no
// plugin registers a delegate for it today).
constexpr UINT_PTR kForceRedrawTimerId = 0xFB15;
constexpr UINT kForceRedrawIntervalMs = 200;
// Give up eventually (with a log), so a genuinely stuck engine doesn't keep a
// timer alive forever. 25 * 200ms covers slow starts comfortably.
constexpr UINT kForceRedrawMaxTries = 25;
// Wait a couple of non-flashing ForceRedraw() ticks after the window actually
// becomes visible before attempting a single fallback ForceChildRefresh() if
// no post-show frame has arrived or an external post-show resize (e.g.
// FancyZones) wedged FlutterWindowsView in kResizeStarted.
constexpr UINT kForceRedrawChildRefreshTick = 3;

// A nonzero intermediate width can time out before Flutter resizes its surface.
// Restoring the old width then leaves that intermediate resize pending. Zero
// width resends metrics without creating a new resize target, as in the plugin.
// Returns true only when the child HWND had non-zero dimensions and the refresh
// actually executed.
bool ForceChildRefresh(HWND child) {
  if (!child) {
    return false;
  }
  // FancyZones can queue a hide before the Flutter view is reparented.
  if ((GetWindowLongPtr(child, GWL_STYLE) & WS_VISIBLE) == 0) {
    ShowWindow(child, SW_SHOWNA);
  }
  RECT rect;
  if (!GetWindowRect(child, &rect)) {
    return false;
  }
  LONG width = rect.right - rect.left;
  LONG height = rect.bottom - rect.top;
  if (width <= 0 || height <= 0) {
    return false;
  }
  SetWindowPos(child, nullptr, 0, 0, 0, height,
               SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOMOVE | SWP_FRAMECHANGED);
  SetWindowPos(child, nullptr, 0, 0, width, height,
               SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOMOVE | SWP_FRAMECHANGED);
  return true;
}

HWND ResolveTopLevelWindow(HWND fallback_hwnd, flutter::FlutterView* view) {
  if (fallback_hwnd != nullptr && IsWindow(fallback_hwnd)) {
    return fallback_hwnd;
  }
  if (view == nullptr) {
    return nullptr;
  }
  HWND child = view->GetNativeWindow();
  if (child == nullptr) {
    return nullptr;
  }
  HWND root = GetAncestor(child, GA_ROOT);
  return root != nullptr ? root : child;
}

// Returns true only on Windows 10 2004 (Build 19041) or later, where
// WDA_EXCLUDEFROMCAPTURE (0x11) omits the window from screen capture instead
// of falling back to WDA_MONITOR (0x01) opaque black-box rendering.
bool SupportsWdaExcludeFromCapture() {
  using RtlGetVersionFn = LONG(WINAPI*)(OSVERSIONINFOW*);
  HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
  if (!ntdll) {
    return false;
  }
  auto rtl_get_version = reinterpret_cast<RtlGetVersionFn>(
      GetProcAddress(ntdll, "RtlGetVersion"));
  if (!rtl_get_version) {
    return false;
  }
  OSVERSIONINFOW osvi{};
  osvi.dwOSVersionInfoSize = sizeof(osvi);
  if (rtl_get_version(&osvi) != 0) {
    return false;
  }
  return osvi.dwMajorVersion > 10 ||
         (osvi.dwMajorVersion == 10 && osvi.dwBuildNumber >= 19041);
}

void RegisterHostMethodChannel(flutter::BinaryMessenger* messenger,
                               HWND target_hwnd) {
  if (!messenger) {
    return;
  }
  flutter::MethodChannel<> channel(
      messenger, "org.rustdesk.rustdesk/host",
      &flutter::StandardMethodCodec::GetInstance());

  channel.SetMethodCallHandler(
      [target_hwnd](const flutter::MethodCall<>& call,
                    std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() == "bumpMouse") {
          const auto* arguments = call.arguments();
          int dx = 0;
          int dy = 0;
          if (arguments != nullptr) {
            if (std::holds_alternative<flutter::EncodableMap>(*arguments)) {
              const auto& argsMap = std::get<flutter::EncodableMap>(*arguments);
              auto dxIt = argsMap.find(flutter::EncodableValue("dx"));
              auto dyIt = argsMap.find(flutter::EncodableValue("dy"));
              if ((dxIt != argsMap.end()) &&
                  std::holds_alternative<int>(dxIt->second)) {
                dx = std::get<int>(dxIt->second);
              }
              if ((dyIt != argsMap.end()) &&
                  std::holds_alternative<int>(dyIt->second)) {
                dy = std::get<int>(dyIt->second);
              }
            } else if (std::holds_alternative<flutter::EncodableList>(
                           *arguments)) {
              const auto& argsList =
                  std::get<flutter::EncodableList>(*arguments);
              if ((argsList.size() >= 1) &&
                  std::holds_alternative<int>(argsList[0])) {
                dx = std::get<int>(argsList[0]);
              }
              if ((argsList.size() >= 2) &&
                  std::holds_alternative<int>(argsList[1])) {
                dy = std::get<int>(argsList[1]);
              }
            }
          }
          bool succeeded = Win32Desktop::BumpMouse(dx, dy);
          result->Success(flutter::EncodableValue(succeeded));
          return;
        }
        if (call.method_name() == "setAlwaysOnTop") {
          bool enabled = false;
          const auto* arguments = call.arguments();
          if (arguments != nullptr &&
              std::holds_alternative<flutter::EncodableMap>(*arguments)) {
            const auto& argsMap = std::get<flutter::EncodableMap>(*arguments);
            auto it = argsMap.find(flutter::EncodableValue("enabled"));
            if (it != argsMap.end() &&
                std::holds_alternative<bool>(it->second)) {
              enabled = std::get<bool>(it->second);
            }
          }
          if (!target_hwnd || !IsWindow(target_hwnd)) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          BOOL ok = SetWindowPos(
              target_hwnd, enabled ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
              SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
          result->Success(flutter::EncodableValue(ok != FALSE));
          return;
        }
        if (call.method_name() == "setExcludeFromCapture") {
          bool enabled = false;
          const auto* arguments = call.arguments();
          if (arguments != nullptr &&
              std::holds_alternative<flutter::EncodableMap>(*arguments)) {
            const auto& argsMap = std::get<flutter::EncodableMap>(*arguments);
            auto it = argsMap.find(flutter::EncodableValue("enabled"));
            if (it != argsMap.end() &&
                std::holds_alternative<bool>(it->second)) {
              enabled = std::get<bool>(it->second);
            }
          }
          if (!target_hwnd || !IsWindow(target_hwnd)) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          // WDA_EXCLUDEFROMCAPTURE (0x11) requires Windows 10 2004+ (Build
          // 19041+). Earlier Windows builds treat 0x11 as WDA_MONITOR (0x01),
          // rendering an opaque black box in remote capture, so fail closed to
          // false without calling SetWindowDisplayAffinity on older builds.
          if (enabled && !SupportsWdaExcludeFromCapture()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          constexpr DWORD kWdaNone = 0x00000000;
          constexpr DWORD kWdaExcludeFromCapture = 0x00000011;
          BOOL ok = SetWindowDisplayAffinity(
              target_hwnd, enabled ? kWdaExcludeFromCapture : kWdaNone);
          result->Success(flutter::EncodableValue(ok != FALSE));
          return;
        }
        result->NotImplemented();
      });
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  if (callback_alive_) {
    *callback_alive_ = false;
  }
  flutter_controller_.reset();
}

void FlutterWindow::RegisterNextFrameCallback() {
  if (!flutter_controller_ || !flutter_controller_->engine()) {
    return;
  }
  auto alive = callback_alive_;
  flutter_controller_->engine()->SetNextFrameCallback([alive, this]() {
    if (!alive || !*alive) {
      return;
    }
    frame_after_show_ = true;
  });
}

void FlutterWindow::ArmPostShowRecovery(HWND hwnd, bool require_visible) {
  if (!flutter_controller_ || !hwnd ||
      (require_visible && !IsWindowVisible(hwnd)) || IsIconic(hwnd)) {
    return;
  }
  force_redraw_tries_ = 0;
  child_refresh_attempted_ = false;
  frame_after_show_ = false;
  post_show_resize_seen_ = false;
  RegisterNextFrameCallback();
  // Kick a cheap, non-flashing redraw immediately. In the normal non-wedged
  // startup path this presents cleanly and completes on the first timer tick
  // without ever invoking ForceChildRefresh().
  flutter_controller_->ForceRedraw();
  SetTimer(hwnd, kForceRedrawTimerId, kForceRedrawIntervalMs, nullptr);
  recovery_timer_active_ = true;
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  RegisterHostMethodChannel(flutter_controller_->engine()->messenger(),
                            GetHandle());

  DesktopMultiWindowSetWindowCreatedCallback([](void *controller) {
    auto *flutter_view_controller =
        reinterpret_cast<flutter::FlutterViewController *>(controller);
    if (!flutter_view_controller) {
      return;
    }
    auto *registry = flutter_view_controller->engine();
    if (!registry) {
      return;
    }
    DesktopDropPluginRegisterWithRegistrar(
        registry->GetRegistrarForPlugin("DesktopDropPlugin"));
    TextureRgbaRendererPluginCApiRegisterWithRegistrar(
        registry->GetRegistrarForPlugin("TextureRgbaRendererPlugin"));
    FlutterGpuTextureRendererPluginCApiRegisterWithRegistrar(
        registry->GetRegistrarForPlugin("FlutterGpuTextureRendererPluginCApi"));
    HWND subwindow_hwnd =
        ResolveTopLevelWindow(nullptr, flutter_view_controller->view());
    RegisterHostMethodChannel(registry->messenger(), subwindow_hwnd);
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // Track engine frames without arming kForceRedrawTimerId while the top-level
  // window is hidden (before Dart finishes initEnv/runApp/windowManager.show):
  // firing ForceChildRefresh every 200ms during startup starves the platform
  // thread and causes intense multi-second window flashing. Arm recovery once
  // the window actually becomes visible in WM_SHOWWINDOW (or immediately if
  // already visible and not minimized).
  RegisterNextFrameCallback();
  if (IsWindowVisible(GetHandle()) && !IsIconic(GetHandle())) {
    ArmPostShowRecovery(GetHandle());
  }

  return true;
}

void FlutterWindow::OnDestroy() {
  if (callback_alive_) {
    *callback_alive_ = false;
  }
  if (HWND hwnd = GetHandle()) {
    KillTimer(hwnd, kForceRedrawTimerId);
  }
  recovery_timer_active_ = false;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Observe minimize BEFORE plugin delegates run: WindowManagerPlugin consumes
  // WM_SIZE(SIZE_MINIMIZED) and returns 0, so waiting until after
  // HandleTopLevelWindowProc would leave was_minimized_ permanently false.
  if (message == WM_SIZE && wparam == SIZE_MINIMIZED) {
    was_minimized_ = true;
    if (recovery_timer_active_) {
      KillTimer(hwnd, kForceRedrawTimerId);
      recovery_timer_active_ = false;
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_TIMER:
      if (wparam == kForceRedrawTimerId) {
        if (!flutter_controller_ || !IsWindowVisible(hwnd) || IsIconic(hwnd)) {
          if (IsIconic(hwnd)) {
            was_minimized_ = true;
          }
          KillTimer(hwnd, kForceRedrawTimerId);
          recovery_timer_active_ = false;
        } else if (frame_after_show_ && !post_show_resize_seen_) {
          // A fresh frame was generated after the window became visible and no
          // external post-show resize invalidated it: done without flashing.
          KillTimer(hwnd, kForceRedrawTimerId);
          recovery_timer_active_ = false;
        } else if (++force_redraw_tries_ > kForceRedrawMaxTries) {
          // Not std::cerr: the runner only attaches a console when started from
          // one or under a debugger (see main.cpp), and this fires on end-user
          // machines. OutputDebugString is readable with DebugView there.
          OutputDebugStringA(
              "rustdesk: Flutter window did not render its first frame, "
              "giving up.\n");
          KillTimer(hwnd, kForceRedrawTimerId);
          recovery_timer_active_ = false;
        } else if (force_redraw_tries_ >= kForceRedrawChildRefreshTick &&
                   !child_refresh_attempted_) {
          // Visible for ~600ms without a confirmed post-show frame (e.g.
          // pre-show resize wedge, hidden-start --cm / tray restore wedge, or
          // FancyZones post-show resize): run at most ONE ForceChildRefresh
          // for this show cycle, never looping it every 200ms.
          frame_after_show_ = false;
          RegisterNextFrameCallback();
          if (ForceChildRefresh(flutter_controller_->view()->GetNativeWindow())) {
            child_refresh_attempted_ = true;
            post_show_resize_seen_ = false;
          }
        } else {
          flutter_controller_->ForceRedraw();
        }
        return 0;
      }
      break;
    case WM_SHOWWINDOW:
      // Cancel recovery when hidden; arm fresh post-show recovery whenever the
      // window becomes visible (including initial show, hidden-start --cm, and
      // tray restore). Note WM_SHOWWINDOW(TRUE) fires BEFORE USER32 sets
      // WS_VISIBLE, so require_visible must be false here.
      if (wparam == FALSE) {
        KillTimer(hwnd, kForceRedrawTimerId);
        recovery_timer_active_ = false;
      } else if (wparam == TRUE) {
        was_minimized_ = IsIconic(hwnd) != FALSE;
        ArmPostShowRecovery(hwnd, /*require_visible=*/false);
      }
      break;
    case WM_SIZE:
      // Let Win32Window::MessageHandler resize child_content_ after updating
      // our recovery state (do not return early here).
      if (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) {
        if (was_minimized_) {
          was_minimized_ = false;
          if (IsWindowVisible(hwnd)) {
            ArmPostShowRecovery(hwnd);
          }
        } else if (recovery_timer_active_ && LOWORD(lparam) > 0 &&
                   HIWORD(lparam) > 0) {
          // External resize while visible during startup (e.g. FancyZones):
          // mark resize seen so a rejected old-size frame cannot stop recovery
          // before a single ForceChildRefresh heals kResizeStarted.
          post_show_resize_seen_ = true;
          frame_after_show_ = false;
          RegisterNextFrameCallback();
        }
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
