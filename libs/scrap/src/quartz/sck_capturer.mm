#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <dlfcn.h>
#include <memory>
#include <mutex>
#include <set>
#include <unordered_map>
#include <vector>

#if !__has_feature(objc_arc)
#error "sck_capturer.mm must be compiled with -fobjc-arc"
#endif

typedef void (*ScrapSckFrameCallback)(void *user_data, IOSurfaceRef surface);
typedef void (*ScrapSckStopCallback)(void *user_data);

namespace {

struct SckRuntimeSymbols {
    bool initialized = false;
    bool supported = false;
    void *handle = nullptr;
    Class clsShareableContent = Nil;
    Class clsContentFilter = Nil;
    Class clsStreamConfiguration = Nil;
    Class clsStream = Nil;
    NSString *frameInfoStatusKey = nil;
};

static std::once_flag g_sckInitOnce;
static SckRuntimeSymbols g_sck;

static const SckRuntimeSymbols &GetSckSymbols() {
    std::call_once(g_sckInitOnce, []() {
        g_sck.initialized = true;
        if (@available(macOS 12.3, *)) {
            g_sck.handle = dlopen(
                "/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit",
                RTLD_LAZY | RTLD_LOCAL);
            if (!g_sck.handle) {
                return;
            }
            g_sck.clsShareableContent = NSClassFromString(@"SCShareableContent");
            g_sck.clsContentFilter = NSClassFromString(@"SCContentFilter");
            g_sck.clsStreamConfiguration = NSClassFromString(@"SCStreamConfiguration");
            g_sck.clsStream = NSClassFromString(@"SCStream");
            auto *statusKeyPtr = reinterpret_cast<NSString *const *>(
                dlsym(g_sck.handle, "SCStreamFrameInfoStatus"));
            if (statusKeyPtr != nullptr) {
                g_sck.frameInfoStatusKey = *statusKeyPtr;
            }
            if (g_sck.clsShareableContent != Nil &&
                g_sck.clsContentFilter != Nil &&
                g_sck.clsStreamConfiguration != Nil &&
                g_sck.clsStream != Nil) {
                g_sck.supported = true;
            }
        }
    });
    return g_sck;
}

struct SckCapturerBox;

} // namespace

@interface ScrapSckStreamDelegate : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
    std::weak_ptr<SckCapturerBox> _box;
}
@end

namespace {

struct SckCapturerBox {
    uint32_t display_id = 0;
    uint32_t expected_width = 0;
    uint32_t expected_height = 0;
    bool show_cursor = false;
    ScrapSckFrameCallback frame_cb = nullptr;
    ScrapSckStopCallback stop_cb = nullptr;
    void *user_data = nullptr;
    std::mutex cb_mutex;
    std::mutex stream_op_mutex;
    std::atomic<bool> alive{true};
    std::atomic<bool> frames_enabled{false};
    std::atomic<bool> stopped{false};
    // Guarded by cb_mutex: retains the latest valid pre-enable frame so static desktops
    // deliver an initial frame immediately when frames_enabled flips true (or discarded if
    // the exclusion filter changed during startCaptureWithCompletionHandler:).
    IOSurfaceRef pending_initial_surface = nullptr;
    // Immutable after construction (before publication in g_activeCapturers); released only
    // in ~SckCapturerBox() once every shared_ptr holder has dropped.
    id stream = nil; // SCStream *
    ScrapSckStreamDelegate *delegate = nil;
    dispatch_queue_t sample_queue = nil;

