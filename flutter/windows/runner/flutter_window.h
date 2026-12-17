#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void ArmPostShowRecovery(HWND hwnd, bool require_visible = true);
  void RegisterNextFrameCallback();

  // The project to run.
  flutter::DartProject project_;

  // Guard token cleared before tearing down flutter_controller_ so any queued
  // engine frame callback cannot touch destroyed members. Declared before
  // flutter_controller_ so destruction tears down the controller first.
  std::shared_ptr<bool> callback_alive_ = std::make_shared<bool>(true);

  // Whether the engine has generated a frame after the most recent visible
  // show/restore or post-show resize.
  bool frame_after_show_ = false;

  // True if a non-minimized WM_SIZE arrived during the post-show recovery
  // window (e.g. PowerToys FancyZones moving a newly shown window), where
  // SetNextFrameCallback may still fire for a rejected old-size frame.
  bool post_show_resize_seen_ = false;

  // Whether kForceRedrawTimerId is currently armed.
  bool recovery_timer_active_ = false;

  // Tracks minimized state so restoring from minimized re-arms recovery.
  bool was_minimized_ = false;

  // Number of force-redraw attempts made since the window became visible.
  UINT force_redraw_tries_ = 0;

  // Guard so ForceChildRefresh() (which briefly collapses the child HWND width
  // to 0 and back) runs at most once per show/restore cycle if the visible
  // window stays wedged, preventing repetitive startup flicker.
  bool child_refresh_attempted_ = false;

  // The Flutter instance hosted by this window (declared last so it is
  // destroyed before the state members above).
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
