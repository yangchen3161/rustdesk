#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include <algorithm>
#include <atomic>
#include <dlfcn.h>
#include <memory>
#include <mutex>
#include <set>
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

static std::mutex g_sckInitMutex;
static SckRuntimeSymbols g_sck;

static const SckRuntimeSymbols &GetSckSymbols() {
    std::lock_guard<std::mutex> lock(g_sckInitMutex);
    if (g_sck.initialized) {
        return g_sck;
    }
    g_sck.initialized = true;
    if (@available(macOS 12.3, *)) {
        g_sck.handle = dlopen(
            "/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit",
            RTLD_LAZY | RTLD_LOCAL);
        if (!g_sck.handle) {
            return g_sck;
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
    ScrapSckFrameCallback frame_cb = nullptr;
    ScrapSckStopCallback stop_cb = nullptr;
    void *user_data = nullptr;
    std::mutex cb_mutex;
    std::atomic<bool> alive{true};
    std::atomic<bool> stopped{false};
    id stream = nil; // SCStream *
    ScrapSckStreamDelegate *delegate = nil;
    dispatch_queue_t sample_queue = nil;
};

static std::mutex g_sckStateMutex;
static std::vector<uint32_t> g_excludedWindowIDs;
static std::vector<std::shared_ptr<SckCapturerBox>> g_activeCapturers;

static id FetchShareableContentSync(int64_t timeoutMs) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported) {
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
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, timeoutMs * NSEC_PER_MSEC);
    if (dispatch_semaphore_wait(sem, deadline) != 0) {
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
                                       const std::vector<uint32_t> &excluded_ids,
                                       size_t *matched_count_out) {
    NSMutableArray *result = [NSMutableArray array];
    size_t matched = 0;
    if (content && !excluded_ids.empty()) {
        std::set<uint32_t> wanted(excluded_ids.begin(), excluded_ids.end());
        std::set<uint32_t> found;
        if (@available(macOS 12.3, *)) {
            SCShareableContent *sc = (SCShareableContent *)content;
            for (SCWindow *win in sc.windows) {
                uint32_t wid = (uint32_t)win.windowID;
                if (wanted.count(wid) > 0) {
                    [result addObject:win];
                    found.insert(wid);
                }
            }
        }
        matched = found.size();
    }
    if (matched_count_out) {
        *matched_count_out = matched;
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
    // Check SCFrameStatus attachment when available: only forward Complete (0) or Started (4).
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
    if (box->alive.load(std::memory_order_acquire) && box->frame_cb != nullptr) {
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

extern "C" void *ScrapSckCapturerCreate(uint32_t display_id,
                                        uint32_t width,
                                        uint32_t height,
                                        ScrapSckFrameCallback frame_cb,
                                        ScrapSckStopCallback stop_cb,
                                        void *user_data) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported || width == 0 || height == 0 || frame_cb == nullptr) {
        return nullptr;
    }
    if ([NSThread isMainThread]) {
        return nullptr;
    }
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            id content = FetchShareableContentSync(2000);
            if (!content) {
                return nullptr;
            }
            id scDisplay = FindDisplayInContent(content, display_id);
            if (!scDisplay) {
                return nullptr;
            }
            std::vector<uint32_t> excludedCopy;
            {
                std::lock_guard<std::mutex> lock(g_sckStateMutex);
                excludedCopy = g_excludedWindowIDs;
            }
            size_t matched = 0;
            NSArray *excludedWindows = CollectExcludedWindows(content, excludedCopy, &matched);
            id filter = BuildContentFilter(scDisplay, excludedWindows);
            if (!filter) {
                return nullptr;
            }

            SCStreamConfiguration *cfg =
                (SCStreamConfiguration *)[[sck.clsStreamConfiguration alloc] init];
            cfg.width = width;
            cfg.height = height;
            cfg.pixelFormat = kCVPixelFormatType_32BGRA;
            cfg.showsCursor = YES;
            cfg.scalesToFit = YES;
            cfg.queueDepth = 3;
            cfg.minimumFrameInterval = CMTimeMake(1, 60);

            auto box = std::make_shared<SckCapturerBox>();
            box->display_id = display_id;
            box->expected_width = width;
            box->expected_height = height;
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
            if (!stream) {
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

            {
                std::lock_guard<std::mutex> lock(g_sckStateMutex);
                g_activeCapturers.push_back(box);
            }

            __block BOOL startedOk = NO;
            dispatch_semaphore_t startSem = dispatch_semaphore_create(0);
            [stream startCaptureWithCompletionHandler:^(NSError *_Nullable error) {
                startedOk = (error == nil);
                dispatch_semaphore_signal(startSem);
            }];
            dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 2500 * NSEC_PER_MSEC);
            if (dispatch_semaphore_wait(startSem, deadline) != 0 || !startedOk) {
                box->alive.store(false, std::memory_order_release);
                {
                    std::lock_guard<std::mutex> lock(g_sckStateMutex);
                    g_activeCapturers.erase(
                        std::remove(g_activeCapturers.begin(), g_activeCapturers.end(), box),
                        g_activeCapturers.end());
                }
                [stream stopCaptureWithCompletionHandler:nil];
                return nullptr;
            }

            // Re-check excluded windows in case ScrapSckSetExcludedWindowIDs ran concurrently
            // while startCaptureWithCompletionHandler was in flight.
            std::vector<uint32_t> latestExcluded;
            {
                std::lock_guard<std::mutex> lock(g_sckStateMutex);
                latestExcluded = g_excludedWindowIDs;
            }
            if (latestExcluded != excludedCopy) {
                id refreshedContent = FetchShareableContentSync(1500);
                id refreshedDisp = FindDisplayInContent(refreshedContent, display_id);
                if (refreshedDisp) {
                    NSArray *refreshedExcluded =
                        CollectExcludedWindows(refreshedContent, latestExcluded, nullptr);
                    id refreshedFilter = BuildContentFilter(refreshedDisp, refreshedExcluded);
                    if (refreshedFilter) {
                        dispatch_semaphore_t updSem = dispatch_semaphore_create(0);
                        [stream updateContentFilter:(SCContentFilter *)refreshedFilter
                                  completionHandler:^(NSError *_Nullable error) {
                                      (void)error;
                                      dispatch_semaphore_signal(updSem);
                                  }];
                        dispatch_semaphore_wait(
                            updSem, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC));
                    }
                }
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
        box->alive.store(false, std::memory_order_release);
        box->frame_cb = nullptr;
        box->stop_cb = nullptr;
        box->user_data = nullptr;
    }
    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            SCStream *stream = (SCStream *)box->stream;
            if (stream != nil) {
                dispatch_semaphore_t stopSem = dispatch_semaphore_create(0);
                [stream stopCaptureWithCompletionHandler:^(NSError *_Nullable error) {
                    (void)error;
                    dispatch_semaphore_signal(stopSem);
                }];
                dispatch_semaphore_wait(
                    stopSem, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC));
            }
            box->stream = nil;
            box->delegate = nil;
            box->sample_queue = nil;
        }
    }
}