    ~SckCapturerBox() {
        if (pending_initial_surface != nullptr) {
            CFRelease(pending_initial_surface);
            pending_initial_surface = nullptr;
        }
    }
};

static std::timed_mutex g_sckUpdateMutex;
static std::mutex g_sckStateMutex;
static std::unordered_map<uint32_t, uint64_t> g_sckDisplayCancelGen;
static std::vector<uint32_t> g_excludedWindowIDs;
// Best-effort excluded process IDs (e.g. host `--cm` status bar window). Kept
// strictly separate from fail-closed Privacy Wallpaper `g_excludedWindowIDs` so
// a missing/hidden `--cm` window never aborts screen capture.
static std::vector<int32_t> g_bestEffortExcludedPids;
static std::atomic<uint64_t> g_bestEffortRetryGen{0};
static std::vector<std::shared_ptr<SckCapturerBox>> g_activeCapturers;

static dispatch_queue_t GetSckBestEffortQueue() {
    static dispatch_queue_t queue = nullptr;
    static std::once_flag once;
    std::call_once(once, []() {
        queue = dispatch_queue_create("com.kapidesk.scrap.sck.best_effort", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

struct SckCreateGeneration {
    uint32_t displayId;
    uint64_t generation;
};

static uint64_t GenerationForDisplayLocked(uint32_t displayId) {
    const auto it = g_sckDisplayCancelGen.find(displayId);
    return it == g_sckDisplayCancelGen.end() ? 0 : it->second;
}

static bool CreateCancelledForDisplay(const SckCreateGeneration &createGen) {
    std::lock_guard<std::mutex> lock(g_sckStateMutex);
    return GenerationForDisplayLocked(createGen.displayId) != createGen.generation;
}

static bool WaitForSck(dispatch_semaphore_t sem, int64_t timeoutMs,
                       const SckCreateGeneration *createGen = nullptr) {
    if (!createGen) {
        return dispatch_semaphore_wait(
            sem, dispatch_time(DISPATCH_TIME_NOW, timeoutMs * NSEC_PER_MSEC)) == 0;
    }
    using namespace std::chrono;
    const auto deadline = steady_clock::now() + milliseconds(timeoutMs);
    while (!CreateCancelledForDisplay(*createGen)) {
        const auto left = duration_cast<nanoseconds>(deadline - steady_clock::now());
        if (left <= nanoseconds::zero()) {
            return false;
        }
        const auto slice = std::min(left, nanoseconds(milliseconds(25)));
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, slice.count())) == 0) {
            return !CreateCancelledForDisplay(*createGen);
        }
    }
    return false;
}

static void StopSckStreamAsync(std::shared_ptr<SckCapturerBox> box, dispatch_semaphore_t done) {
    static dispatch_queue_t cleanupQueue =
        dispatch_queue_create("com.kapidesk.scrap.sck.cleanup", DISPATCH_QUEUE_CONCURRENT);
    dispatch_async(cleanupQueue, ^{
        @autoreleasepool {
            if (@available(macOS 12.3, *)) {
                std::lock_guard<std::mutex> opLock(box->stream_op_mutex);
                SCStream *stream = (SCStream *)box->stream;
                [stream stopCaptureWithCompletionHandler:^(NSError *_Nullable error) {
                    (void)error;
                    // Retain the stream and its delegate through completion, even after timeout.
                    box->stopped.store(true, std::memory_order_release);
                    if (done) {
                        dispatch_semaphore_signal(done);
                    }
                }];
            }
        }
    });
}

static void AbortAndStopSckBox(const std::shared_ptr<SckCapturerBox> &box) {
    if (!box) {
        return;
    }
    {
        std::lock_guard<std::mutex> lock(g_sckStateMutex);
        g_activeCapturers.erase(
            std::remove(g_activeCapturers.begin(), g_activeCapturers.end(), box),
            g_activeCapturers.end());
    }
    {
        std::lock_guard<std::mutex> lock(box->cb_mutex);
        box->frames_enabled.store(false, std::memory_order_release);
        box->alive.store(false, std::memory_order_release);
        box->frame_cb = nullptr;
        box->stop_cb = nullptr;
        box->user_data = nullptr;
        if (box->pending_initial_surface != nullptr) {
            CFRelease(box->pending_initial_surface);
            box->pending_initial_surface = nullptr;
        }
    }
    if (box->stream != nil) {
        dispatch_semaphore_t stopSem = dispatch_semaphore_create(0);
        StopSckStreamAsync(box, stopSem);
        WaitForSck(stopSem, 400);
    }
}

static id FetchShareableContentSync(int64_t timeoutMs, const SckCreateGeneration *createGen = nullptr) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported || (createGen && CreateCancelledForDisplay(*createGen))) {
        return nil;
    }
    if ([NSThread isMainThread]) {
        return nil;
    }
    __block id fetched = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    if (@available(macOS 12.3, *)) {
        using GetContentFn = void (*)(id, SEL, BOOL, BOOL,
                                      void (^)(id _Nullable, NSError *_Nullable));
        SEL sel = @selector(getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:);
        GetContentFn fn = reinterpret_cast<GetContentFn>(
            [sck.clsShareableContent methodForSelector:sel]);
        if (!fn) {
            return nil;
        }
        fn(sck.clsShareableContent, sel, NO, NO,
           ^(id _Nullable content, NSError *_Nullable error) {
               if (!error && content != nil) {
                   fetched = content;
               }
               dispatch_semaphore_signal(sem);
           });
    } else {
        return nil;
    }
    if (!WaitForSck(sem, timeoutMs, createGen)) {
        return nil;
    }
    return fetched;
}

static id FindDisplayInContent(id content, uint32_t display_id) {
    if (!content) return nil;
    if (@available(macOS 12.3, *)) {
        SCShareableContent *sc = (SCShareableContent *)content;
        for (SCDisplay *disp in sc.displays) {
            if ((uint32_t)disp.displayID == display_id) {
                return disp;
            }
        }
    }
    return nil;
}

