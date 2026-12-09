// d3d12mtl backend: presentation pacing (split out of present.mm, 2026-12-02).
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// - App and window state: active, minimized, hidden (Mission Control, another Space, covered). While the
//   game cannot be seen, presents skip CAMetalLayer drawables (they would wait for nextDrawable's 1 s timeout).
// - Display sync: always on, so a game with VSync off does not tear in direct-to-display presentation.
// - Frame latency limit (D3D12MTL_MAX_FRAME_LATENCY).
// - Display capture guard (D3D12MTL_CAPTURE_GUARD): Wine's capture after Cmd+Tab.
#include "present_internal.hpp"
#import <CoreGraphics/CGGeometry.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <mach/mach_time.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>
#include <string>
#include <vector>

namespace d3d12mtl::backend {

static std::atomic<bool> g_app_active{true};
static std::atomic<bool> g_win_minimized{false};
static std::atomic<bool> g_win_occluded{false}; // all real game windows are not visible (Mission Control, another Space, covered)
static std::atomic<double> g_app_fg_resume_at{0.0};

// Main-thread helper: returns true only when the app has at least one real visible non-miniaturized
// window (>= 64x64, ignoring tiny Wine helper/message windows) and ALL of them are occluded.
static bool app_windows_occluded(NSUInteger *out_state = nullptr) {
  Class nsapp_cls = objc_getClass("NSApplication");
  if (!nsapp_cls) return false;
  id app = ((id (*)(id, SEL))objc_msgSend)((id)nsapp_cls, sel_registerName("sharedApplication"));
  if (!app || ![app respondsToSelector:sel_registerName("windows")]) return false;
  NSArray *wins = ((NSArray *(*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
  if (!wins) return false;
  int real_count = 0;
  NSUInteger last_st = 0;
  for (id w in wins) {
    if (![w respondsToSelector:@selector(occlusionState)] || ![w respondsToSelector:sel_registerName("isVisible")]) continue;
    if (!((BOOL (*)(id, SEL))objc_msgSend)(w, sel_registerName("isVisible"))) continue;
    if ([w respondsToSelector:sel_registerName("isMiniaturized")] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(w, sel_registerName("isMiniaturized"))) continue;
    if ([w respondsToSelector:sel_registerName("frame")]) {
#if defined(__x86_64__)
      const CGRect fr = ((CGRect (*)(id, SEL))objc_msgSend_stret)(w, sel_registerName("frame"));
#else
      const CGRect fr = ((CGRect (*)(id, SEL))objc_msgSend)(w, sel_registerName("frame"));
#endif
      if (fr.size.width < 64.0 || fr.size.height < 64.0) continue;
    }
    real_count++;
    const NSUInteger st = ((NSUInteger (*)(id, SEL))objc_msgSend)(w, sel_registerName("occlusionState"));
    last_st = st;
    if (st & (1u << 1)) { // NSWindowOcclusionStateVisible
      if (out_state) *out_state = st;
      return false;
    }
  }
  if (out_state) *out_state = last_st;
  return real_count > 0;
}

void ensure_app_lifecycle_observers() {
  static std::once_flag once;
  std::call_once(once, [] {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (!nc) return;
    NSOperationQueue *mq = [NSOperationQueue mainQueue];
    auto on_resign = ^(NSNotification *) {
      g_app_active.store(false, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    };
    auto on_active = ^(NSNotification *) {
      g_app_active.store(true, std::memory_order_release);
      g_win_minimized.store(false, std::memory_order_release);
      NSUInteger st = 0;
      const bool occluded = app_windows_occluded(&st);
      if (g_win_occluded.exchange(occluded) != occluded)
        BLOG("window %s on activate (occlusion state %#lx)", occluded ? "hidden" : "visible again", (unsigned long)st);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    };
    [nc addObserverForName:@"NSApplicationWillResignActiveNotification" object:nil queue:mq usingBlock:on_resign];
    [nc addObserverForName:@"NSApplicationDidResignActiveNotification" object:nil queue:mq usingBlock:on_resign];
    [nc addObserverForName:@"NSApplicationWillBecomeActiveNotification" object:nil queue:mq usingBlock:on_active];
    [nc addObserverForName:@"NSApplicationDidBecomeActiveNotification" object:nil queue:mq usingBlock:on_active];
    // Mission Control / Exposé, another Space, or a covering window: CAMetalLayer hands out no drawable for an
    // invisible window until nextDrawable times out (1 s each), and frame generation asks for 2-3 a frame. While
    // all real app windows are occluded, presents are skipped like those of an inactive app.
    [nc addObserverForName:@"NSWindowDidChangeOcclusionStateNotification" object:nil queue:mq usingBlock:^(NSNotification *n) {
      id win = n.object;
      if (!win || ![win respondsToSelector:@selector(occlusionState)]) return;
      if (!((BOOL (*)(id, SEL))objc_msgSend)(win, sel_registerName("isVisible"))) return;
      if ([win respondsToSelector:sel_registerName("frame")]) {
#if defined(__x86_64__)
        const CGRect fr = ((CGRect (*)(id, SEL))objc_msgSend_stret)(win, sel_registerName("frame"));
#else
        const CGRect fr = ((CGRect (*)(id, SEL))objc_msgSend)(win, sel_registerName("frame"));
#endif
        if (fr.size.width < 64.0 || fr.size.height < 64.0) return;
      }
      NSUInteger st = 0;
      const bool occluded = app_windows_occluded(&st);
      if (g_win_occluded.exchange(occluded) != occluded) {
        BLOG("window %s (occlusion state %#lx)", occluded ? "hidden" : "visible again", (unsigned long)st);
        g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
      }
    }];
    [nc addObserverForName:@"NSWindowWillMiniaturizeNotification" object:nil queue:mq usingBlock:^(NSNotification *) {
      g_win_minimized.store(true, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    }];
    [nc addObserverForName:@"NSWindowDidDeminiaturizeNotification" object:nil queue:mq usingBlock:^(NSNotification *) {
      g_win_minimized.store(false, std::memory_order_release);
      g_app_fg_resume_at.store(CACurrentMediaTime() + 0.65, std::memory_order_release);
    }];
  });
}

bool present_app_active() {
  return g_app_active.load(std::memory_order_acquire) && !g_win_minimized.load(std::memory_order_acquire) &&
         !g_win_occluded.load(std::memory_order_acquire);
}

bool present_fg_allowed() {
  return present_app_active() && CACurrentMediaTime() >= g_app_fg_resume_at.load(std::memory_order_acquire);
}


std::string pacing_state_text() {
  char b[96];
  snprintf(b, sizeof(b), "app active %d, minimized %d, window hidden %d", (int)g_app_active.load(), (int)g_win_minimized.load(),
           (int)g_win_occluded.load());
  return b;
}

// Always synchronised with the display (2026-12-02): with the game's VSync off, displaySyncEnabled = NO tears
// visibly in direct-to-display (captured, full screen) presentation; on a 120 Hz panel the sync costs at most
// ~8 ms of latency. D3D12MTL_ALLOW_TEARING=1 follows the game's sync interval as before.
bool pacing_display_sync(uint32_t sync_interval) {
  ensure_app_lifecycle_observers();
  static const bool allow_tearing = getenv("D3D12MTL_ALLOW_TEARING") && getenv("D3D12MTL_ALLOW_TEARING")[0] == '1';
  return (allow_tearing ? sync_interval > 0 : true) && present_fg_allowed();
}

// Adaptive hardware frame pacing (D3D12MTL_FRAME_PACE, live, default 1) and optional FPS cap
// (D3D12MTL_FPS_LIMIT, live, default 0) via CAMetalDrawable presentAfterMinimumDuration:, plus
// real CoreAnimation presentedTime telemetry (D3D12MTL_PACE_LOG=1 or D3D12MTL_PROFILE=1).
void pacing_present_drawable(SwapChain *S, id<CAMetalDrawable> drawable, uint32_t sync_interval) {
  static const bool pace_log_on =
      (getenv("D3D12MTL_PACE_LOG") && getenv("D3D12MTL_PACE_LOG")[0] == '1') ||
      (getenv("D3D12MTL_PROFILE") && getenv("D3D12MTL_PROFILE")[0] == '1');
  const int pace_mode = (int)live_value("D3D12MTL_FRAME_PACE", 1);
  const double fps_limit = live_value("D3D12MTL_FPS_LIMIT", 0);
  const double pace_frac = live_value("D3D12MTL_PACE_FRAC", 0.92);
  const double pace_margin_ms = live_value("D3D12MTL_PACE_MARGIN_MS", 2.5);

  const double now = CACurrentMediaTime();
  if (S->pace_last > 0.0) {
    const double dt = now - S->pace_last;
    if (dt >= 0.004 && dt <= 0.125) {
      if (S->pace_ema <= 0.0) {
        S->pace_ema = dt;
      } else {
        const double alpha = (dt < S->pace_ema) ? 0.25 : 0.12;
        S->pace_ema += alpha * (dt - S->pace_ema);
      }
    } else if (dt > 0.125) {
      S->pace_ema = 0.0;
    }
  }
  S->pace_last = now;

  double min_dur = 0.0;
  const bool synced = present_fg_allowed() && pacing_display_sync(sync_interval);
  if (synced) {
    if (pace_mode > 0 && S->pace_ema > (1.0 / 85.0)) {
      min_dur = std::clamp(S->pace_ema * pace_frac - pace_margin_ms * 0.001, 0.0, 0.045);
    }
    if (fps_limit >= 10.0) {
      min_dur = std::max(min_dur, std::max(0.0, (1.0 / fps_limit) - 0.0015));
    }
  } else if (fps_limit >= 10.0 && present_fg_allowed()) {
    // GAP-D-08 / P5: honor D3D12MTL_FPS_LIMIT even under -dxm-allow-tearing using mach_wait_until (0 busy-spin).
    const double period = 1.0 / fps_limit;
    if (S->fps_cap_next_t <= 0.0 || now - S->fps_cap_next_t > 0.25) {
      S->fps_cap_next_t = now + period;
    } else {
      const double wait_s = S->fps_cap_next_t - now;
      if (wait_s > 0.0002 && wait_s < 0.25) {
        static mach_timebase_info_data_t tb = [] { mach_timebase_info_data_t t{}; mach_timebase_info(&t); return t; }();
        const uint64_t wait_ns = (uint64_t)(wait_s * 1e9);
        const uint64_t ticks = (wait_ns * (uint64_t)tb.denom) / (uint64_t)tb.numer;
        mach_wait_until(mach_absolute_time() + ticks);
      }
      S->fps_cap_next_t += period;
    }
  }

  if (pace_log_on) {
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
      const double pt = d.presentedTime;
      if (pt <= 0.0) return;
      static std::mutex &pm = *new std::mutex;
      static double prev_pt = 0.0, t0 = 0.0, sum = 0.0, sum2 = 0.0;
      static std::vector<double> &dts = *new std::vector<double>;
      std::lock_guard<std::mutex> lk(pm);
      if (t0 == 0.0) t0 = pt;
      if (prev_pt > 0.0) {
        const double dt = pt - prev_pt;
        if (dt > 0.0 && dt < 1.0 && dts.size() < 4096) {
          dts.push_back(dt);
          sum += dt;
          sum2 += dt * dt;
        }
      }
      prev_pt = pt;
      if (pt - t0 >= 5.0 && dts.size() >= 10) {
        const size_t n = dts.size();
        const double mean = sum / (double)n;
        const double var = std::max(0.0, sum2 / (double)n - mean * mean);
        const double sd = std::sqrt(var);
        std::sort(dts.begin(), dts.end());
        const double p50 = dts[n / 2];
        const double p95 = dts[std::min(n - 1, (size_t)(n * 0.95))];
        const double p99 = dts[std::min(n - 1, (size_t)(n * 0.99))];
        const double mn = dts.front();
        const double mx = dts.back();
        BLOG("present pacing: %zu frames, mean %.2f ms (%.1f fps), sd %.2f ms, p50 %.2f, p95 %.2f, p99 %.2f, min %.2f, max %.2f ms (min_dur %.2f ms, mode %d)",
             n, mean * 1000.0, mean > 0.0 ? 1.0 / mean : 0.0, sd * 1000.0,
             p50 * 1000.0, p95 * 1000.0, p99 * 1000.0, mn * 1000.0, mx * 1000.0,
             min_dur * 1000.0, pace_mode);
        dts.clear();
        sum = sum2 = 0.0;
        t0 = pt;
      }
    }];
  }

  if (min_dur > 0.001) [drawable presentAfterMinimumDuration:min_dur];
  else [drawable present];
}

// D3D12MTL_MAX_FRAME_LATENCY (live, 0 = off): the game's present thread waits until at most this many
// presented frames are still unfinished on the GPU, so the CPU does not run ahead and input reaches the
// screen sooner (as NVIDIA Reflex / AMD Anti-Lag do). The wait is bounded (100 ms) and skipped while
// the app is inactive or its window hidden.
void pacing_after_present(SwapChain *S, Queue *q) {
  if (q) {
      // GAP-D-01: respect explicit D3D12MTL_MAX_FRAME_LATENCY env/live file first, else PE-side NVAPI Reflex / SwapChain override.
      const int env_lim = (int)live_value("D3D12MTL_MAX_FRAME_LATENCY", -1.0);
      const int lim = env_lim >= 0 ? env_lim : (S->reflex_latency >= 0 ? S->reflex_latency : 0);
      S->latency_marks.push_back(q->submits);
      while ((int)S->latency_marks.size() > std::max(lim, 1) + 8) S->latency_marks.pop_front();
      // How many presented frames the GPU has not finished yet (before any wait), and the time waited.
      static double st_t0 = CACurrentMediaTime(), st_wait = 0; static uint64_t st_n = 0, st_depth = 0;
      const uint64_t done = q->timeline.signaledValue;
      for (uint64_t m : S->latency_marks) st_depth += m > done ? 1 : 0;
      st_n++;
      if (lim > 0 && present_app_active()) {
        const double tw = CACurrentMediaTime();
        while ((int)S->latency_marks.size() > lim) {
          const uint64_t v = S->latency_marks.front();
          S->latency_marks.pop_front();
          if ((int)S->latency_marks.size() < lim) break;
          if (q->timeline.signaledValue < v) [q->timeline waitUntilSignaledValue:v timeoutMS:100];
        }
        st_wait += CACurrentMediaTime() - tw;
      }
      if (const double now = CACurrentMediaTime(); now - st_t0 > 5) {
        BLOG("frame latency: limit %d, %.2f presented frames unfinished on the GPU at a present (avg), present waited %.1f ms a frame",
             lim, st_n ? (double)st_depth / st_n : 0.0, st_n ? st_wait * 1000 / st_n : 0.0);
        st_t0 = now; st_wait = 0; st_n = st_depth = 0;
      }
    }
}

// D3D12MTL_CAPTURE_GUARD=1 (the Steam tool sets it with CaptureDisplaysForFullscreen): Wine's Mac driver
// releases the captured displays at Cmd+Tab; when the game is brought back, it looks for a full-screen
// window (updateFullscreenWindows) before Unreal has restored its minimized window, finds none, and the
// game stays composited by WindowServer (~20 % of the GPU in Expedition 33). Twice a second, on the main
// thread: when the app is active and the swap chain's window is visible, not minimized, covers its screen
// and that display is not captured for 1 s, ask Wine's controller to look again (the same call it makes
// itself; it captures only if its own window counts as full screen). Logs each change.
void capture_guard(SwapChain *S) {
  static const bool on = getenv("D3D12MTL_CAPTURE_GUARD") && getenv("D3D12MTL_CAPTURE_GUARD")[0] == '1';
  if (!on || !S->layer) return;
  static double last = 0;
  const double now = CACurrentMediaTime();
  if (now - last < 0.5) return;
  last = now;
  static std::atomic<bool> busy{false};
  if (busy.exchange(true)) return;
  CAMetalLayer *layer = S->layer;
  dispatch_async(dispatch_get_main_queue(), ^{
    @autoreleasepool {
      static int streak = 0, state = -1; // state: 0 n/a, 1 captured, 2 not captured
      auto msg_b = [](id o, const char *sel) { return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
      auto msg_o = [](id o, const char *sel) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
      auto msg_r = [](id o, const char *sel) { return ((CGRect (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); };
      int now_state = 0;
      id ctl = nil;
      Class wc = NSClassFromString(@"WineApplicationController");
      if (wc && [(id)wc respondsToSelector:sel_registerName("sharedController")]) ctl = msg_o((id)wc, "sharedController");
      // Wine's own record of the capture (CGDisplayIsCaptured is no longer supported by macOS)
      auto captured = [&]() -> bool {
        BOOL v = NO;
        @try { v = [[ctl valueForKey:@"displaysCapturedForFullscreen"] boolValue]; } @catch (id) {}
        return v;
      };
      id app = msg_o((id)NSClassFromString(@"NSApplication"), "sharedApplication");
      id view = (id)layer.delegate;
      id win = view && [view respondsToSelector:sel_registerName("window")] ? msg_o(view, "window") : nil;
      id screen = win ? msg_o(win, "screen") : nil;
      const bool active = app && msg_b(app, "isActive"), visible = win && msg_b(win, "isVisible"),
                 mini = win && msg_b(win, "isMiniaturized");
      CGRect wf = win ? msg_r(win, "frame") : CGRectZero;
      const CGRect sf = screen ? msg_r(screen, "frame") : CGRectZero;
      // When switching from Exclusive Fullscreen to Borderless, macOS/winemac can leave a screen-sized
      // borderless window shifted below the menu bar (e.g. y = -37..-66), exposing the menu bar and
      // forcing Composited mode (~20% GPU). Snap it back to the screen frame so Wine captures it.
      if (ctl && active && present_fg_allowed() && visible && !mini && win && screen && !CGRectEqualToRect(wf, sf) &&
          fabs(wf.size.width - sf.size.width) <= 1.0 && fabs(wf.size.height - sf.size.height) <= 1.0) {
        const NSUInteger mask = ((NSUInteger (*)(id, SEL))objc_msgSend)(win, sel_registerName("styleMask"));
        if (!(mask & 1 /* NSWindowStyleMaskTitled */)) {
          ((void (*)(id, SEL, CGRect, BOOL))objc_msgSend)(win, sel_registerName("setFrame:display:"), sf, YES);
          wf = msg_r(win, "frame");
          if (CGRectEqualToRect(wf, sf)) {
            if ([ctl respondsToSelector:sel_registerName("updateFullscreenWindows")]) {
              ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("updateFullscreenWindows"));
              if ([ctl respondsToSelector:sel_registerName("adjustWindowLevels")])
                ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("adjustWindowLevels"));
            }
            BLOG("display capture: snapped displaced borderless window back to screen (%.0fx%.0f), captured=%d",
                 sf.size.width, sf.size.height, (int)captured());
          }
        }
      }
      if (ctl && active && visible && !mini && CGRectEqualToRect(wf, sf)) {
        if (!layer.opaque) layer.opaque = YES;
        if (win) {
          if (!msg_b(win, "isOpaque")) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setOpaque:"), YES);
          if (msg_b(win, "hasShadow")) ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHasShadow:"), NO);
        }
        now_state = captured() ? 1 : 2;
      }
      if (now_state != state) {
        BLOG("display capture: %s (active %d, visible %d, minimized %d, window %.0f,%.0f %.0fx%.0f, screen %.0fx%.0f)",
             now_state == 1 ? "full-screen window, display captured (direct)"
             : now_state == 2 ? "full-screen window, display NOT captured (composited)"
                              : "not applicable",
             (int)active, (int)visible, (int)mini, wf.origin.x, wf.origin.y, wf.size.width, wf.size.height, sf.size.width,
             sf.size.height);
        state = now_state;
      }
      // D3D12MTL_TEST_CMDTAB (live, tests only): 1 = what Wine does at Cmd+Tab (release the capture, activate
      // another app); 3 = the same with the window minimized first; 2 = bring this app back to the front.
      static int test_step = 0;
      const int want = (int)live_value("D3D12MTL_TEST_CMDTAB", 0);
      if (want != test_step) {
        test_step = want;
        if ((want == 1 || want == 3) && [ctl respondsToSelector:sel_registerName("handleCommandTab")]) {
          BLOG("display capture test: Cmd+Tab away%s", want == 3 ? ", window minimized" : "");
          if (want == 3 && win) ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("miniaturize:"), nil);
          ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("handleCommandTab"));
        } else if (want == 2 && app) {
          BLOG("display capture test: back to the game");
          ((void (*)(id, SEL, BOOL))objc_msgSend)(app, sel_registerName("activateIgnoringOtherApps:"), YES);
        }
      }
      streak = now_state == 2 ? streak + 1 : 0;
      if (streak >= 2) {
        streak = 0;
        BOOL wine_fs = NO;
        @try { wine_fs = [[win valueForKey:@"fullscreen"] boolValue]; } @catch (id) {}
        if ([ctl respondsToSelector:sel_registerName("updateFullscreenWindows")]) {
          ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("updateFullscreenWindows"));
          if ([ctl respondsToSelector:sel_registerName("adjustWindowLevels")])
            ((void (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("adjustWindowLevels"));
        }
        BLOG("display capture: asked Wine to capture again (its window full screen: %d): %s", (int)wine_fs,
             captured() ? "captured" : "still not captured");
      }
    }
    busy = false;
  });
}


} // namespace d3d12mtl::backend