extern "C" bool ScrapSckSetExcludedWindowIDs(const uint32_t *window_ids, uint32_t count) {
    const auto &sck = GetSckSymbols();
    if (!sck.supported) {
        return false;
    }
    std::vector<uint32_t> nextIds;
    if (window_ids != nullptr && count > 0) {
        nextIds.assign(window_ids, window_ids + count);
        std::sort(nextIds.begin(), nextIds.end());
        nextIds.erase(std::unique(nextIds.begin(), nextIds.end()), nextIds.end());
    }

    std::vector<std::shared_ptr<SckCapturerBox>> snapshot;
    {
        std::lock_guard<std::mutex> lock(g_sckStateMutex);
        g_excludedWindowIDs = nextIds;
        snapshot = g_activeCapturers;
    }

    if ([NSThread isMainThread]) {
        // Never synchronously wait on SCShareableContent/updateContentFilter on the main thread.
        return false;
    }

    if (snapshot.empty() && nextIds.empty()) {
        return true;
    }

    if (@available(macOS 12.3, *)) {
        @autoreleasepool {
            id content = FetchShareableContentSync(2000);
            if (!content) {
                return false;
            }
            size_t matched = 0;
            NSArray *excludedWindows = CollectExcludedWindows(content, nextIds, &matched);
            if (!nextIds.empty() && matched < nextIds.size()) {
                // Fail closed: every privacy wallpaper window MUST be matched in SCShareableContent
                // before we allow making it opaque, otherwise remote viewers would see the wallpaper.
                return false;
            }

            bool allOk = true;
            for (const auto &box : snapshot) {
                if (!box || !box->alive.load(std::memory_order_acquire)) {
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
                dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC);
                if (dispatch_semaphore_wait(sem, deadline) != 0 || !ok) {
                    if (box->alive.load(std::memory_order_acquire)) {
                        allOk = false;
                    }
                }
            }
            return allOk;
        }
    }
    return false;
}

extern "C" bool ScrapSckHasActiveStreams(void) {
    std::lock_guard<std::mutex> lock(g_sckStateMutex);
    return !g_activeCapturers.empty();
}