static NSArray *CollectExcludedWindows(id content,
                                       const std::vector<uint32_t> &strict_ids,
                                       const std::vector<int32_t> &best_effort_pids,
                                       size_t *strict_matched_out,
                                       size_t *best_effort_onscreen_out) {
    NSMutableArray *result = [NSMutableArray array];
    size_t strictMatched = 0;
    size_t bestEffortOnScreen = 0;
    if (content && (!strict_ids.empty() || !best_effort_pids.empty())) {
        std::set<uint32_t> strictWanted(strict_ids.begin(), strict_ids.end());
        std::set<int32_t> pidWanted(best_effort_pids.begin(), best_effort_pids.end());
        std::set<uint32_t> strictFound;
        std::set<uint32_t> addedWindowIds;
        if (@available(macOS 12.3, *)) {
            SCShareableContent *sc = (SCShareableContent *)content;
            for (SCWindow *win in sc.windows) {
                uint32_t wid = (uint32_t)win.windowID;
                bool matchedStrict = strictWanted.count(wid) > 0;
                bool matchedPid = false;
                if (!pidWanted.empty() && win.owningApplication != nil) {
                    matchedPid = pidWanted.count((int32_t)win.owningApplication.processID) > 0;
                }
                if (matchedStrict || matchedPid) {
                    if (addedWindowIds.insert(wid).second) {
                        [result addObject:win];
                    }
                    if (matchedStrict) {
                        strictFound.insert(wid);
                    }
                    if (matchedPid && win.isOnScreen) {
                        bestEffortOnScreen += 1;
                    }
                }
            }
        }
        strictMatched = strictFound.size();
    }
    if (strict_matched_out) {
        *strict_matched_out = strictMatched;
    }
    if (best_effort_onscreen_out) {
        *best_effort_onscreen_out = bestEffortOnScreen;
    }
    return result;
}

static id BuildContentFilter(id scDisplay, NSArray *excludedWindows) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported || !scDisplay) {
        return nil;
    }
    if (@available(macOS 12.3, *)) {
        id allocated = [sck.clsContentFilter alloc];
        return [(SCContentFilter *)allocated initWithDisplay:(SCDisplay *)scDisplay
                                            excludingWindows:excludedWindows ?: @[]];
    }
    return nil;
}

// Re-applies stream configuration after a content-filter change so ScreenCaptureKit
// immediately emits a fresh post-exclusion frame even on a completely static desktop.
// Caller must hold box.stream_op_mutex.
static void NudgeSckStreamFrameLocked(id streamObj, const SckCapturerBox &box,
                                      const SckCreateGeneration *createGen = nullptr) {
    if (!box.alive.load(std::memory_order_acquire) ||
        box.stopped.load(std::memory_order_acquire)) {
        return;
    }
    const auto &sck = GetSckSymbols();
    if (!sck.supported || !streamObj || sck.clsStreamConfiguration == Nil) {
        return;
    }
    if (@available(macOS 12.3, *)) {
        SCStream *stream = (SCStream *)streamObj;
        SCStreamConfiguration *cfg =
            (SCStreamConfiguration *)[[sck.clsStreamConfiguration alloc] init];
        cfg.width = box.expected_width;
        cfg.height = box.expected_height;
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.showsCursor = box.show_cursor ? YES : NO;
        cfg.scalesToFit = YES;
        cfg.queueDepth = 3;
        cfg.minimumFrameInterval = CMTimeMake(1, 60);
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [stream updateConfiguration:cfg
                  completionHandler:^(NSError *_Nullable error) {
                      (void)error;
                      dispatch_semaphore_signal(sem);
                  }];
        WaitForSck(sem, 400, createGen);
    }
}

static void ScheduleBestEffortExclusionPass(uint64_t gen, size_t retryIndex);

static void ApplyBestEffortExclusionPass(uint64_t gen, size_t retryIndex) {
    static constexpr int64_t kRetryDelaysMs[] = {150, 350, 700, 1200, 2000};
    static constexpr size_t kMaxRetries = sizeof(kRetryDelaysMs) / sizeof(kRetryDelaysMs[0]);

    const auto &sck = GetSckSymbols();
    if (!sck.supported) {
        return;
    }
    if (g_bestEffortRetryGen.load(std::memory_order_acquire) != gen) {
        return;
    }

    bool needRetry = false;
    {
        std::lock_guard<std::timed_mutex> updateLock(g_sckUpdateMutex);
        if (g_bestEffortRetryGen.load(std::memory_order_acquire) != gen) {
            return;
        }
        std::vector<uint32_t> strictIds;
        std::vector<int32_t> bestEffortPids;
        std::vector<std::shared_ptr<SckCapturerBox>> snapshot;
        {
            std::lock_guard<std::mutex> lock(g_sckStateMutex);
            strictIds = g_excludedWindowIDs;
            bestEffortPids = g_bestEffortExcludedPids;
            snapshot = g_activeCapturers;
        }
        if (snapshot.empty()) {
            return;
        }

        if (@available(macOS 12.3, *)) {
            @autoreleasepool {
                id content = FetchShareableContentSync(500);
                if (!content) {
                    needRetry = !bestEffortPids.empty();
                } else {
                    size_t strictMatched = 0;
                    size_t bestEffortOnScreen = 0;
                    NSArray *excludedWindows = CollectExcludedWindows(
                        content, strictIds, bestEffortPids, &strictMatched, &bestEffortOnScreen);
                    if (!strictIds.empty() && strictMatched < strictIds.size()) {
                        // Never weaken an active fail-closed privacy wallpaper filter.
                        needRetry = true;
                    } else {
                        bool allUpdated = true;
                        for (const auto &box : snapshot) {
                            if (!box) {
                                continue;
                            }
                            std::lock_guard<std::mutex> opLock(box->stream_op_mutex);
                            if (!box->alive.load(std::memory_order_acquire) ||
                                box->stopped.load(std::memory_order_acquire)) {
                                continue;
                            }
                            SCStream *stream = (SCStream *)box->stream;
                            if (!stream) {
                                continue;
                            }
                            id scDisplay = FindDisplayInContent(content, box->display_id);
                            if (!scDisplay) {
                                allUpdated = false;
                                continue;
                            }
                            id filter = BuildContentFilter(scDisplay, excludedWindows);
                            if (!filter) {
                                allUpdated = false;
                                continue;
                            }
                            __block BOOL ok = NO;
                            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                            [stream updateContentFilter:(SCContentFilter *)filter
                                      completionHandler:^(NSError *_Nullable error) {
                                          ok = (error == nil);
                                          dispatch_semaphore_signal(sem);
                                      }];
                            dispatch_time_t deadline =
                                dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC);
                            if (dispatch_semaphore_wait(sem, deadline) == 0 && ok) {
                                NudgeSckStreamFrameLocked(stream, *box);
                            } else if (box->alive.load(std::memory_order_acquire) &&
                                       !box->stopped.load(std::memory_order_acquire)) {
                                allUpdated = false;
                            }
                        }
                        needRetry = !allUpdated ||
                                    (!bestEffortPids.empty() && bestEffortOnScreen == 0);
                    }
                }
            }
        }
    }

    if (needRetry && retryIndex < kMaxRetries &&
        g_bestEffortRetryGen.load(std::memory_order_acquire) == gen) {
        int64_t delayMs = kRetryDelaysMs[retryIndex];
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
            GetSckBestEffortQueue(),
            ^{
                ApplyBestEffortExclusionPass(gen, retryIndex + 1);
            });
    }
}

static void ScheduleBestEffortExclusionPass(uint64_t gen, size_t retryIndex) {
    dispatch_async(GetSckBestEffortQueue(), ^{
        ApplyBestEffortExclusionPass(gen, retryIndex);
    });
}

} // namespace

@implementation ScrapSckStreamDelegate

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type API_AVAILABLE(macos(12.3)) {
    (void)stream;
    if (type != SCStreamOutputTypeScreen || sampleBuffer == nullptr) {
        return;
    }
    auto box = _box.lock();
    if (!box || !box->alive.load(std::memory_order_acquire)) {
        return;
    }
    // Check SCFrameStatus attachment when available:
    // - 5 (SCFrameStatusStopped): mark stream stopped and notify stop_cb.
    // - 0 (SCFrameStatusComplete) / 4 (SCFrameStatusStarted): valid frame.
    const auto &sck = GetSckSymbols();
    if (sck.frameInfoStatusKey != nil) {
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        if (attachments != nullptr && CFArrayGetCount(attachments) > 0) {
            CFDictionaryRef dict =
                static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
            if (dict != nullptr) {
                const void *statusVal =
                    CFDictionaryGetValue(dict, (__bridge const void *)sck.frameInfoStatusKey);
                if (statusVal != nullptr) {
                    NSNumber *statusNum = (__bridge NSNumber *)statusVal;
                    NSInteger status = [statusNum integerValue];
                    if (status == 5 /* SCFrameStatusStopped */) {
                        box->stopped.store(true, std::memory_order_release);
                        std::lock_guard<std::mutex> lock(box->cb_mutex);
                        if (box->alive.load(std::memory_order_acquire) && box->stop_cb != nullptr) {
                            box->stop_cb(box->user_data);
                        }
                        return;
                    }
                    if (status != 0 /* SCFrameStatusComplete */ &&
                        status != 4 /* SCFrameStatusStarted */) {
                        return;
                    }
                }
            }
        }
    }
    CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (imageBuffer == nullptr) {
        return;
    }
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(imageBuffer);
    if (surface == nullptr) {
        return;
    }
    size_t surfW = IOSurfaceGetWidth(surface);
    size_t surfH = IOSurfaceGetHeight(surface);
    if (surfW != (size_t)box->expected_width || surfH != (size_t)box->expected_height) {
        return;
    }
    std::lock_guard<std::mutex> lock(box->cb_mutex);
    if (!box->alive.load(std::memory_order_acquire)) {
        return;
    }
    if (!box->frames_enabled.load(std::memory_order_acquire)) {
        if (box->pending_initial_surface != nullptr) {
            CFRelease(box->pending_initial_surface);
        }
        CFRetain(surface);
        box->pending_initial_surface = surface;
        return;
    }
    if (box->frame_cb != nullptr) {
        box->frame_cb(box->user_data, surface);
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error API_AVAILABLE(macos(12.3)) {
    (void)stream;
    (void)error;
    auto box = _box.lock();
    if (!box) {
        return;
    }
    box->stopped.store(true, std::memory_order_release);
    std::lock_guard<std::mutex> lock(box->cb_mutex);
    if (box->alive.load(std::memory_order_acquire) && box->stop_cb != nullptr) {
        box->stop_cb(box->user_data);
    }
}

@end

extern "C" bool ScrapSckIsSupported(void) {
    return GetSckSymbols().supported;
}

extern "C" bool ScrapSckHasStrictExcludedWindows(void) {
    std::lock_guard<std::mutex> lock(g_sckStateMutex);
    return !g_excludedWindowIDs.empty();
}

extern "C" void ScrapSckCancelPendingCreatesForDisplay(uint32_t displayId) {
    std::lock_guard<std::mutex> lock(g_sckStateMutex);
    ++g_sckDisplayCancelGen[displayId];
}

extern "C" uint64_t ScrapSckCreateCancelGenerationForDisplay(uint32_t displayId) {
    std::lock_guard<std::mutex> lock(g_sckStateMutex);
    return GenerationForDisplayLocked(displayId);
}

// Some macOS sessions reject both stream APIs. Resolve this legacy API at runtime
// because recent SDKs mark it unavailable even when the OS still exports it.
extern "C" bool ScrapCGDisplayCopyBGRA(uint32_t displayID, size_t width, size_t height,
                                        uint8_t *pixels) {
    using CreateImage = CGImageRef (*)(CGDirectDisplayID);
    static auto createImage = reinterpret_cast<CreateImage>(dlsym(RTLD_DEFAULT, "CGDisplayCreateImage"));
    if (!createImage || !width || !height || !pixels) {
        return false;
    }
    @autoreleasepool {
        CGImageRef image = createImage(displayID);
        if (!image) {
            return false;
        }
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(
            pixels, width, height, 8, width * 4, colorSpace,
            static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(colorSpace);
        if (context) {
            CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
            CGContextRelease(context);
        }
        CGImageRelease(image);
        return context != nullptr;
    }
}

extern "C" void *ScrapSckCapturerCreate(uint32_t display_id,
                                        uint32_t width,
                                        uint32_t height,
                                        bool show_cursor,
                                        ScrapSckFrameCallback frame_cb,
                                        ScrapSckStopCallback stop_cb,
                                        void *user_data,
                                        uint64_t expected_cancel_gen) {
    const SckCreateGeneration createGen{display_id, expected_cancel_gen};
    if (CreateCancelledForDisplay(createGen)) {
        return nullptr;
    }
    const auto &sck = GetSckSymbols();
    if (!sck.supported || width == 0 || height == 0 || frame_cb == nullptr) {
        return nullptr;
    }
    if ([NSThread isMainThread]) {
        return nullptr;
    }
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            id content = FetchShareableContentSync(500, &createGen);
            if (!content || CreateCancelledForDisplay(createGen)) {
                return nullptr;
            }
            id scDisplay = FindDisplayInContent(content, display_id);
            if (!scDisplay) {
                return nullptr;
            }
            std::vector<uint32_t> excludedCopy;
            std::vector<int32_t> bestEffortPidsCopy;
            {
                std::lock_guard<std::mutex> lock(g_sckStateMutex);
                excludedCopy = g_excludedWindowIDs;
                bestEffortPidsCopy = g_bestEffortExcludedPids;
            }
            size_t matched = 0;
            size_t bestEffortOnScreen = 0;
            NSArray *excludedWindows = CollectExcludedWindows(
                content, excludedCopy, bestEffortPidsCopy, &matched, &bestEffortOnScreen);
            if (!excludedCopy.empty() && matched < excludedCopy.size()) {
                // Fail closed: never start an SCStream that cannot exclude every active privacy
                // wallpaper window, otherwise remote viewers would see the wallpaper.
                return nullptr;
            }
            id filter = BuildContentFilter(scDisplay, excludedWindows);
            if (!filter || CreateCancelledForDisplay(createGen)) {
                return nullptr;
            }

            SCStreamConfiguration *cfg =
                (SCStreamConfiguration *)[[sck.clsStreamConfiguration alloc] init];
            cfg.width = width;
            cfg.height = height;
            cfg.pixelFormat = kCVPixelFormatType_32BGRA;
            cfg.showsCursor = show_cursor ? YES : NO;
            cfg.scalesToFit = YES;
            cfg.queueDepth = 3;
            cfg.minimumFrameInterval = CMTimeMake(1, 60);

            auto box = std::make_shared<SckCapturerBox>();
            box->display_id = display_id;
            box->expected_width = width;
            box->expected_height = height;
            box->show_cursor = show_cursor;
            box->frame_cb = frame_cb;
            box->stop_cb = stop_cb;
            box->user_data = user_data;
            box->delegate = [[ScrapSckStreamDelegate alloc] init];
            box->delegate->_box = box;
            box->sample_queue =
                dispatch_queue_create("com.kapidesk.scrap.sck", DISPATCH_QUEUE_SERIAL);

            SCStream *stream = [(SCStream *)[sck.clsStream alloc]
                initWithFilter:(SCContentFilter *)filter
                 configuration:cfg
                      delegate:box->delegate];
            if (!stream || CreateCancelledForDisplay(createGen)) {
                return nullptr;
            }
            NSError *addErr = nil;
            BOOL added = [stream addStreamOutput:box->delegate
                                            type:SCStreamOutputTypeScreen
                              sampleHandlerQueue:box->sample_queue
                                           error:&addErr];
            if (!added || addErr != nil) {
                return nullptr;
            }
            box->stream = stream;

            // Start the stream BEFORE publishing into g_activeCapturers so ScrapSckSetExcludedWindowIDs
            // never calls updateContentFilter: concurrently with startCaptureWithCompletionHandler:.
            __block BOOL startedOk = NO;
            dispatch_semaphore_t startSem = dispatch_semaphore_create(0);
            [stream startCaptureWithCompletionHandler:^(NSError *_Nullable error) {
                startedOk = (error == nil);
                if (!error && !box->alive.load(std::memory_order_acquire)) {
                    // The earlier stop may have raced a start that was still pending.
                    StopSckStreamAsync(box, nullptr);
                }
                dispatch_semaphore_signal(startSem);
            }];
            if (!WaitForSck(startSem, 600, &createGen) || !startedOk || CreateCancelledForDisplay(createGen)) {
                AbortAndStopSckBox(box);
                return nullptr;
            }

            // Serialize post-start filter reconciliation and publication with ScrapSckSetExcludedWindowIDs
            // so g_excludedWindowIDs cannot drift between check and publication, and no two
            // updateContentFilter: calls ever overlap on the same stream.
            bool scheduleBestEffortFollowup = false;
            uint64_t followupGen = 0;
            {
                std::unique_lock<std::timed_mutex> updateLock(g_sckUpdateMutex, std::defer_lock);
                const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(400);
                while (!CreateCancelledForDisplay(createGen) && std::chrono::steady_clock::now() < deadline &&
                       !updateLock.try_lock_for(std::chrono::milliseconds(25))) {}
                if (!updateLock.owns_lock() || CreateCancelledForDisplay(createGen)) {
                    if (updateLock.owns_lock()) {
                        updateLock.unlock();
                    }
                    AbortAndStopSckBox(box);
                    return nullptr;
                }
                std::vector<uint32_t> latestExcluded;
                std::vector<int32_t> latestBestEffortPids;
                {
                    std::lock_guard<std::mutex> lock(g_sckStateMutex);
                    latestExcluded = g_excludedWindowIDs;
                    latestBestEffortPids = g_bestEffortExcludedPids;
                }
                const bool strictChanged = (latestExcluded != excludedCopy);
                const bool bestEffortChanged = (latestBestEffortPids != bestEffortPidsCopy);
                const bool requireStrictFailClosed = strictChanged && !latestExcluded.empty();
                bool filterReconciled = false;
                bool needsPostEnableNudge = false;
                bool bestEffortReconcileFailed = false;
                size_t finalBestEffortOnScreen = bestEffortOnScreen;
                if (strictChanged || bestEffortChanged) {
                    if (requireStrictFailClosed) {
                        filterReconciled = true;
                        // Discard any frame captured under the old filter before updating.
                        std::lock_guard<std::mutex> cbLock(box->cb_mutex);
                        if (box->pending_initial_surface != nullptr) {
                            CFRelease(box->pending_initial_surface);
                            box->pending_initial_surface = nullptr;
                        }
                    }
                    id refreshedContent = FetchShareableContentSync(400, &createGen);
                    if (CreateCancelledForDisplay(createGen)) {
                        updateLock.unlock();
                        AbortAndStopSckBox(box);
                        return nullptr;
                    }
                    id refreshedDisp = FindDisplayInContent(refreshedContent, display_id);
                    size_t refreshedMatched = 0;
                    size_t refreshedBestEffortOnScreen = 0;
                    NSArray *refreshedExcluded = CollectExcludedWindows(
                        refreshedContent,
                        latestExcluded,
                        latestBestEffortPids,
                        &refreshedMatched,
                        &refreshedBestEffortOnScreen);
                    if (!refreshedDisp ||
                        (!latestExcluded.empty() && refreshedMatched < latestExcluded.size())) {
                        if (requireStrictFailClosed) {
                            updateLock.unlock();
                            AbortAndStopSckBox(box);
                            return nullptr;
                        }
                        if (bestEffortChanged) {
                            bestEffortReconcileFailed = true;
                        }
                    } else {
                        id refreshedFilter = BuildContentFilter(refreshedDisp, refreshedExcluded);
                        if (!refreshedFilter) {
                            if (requireStrictFailClosed) {
                                updateLock.unlock();
                                AbortAndStopSckBox(box);
                                return nullptr;
                            }
                            if (bestEffortChanged) {
                                bestEffortReconcileFailed = true;
                            }
                        } else {
                            std::lock_guard<std::mutex> opLock(box->stream_op_mutex);
                            __block BOOL updOk = NO;
                            dispatch_semaphore_t updSem = dispatch_semaphore_create(0);
                            [stream updateContentFilter:(SCContentFilter *)refreshedFilter
                                      completionHandler:^(NSError *_Nullable error) {
                                          updOk = (error == nil);
                                          dispatch_semaphore_signal(updSem);
                                      }];
                            if (!WaitForSck(updSem, 400, &createGen) || !updOk) {
                                if (requireStrictFailClosed) {
                                    box->stopped.store(true, std::memory_order_release);
                                } else if (bestEffortChanged) {
                                    bestEffortReconcileFailed = true;
                                }
                            } else {
                                filterReconciled = true;
                                needsPostEnableNudge = true;
                                finalBestEffortOnScreen = refreshedBestEffortOnScreen;
                            }
                        }
                        if (box->stopped.load(std::memory_order_acquire) &&
                            requireStrictFailClosed) {
                            updateLock.unlock();
                            AbortAndStopSckBox(box);
                            return nullptr;
                        }
                    }
                    if (filterReconciled) {
                        // Drain any pre-filter sample buffers already queued on sample_queue and
                        // discard any buffered surface so zero pre-exclusion frames can leak.
                        dispatch_sync(box->sample_queue, ^{});
                        std::lock_guard<std::mutex> cbLock(box->cb_mutex);
                        if (box->pending_initial_surface != nullptr) {
                            CFRelease(box->pending_initial_surface);
                            box->pending_initial_surface = nullptr;
                        }
                    }
                }
                if (box->stopped.load(std::memory_order_acquire) || CreateCancelledForDisplay(createGen)) {
                    updateLock.unlock();
                    AbortAndStopSckBox(box);
                    return nullptr;
                }
                {
                    // Atomically publish `box` and check for any concurrent
                    // best-effort PID drift while allocating the retry gen
                    // under g_sckStateMutex to eliminate startup TOCTOU races.
                    std::unique_lock<std::mutex> lock(g_sckStateMutex);
                    if (GenerationForDisplayLocked(display_id) != createGen.generation) {
                        lock.unlock();
                        updateLock.unlock();
                        AbortAndStopSckBox(box);
                        return nullptr;
                    }
                    g_activeCapturers.push_back(box);
                    const bool driftedSinceSnapshot =
                        (g_bestEffortExcludedPids != latestBestEffortPids);
                    scheduleBestEffortFollowup =
                        driftedSinceSnapshot ||
                        bestEffortReconcileFailed ||
                        (!g_bestEffortExcludedPids.empty() && finalBestEffortOnScreen == 0);
                    if (scheduleBestEffortFollowup) {
                        followupGen =
                            g_bestEffortRetryGen.fetch_add(1, std::memory_order_acq_rel) + 1;
                    }
                }
                {
                    std::lock_guard<std::mutex> cbLock(box->cb_mutex);
                    box->frames_enabled.store(true, std::memory_order_release);
                    IOSurfaceRef initSurf = box->pending_initial_surface;
                    box->pending_initial_surface = nullptr;
                    if (!filterReconciled && initSurf != nullptr &&
                        box->alive.load(std::memory_order_acquire) && box->frame_cb != nullptr) {
                        box->frame_cb(box->user_data, initSurf);
                    }
                    if (initSurf != nullptr) {
                        CFRelease(initSurf);
                    }
                }
                if (needsPostEnableNudge) {
                    std::lock_guard<std::mutex> opLock(box->stream_op_mutex);
                    if (box->alive.load(std::memory_order_acquire) &&
                        !box->stopped.load(std::memory_order_acquire)) {
                        NudgeSckStreamFrameLocked(stream, *box, &createGen);
                    }
                }
            }

            if (CreateCancelledForDisplay(createGen)) {
                AbortAndStopSckBox(box);
                return nullptr;
            }
            if (scheduleBestEffortFollowup) {
                ScheduleBestEffortExclusionPass(followupGen, 0);
            }

            auto *holder = new std::shared_ptr<SckCapturerBox>(box);
            return static_cast<void *>(holder);
        }
    }
    return nullptr;
}

extern "C" void ScrapSckCapturerDestroy(void *handle) {
    if (handle == nullptr) {
        return;
    }
    auto *holder = static_cast<std::shared_ptr<SckCapturerBox> *>(handle);
    std::shared_ptr<SckCapturerBox> box = *holder;
    delete holder;
    AbortAndStopSckBox(box);
}

extern "C" bool ScrapSckSetExcludedWindowIDs(const uint32_t *window_ids, uint32_t count) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported) {
        return false;
    }
    if ([NSThread isMainThread]) {
        // Never synchronously wait on SCShareableContent/updateContentFilter on the main thread
        // or mutate g_excludedWindowIDs from a rejected main-thread call.
        return false;
    }

    std::vector<uint32_t> nextIds;
    if (window_ids != nullptr && count > 0) {
        nextIds.assign(window_ids, window_ids + count);
        std::sort(nextIds.begin(), nextIds.end());
        nextIds.erase(std::unique(nextIds.begin(), nextIds.end()), nextIds.end());
    }

    std::lock_guard<std::timed_mutex> updateLock(g_sckUpdateMutex);

    if (nextIds.empty()) {
        std::vector<int32_t> bestEffortPids;
        std::vector<std::shared_ptr<SckCapturerBox>> snapshot;
        {
            std::lock_guard<std::mutex> lock(g_sckStateMutex);
            g_excludedWindowIDs.clear();
            bestEffortPids = g_bestEffortExcludedPids;
            snapshot = g_activeCapturers;
        }
        if (snapshot.empty()) {
            return true;
        }
        if (@available(macOS 12.3, *)) {
            @autoreleasepool {
                id content = FetchShareableContentSync(500);
                if (!content) {
                    return false;
                }
                NSArray *excludedWindows = CollectExcludedWindows(
                    content, {}, bestEffortPids, nullptr, nullptr);
                bool allOk = true;
                for (const auto &box : snapshot) {
                    if (!box) {
                        continue;
                    }
                    std::lock_guard<std::mutex> opLock(box->stream_op_mutex);
                    if (!box->alive.load(std::memory_order_acquire) ||
                        box->stopped.load(std::memory_order_acquire)) {
                        continue;
                    }
                    SCStream *stream = (SCStream *)box->stream;
                    if (!stream) {
                        continue;
                    }
                    id scDisplay = FindDisplayInContent(content, box->display_id);
                    if (!scDisplay) {
                        allOk = false;
                        continue;
                    }
                    id filter = BuildContentFilter(scDisplay, excludedWindows);
                    if (!filter) {
                        allOk = false;
                        continue;
                    }
                    __block BOOL ok = NO;
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    [stream updateContentFilter:(SCContentFilter *)filter
                              completionHandler:^(NSError *_Nullable error) {
                                  ok = (error == nil);
                                  dispatch_semaphore_signal(sem);
                              }];
                    if (!WaitForSck(sem, 400) || !ok) {
                        if (box->alive.load(std::memory_order_acquire) &&
                            !box->stopped.load(std::memory_order_acquire)) {
                            allOk = false;
                        }
                    } else {
                        NudgeSckStreamFrameLocked(stream, *box);
                    }
                }
                return allOk;
            }
        }
        return false;
    }

    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            id content = FetchShareableContentSync(500);
            if (!content) {
                return false;
            }
            std::vector<int32_t> bestEffortPids;
            {
                std::lock_guard<std::mutex> lock(g_sckStateMutex);
                bestEffortPids = g_bestEffortExcludedPids;
            }
            size_t matched = 0;
            NSArray *excludedWindows = CollectExcludedWindows(
                content, nextIds, bestEffortPids, &matched, nullptr);
            if (matched < nextIds.size()) {
                // Fail closed: every privacy wallpaper window MUST be matched in SCShareableContent
                // before committing g_excludedWindowIDs or allowing opaque reveal.
                return false;
            }

            std::vector<std::shared_ptr<SckCapturerBox>> snapshot;
            {
                std::lock_guard<std::mutex> lock(g_sckStateMutex);
                g_excludedWindowIDs = nextIds;
                snapshot = g_activeCapturers;
            }

            bool allOk = true;
            for (const auto &box : snapshot) {
                if (!box) {
                    continue;
                }
                std::lock_guard<std::mutex> opLock(box->stream_op_mutex);
                if (!box->alive.load(std::memory_order_acquire) ||
                    box->stopped.load(std::memory_order_acquire)) {
                    continue;
                }
                SCStream *stream = (SCStream *)box->stream;
                if (!stream) {
                    continue;
                }
                id scDisplay = FindDisplayInContent(content, box->display_id);
                if (!scDisplay) {
                    allOk = false;
                    continue;
                }
                id filter = BuildContentFilter(scDisplay, excludedWindows);
                if (!filter) {
                    allOk = false;
                    continue;
                }
                __block BOOL ok = NO;
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                [stream updateContentFilter:(SCContentFilter *)filter
                          completionHandler:^(NSError *_Nullable error) {
                              ok = (error == nil);
                              dispatch_semaphore_signal(sem);
                          }];
                if (!WaitForSck(sem, 400) || !ok) {
                    if (box->alive.load(std::memory_order_acquire) &&
                        !box->stopped.load(std::memory_order_acquire)) {
                        allOk = false;
                    }
                } else {
                    NudgeSckStreamFrameLocked(stream, *box);
                }
            }
            return allOk;
        }
    }
    return false;
}

extern "C" void ScrapSckSetBestEffortExcludedPids(const int32_t *pids, uint32_t count) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported) {
        return;
    }

    std::vector<int32_t> nextPids;
    if (pids != nullptr && count > 0) {
        for (uint32_t i = 0; i < count; i++) {
            if (pids[i] > 0) {
                nextPids.push_back(pids[i]);
            }
        }
        std::sort(nextPids.begin(), nextPids.end());
        nextPids.erase(std::unique(nextPids.begin(), nextPids.end()), nextPids.end());
    }

    bool hasActive = false;
    uint64_t gen = 0;
    {
        // Serialize PID publication, active-stream observation, and retry
        // generation allocation under g_sckStateMutex so an older call seeing
        // hasActive == false can never invalidate a newer pass.
        std::lock_guard<std::mutex> lock(g_sckStateMutex);
        g_bestEffortExcludedPids = std::move(nextPids);
        hasActive = !g_activeCapturers.empty();
        gen = g_bestEffortRetryGen.fetch_add(1, std::memory_order_acq_rel) + 1;
    }
    if (hasActive) {
        ScheduleBestEffortExclusionPass(gen, 0);
    }
}

extern "C" bool ScrapSckHasActiveStreams(void) {
    std::lock_guard<std::mutex> lock(g_sckStateMutex);
    return !g_activeCapturers.empty();
}
