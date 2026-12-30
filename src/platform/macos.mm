#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <ImageIO/ImageIO.h>
#import <OpenDirectory/OpenDirectory.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>

#include <CoreGraphics/CoreGraphics.h>
#include <atomic>
#include <condition_variable>
#include <dlfcn.h>
#include <fcntl.h>
#include <memory>
#include <pthread/qos.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>
#include <map>
#include <set>
#include <mutex>
#include <string>

extern "C" bool CanUseNewApiForScreenCaptureCheck() {
    #ifdef NO_InputMonitoringAuthStatus
    return false;
    #else
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    return version.majorVersion >= 11;
    #endif
}

extern "C" uint32_t majorVersion() {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    return version.majorVersion;
}

extern "C" bool IsCanScreenRecording(bool prompt) {
    #ifdef NO_InputMonitoringAuthStatus
    return false;
    #else
    bool res = CGPreflightScreenCaptureAccess();
    if (!res && prompt) {
        CGRequestScreenCaptureAccess();
    }
    return res;
    #endif
}


// https://github.com/codebytere/node-mac-permissions/blob/main/permissions.mm

extern "C" bool InputMonitoringAuthStatus(bool prompt) {
    #ifdef NO_InputMonitoringAuthStatus
    return true;
    #else
    if (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_15) {
        IOHIDAccessType theType = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
        NSLog(@"IOHIDCheckAccess = %d, kIOHIDAccessTypeGranted = %d", theType, kIOHIDAccessTypeGranted);
        switch (theType) {
            case kIOHIDAccessTypeGranted:
                return true;
                break;
            case kIOHIDAccessTypeDenied: {
                if (prompt) {
                    NSString *urlString = @"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent";
                    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:urlString]];
                }
                break;
            }
            case kIOHIDAccessTypeUnknown: {
                if (prompt) {
                    bool result = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
                    NSLog(@"IOHIDRequestAccess result = %d", result);
                }
                break;
            }
            default:
                break;
        }
    } else {
        return true;
    }
    return false;
    #endif
}

extern "C" bool Elevate(char* process, char** args) {
    AuthorizationRef authRef;
    OSStatus status;

    status = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment,
                                kAuthorizationFlagDefaults, &authRef);
    if (status != errAuthorizationSuccess) {
        printf("Failed to create AuthorizationRef\n");
        return false;
    }

    AuthorizationItem authItem = {kAuthorizationRightExecute, 0, NULL, 0};
    AuthorizationRights authRights = {1, &authItem};
    AuthorizationFlags flags = kAuthorizationFlagDefaults |
                                kAuthorizationFlagInteractionAllowed |
                                kAuthorizationFlagPreAuthorize |
                                kAuthorizationFlagExtendRights;
    status = AuthorizationCopyRights(authRef, &authRights, kAuthorizationEmptyEnvironment, flags, NULL);
    if (status != errAuthorizationSuccess) {
        printf("Failed to authorize\n");
        return false;
    }

    if (process != NULL) {
        FILE *pipe = NULL;
        status = AuthorizationExecuteWithPrivileges(authRef, process, kAuthorizationFlagDefaults, args, &pipe);
        if (status != errAuthorizationSuccess) {
            printf("Failed to run as root\n");
            AuthorizationFree(authRef, kAuthorizationFlagDefaults);
            return false;
        }
    }

    AuthorizationFree(authRef, kAuthorizationFlagDefaults);
    return true;
}

extern "C" bool MacCheckAdminAuthorization() {
    return Elevate(NULL, NULL);
}

// https://gist.github.com/briankc/025415e25900750f402235dbf1b74e42
extern "C" float BackingScaleFactor(uint32_t display) {
    @autoreleasepool {
        NSArray<NSScreen *> *screens = [NSScreen screens];
        for (NSScreen *screen in screens) {
            NSDictionary *deviceDescription = [screen deviceDescription];
            NSNumber *screenNumber = [deviceDescription objectForKey:@"NSScreenNumber"];
            CGDirectDisplayID screenDisplayID = [screenNumber unsignedIntValue];
            if (screenDisplayID == display) {
                return [screen backingScaleFactor];
            }
        }
        return 1;
    }
}

// https://github.com/jhford/screenresolution/blob/master/cg_utils.c
// https://github.com/jdoupe/screenres/blob/master/setgetscreen.m

size_t bitDepth(CGDisplayModeRef mode) {
    size_t depth = 0;
    // Deprecated, same display same bpp? 
    // https://stackoverflow.com/questions/8210824/how-to-avoid-cgdisplaymodecopypixelencoding-to-get-bpp
    // https://github.com/libsdl-org/SDL/pull/6628
	CFStringRef pixelEncoding = CGDisplayModeCopyPixelEncoding(mode);	
    // my numerical representation for kIO16BitFloatPixels and kIO32bitFloatPixels	
    // are made up and possibly non-sensical	
    if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO32BitFloatPixels), kCFCompareCaseInsensitive)) {	
        depth = 96;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO64BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 64;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO16BitFloatPixels), kCFCompareCaseInsensitive)) {	
        depth = 48;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(IO32BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 32;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(kIO30BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 30;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(IO16BitDirectPixels), kCFCompareCaseInsensitive)) {	
        depth = 16;	
    } else if (kCFCompareEqualTo == CFStringCompare(pixelEncoding, CFSTR(IO8BitIndexedPixels), kCFCompareCaseInsensitive)) {	
        depth = 8;	
    }	
    CFRelease(pixelEncoding);	
    return depth;	
}

static bool isHiDPIMode(CGDisplayModeRef mode) {
    // Check if the mode is HiDPI by comparing pixel width to width
    // If pixel width is greater than width, it's a HiDPI mode
    return CGDisplayModeGetPixelWidth(mode) > CGDisplayModeGetWidth(mode);
}

static bool displayHasHiDPIMode(CGDisplayModeRef currentMode, CFArrayRef allModes) {
    uint32_t allModeCount = CFArrayGetCount(allModes);
    double currentRate = CGDisplayModeGetRefreshRate(currentMode);
    size_t currentDepth = bitDepth(currentMode);
    for (uint32_t i = 0; i < allModeCount; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (CGDisplayModeGetRefreshRate(mode) == currentRate &&
            bitDepth(mode) == currentDepth &&
            isHiDPIMode(mode)) {
            return true;
        }
    }
    return false;
}

CFArrayRef getAllModes(CGDirectDisplayID display) {
    // Create options dictionary to include HiDPI modes
    CFMutableDictionaryRef options = CFDictionaryCreateMutable(
        kCFAllocatorDefault,
        0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    // Include HiDPI modes
    CFDictionarySetValue(options, kCGDisplayShowDuplicateLowResolutionModes, kCFBooleanTrue);
    CFArrayRef allModes = CGDisplayCopyAllDisplayModes(display, options);
    CFRelease(options);
    return allModes;
}

extern "C" bool MacGetModeNum(CGDirectDisplayID display, uint32_t *numModes) {
    CFArrayRef allModes = getAllModes(display);
    if (allModes == NULL) {
        return false;
    }
    *numModes = CFArrayGetCount(allModes);
    CFRelease(allModes);
    return true;
}

extern "C" bool MacGetModes(CGDirectDisplayID display, uint32_t *widths, uint32_t *heights, bool *hidpis, uint32_t max, uint32_t *numModes) {
    CGDisplayModeRef currentMode = CGDisplayCopyDisplayMode(display);
    if (currentMode == NULL) {
        return false;
    }
    CFArrayRef allModes = getAllModes(display);
    if (allModes == NULL) {
        CGDisplayModeRelease(currentMode);
        return false;
    }
    // Retina / HiDPI displays must never advertise non-HiDPI 1x physical modes
    // (e.g. 3024x1964 @ 1x): switching between 2x and 1x triggers system-wide
    // backingScaleFactor whiplash that breaks DPI scaling in macOS apps (WeChat, Qt, etc.).
    bool hasHiDPI = isHiDPIMode(currentMode) || displayHasHiDPIMode(currentMode, allModes);
    uint32_t allModeCount = CFArrayGetCount(allModes);
    uint32_t realNum = 0;
    for (uint32_t i = 0; i < allModeCount && realNum < max; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (CGDisplayModeGetRefreshRate(currentMode) == CGDisplayModeGetRefreshRate(mode) &&
            bitDepth(currentMode) == bitDepth(mode)) {
            bool modeHiDPI = isHiDPIMode(mode);
            if (hasHiDPI && !modeHiDPI) {
                continue;
            }
            widths[realNum] = (uint32_t)CGDisplayModeGetWidth(mode);
            heights[realNum] = (uint32_t)CGDisplayModeGetHeight(mode);
            hidpis[realNum] = modeHiDPI;
            realNum++;
        }
    }
    *numModes = realNum;
    CGDisplayModeRelease(currentMode);
    CFRelease(allModes);
    return true;
}

extern "C" bool MacGetMode(CGDirectDisplayID display, uint32_t *width, uint32_t *height) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (mode == NULL) {
        return false;
    }
    *width = (uint32_t)CGDisplayModeGetWidth(mode);
    *height = (uint32_t)CGDisplayModeGetHeight(mode);
    CGDisplayModeRelease(mode);
    return true;
}

extern "C" bool MacIsCurrentModeHiDPI(CGDirectDisplayID display) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (mode == NULL) {
        return false;
    }
    bool hidpi = isHiDPIMode(mode);
    CGDisplayModeRelease(mode);
    return hidpi;
}

static bool setDisplayToMode(CGDirectDisplayID display, CGDisplayModeRef mode) {
    CGError rc;
    CGDisplayConfigRef config;
    rc = CGBeginDisplayConfiguration(&config);
    if (rc != kCGErrorSuccess) {
        return false;
    }
    rc = CGConfigureDisplayWithDisplayMode(config, display, mode, NULL);
    if (rc != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        return false;
    }
    rc = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    if (rc != kCGErrorSuccess) {
        return false;
    }
    return true;
}

// Set the display to a specific mode based on width and height.
// Returns true if the display mode was successfully changed, false otherwise.
// If no such mode is available, it will not change the display mode.
//
// If `tryHiDPI` is true and the display supports HiDPI modes, it strictly requires
// a HiDPI mode and refuses to downgrade a Retina display to a 1x non-HiDPI mode
// (which also protects against stale 1x custom_resolutions sent by older clients).
// Non-HiDPI displays still fall back normally.
extern "C" bool MacSetMode(CGDirectDisplayID display, uint32_t width, uint32_t height, bool tryHiDPI)
{
    bool ret = false;
    CGDisplayModeRef currentMode = CGDisplayCopyDisplayMode(display);
    if (currentMode == NULL) {
        return ret;
    }
    CFArrayRef allModes = getAllModes(display);

    if (allModes == NULL) {
        CGDisplayModeRelease(currentMode);
        return ret;
    }
    bool hasHiDPI = isHiDPIMode(currentMode) || displayHasHiDPIMode(currentMode, allModes);
    int numModes = CFArrayGetCount(allModes);
    CGDisplayModeRef preferredHiDPIMode = NULL;
    CGDisplayModeRef fallbackMode = NULL;
    for (int i = 0; i < numModes; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (width == CGDisplayModeGetWidth(mode) &&
            height == CGDisplayModeGetHeight(mode) && 
            CGDisplayModeGetRefreshRate(currentMode) == CGDisplayModeGetRefreshRate(mode) &&
            bitDepth(currentMode) == bitDepth(mode)) {

            if (isHiDPIMode(mode)) {
                preferredHiDPIMode = mode;
                if (tryHiDPI) {
                    break;
                }
            } else {
                fallbackMode = mode;
                if (!tryHiDPI) {
                    break;
                }
            }
        }
    }

    if (tryHiDPI) {
        if (preferredHiDPIMode) {
            ret = setDisplayToMode(display, preferredHiDPIMode);
        } else if (fallbackMode && !hasHiDPI) {
            ret = setDisplayToMode(display, fallbackMode);
        }
    } else {
        if (fallbackMode) {
            ret = setDisplayToMode(display, fallbackMode);
        } else if (preferredHiDPIMode) {
            ret = setDisplayToMode(display, preferredHiDPIMode);
        }
    }

    CGDisplayModeRelease(currentMode);
    CFRelease(allModes);
    return ret;
}

enum KapiWallpaperPreset {
    kKapiPresetDefault = 0,
    kKapiPresetUpdate = 1,
    kKapiPresetTerminal = 2,
    kKapiPresetCapy = 3,
    kKapiPresetClock = 4,
    kKapiPresetAurora = 5,
    kKapiPresetCustom = 6,
    kKapiPresetBlack = 7,
};

static KapiWallpaperPreset ParseKapiWallpaperPreset(const char *presetUtf8) {
    if (presetUtf8 == NULL || presetUtf8[0] == '\0') {
        return kKapiPresetDefault;
    }
    std::string p(presetUtf8);
    if (p == "update") return kKapiPresetUpdate;
    if (p == "terminal") return kKapiPresetTerminal;
    if (p == "capy") return kKapiPresetCapy;
    if (p == "clock") return kKapiPresetClock;
    if (p == "aurora") return kKapiPresetAurora;
    if (p == "custom") return kKapiPresetCustom;
    if (p == "black") return kKapiPresetBlack;
    return kKapiPresetDefault;
}

enum KapiExitPillAction : int {
    kKapiExitActionNone = 0,
    kKapiExitActionExitOnly = 1,
    kKapiExitActionExitAndDisconnect = 2,
};

static std::atomic<CFMachPortRef> g_eventTap{NULL};
static CFRunLoopSourceRef g_runLoopSource = NULL;
static CFRunLoopRef g_eventTapRunLoop = NULL;
// Heap-allocated so process exit() while privacy mode is active never invokes
// a static ~std::thread() destructor on a joinable thread (which would call std::terminate).
static std::thread *g_eventTapThread = nullptr;
static double g_eventTapAccumDx = 0.0;
static double g_eventTapAccumDy = 0.0;
static CFAbsoluteTime g_eventTapLastDispatchAt = 0.0;
static std::mutex g_privacyModeMutex;
static bool g_privacyModeActive = false;
static bool g_privacyModeUsingWallpaper = false;
static bool g_privacyModeWantsWallpaper = true;
static bool g_privacyPrefUseWallpaper = true;
static KapiWallpaperPreset g_privacyWallpaperPreset = kKapiPresetDefault;
static std::string g_privacyWallpaperPath;
static std::string g_privacyHotkeyLabel = "⌃⌥⌘P";
struct KapiWallpaperFileStamp {
    bool valid = false;
    dev_t dev = 0;
    ino_t ino = 0;
    off_t size = 0;
    time_t mtime_sec = 0;
    long mtime_nsec = 0;

    bool operator==(const KapiWallpaperFileStamp &other) const {
        return valid && other.valid &&
               dev == other.dev &&
               ino == other.ino &&
               size == other.size &&
               mtime_sec == other.mtime_sec &&
               mtime_nsec == other.mtime_nsec;
    }
};

static NSImage *g_cachedWallpaperImage = nil;
static std::string g_cachedWallpaperImagePath;
static KapiWallpaperFileStamp g_cachedWallpaperImageStamp;
static std::vector<NSWindow *> g_wallpaperWindows;
static std::vector<CGDirectDisplayID> g_wallpaperCoveredDisplays;
static dispatch_source_t g_clockRefreshTimer = NULL;
static bool g_wallpaperUpgradeInFlight = false;
static bool g_unlockUpgradePollingActive = false;
static bool g_deferWallpaperUpgradeForLockSettle = false;
static uint64_t g_wallpaperGeneration = 0;
// Monotonic epoch incremented on privacy mode start/stop so deferred main-queue
// callbacks (such as Lock Screen EventTap retry) ignore stale generations.
static uint64_t g_privacyModeEpoch = 0;

static std::atomic<bool> g_exitHotkeyEnabled{true};
static std::atomic<int32_t> g_exitHotkeyKeyCode{0x23}; // kVK_ANSI_P
static std::atomic<uint64_t> g_exitHotkeyModifiers{
    (uint64_t)(kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand)
};
static std::atomic<uint64_t> g_privacyModeEpochAtomic{0};
static std::atomic<uint64_t> g_wallpaperGenerationAtomic{0};
static std::atomic<bool> g_wallpaperActiveOrPending{false};
static std::atomic<uint64_t> g_privacyPresentationSeq{0};

extern "C" bool KapiScrapIsSckOsSupported(void);
extern "C" bool KapiScrapIsSckSupported(void);
extern "C" void KapiScrapRequestCgUpgradeToSck(void);
extern "C" bool KapiScrapSetExcludedWindowIDs(const uint32_t *window_ids, uint32_t count);
extern "C" void KapiOnLocalPrivacyExitHotkey(uint64_t epoch);
extern "C" void KapiOnLocalPrivacyExitAndDisconnect(uint64_t epoch);
extern "C" void KapiOnNativePrivacyModeErrorShutdown(uint64_t epoch);
extern "C" bool KapiIsWithinLockOnCloseSettleWindow(void);

static dispatch_queue_t GetPrivacyExclusionQueue() {
    static dispatch_queue_t q = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("com.kapidesk.privacy.sck-exclusion", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static uint64_t BumpWallpaperGenerationLocked() {
    g_wallpaperGeneration++;
    g_unlockUpgradePollingActive = false;
    g_wallpaperGenerationAtomic.store(g_wallpaperGeneration, std::memory_order_release);
    return g_wallpaperGeneration;
}

static void UpdateWallpaperActiveOrPendingLocked() {
    bool active = g_privacyModeActive &&
                  (g_privacyModeUsingWallpaper || g_wallpaperUpgradeInFlight || !g_wallpaperWindows.empty());
    g_wallpaperActiveOrPending.store(active, std::memory_order_release);
}

static KapiWallpaperFileStamp StatWallpaperFileOffMainThread(const std::string &path) {
    KapiWallpaperFileStamp stamp;
    if (path.empty()) {
        return stamp;
    }
    struct stat st;
    if (lstat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode)) {
        stamp.valid = true;
        stamp.dev = st.st_dev;
        stamp.ino = st.st_ino;
        stamp.size = st.st_size;
        stamp.mtime_sec = st.st_mtimespec.tv_sec;
        stamp.mtime_nsec = st.st_mtimespec.tv_nsec;
    }
    return stamp;
}

static bool IsAllowedWallpaperImageUTI(CFStringRef uti) {
    if (uti == NULL) {
        return false;
    }
    return CFEqual(uti, CFSTR("public.png")) ||
           CFEqual(uti, CFSTR("public.jpeg")) ||
           CFEqual(uti, CFSTR("org.webmproject.webp")) ||
           CFEqual(uti, CFSTR("public.heic")) ||
           CFEqual(uti, CFSTR("public.heif"));
}

static NSImage *LoadValidatedWallpaperImageOffMainThread(const std::string &path,
                                                         KapiWallpaperFileStamp *outStamp) {
    if (outStamp != NULL) {
        *outStamp = KapiWallpaperFileStamp{};
    }
    if (path.empty()) {
        return nil;
    }
    int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        return nil;
    }
    struct stat st;
    static const size_t kMaxWallpaperBytes = 20 * 1024 * 1024;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || (uint64_t)st.st_size > kMaxWallpaperBytes) {
        close(fd);
        return nil;
    }
    KapiWallpaperFileStamp fileStamp;
    fileStamp.valid = true;
    fileStamp.dev = st.st_dev;
    fileStamp.ino = st.st_ino;
    fileStamp.size = st.st_size;
    fileStamp.mtime_sec = st.st_mtimespec.tv_sec;
    fileStamp.mtime_nsec = st.st_mtimespec.tv_nsec;

    std::vector<uint8_t> bytes;
    bytes.reserve((size_t)st.st_size);
    uint8_t chunk[65536];
    while (true) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return nil;
        }
        if (n == 0) {
            break;
        }
        if (bytes.size() + (size_t)n > kMaxWallpaperBytes) {
            close(fd);
            return nil;
        }
        bytes.insert(bytes.end(), chunk, chunk + n);
    }
    close(fd);
    if (bytes.empty()) {
        return nil;
    }
    NSImage *result = nil;
    static const size_t kMaxWallpaperPixels = 5120;
    @autoreleasepool {
        NSData *data = [[NSData alloc] initWithBytes:bytes.data() length:bytes.size()];
        if (data != nil) {
            // Decode strictly via ImageIO thumbnail API with an explicit raster UTI allowlist:
            // - rejects non-raster PDF/EPS payloads renamed to .png
            // - applies EXIF orientation accurately (e.g. iPhone portrait photos)
            // - uses true pixel dimensions (immune to bogus DPI metadata)
            // - caps huge decompression bombs at 5120px without unguarded fallback decoders
            CGImageSourceRef src = CGImageSourceCreateWithData((CFDataRef)data, NULL);
            if (src != NULL) {
                CFStringRef uti = CGImageSourceGetType(src);
                if (IsAllowedWallpaperImageUTI(uti)) {
                    NSDictionary *opts = @{
                        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                        (id)kCGImageSourceThumbnailMaxPixelSize: @(kMaxWallpaperPixels),
                        (id)kCGImageSourceShouldCacheImmediately: @YES,
                    };
                    CGImageRef cgImg =
                        CGImageSourceCreateThumbnailAtIndex(src, 0, (CFDictionaryRef)opts);
                    if (cgImg != NULL) {
                        size_t pxW = CGImageGetWidth(cgImg);
                        size_t pxH = CGImageGetHeight(cgImg);
                        if (pxW > 0 && pxH > 0 &&
                            pxW <= kMaxWallpaperPixels && pxH <= kMaxWallpaperPixels) {
                            NSImage *img = [[NSImage alloc]
                                initWithCGImage:cgImg
                                           size:NSMakeSize((CGFloat)pxW, (CGFloat)pxH)];
                            if (img != nil) {
                                result = img; // +1 retained
                            }
                        }
                        CGImageRelease(cgImg);
                    }
                }
                CFRelease(src);
            }
            [data release];
        }
    }
    if (result != nil && outStamp != NULL) {
        *outStamp = fileStamp;
    }
    return result;
}

static CGFloat KapiClampFloat(CGFloat v, CGFloat lo, CGFloat hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static NSFont *KapiMonospaceFont(CGFloat size, NSFontWeight weight) {
#if defined(__MAC_10_15) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_10_15
    if (@available(macOS 10.15, *)) {
        NSFont *sysMono = [NSFont monospacedSystemFontOfSize:size weight:weight];
        if (sysMono != nil) {
            return sysMono;
        }
    }
#endif
    NSFont *menlo = [NSFont fontWithName:(weight >= NSFontWeightSemibold ? @"Menlo-Bold" : @"Menlo")
                                    size:size];
    if (menlo != nil) {
        return menlo;
    }
    NSFont *fixed = [NSFont userFixedPitchFontOfSize:size];
    if (fixed != nil) {
        return fixed;
    }
    return [NSFont systemFontOfSize:size weight:weight];
}

static int64_t CurrentClockMinuteKey() {
    @autoreleasepool {
        NSCalendar *cal = [NSCalendar autoupdatingCurrentCalendar];
        NSDateComponents *comp = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth |
                                                  NSCalendarUnitDay | NSCalendarUnitHour |
                                                  NSCalendarUnitMinute)
                                        fromDate:[NSDate date]];
        return (int64_t)comp.year * 100000000LL +
               (int64_t)comp.month * 1000000LL +
               (int64_t)comp.day * 10000LL +
               (int64_t)comp.hour * 100LL +
               (int64_t)comp.minute;
    }
}

static void DrawKapiPixelCapybara(NSRect box) {
    // 24x24 pixel-art Capybara with a tangerine on its head relaxing in a hot spring.
    CGFloat px = box.size.width / 24.0;
    CGFloat py = box.size.height / 24.0;
    auto fillRect = [&](CGFloat x, CGFloat yTop, CGFloat w, CGFloat h, NSColor *col, CGFloat radius) {
        NSRect r = NSMakeRect(
            box.origin.x + x * px,
            box.origin.y + (24.0 - yTop - h) * py,
            w * px,
            h * py);
        [col setFill];
        if (radius > 0.0) {
            [[NSBezierPath bezierPathWithRoundedRect:r xRadius:radius * px yRadius:radius * py] fill];
        } else {
            NSRectFillUsingOperation(r, NSCompositingOperationSourceOver);
        }
    };

    // Hot spring glow & water waves
    fillRect(2.0, 18.0, 20.0, 4.0, [NSColor colorWithCalibratedRed:0.22 green:0.74 blue:0.97 alpha:0.42], 2.0);
    fillRect(4.0, 19.0, 16.0, 2.0, [NSColor colorWithCalibratedRed:0.49 green:0.83 blue:0.99 alpha:0.55], 1.0);
    // Ears
    fillRect(6.0, 6.0, 2.0, 2.0, [NSColor colorWithCalibratedRed:0.47 green:0.29 blue:0.15 alpha:1.0], 0.4);
    fillRect(16.0, 6.0, 2.0, 2.0, [NSColor colorWithCalibratedRed:0.47 green:0.29 blue:0.15 alpha:1.0], 0.4);
    // Head & shoulders
    fillRect(5.0, 7.0, 14.0, 10.0, [NSColor colorWithCalibratedRed:0.63 green:0.38 blue:0.21 alpha:1.0], 2.6);
    fillRect(4.0, 11.0, 16.0, 8.0, [NSColor colorWithCalibratedRed:0.57 green:0.33 blue:0.17 alpha:1.0], 2.6);
    // Snout
    fillRect(8.0, 11.0, 8.0, 4.0, [NSColor colorWithCalibratedRed:0.47 green:0.26 blue:0.13 alpha:1.0], 1.4);
    // Calm closed eyes & nose
    NSColor *dark = [NSColor colorWithCalibratedRed:0.11 green:0.10 blue:0.09 alpha:1.0];
    fillRect(7.0, 9.5, 2.3, 1.0, dark, 0.3);
    fillRect(14.7, 9.5, 2.3, 1.0, dark, 0.3);
    fillRect(10.4, 11.8, 1.1, 1.0, dark, 0.2);
    fillRect(12.5, 11.8, 1.1, 1.0, dark, 0.2);
    // Tangerine + green leaf resting naturally on top of the head (head top yTop=7.0)
    fillRect(10.0, 4.2, 4.0, 3.0, [NSColor colorWithCalibratedRed:0.98 green:0.57 blue:0.24 alpha:1.0], 1.1);
    fillRect(11.0, 3.1, 2.0, 1.1, [NSColor colorWithCalibratedRed:0.29 green:0.87 blue:0.50 alpha:1.0], 0.3);
}

@interface KapiPrivacyWallpaperView : NSView {
    KapiWallpaperPreset _preset;
    NSImage *_image;
    NSString *_hotkeyHint;
    int64_t _lastClockMinuteKey;
    KapiExitPillAction _hoveredAction;
    KapiExitPillAction _armedAction;
    BOOL _hasLocalCursor;
    NSPoint _localCursorPoint;
}
- (instancetype)initWithFrame:(NSRect)frameRect
                       preset:(KapiWallpaperPreset)preset
                        image:(NSImage *)image
                   hotkeyHint:(NSString *)hotkeyHint;
- (void)updatePreset:(KapiWallpaperPreset)preset
               image:(NSImage *)image
          hotkeyHint:(NSString *)hotkeyHint;
- (void)setLocalCursorPoint:(NSPoint)point
                    visible:(BOOL)visible
              hoveredAction:(KapiExitPillAction)hoveredAction
                armedAction:(KapiExitPillAction)armedAction;
- (KapiExitPillAction)hitActionAtLocalPoint:(NSPoint)point;
- (BOOL)needsClockRedrawForMinuteKey:(int64_t)minuteKey;
@end

@implementation KapiPrivacyWallpaperView

- (instancetype)initWithFrame:(NSRect)frameRect
                       preset:(KapiWallpaperPreset)preset
                        image:(NSImage *)image
                   hotkeyHint:(NSString *)hotkeyHint {
    self = [super initWithFrame:frameRect];
    if (self) {
        _preset = preset;
        _image = [image retain];
        _hotkeyHint = [hotkeyHint copy];
        _lastClockMinuteKey = -1;
        _hoveredAction = kKapiExitActionNone;
        _armedAction = kKapiExitActionNone;
        _hasLocalCursor = NO;
        _localCursorPoint = NSZeroPoint;
    }
    return self;
}

- (void)updatePreset:(KapiWallpaperPreset)preset
               image:(NSImage *)image
          hotkeyHint:(NSString *)hotkeyHint {
    _preset = preset;
    if (_image != image) {
        [_image release];
        _image = [image retain];
    }
    NSString *nextHint = [hotkeyHint copy];
    [_hotkeyHint release];
    _hotkeyHint = nextHint;
    _lastClockMinuteKey = -1;
    [self setNeedsDisplay:YES];
}

- (void)setLocalCursorPoint:(NSPoint)point
                    visible:(BOOL)visible
              hoveredAction:(KapiExitPillAction)hoveredAction
                armedAction:(KapiExitPillAction)armedAction {
    _localCursorPoint = point;
    _hasLocalCursor = visible;
    _hoveredAction = hoveredAction;
    _armedAction = armedAction;
    [self setNeedsDisplay:YES];
}

- (NSString *)exitOnlyIdleText {
    if (_hotkeyHint != nil && _hotkeyHint.length > 0) {
        return [NSString stringWithFormat:@"退出隐私模式 · %@", _hotkeyHint];
    }
    return @"退出隐私模式";
}

- (NSString *)exitOnlyTextForArmed:(BOOL)armed {
    return armed ? @"再点一次确认退出隐私" : [self exitOnlyIdleText];
}

- (NSString *)exitAndDisconnectTextForArmed:(BOOL)armed {
    return armed ? @"再点一次确认退出并断开" : @"退出并断开远控";
}

- (void)computeDualPillRectsOutExitOnly:(NSRect *)outExitOnly
                      outExitDisconnect:(NSRect *)outExitDisconnect
                            outFontSize:(CGFloat *)outFontSize {
    NSRect bounds = self.bounds;
    CGFloat w = bounds.size.width;
    CGFloat h = bounds.size.height;
    CGFloat shortSide = KapiClampFloat(fmin(w, h), 320.0, 1800.0);
    CGFloat pillFontSize = KapiClampFloat(shortSide * 0.0165, 12.0, 14.5);
    NSDictionary *measureAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:pillFontSize weight:NSFontWeightSemibold],
    };
    CGFloat padX = KapiClampFloat(pillFontSize * 1.25, 13.0, 22.0);
    CGFloat padY = KapiClampFloat(pillFontSize * 0.60, 7.0, 11.0);
    CGFloat gap = KapiClampFloat(shortSide * 0.014, 10.0, 16.0);
    CGFloat pillBottom = KapiClampFloat(shortSide * 0.05, 28.0, 58.0);

    // Keep each pill's geometry constant across unarmed & armed labels so a double-click on
    // the exact same pixel always hits the armed button on click #2.
    NSSize exitIdleSz = [[self exitOnlyTextForArmed:NO] sizeWithAttributes:measureAttrs];
    NSSize exitArmedSz = [[self exitOnlyTextForArmed:YES] sizeWithAttributes:measureAttrs];
    CGFloat leftW = fmax(exitIdleSz.width, exitArmedSz.width) + padX * 2.0;

    NSSize discIdleSz = [[self exitAndDisconnectTextForArmed:NO] sizeWithAttributes:measureAttrs];
    NSSize discArmedSz = [[self exitAndDisconnectTextForArmed:YES] sizeWithAttributes:measureAttrs];
    CGFloat rightW = fmax(discIdleSz.width, discArmedSz.width) + padX * 2.0;

    CGFloat pillH = fmax(fmax(exitIdleSz.height, exitArmedSz.height),
                         fmax(discIdleSz.height, discArmedSz.height)) + padY * 2.0;
    CGFloat totalW = leftW + gap + rightW;
    CGFloat maxTotalW = fmax(260.0, w - 32.0);
    if (totalW > maxTotalW) {
        CGFloat scale = (maxTotalW - gap) / fmax(1.0, leftW + rightW);
        leftW *= scale;
        rightW *= scale;
        totalW = leftW + gap + rightW;
    }
    CGFloat startX = (w - totalW) * 0.5;
    if (outExitOnly) {
        *outExitOnly = NSMakeRect(startX, pillBottom, leftW, pillH);
    }
    if (outExitDisconnect) {
        *outExitDisconnect = NSMakeRect(startX + leftW + gap, pillBottom, rightW, pillH);
    }
    if (outFontSize) {
        *outFontSize = pillFontSize;
    }
}

- (KapiExitPillAction)hitActionAtLocalPoint:(NSPoint)point {
    NSRect leftRect = NSZeroRect;
    NSRect rightRect = NSZeroRect;
    [self computeDualPillRectsOutExitOnly:&leftRect
                        outExitDisconnect:&rightRect
                              outFontSize:NULL];
    if (NSPointInRect(point, NSInsetRect(leftRect, -4.0, -8.0))) {
        return kKapiExitActionExitOnly;
    }
    if (NSPointInRect(point, NSInsetRect(rightRect, -4.0, -8.0))) {
        return kKapiExitActionExitAndDisconnect;
    }
    return kKapiExitActionNone;
}

- (BOOL)needsClockRedrawForMinuteKey:(int64_t)minuteKey {
    return _preset == kKapiPresetClock && _lastClockMinuteKey != minuteKey;
}

- (void)dealloc {
    [_image release];
    [_hotkeyHint release];
    [super dealloc];
}

- (BOOL)isOpaque {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat w = bounds.size.width;
    CGFloat h = bounds.size.height;
    CGFloat shortSide = KapiClampFloat(fmin(w, h), 320.0, 1800.0);

    [[NSColor blackColor] setFill];
    NSRectFill(bounds);

    if (_preset == kKapiPresetCustom &&
        _image != nil && _image.size.width > 0 && _image.size.height > 0) {
        // Aspect-fill crop using normalized pixel dimensions so 16:10, 16:9, 21:9, and 9:16
        // displays are covered 100% cleanly without distortion or letterboxing.
        NSSize imgSize = _image.size;
        CGFloat scaleX = w / imgSize.width;
        CGFloat scaleY = h / imgSize.height;
        CGFloat scale = (scaleX > scaleY) ? scaleX : scaleY;
        CGFloat drawW = imgSize.width * scale;
        CGFloat drawH = imgSize.height * scale;
        NSRect destRect = NSMakeRect(
            (w - drawW) * 0.5,
            (h - drawH) * 0.5,
            drawW,
            drawH);
        [NSGraphicsContext saveGraphicsState];
        [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationHigh];
        [_image drawInRect:destRect
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver
                  fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];
    } else if (_preset == kKapiPresetUpdate) {
        // Minimalist software-update disguise screen.
        [[NSColor blackColor] setFill];
        NSRectFill(bounds);

        CGFloat iconSize = KapiClampFloat(shortSide * 0.085, 44.0, 78.0);
        CGFloat barW = KapiClampFloat(fmin(w * 0.28, shortSide * 0.42), 160.0, 320.0);
        CGFloat barH = KapiClampFloat(shortSide * 0.007, 5.0, 8.0);
        CGFloat centerY = h * 0.52;

        // Sleek circular progress emblem above progress bar
        NSRect ringRect = NSMakeRect(
            (w - iconSize) * 0.5,
            centerY + barH + KapiClampFloat(shortSide * 0.04, 20.0, 36.0),
            iconSize,
            iconSize);
        NSBezierPath *ringTrack = [NSBezierPath bezierPathWithOvalInRect:ringRect];
        [ringTrack setLineWidth:KapiClampFloat(iconSize * 0.09, 4.0, 7.0)];
        [[NSColor colorWithCalibratedWhite:1.0 alpha:0.2] setStroke];
        [ringTrack stroke];

        NSBezierPath *ringArc = [NSBezierPath bezierPath];
        [ringArc appendBezierPathWithArcWithCenter:NSMakePoint(NSMidX(ringRect), NSMidY(ringRect))
                                            radius:iconSize * 0.5
                                        startAngle:90.0
                                          endAngle:-140.0
                                         clockwise:YES];
        [ringArc setLineWidth:KapiClampFloat(iconSize * 0.09, 4.0, 7.0)];
        [ringArc setLineCapStyle:NSLineCapStyleRound];
        [[NSColor whiteColor] setStroke];
        [ringArc stroke];

        NSRect barRect = NSMakeRect((w - barW) * 0.5, centerY, barW, barH);
        [[NSColor colorWithCalibratedWhite:1.0 alpha:0.22] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:barRect xRadius:barH * 0.5 yRadius:barH * 0.5] fill];
        NSRect fillBar = NSMakeRect(barRect.origin.x, barRect.origin.y, barW * 0.64, barH);
        [[NSColor whiteColor] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:fillBar xRadius:barH * 0.5 yRadius:barH * 0.5] fill];

        NSString *status = @"正在安装软件更新… 约剩 12 分钟";
        CGFloat fontSize = KapiClampFloat(shortSide * 0.02, 12.0, 18.0);
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:fontSize weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.64],
        };
        NSSize sz = [status sizeWithAttributes:attrs];
        [status drawAtPoint:NSMakePoint((w - sz.width) * 0.5,
                                        centerY - sz.height - KapiClampFloat(shortSide * 0.025, 14.0, 24.0))
             withAttributes:attrs];
    } else if (_preset == kKapiPresetTerminal) {
        // Dark engineering build terminal disguise, safe below MacBook notch & clipped to width.
        [[NSColor colorWithCalibratedRed:0.051 green:0.067 blue:0.090 alpha:1.0] setFill];
        NSRectFill(bounds);

        CGFloat fontSize = KapiClampFloat(fmin(shortSide * 0.02, w * 0.022), 11.0, 17.0);
        CGFloat padX = KapiClampFloat(w * 0.05, 24.0, 72.0);
        CGFloat topY = h - fmax(64.0, shortSide * 0.085);
        CGFloat lineStep = fontSize * 1.85;

        NSFont *monoBold = KapiMonospaceFont(fontSize, NSFontWeightSemibold);
        NSFont *monoReg = KapiMonospaceFont(fontSize, NSFontWeightRegular);
        NSArray<NSDictionary *> *lines = @[
            @{@"text": @"$ cargo build --release --workspace",
              @"font": monoBold,
              @"color": [NSColor colorWithCalibratedRed:0.90 green:0.93 blue:0.95 alpha:1.0]},
            @{@"text": @"   Compiling scrap v0.5.0 (ScreenCaptureKit)",
              @"font": monoReg,
              @"color": [NSColor colorWithCalibratedRed:0.35 green:0.65 blue:1.00 alpha:1.0]},
            @{@"text": @"   Compiling hbb_common v0.1.0",
              @"font": monoReg,
              @"color": [NSColor colorWithCalibratedRed:0.35 green:0.65 blue:1.00 alpha:1.0]},
            @{@"text": @"   Compiling kapidesk v1.5.3",
              @"font": monoReg,
              @"color": [NSColor colorWithCalibratedRed:0.35 green:0.65 blue:1.00 alpha:1.0]},
            @{@"text": @"   Linking macos-arm64 release artifacts...",
              @"font": monoReg,
              @"color": [NSColor colorWithCalibratedRed:0.82 green:0.60 blue:0.13 alpha:1.0]},
            @{@"text": @"   Running verification suite (798/798) _",
              @"font": monoReg,
              @"color": [NSColor colorWithCalibratedRed:0.25 green:0.73 blue:0.31 alpha:1.0]},
        ];
        NSMutableParagraphStyle *clipStyle = [[NSMutableParagraphStyle alloc] init];
        [clipStyle setLineBreakMode:NSLineBreakByTruncatingTail];
        CGFloat availW = fmax(120.0, w - padX * 2.0);
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSDictionary *entry = lines[i];
            NSDictionary *attrs = @{
                NSFontAttributeName: entry[@"font"],
                NSForegroundColorAttributeName: entry[@"color"],
                NSParagraphStyleAttributeName: clipStyle,
            };
            NSRect lineRect = NSMakeRect(padX, topY - (CGFloat)i * lineStep - fontSize * 1.4, availW, fontSize * 1.6);
            [(NSString *)entry[@"text"] drawInRect:lineRect withAttributes:attrs];
        }
        [clipStyle release];
    } else if (_preset == kKapiPresetCapy) {
        // Warm espresso backdrop + pixel-art Capybara relaxing in a hot spring.
        NSGradient *bgGrad = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.169 green:0.141 blue:0.114 alpha:1.0]
                      endingColor:[NSColor colorWithCalibratedRed:0.078 green:0.067 blue:0.055 alpha:1.0]];
        [bgGrad drawInRect:bounds relativeCenterPosition:NSMakePoint(0.0, 0.12)];
        [bgGrad release];

        CGFloat artSize = KapiClampFloat(shortSide * 0.23, 112.0, 224.0);
        CGFloat titleSize = KapiClampFloat(shortSide * 0.032, 18.0, 32.0);
        CGFloat subSize = KapiClampFloat(shortSide * 0.019, 12.0, 17.0);
        CGFloat totalH = artSize + titleSize * 1.5 + subSize * 1.5 + 20.0;
        CGFloat blockBottom = (h - totalH) * 0.5 + 16.0;

        NSRect artBox = NSMakeRect((w - artSize) * 0.5, blockBottom + totalH - artSize, artSize, artSize);
        DrawKapiPixelCapybara(artBox);

        NSString *title = @"咔皮正在值班";
        NSDictionary *titleAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:titleSize weight:NSFontWeightBold],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedRed:0.996 green:0.953 blue:0.780 alpha:1.0],
        };
        NSSize tSz = [title sizeWithAttributes:titleAttrs];
        CGFloat titleY = artBox.origin.y - tSz.height - 10.0;
        [title drawAtPoint:NSMakePoint((w - tSz.width) * 0.5, titleY) withAttributes:titleAttrs];

        NSString *sub = @"远程处理中 · 请勿操作本机";
        NSDictionary *subAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:subSize weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedRed:0.996 green:0.953 blue:0.780 alpha:0.62],
        };
        NSSize sSz = [sub sizeWithAttributes:subAttrs];
        [sub drawAtPoint:NSMakePoint((w - sSz.width) * 0.5, titleY - sSz.height - 6.0)
          withAttributes:subAttrs];
    } else if (_preset == kKapiPresetClock) {
        // StandBy-inspired minimalist flip clock (live minute updates via g_clockRefreshTimer).
        NSGradient *bgGrad = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.086 green:0.098 blue:0.133 alpha:1.0]
                      endingColor:[NSColor colorWithCalibratedRed:0.027 green:0.031 blue:0.043 alpha:1.0]];
        [bgGrad drawInRect:bounds relativeCenterPosition:NSMakePoint(0.0, 0.0)];
        [bgGrad release];

        NSDate *now = [NSDate date];
        NSCalendar *cal = [NSCalendar autoupdatingCurrentCalendar];
        NSDateComponents *comp = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth |
                                                  NSCalendarUnitDay | NSCalendarUnitWeekday |
                                                  NSCalendarUnitHour | NSCalendarUnitMinute)
                                        fromDate:now];
        _lastClockMinuteKey = (int64_t)comp.year * 100000000LL +
                              (int64_t)comp.month * 1000000LL +
                              (int64_t)comp.day * 10000LL +
                              (int64_t)comp.hour * 100LL +
                              (int64_t)comp.minute;
        NSString *hhStr = [NSString stringWithFormat:@"%02ld", (long)comp.hour];
        NSString *mmStr = [NSString stringWithFormat:@"%02ld", (long)comp.minute];
        static NSString *const kWeekdays[7] = {
            @"星期日", @"星期一", @"星期二", @"星期三", @"星期四", @"星期五", @"星期六"
        };
        NSInteger wdIdx = (comp.weekday >= 1 && comp.weekday <= 7) ? (comp.weekday - 1) : 0;
        NSString *dateStr = [NSString stringWithFormat:@"%ld月%ld日 · %@",
                             (long)comp.month, (long)comp.day, kWeekdays[wdIdx]];

        // Scale digits off both shortSide and width so narrow 9:16 portrait displays never clip.
        CGFloat digitSize = KapiClampFloat(fmin(shortSide * 0.17, w * 0.15), 42.0, 144.0);
        NSFont *digitFont = [NSFont monospacedDigitSystemFontOfSize:digitSize weight:NSFontWeightBold];
        NSDictionary *digitAttrs = @{
            NSFontAttributeName: digitFont,
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedRed:0.97 green:0.98 blue:0.99 alpha:1.0],
        };
        NSSize sampleSz = [@"88" sizeWithAttributes:digitAttrs];
        CGFloat cardPadX = KapiClampFloat(digitSize * 0.24, 12.0, 32.0);
        CGFloat cardPadY = KapiClampFloat(digitSize * 0.16, 8.0, 22.0);
        CGFloat cardW = sampleSz.width + cardPadX * 2.0;
        CGFloat cardH = sampleSz.height + cardPadY * 2.0;
        CGFloat colonGap = KapiClampFloat(digitSize * 0.32, 14.0, 42.0);
        CGFloat totalW = cardW * 2.0 + colonGap;
        CGFloat startX = (w - totalW) * 0.5;
        CGFloat cardY = (h - cardH) * 0.5 + KapiClampFloat(shortSide * 0.025, 10.0, 24.0);
        CGFloat cardRadius = KapiClampFloat(digitSize * 0.16, 10.0, 22.0);

        auto drawFlipCard = [&](NSRect cardRect, NSString *text) {
            NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:cardRect
                                                                 xRadius:cardRadius
                                                                 yRadius:cardRadius];
            NSGradient *cardGrad = [[NSGradient alloc]
                initWithStartingColor:[NSColor colorWithCalibratedRed:0.13 green:0.15 blue:0.19 alpha:1.0]
                          endingColor:[NSColor colorWithCalibratedRed:0.08 green:0.09 blue:0.12 alpha:1.0]];
            [cardGrad drawInBezierPath:path angle:-90.0];
            [cardGrad release];

            [[NSColor colorWithCalibratedWhite:1.0 alpha:0.08] setStroke];
            [path setLineWidth:1.0];
            [path stroke];

            NSSize sz = [text sizeWithAttributes:digitAttrs];
            [text drawAtPoint:NSMakePoint(cardRect.origin.x + (cardRect.size.width - sz.width) * 0.5,
                                          cardRect.origin.y + (cardRect.size.height - sz.height) * 0.5)
               withAttributes:digitAttrs];

            // Center split seam (SourceOver preserves opaque backing store alpha)
            [[NSColor colorWithCalibratedWhite:0.0 alpha:0.42] setFill];
            NSRectFillUsingOperation(
                NSMakeRect(cardRect.origin.x, NSMidY(cardRect) - 1.0, cardRect.size.width, 2.0),
                NSCompositingOperationSourceOver);
        };

        drawFlipCard(NSMakeRect(startX, cardY, cardW, cardH), hhStr);
        drawFlipCard(NSMakeRect(startX + cardW + colonGap, cardY, cardW, cardH), mmStr);

        NSDictionary *colonAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:digitSize * 0.72 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.42],
        };
        NSSize colSz = [@":" sizeWithAttributes:colonAttrs];
        [@":" drawAtPoint:NSMakePoint(startX + cardW + (colonGap - colSz.width) * 0.5,
                                      cardY + (cardH - colSz.height) * 0.52)
           withAttributes:colonAttrs];

        CGFloat dateSize = KapiClampFloat(shortSide * 0.022, 12.0, 20.0);
        NSDictionary *dateAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:dateSize weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.54],
        };
        NSSize dSz = [dateStr sizeWithAttributes:dateAttrs];
        [dateStr drawAtPoint:NSMakePoint((w - dSz.width) * 0.5,
                                         cardY - dSz.height - KapiClampFloat(shortSide * 0.025, 14.0, 26.0))
              withAttributes:dateAttrs];
    } else if (_preset == kKapiPresetAurora) {
        // Pure textless ambient aurora gradient (blends naturally like a macOS screensaver).
        NSGradient *base = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.008 green:0.024 blue:0.090 alpha:1.0]
                      endingColor:[NSColor colorWithCalibratedRed:0.043 green:0.075 blue:0.169 alpha:1.0]];
        [base drawInRect:bounds angle:145.0];
        [base release];

        NSGradient *cyanGlow = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.055 green:0.647 blue:0.914 alpha:0.48]
                      endingColor:[NSColor colorWithCalibratedRed:0.055 green:0.647 blue:0.914 alpha:0.0]];
        [cyanGlow drawInRect:bounds relativeCenterPosition:NSMakePoint(-0.55, 0.50)];
        [cyanGlow release];

        NSGradient *emeraldGlow = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.063 green:0.725 blue:0.506 alpha:0.42]
                      endingColor:[NSColor colorWithCalibratedRed:0.063 green:0.725 blue:0.506 alpha:0.0]];
        [emeraldGlow drawInRect:bounds relativeCenterPosition:NSMakePoint(0.55, 0.35)];
        [emeraldGlow release];

        NSGradient *indigoGlow = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.388 green:0.400 blue:0.945 alpha:0.38]
                      endingColor:[NSColor colorWithCalibratedRed:0.388 green:0.400 blue:0.945 alpha:0.0]];
        [indigoGlow drawInRect:bounds relativeCenterPosition:NSMakePoint(0.0, -0.65)];
        [indigoGlow release];
    } else if (_preset == kKapiPresetBlack) {
        // Pure black anti-peep backdrop (already filled with blackColor above); bottom dual
        // exit/disconnect pills still render cleanly so desktop users always have a mouse exit.
    } else {
        // Default: Sleek built-in KapiDesk privacy shield gradient + vector shield emblem.
        NSGradient *gradient = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.094 green:0.157 blue:0.306 alpha:1.0]
                      endingColor:[NSColor colorWithCalibratedRed:0.043 green:0.067 blue:0.137 alpha:1.0]];
        [gradient drawInRect:bounds relativeCenterPosition:NSMakePoint(0.0, 0.20)];
        [gradient release];

        CGFloat badgeSize = KapiClampFloat(shortSide * 0.085, 44.0, 74.0);
        CGFloat titleSize = KapiClampFloat(shortSide * 0.032, 18.0, 32.0);
        NSString *title = @"KapiDesk 防窥保护中";
        NSDictionary *titleAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:titleSize weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.92],
        };
        NSSize tSz = [title sizeWithAttributes:titleAttrs];
        CGFloat gap = KapiClampFloat(shortSide * 0.025, 14.0, 22.0);
        CGFloat totalH = badgeSize + gap + tSz.height;
        CGFloat titleY = (h - totalH) * 0.5 + 10.0;
        NSRect badgeRect = NSMakeRect((w - badgeSize) * 0.5, titleY + tSz.height + gap, badgeSize, badgeSize);

        NSBezierPath *badgeBg = [NSBezierPath bezierPathWithRoundedRect:badgeRect
                                                                xRadius:badgeSize * 0.28
                                                                yRadius:badgeSize * 0.28];
        [[NSColor colorWithCalibratedRed:0.23 green:0.51 blue:0.96 alpha:0.22] setFill];
        [badgeBg fill];
        [[NSColor colorWithCalibratedRed:0.58 green:0.77 blue:0.99 alpha:0.36] setStroke];
        [badgeBg setLineWidth:1.2];
        [badgeBg stroke];

        // Vector shield glyph centered inside badge
        CGFloat sw = badgeSize * 0.44;
        CGFloat sh = badgeSize * 0.50;
        CGFloat cx = NSMidX(badgeRect);
        CGFloat cy = NSMidY(badgeRect);
        NSBezierPath *shield = [NSBezierPath bezierPath];
        [shield moveToPoint:NSMakePoint(cx, cy + sh * 0.5)];
        [shield lineToPoint:NSMakePoint(cx + sw * 0.5, cy + sh * 0.28)];
        [shield lineToPoint:NSMakePoint(cx + sw * 0.44, cy - sh * 0.14)];
        [shield curveToPoint:NSMakePoint(cx, cy - sh * 0.5)
               controlPoint1:NSMakePoint(cx + sw * 0.34, cy - sh * 0.36)
               controlPoint2:NSMakePoint(cx + sw * 0.14, cy - sh * 0.46)];
        [shield curveToPoint:NSMakePoint(cx - sw * 0.44, cy - sh * 0.14)
               controlPoint1:NSMakePoint(cx - sw * 0.14, cy - sh * 0.46)
               controlPoint2:NSMakePoint(cx - sw * 0.34, cy - sh * 0.36)];
        [shield lineToPoint:NSMakePoint(cx - sw * 0.5, cy + sh * 0.28)];
        [shield closePath];
        [[NSColor colorWithCalibratedRed:0.58 green:0.77 blue:0.99 alpha:0.92] setStroke];
        [shield setLineWidth:KapiClampFloat(badgeSize * 0.055, 2.0, 3.2)];
        [shield stroke];

        [title drawAtPoint:NSMakePoint((w - tSz.width) * 0.5, titleY) withAttributes:titleAttrs];
    }

    {
        NSRect leftRect = NSZeroRect;
        NSRect rightRect = NSZeroRect;
        CGFloat pillFontSize = 13.0;
        [self computeDualPillRectsOutExitOnly:&leftRect
                            outExitDisconnect:&rightRect
                                  outFontSize:&pillFontSize];

        auto drawPill = [&](NSRect rect, NSString *label, BOOL isDanger, BOOL hovered, BOOL armed) {
            NSBezierPath *pillPath = [NSBezierPath bezierPathWithRoundedRect:rect
                                                                     xRadius:rect.size.height * 0.5
                                                                     yRadius:rect.size.height * 0.5];
            NSColor *fillColor = nil;
            NSColor *strokeColor = nil;
            NSColor *textColor = nil;
            if (isDanger) {
                if (armed) {
                    fillColor = [NSColor colorWithCalibratedRed:0.86 green:0.15 blue:0.15 alpha:0.94];
                    strokeColor = [NSColor colorWithCalibratedRed:1.0 green:0.86 blue:0.86 alpha:0.94];
                    textColor = [NSColor whiteColor];
                } else if (hovered) {
                    fillColor = [NSColor colorWithCalibratedRed:0.78 green:0.16 blue:0.16 alpha:0.78];
                    strokeColor = [NSColor colorWithCalibratedRed:1.0 green:0.65 blue:0.65 alpha:0.90];
                    textColor = [NSColor whiteColor];
                } else {
                    fillColor = [NSColor colorWithCalibratedRed:0.24 green:0.06 blue:0.07 alpha:0.58];
                    strokeColor = [NSColor colorWithCalibratedRed:0.96 green:0.35 blue:0.35 alpha:0.52];
                    textColor = [NSColor colorWithCalibratedRed:1.0 green:0.86 blue:0.86 alpha:0.90];
                }
            } else {
                if (armed) {
                    fillColor = [NSColor colorWithCalibratedRed:0.85 green:0.47 blue:0.02 alpha:0.92];
                    strokeColor = [NSColor colorWithCalibratedRed:1.0 green:0.95 blue:0.78 alpha:0.92];
                    textColor = [NSColor whiteColor];
                } else if (hovered) {
                    fillColor = [NSColor colorWithCalibratedRed:0.15 green:0.39 blue:0.92 alpha:0.68];
                    strokeColor = [NSColor colorWithCalibratedRed:0.58 green:0.77 blue:0.99 alpha:0.88];
                    textColor = [NSColor whiteColor];
                } else {
                    fillColor = [NSColor colorWithCalibratedWhite:0.0 alpha:0.52];
                    strokeColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.24];
                    textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.88];
                }
            }
            [fillColor setFill];
            [pillPath fill];
            [strokeColor setStroke];
            [pillPath setLineWidth:1.2];
            [pillPath stroke];

            NSDictionary *attrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:pillFontSize
                                                       weight:armed ? NSFontWeightSemibold : NSFontWeightMedium],
                NSForegroundColorAttributeName: textColor,
            };
            NSSize tSz = [label sizeWithAttributes:attrs];
            [label drawAtPoint:NSMakePoint(
                rect.origin.x + (rect.size.width - tSz.width) * 0.5,
                rect.origin.y + (rect.size.height - tSz.height) * 0.5)
                withAttributes:attrs];
        };

        BOOL leftArmed = (_armedAction == kKapiExitActionExitOnly);
        BOOL rightArmed = (_armedAction == kKapiExitActionExitAndDisconnect);
        drawPill(leftRect,
                 [self exitOnlyTextForArmed:leftArmed],
                 NO,
                 _hoveredAction == kKapiExitActionExitOnly,
                 leftArmed);
        drawPill(rightRect,
                 [self exitAndDisconnectTextForArmed:rightArmed],
                 YES,
                 _hoveredAction == kKapiExitActionExitAndDisconnect,
                 rightArmed);
    }

    // Local-only pointer (never visible to remote ScreenCaptureKit capture) so the desktop user
    // can aim and double-click the bottom exit pill without disturbing the remote controller cursor.
    if (_hasLocalCursor) {
        CGFloat px = _localCursorPoint.x;
        CGFloat py = _localCursorPoint.y;
        NSBezierPath *arrow = [NSBezierPath bezierPath];
        [arrow moveToPoint:NSMakePoint(px, py)];
        [arrow lineToPoint:NSMakePoint(px, py - 17.0)];
        [arrow lineToPoint:NSMakePoint(px + 4.5, py - 13.0)];
        [arrow lineToPoint:NSMakePoint(px + 7.5, py - 19.0)];
        [arrow lineToPoint:NSMakePoint(px + 10.0, py - 17.8)];
        [arrow lineToPoint:NSMakePoint(px + 7.2, py - 11.8)];
        [arrow lineToPoint:NSMakePoint(px + 12.2, py - 11.8)];
        [arrow closePath];
        [[NSColor colorWithCalibratedWhite:0.08 alpha:0.95] setFill];
        [arrow fill];
        [[NSColor whiteColor] setStroke];
        [arrow setLineWidth:1.6];
        [arrow stroke];
    }
}

@end

@interface KapiPrivacyWallpaperWindow : NSWindow
@end

@implementation KapiPrivacyWallpaperWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    (void)screen;
    return frameRect;
}
@end

// Must be called on the main thread while holding g_privacyModeMutex.
static void StopClockRefreshTimerLocked() {
    if (g_clockRefreshTimer != NULL) {
        dispatch_source_cancel(g_clockRefreshTimer);
        dispatch_release(g_clockRefreshTimer);
        g_clockRefreshTimer = NULL;
    }
}

// Starts or stops the 15s live flip-clock refresh timer on the main thread.
// Must be called on the main thread while holding g_privacyModeMutex.
static void SyncClockRefreshTimerLocked() {
    bool shouldRun = g_privacyModeActive &&
                     g_privacyModeUsingWallpaper &&
                     g_privacyWallpaperPreset == kKapiPresetClock &&
                     !g_wallpaperWindows.empty();
    if (!shouldRun) {
        StopClockRefreshTimerLocked();
        return;
    }
    if (g_clockRefreshTimer != NULL) {
        return;
    }
    g_clockRefreshTimer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (g_clockRefreshTimer == NULL) {
        return;
    }
    dispatch_source_set_timer(
        g_clockRefreshTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
        (uint64_t)(15 * NSEC_PER_SEC),
        (uint64_t)(2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(g_clockRefreshTimer, ^{
        @autoreleasepool {
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive || !g_privacyModeUsingWallpaper ||
                g_privacyWallpaperPreset != kKapiPresetClock || g_wallpaperWindows.empty()) {
                StopClockRefreshTimerLocked();
                return;
            }
            int64_t minuteKey = CurrentClockMinuteKey();
            for (NSWindow *win : g_wallpaperWindows) {
                NSView *cv = (win != nil) ? [win contentView] : nil;
                if ([cv isKindOfClass:[KapiPrivacyWallpaperView class]] &&
                    [(KapiPrivacyWallpaperView *)cv needsClockRedrawForMinuteKey:minuteKey]) {
                    [cv setNeedsDisplay:YES];
                }
            }
        }
    });
    dispatch_resume(g_clockRefreshTimer);
}

// Applies the latest cached preset, custom image, and exit hotkey label to all
// live (or in-flight) wallpaper overlay windows. Must be called on the main thread
// while holding g_privacyModeMutex.
static void ApplyPresentationToWallpaperWindowsLocked() {
    if (g_wallpaperWindows.empty()) {
        return;
    }
    NSImage *img = (g_cachedWallpaperImage != nil) ? [g_cachedWallpaperImage retain] : nil;
    NSString *hint = !g_privacyHotkeyLabel.empty()
        ? [[NSString alloc] initWithUTF8String:g_privacyHotkeyLabel.c_str()]
        : nil;
    for (NSWindow *win : g_wallpaperWindows) {
        NSView *cv = (win != nil) ? [win contentView] : nil;
        if ([cv isKindOfClass:[KapiPrivacyWallpaperView class]]) {
            [(KapiPrivacyWallpaperView *)cv updatePreset:g_privacyWallpaperPreset
                                                   image:img
                                              hotkeyHint:hint];
        }
    }
    [img release];
    [hint release];
}

static bool g_localCursorInitialized = false;
static bool g_localCursorVisible = false;
static NSPoint g_localCursorScreenPt = {0.0, 0.0};
static KapiExitPillAction g_armedExitAction = kKapiExitActionNone;
static uint64_t g_exitArmGeneration = 0;
static uint64_t g_localCursorFadeGen = 0;

// Must be called on the main thread while holding g_privacyModeMutex.
static void ResetLocalExitUiLocked() {
    g_localCursorInitialized = false;
    g_localCursorVisible = false;
    g_localCursorScreenPt = NSZeroPoint;
    g_armedExitAction = kKapiExitActionNone;
    g_exitArmGeneration++;
    g_localCursorFadeGen++;
}

static void RefreshLocalExitPillViewsLocked() {
    NSWindow *targetWin = nil;
    for (NSWindow *win : g_wallpaperWindows) {
        if (win != nil && NSPointInRect(g_localCursorScreenPt, win.frame)) {
            targetWin = win;
            break;
        }
    }
    if (targetWin == nil && !g_wallpaperWindows.empty()) {
        targetWin = g_wallpaperWindows.front();
    }
    for (NSWindow *win : g_wallpaperWindows) {
        NSView *cv = (win != nil) ? [win contentView] : nil;
        if (![cv isKindOfClass:[KapiPrivacyWallpaperView class]]) {
            continue;
        }
        KapiPrivacyWallpaperView *view = (KapiPrivacyWallpaperView *)cv;
        BOOL isTarget = (win == targetWin);
        NSPoint localPt = NSMakePoint(
            g_localCursorScreenPt.x - win.frame.origin.x,
            g_localCursorScreenPt.y - win.frame.origin.y);
        KapiExitPillAction hovered = (isTarget && g_localCursorVisible)
            ? [view hitActionAtLocalPoint:localPt]
            : kKapiExitActionNone;
        [view setLocalCursorPoint:localPt
                          visible:(isTarget && g_localCursorVisible)
                    hoveredAction:hovered
                      armedAction:g_armedExitAction];
    }
}

static void HandleLocalPhysicalMouseOnMainThread(
    bool isClick, CGPoint quartzPt, double dx, double dy, uint64_t epoch) {
    KapiExitPillAction triggeredAction = kKapiExitActionNone;
    {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (!g_privacyModeActive || !g_privacyModeUsingWallpaper ||
            g_wallpaperWindows.empty() || g_privacyModeEpoch != epoch) {
            return;
        }

        CGFloat mainH = CGDisplayBounds(CGMainDisplayID()).size.height;
        NSPoint appKitPt = NSMakePoint(quartzPt.x, mainH - quartzPt.y);
        if (!g_localCursorInitialized) {
            g_localCursorScreenPt = appKitPt;
            g_localCursorInitialized = true;
        } else if (dx != 0.0 || dy != 0.0) {
            g_localCursorScreenPt.x += dx;
            g_localCursorScreenPt.y -= dy;
        }

        // Clamp local pointer inside a covered display frame so it never gets lost off-screen.
        NSWindow *targetWin = nil;
        for (NSWindow *win : g_wallpaperWindows) {
            if (win != nil && NSPointInRect(g_localCursorScreenPt, win.frame)) {
                targetWin = win;
                break;
            }
        }
        if (targetWin == nil) {
            double bestDist = 1e30;
            for (NSWindow *win : g_wallpaperWindows) {
                if (win == nil) continue;
                NSRect f = win.frame;
                double cx = fmax(f.origin.x, fmin(g_localCursorScreenPt.x, NSMaxX(f) - 1.0));
                double cy = fmax(f.origin.y, fmin(g_localCursorScreenPt.y, NSMaxY(f) - 1.0));
                double dist = (cx - g_localCursorScreenPt.x) * (cx - g_localCursorScreenPt.x) +
                              (cy - g_localCursorScreenPt.y) * (cy - g_localCursorScreenPt.y);
                if (dist < bestDist) {
                    bestDist = dist;
                    targetWin = win;
                }
            }
            if (targetWin != nil) {
                NSRect f = targetWin.frame;
                g_localCursorScreenPt.x = fmax(f.origin.x, fmin(g_localCursorScreenPt.x, NSMaxX(f) - 1.0));
                g_localCursorScreenPt.y = fmax(f.origin.y, fmin(g_localCursorScreenPt.y, NSMaxY(f) - 1.0));
            }
        }

        g_localCursorVisible = true;
        uint64_t fadeGen = ++g_localCursorFadeGen;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4000 * NSEC_PER_MSEC)),
            dispatch_get_main_queue(),
            ^{
                std::lock_guard<std::mutex> fadeLock(g_privacyModeMutex);
                if (g_localCursorFadeGen == fadeGen && g_privacyModeActive && g_privacyModeUsingWallpaper) {
                    g_localCursorVisible = false;
                    RefreshLocalExitPillViewsLocked();
                }
            });

        KapiExitPillAction hitAction = kKapiExitActionNone;
        if (targetWin != nil) {
            NSView *cv = [targetWin contentView];
            if ([cv isKindOfClass:[KapiPrivacyWallpaperView class]]) {
                NSPoint localPt = NSMakePoint(
                    g_localCursorScreenPt.x - targetWin.frame.origin.x,
                    g_localCursorScreenPt.y - targetWin.frame.origin.y);
                hitAction = [(KapiPrivacyWallpaperView *)cv hitActionAtLocalPoint:localPt];
            }
        }

        if (isClick) {
            if (hitAction != kKapiExitActionNone) {
                if (g_armedExitAction == hitAction) {
                    g_armedExitAction = kKapiExitActionNone;
                    g_exitArmGeneration++;
                    triggeredAction = hitAction;
                } else {
                    g_armedExitAction = hitAction;
                    uint64_t armGen = ++g_exitArmGeneration;
                    dispatch_after(
                        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3500 * NSEC_PER_MSEC)),
                        dispatch_get_main_queue(),
                        ^{
                            std::lock_guard<std::mutex> armLock(g_privacyModeMutex);
                            if (g_exitArmGeneration == armGen) {
                                g_armedExitAction = kKapiExitActionNone;
                                RefreshLocalExitPillViewsLocked();
                            }
                        });
                }
            } else if (g_armedExitAction != kKapiExitActionNone) {
                g_armedExitAction = kKapiExitActionNone;
                g_exitArmGeneration++;
            }
        }

        RefreshLocalExitPillViewsLocked();
    }

    if (triggeredAction == kKapiExitActionExitOnly) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            KapiOnLocalPrivacyExitHotkey(epoch);
        });
    } else if (triggeredAction == kKapiExitActionExitAndDisconnect) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            KapiOnLocalPrivacyExitAndDisconnect(epoch);
        });
    }
}

// Must be called on the main thread while holding g_privacyModeMutex.
static void DestroyWallpaperWindowsOnMainThreadLocked() {
    StopClockRefreshTimerLocked();
    ResetLocalExitUiLocked();
    for (NSWindow *win : g_wallpaperWindows) {
        if (win != nil) {
            [win orderOut:nil];
            [win close];
            [win release];
        }
    }
    g_wallpaperWindows.clear();
    g_wallpaperCoveredDisplays.clear();
}

// Verifies that every currently online display is covered by an active wallpaper window.
// Must be called while holding g_privacyModeMutex.
static bool AllOnlineDisplaysCoveredByWallpaperLocked() {
    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    if (count == 0 || g_wallpaperWindows.size() != count || g_wallpaperCoveredDisplays.size() != count) {
        return false;
    }
    std::vector<CGDirectDisplayID> displays(count);
    CGGetOnlineDisplayList(count, displays.data(), &count);
    if (g_wallpaperCoveredDisplays.size() != count) {
        return false;
    }
    std::set<CGDirectDisplayID> covered(
        g_wallpaperCoveredDisplays.begin(), g_wallpaperCoveredDisplays.end());
    for (uint32_t i = 0; i < count; i++) {
        if (covered.count(displays[i]) == 0) {
            return false;
        }
    }
    return true;
}

// Creates transparent-probed (alpha=0.005) wallpaper overlay windows covering EVERY online display.
// Must be called on the main thread while holding g_privacyModeMutex.
static bool CreateWallpaperWindowsOnMainThreadLocked(std::vector<uint32_t> &outWindowIDs) {
    DestroyWallpaperWindowsOnMainThreadLocked();
    BumpWallpaperGenerationLocked();
    outWindowIDs.clear();

    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    if (count == 0) {
        return false;
    }
    std::vector<CGDirectDisplayID> displays(count);
    CGGetOnlineDisplayList(count, displays.data(), &count);

    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens == nil || screens.count == 0) {
        return false;
    }

    std::vector<NSScreen *> matchedScreens;
    std::vector<CGDirectDisplayID> matchedDisplayIDs;
    matchedScreens.reserve(count);
    matchedDisplayIDs.reserve(count);
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID targetId = displays[i];
        NSScreen *found = nil;
        for (NSScreen *scr in screens) {
            NSNumber *num = scr.deviceDescription[@"NSScreenNumber"];
            if (num != nil && (CGDirectDisplayID)[num unsignedIntValue] == targetId) {
                found = scr;
                break;
            }
        }
        if (found == nil) {
            NSLog(@"KapiPrivacyWallpaper: Display %u missing from NSScreen.screens; aborting wallpaper", (unsigned)targetId);
            return false;
        }
        matchedScreens.push_back(found);
        matchedDisplayIDs.push_back(targetId);
    }

    NSImage *customImage = (g_cachedWallpaperImage != nil) ? [g_cachedWallpaperImage retain] : nil;
    NSString *hotkeyHint = nil;
    if (!g_privacyHotkeyLabel.empty()) {
        hotkeyHint = [[NSString alloc] initWithUTF8String:g_privacyHotkeyLabel.c_str()];
    }

    bool allOk = true;
    for (size_t i = 0; i < matchedScreens.size(); i++) {
        NSScreen *scr = matchedScreens[i];
        NSRect frame = scr.frame;
        KapiPrivacyWallpaperWindow *win = [[KapiPrivacyWallpaperWindow alloc]
            initWithContentRect:frame
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        if (win == nil) {
            allOk = false;
            break;
        }
        [win setReleasedWhenClosed:NO];
        [win setLevel:CGShieldingWindowLevel()];
        [win setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces |
                                   NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorStationary |
                                   NSWindowCollectionBehaviorIgnoresCycle];
        [win setIgnoresMouseEvents:YES];
        // Keep default NSWindowSharingReadOnly (do NOT set NSWindowSharingNone) so replayd /
        // SCShareableContent reliably enumerates this window's CGWindowID for explicit exclusion
        // via SCContentFilter(display:excludingWindows:).
        [win setHasShadow:NO];
        [win setOpaque:YES];
        [win setBackgroundColor:[NSColor blackColor]];
        [win setFrame:frame display:NO];

        KapiPrivacyWallpaperView *view = [[KapiPrivacyWallpaperView alloc]
            initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)
                   preset:g_privacyWallpaperPreset
                    image:customImage
               hotkeyHint:hotkeyHint];
        [win setContentView:view];
        [view release];

        // Start nearly transparent while ScreenCaptureKit excludes these CGWindowIDs.
        [win setAlphaValue:0.005];
        [win orderFrontRegardless];

        NSInteger winNum = [win windowNumber];
        g_wallpaperWindows.push_back(win);
        g_wallpaperCoveredDisplays.push_back(matchedDisplayIDs[i]);
        if (winNum <= 0) {
            allOk = false;
            break;
        }
        outWindowIDs.push_back((uint32_t)winNum);
    }

    [customImage release];
    [hotkeyHint release];

    if (!allOk || outWindowIDs.size() != matchedScreens.size()) {
        DestroyWallpaperWindowsOnMainThreadLocked();
        outWindowIDs.clear();
        return false;
    }

    [CATransaction flush];
    return true;
}

static bool ExcludeWallpaperWindowsWithRetry(const std::vector<uint32_t> &windowIDs,
                                             uint64_t expectedGen) {
    if (windowIDs.empty()) {
        return false;
    }
    if (g_wallpaperGenerationAtomic.load(std::memory_order_acquire) != expectedGen) {
        return false;
    }
    if (KapiScrapSetExcludedWindowIDs(windowIDs.data(), (uint32_t)windowIDs.size())) {
        return true;
    }
    usleep(60000);
    if (g_wallpaperGenerationAtomic.load(std::memory_order_acquire) != expectedGen) {
        return false;
    }
    return KapiScrapSetExcludedWindowIDs(windowIDs.data(), (uint32_t)windowIDs.size());
}

static void ClearExcludedWindowsAsync(uint64_t expectedGen) {
    dispatch_async(GetPrivacyExclusionQueue(), ^{
        // Skip clearing ONLY if a newer wallpaper exclusion is actively shown or pending;
        // otherwise always clear stale window IDs (including across multi-display reconfigs
        // and fast reconnects into Lock Screen / pure blackout mode).
        if (g_wallpaperGenerationAtomic.load(std::memory_order_acquire) != expectedGen &&
            g_wallpaperActiveOrPending.load(std::memory_order_acquire)) {
            return;
        }
        KapiScrapSetExcludedWindowIDs(NULL, 0);
    });
}

extern "C" bool MacIsScreenLocked();
static bool ApplyStrictGammaBlackoutLocked();
static void ScheduleDelayedBlackoutReapplication(const char* reason);
static void ScheduleAsyncPrivacyModeShutdown(const char* reason);
static void ScheduleWallpaperUpgradeFromBlackout(uint64_t epoch, uint32_t retryAttempts);
static void StartWallpaperUpgradeAfterUnlockLocked(uint64_t epoch, uint32_t attempts);

extern "C" void MacConfigurePrivacyPresentation(bool useWallpaper,
                                                const char *presetUtf8,
                                                const char *wallpaperPathUtf8,
                                                const char *hotkeyLabelUtf8) {
    uint64_t mySeq = g_privacyPresentationSeq.fetch_add(1, std::memory_order_acq_rel) + 1;
    // When ScreenCaptureKit exclusion is supported, render "pure black" mode via the
    // SCK-excluded black overlay window (kKapiPresetBlack) instead of pitch-black Gamma
    // blackout so unlocked local desktop users can always see and click the bottom dual
    // exit/disconnect pills. Lock Screen still automatically enforces Gamma blackout.
    bool effectiveUseWallpaper = useWallpaper;
    KapiWallpaperPreset nextPreset = ParseKapiWallpaperPreset(presetUtf8);
    if (!useWallpaper && KapiScrapIsSckOsSupported()) {
        effectiveUseWallpaper = true;
        nextPreset = kKapiPresetBlack;
    }
    std::string nextPath = (effectiveUseWallpaper && nextPreset == kKapiPresetCustom && wallpaperPathUtf8 != NULL)
        ? std::string(wallpaperPathUtf8)
        : std::string();
    std::string nextLabel = (hotkeyLabelUtf8 != NULL) ? std::string(hotkeyLabelUtf8) : std::string();

    // Stat & decode any custom wallpaper bytes off the main thread and outside g_privacyModeMutex
    // (using lstat metadata stamp + O_NOFOLLOW + fstat <=20MiB + strict ImageIO raster/EXIF/5120px).
    KapiWallpaperFileStamp currentStamp =
        !nextPath.empty() ? StatWallpaperFileOffMainThread(nextPath) : KapiWallpaperFileStamp{};
    bool shouldReloadImage = false;
    {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        shouldReloadImage = (nextPath != g_cachedWallpaperImagePath) ||
                            (!nextPath.empty() &&
                             (g_cachedWallpaperImage == nil ||
                              !(currentStamp == g_cachedWallpaperImageStamp)));
    }
    NSImage *loadedImage = nil;
    KapiWallpaperFileStamp loadedStamp;
    if (shouldReloadImage && !nextPath.empty()) {
        loadedImage = LoadValidatedWallpaperImageOffMainThread(nextPath, &loadedStamp);
    }

    NSImage *oldImageToRelease = nil;
    bool needSyncActiveSession = false;
    {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (g_privacyPresentationSeq.load(std::memory_order_acquire) != mySeq) {
            // A newer presentation update superseded this call while loading disk bytes;
            // discard our image so an older slow load can never overwrite newer preferences.
            oldImageToRelease = loadedImage;
            loadedImage = nil;
        } else {
            g_privacyPrefUseWallpaper = effectiveUseWallpaper;
            g_privacyWallpaperPreset = nextPreset;
            g_privacyWallpaperPath = nextPath;
            g_privacyHotkeyLabel = nextLabel;
            if (shouldReloadImage || nextPath != g_cachedWallpaperImagePath) {
                oldImageToRelease = g_cachedWallpaperImage;
                g_cachedWallpaperImage = loadedImage;
                loadedImage = nil;
                g_cachedWallpaperImagePath = nextPath;
                g_cachedWallpaperImageStamp = loadedStamp;
            }
            if (g_privacyModeActive) {
                g_privacyModeWantsWallpaper = effectiveUseWallpaper;
                needSyncActiveSession = true;
            }
        }
    }

    if (loadedImage != nil) {
        NSImage *unused = loadedImage;
        dispatch_async(dispatch_get_main_queue(), ^{
            [unused release];
        });
    }
    if (oldImageToRelease != nil) {
        NSImage *oldImg = oldImageToRelease;
        dispatch_async(dispatch_get_main_queue(), ^{
            [oldImg release];
        });
    }
    if (needSyncActiveSession) {
        dispatch_async(dispatch_get_main_queue(), ^{
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive) {
                return;
            }
            if (!g_privacyModeWantsWallpaper) {
                // Live switch: wallpaper -> strict Gamma blackout (zero desktop flash).
                if (g_privacyModeUsingWallpaper || !g_wallpaperWindows.empty() ||
                    g_wallpaperUpgradeInFlight) {
                    uint64_t gen = BumpWallpaperGenerationLocked();
                    g_wallpaperUpgradeInFlight = false;
                    g_unlockUpgradePollingActive = false;
                    if (ApplyStrictGammaBlackoutLocked()) {
                        DestroyWallpaperWindowsOnMainThreadLocked();
                        g_privacyModeUsingWallpaper = false;
                        UpdateWallpaperActiveOrPendingLocked();
                        ClearExcludedWindowsAsync(gen);
                        ScheduleDelayedBlackoutReapplication("live switch wallpaper to blackout");
                    } else {
                        UpdateWallpaperActiveOrPendingLocked();
                        ScheduleAsyncPrivacyModeShutdown("live switch to blackout failed");
                    }
                }
                return;
            }

            // Live switch: wallpaper mode enabled (update both visible and in-flight upgrade windows).
            if ((g_privacyModeUsingWallpaper || g_wallpaperUpgradeInFlight) &&
                !g_wallpaperWindows.empty()) {
                ApplyPresentationToWallpaperWindowsLocked();
                SyncClockRefreshTimerLocked();
            } else if (!g_wallpaperUpgradeInFlight && !g_deferWallpaperUpgradeForLockSettle &&
                       KapiScrapIsSckOsSupported()) {
                // Live switch: pure Gamma blackout -> wallpaper overlay.
                if (MacIsScreenLocked() || !KapiScrapIsSckSupported()) {
                    StartWallpaperUpgradeAfterUnlockLocked(g_privacyModeEpoch, 240);
                } else {
                    ScheduleWallpaperUpgradeFromBlackout(g_privacyModeEpoch, 8);
                }
            }
        });
    }
}

extern "C" void MacSetPrivacyExitHotkey(int32_t keyCode, uint64_t modifierMask, bool enabled) {
    g_exitHotkeyKeyCode.store(keyCode, std::memory_order_release);
    g_exitHotkeyModifiers.store(modifierMask, std::memory_order_release);
    g_exitHotkeyEnabled.store(enabled, std::memory_order_release);
}

// Flag to request asynchronous shutdown of privacy mode.
// This is set by DisplayReconfigurationCallback when an error occurs, instead of calling
// TurnOffPrivacyModeInternal() directly from within the callback. This avoids potential
// issues with unregistering a callback from within itself, which is not explicitly
// guaranteed to be safe by Apple documentation.
static bool g_privacyModeShutdownRequested = false;

// Timestamp of the last display reconfiguration event (in milliseconds).
// Used for debouncing rapid successive changes (e.g., multiple resolution changes).
static uint64_t g_lastReconfigTimestamp = 0;

// Flag indicating whether a delayed blackout reapplication is already scheduled.
// Prevents multiple concurrent delayed tasks from being created.
static bool g_blackoutReapplicationScheduled = false;

// Use CFStringRef (UUID) as key instead of CGDirectDisplayID for stability across reconnections
// CGDirectDisplayID can change when displays are reconnected, but UUID remains stable
static std::map<std::string, std::vector<CGGammaValue>> g_originalGammas;

// The event source user data value used by enigo library for injected events.
// This allows us to distinguish remote input (which should be allowed) from local physical input.
// See: libs/enigo/src/macos/macos_impl.rs - ENIGO_INPUT_EXTRA_VALUE
static const int64_t ENIGO_INPUT_EXTRA_VALUE = 100;

// Duration in milliseconds to monitor and enforce blackout after display reconfiguration.
// macOS may restore default gamma (via ColorSync) at unpredictable times after display changes,
// so we need to actively monitor and reapply blackout during this period.
static const int64_t DISPLAY_RECONFIG_MONITOR_DURATION_MS = 5000;

// Interval in milliseconds between gamma checks during the monitoring period.
static const int64_t GAMMA_CHECK_INTERVAL_MS = 200;

// Helper function to get UUID string from DisplayID
static std::string GetDisplayUUID(CGDirectDisplayID displayId) {
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(displayId);
    if (uuid == NULL) {
        return "";
    }
    CFStringRef uuidStr = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    if (uuidStr == NULL) {
        return "";
    }
    char buffer[128];
    if (CFStringGetCString(uuidStr, buffer, sizeof(buffer), kCFStringEncodingUTF8)) {
        CFRelease(uuidStr);
        return std::string(buffer);
    }
    CFRelease(uuidStr);
    return "";
}

// Helper function to find DisplayID by UUID from current online displays
static CGDirectDisplayID FindDisplayIdByUUID(const std::string& targetUuid) {
    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    if (count == 0) return kCGNullDirectDisplay;
    
    std::vector<CGDirectDisplayID> displays(count);
    CGGetOnlineDisplayList(count, displays.data(), &count);
    
    for (uint32_t i = 0; i < count; i++) {
        std::string uuid = GetDisplayUUID(displays[i]);
        if (uuid == targetUuid) {
            return displays[i];
        }
    }
    return kCGNullDirectDisplay;
}

// Helper function to restore gamma values for all displays in g_originalGammas.
// Returns true if all displays were restored successfully, false if any failed.
// Note: This function does NOT clear g_originalGammas - caller should do that if needed.
static bool RestoreAllGammas() {
    bool allSuccess = true;
    for (auto const& [uuid, gamma] : g_originalGammas) {
        CGDirectDisplayID d = FindDisplayIdByUUID(uuid);
        if (d == kCGNullDirectDisplay) {
            NSLog(@"Display with UUID %s no longer online, skipping gamma restore", uuid.c_str());
            continue;
        }
        
        uint32_t sampleCount = gamma.size() / 3;
        if (sampleCount > 0) {
            const CGGammaValue* red = gamma.data();
            const CGGammaValue* green = red + sampleCount;
            const CGGammaValue* blue = green + sampleCount;
            CGError error = CGSetDisplayTransferByTable(d, sampleCount, red, green, blue);
            if (error != kCGErrorSuccess) {
                NSLog(@"Failed to restore gamma for display (ID: %u, UUID: %s, error: %d)", (unsigned)d, uuid.c_str(), error);
                allSuccess = false;
            }
        }
    }
    return allSuccess;
}

// Helper function to apply blackout to a single display
static bool ApplyBlackoutToDisplay(CGDirectDisplayID display) {
    uint32_t capacity = CGDisplayGammaTableCapacity(display);
    if (capacity > 0) {
        std::vector<CGGammaValue> zeros(capacity, 0.0f);
        CGError error = CGSetDisplayTransferByTable(display, capacity, zeros.data(), zeros.data(), zeros.data());
        if (error != kCGErrorSuccess) {
            NSLog(@"ApplyBlackoutToDisplay: Failed to set gamma for display %u (error %d)", (unsigned)display, error);
            return false;
        }
        return true;
    }
    NSLog(@"ApplyBlackoutToDisplay: Display %u has zero gamma table capacity, blackout not supported", (unsigned)display);
    return false;
}

// Forward declaration - defined later in the file
// Must be called while holding g_privacyModeMutex
static bool TurnOffPrivacyModeInternal();

// Helper function to schedule asynchronous fail-closed shutdown of privacy mode.
// Routes through Rust so auto-unlocked sessions confirm screen lock BEFORE lifting the shield,
// Rust PrivacyModeImpl state resets cleanly, and the remote controller UI stays synchronized.
// Note: Must be called while holding g_privacyModeMutex.
static void ScheduleAsyncPrivacyModeShutdown(const char* reason) {
    if (!g_privacyModeActive) {
        return;
    }
    uint64_t epoch = g_privacyModeEpoch;
    g_privacyModeShutdownRequested = true;
    NSLog(@"Privacy mode safe shutdown requested (epoch=%llu): %s",
          (unsigned long long)epoch, reason);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        KapiOnNativePrivacyModeErrorShutdown(epoch);
    });
}

// Helper function to apply blackout to all online displays.
// Must be called while holding g_privacyModeMutex.
static void ApplyBlackoutToAllDisplays() {
    uint32_t onlineCount = 0;
    CGGetOnlineDisplayList(0, NULL, &onlineCount);
    std::vector<CGDirectDisplayID> onlineDisplays(onlineCount);
    CGGetOnlineDisplayList(onlineCount, onlineDisplays.data(), &onlineCount);
    
    for (uint32_t i = 0; i < onlineCount; i++) {
        ApplyBlackoutToDisplay(onlineDisplays[i]);
    }
}

// Helper function to get current timestamp in milliseconds
static uint64_t GetCurrentTimestampMs() {
    return (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
}

// Helper function to check if a display's gamma is currently blacked out (all zeros).
// Returns true if gamma appears to be blacked out, false otherwise.
static bool IsDisplayBlackedOut(CGDirectDisplayID display) {
    uint32_t capacity = CGDisplayGammaTableCapacity(display);
    if (capacity == 0) {
        return true; // Can't check, assume it's fine
    }
    
    std::vector<CGGammaValue> red(capacity), green(capacity), blue(capacity);
    uint32_t sampleCount = 0;
    if (CGGetDisplayTransferByTable(display, capacity, red.data(), green.data(), blue.data(), &sampleCount) != kCGErrorSuccess) {
        return true; // Can't read, assume it's fine
    }
    
    // Check if all values are zero (or very close to zero)
    for (uint32_t i = 0; i < sampleCount; i++) {
        if (red[i] > 0.01f || green[i] > 0.01f || blue[i] > 0.01f) {
            return false; // Not blacked out
        }
    }
    return true;
}

// Internal function that monitors and enforces blackout for a period after display reconfiguration.
// This function checks gamma values periodically and reapplies blackout if needed.
// Must NOT be called while holding g_privacyModeMutex (it acquires the lock internally).
static void RunBlackoutMonitor() {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(GAMMA_CHECK_INTERVAL_MS * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        
        if (!g_privacyModeActive || g_privacyModeUsingWallpaper) {
            g_blackoutReapplicationScheduled = false;
            return;
        }
        
        uint64_t now = GetCurrentTimestampMs();
        
        // Calculate effective end time based on the last reconfig event
        uint64_t effectiveEndTime = g_lastReconfigTimestamp + DISPLAY_RECONFIG_MONITOR_DURATION_MS;
        
        // Check all displays and reapply blackout if any has been restored
        uint32_t onlineCount = 0;
        CGGetOnlineDisplayList(0, NULL, &onlineCount);
        std::vector<CGDirectDisplayID> onlineDisplays(onlineCount);
        CGGetOnlineDisplayList(onlineCount, onlineDisplays.data(), &onlineCount);
        
        bool needsReapply = false;
        for (uint32_t i = 0; i < onlineCount; i++) {
            if (!IsDisplayBlackedOut(onlineDisplays[i])) {
                needsReapply = true;
                break;
            }
        }
        
        if (needsReapply) {
            NSLog(@"Gamma was restored by system, reapplying blackout");
            ApplyBlackoutToAllDisplays();
        }
        
        // Continue monitoring if we haven't reached the end time
        if (now < effectiveEndTime) {
            RunBlackoutMonitor();
        } else {
            NSLog(@"Blackout monitoring period ended");
            g_blackoutReapplicationScheduled = false;
        }
    });
}

// Helper function to start monitoring and enforcing blackout after display reconfiguration.
// This is used after display reconfiguration events because macOS may restore
// default gamma (via ColorSync) at unpredictable times after display changes.
// Note: This function should be called while holding g_privacyModeMutex.
static void ScheduleDelayedBlackoutReapplication(const char* reason) {
    // Update timestamp to current time
    g_lastReconfigTimestamp = GetCurrentTimestampMs();
    
    NSLog(@"Starting blackout monitor: %s", reason);
    
    // Only schedule if not already scheduled
    if (!g_blackoutReapplicationScheduled) {
        g_blackoutReapplicationScheduled = true;
        RunBlackoutMonitor();
    }
    // If already scheduled, the running monitor will see the updated timestamp
    // and extend its monitoring period
}

// Display reconfiguration callback to handle display connect/disconnect events
//
// IMPORTANT: When errors occur in this callback, we use ScheduleAsyncPrivacyModeShutdown()
// instead of calling TurnOffPrivacyModeInternal() directly. This is because:
// 1. TurnOffPrivacyModeInternal() calls CGDisplayRemoveReconfigurationCallback to unregister
//    this callback, and unregistering a callback from within itself is not explicitly
//    guaranteed to be safe by Apple documentation.
// 2. Using async dispatch ensures we're completely outside the callback context when
//    performing the cleanup, avoiding any potential undefined behavior.
extern "C" bool MacIsScreenLocked();
static void ScheduleWallpaperUpgradeFromBlackout(uint64_t epoch, uint32_t retryAttempts);
static void ScheduleWallpaperUpgradeRetry(uint64_t epoch, uint64_t expectedGen, uint32_t nextRetries);
static void ScheduleDeferredLockSettleResume(uint64_t epoch,
                                             uint64_t expectedGen,
                                             uint32_t delayMs);
static bool ApplyStrictGammaBlackoutLocked();

static void DisplayReconfigurationCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)userInfo;
    
    // Skip begin configuration flag - wait for the actual change
    if (flags & kCGDisplayBeginConfigurationFlag) {
        return;
    }

    const CGDisplayChangeSummaryFlags kGeometryFlags =
        kCGDisplayAddFlag | kCGDisplayRemoveFlag | kCGDisplayMovedFlag |
        kCGDisplaySetModeFlag | kCGDisplayEnabledFlag | kCGDisplayDisabledFlag |
        kCGDisplayMirrorFlag | kCGDisplayUnMirrorFlag | kCGDisplayDesktopShapeChangedFlag;
    if ((flags & kGeometryFlags) == 0) {
        return;
    }
    
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    
    if (!g_privacyModeActive) {
        return;
    }

    // Invalidate any in-flight wallpaper upgrade or pending 50ms gamma restore so a hot-plugged
    // or rearranged display can NEVER have its blackout lifted before it has an excluded overlay.
    uint64_t epoch = g_privacyModeEpoch;
    uint64_t reconfigGen = BumpWallpaperGenerationLocked();

    if (g_privacyModeUsingWallpaper || !g_wallpaperWindows.empty() || g_wallpaperUpgradeInFlight) {
        NSLog(@"Display %u reconfigured (flags=0x%x) during wallpaper privacy mode; shielding and rebuilding overlays",
              (unsigned)display, (unsigned)flags);
        // Shield immediately with Gamma blackout BEFORE destroying wallpaper windows so no
        // monitor is ever exposed while overlays are rebuilt and re-excluded.
        if (ApplyStrictGammaBlackoutLocked()) {
            DestroyWallpaperWindowsOnMainThreadLocked();
            g_privacyModeUsingWallpaper = false;
            g_wallpaperUpgradeInFlight = false;
            UpdateWallpaperActiveOrPendingLocked();
            ClearExcludedWindowsAsync(reconfigGen);
            ScheduleDelayedBlackoutReapplication("wallpaper reconfig transition");
            if (g_deferWallpaperUpgradeForLockSettle) {
                ScheduleDeferredLockSettleResume(epoch, reconfigGen, 1400);
            } else if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
                if (MacIsScreenLocked() || !KapiScrapIsSckSupported()) {
                    StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
                } else {
                    // Defer slightly so AppKit updates [NSScreen screens] before rebuilding overlays.
                    ScheduleWallpaperUpgradeRetry(epoch, reconfigGen, 12);
                }
            }
        } else {
            ScheduleAsyncPrivacyModeShutdown("Failed to shield reconfigured displays during wallpaper mode");
        }
        return;
    }

    const CGDisplayChangeSummaryFlags kTopologyAddFlags =
        kCGDisplayAddFlag | kCGDisplayEnabledFlag | kCGDisplayUnMirrorFlag |
        kCGDisplayDesktopShapeChangedFlag;
    if (flags & kTopologyAddFlags) {
        NSLog(@"Display %u topology changed (flags=0x%x) during blackout privacy mode; shielding all displays",
              (unsigned)display, (unsigned)flags);
        if (!ApplyStrictGammaBlackoutLocked()) {
            ScheduleAsyncPrivacyModeShutdown("Failed to blackout reconfigured displays");
            return;
        }
        ScheduleDelayedBlackoutReapplication("after display topology change");
    } else {
        NSLog(@"Display %u mode/layout changed (flags=0x%x) during blackout privacy mode; reapplying blackout",
              (unsigned)display, (unsigned)flags);
        ScheduleDelayedBlackoutReapplication("after display mode/layout change");
    }

    if (g_deferWallpaperUpgradeForLockSettle) {
        ScheduleDeferredLockSettleResume(epoch, reconfigGen, 1400);
    } else if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
        if (MacIsScreenLocked() || !KapiScrapIsSckSupported()) {
            StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
        } else {
            ScheduleWallpaperUpgradeRetry(epoch, reconfigGen, 12);
        }
    }
}

CGEventRef MyEventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    
    // Handle EventTap being disabled by system timeout
    if (type == kCGEventTapDisabledByTimeout) {
        NSLog(@"EventTap was disabled by timeout, re-enabling");
        CFMachPortRef tap = g_eventTap.load(std::memory_order_acquire);
        if (tap) {
            CGEventTapEnable(tap, true);
        }
        return event;
    }
    
    // Handle EventTap being disabled by user input
    if (type == kCGEventTapDisabledByUserInput) {
        NSLog(@"EventTap was disabled by user input, re-enabling");
        CFMachPortRef tap = g_eventTap.load(std::memory_order_acquire);
        if (tap) {
            CGEventTapEnable(tap, true);
        }
        return event;
    }
    
    // Allow events explicitly injected by enigo (remote input), identified via custom user data.
    int64_t userData = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
    if (userData == ENIGO_INPUT_EXTRA_VALUE) {
        return event;
    }
    // Check host-local emergency exit hotkey before dropping physical HID input.
    if (type == kCGEventKeyDown &&
        CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0 &&
        CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState &&
        g_exitHotkeyEnabled.load(std::memory_order_acquire)) {
        int64_t keyCode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        CGEventFlags rawFlags = CGEventGetFlags(event);
        const uint64_t relevantMask = (uint64_t)(kCGEventFlagMaskControl |
                                                 kCGEventFlagMaskAlternate |
                                                 kCGEventFlagMaskCommand |
                                                 kCGEventFlagMaskShift);
        uint64_t maskedFlags = (uint64_t)rawFlags & relevantMask;
        if (keyCode == (int64_t)g_exitHotkeyKeyCode.load(std::memory_order_acquire) &&
            maskedFlags == g_exitHotkeyModifiers.load(std::memory_order_acquire)) {
            uint64_t epoch = g_privacyModeEpochAtomic.load(std::memory_order_acquire);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                KapiOnLocalPrivacyExitHotkey(epoch);
            });
            return NULL;
        }
    }
    // Block local physical HID input, while routing physical mouse move/click to the
    // local-only wallpaper exit pill (invisible to remote ScreenCaptureKit capture).
    if (CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState) {
        if (type == kCGEventMouseMoved ||
            type == kCGEventLeftMouseDragged ||
            type == kCGEventLeftMouseDown) {
            g_eventTapAccumDx += CGEventGetDoubleValueField(event, kCGMouseEventDeltaX);
            g_eventTapAccumDy += CGEventGetDoubleValueField(event, kCGMouseEventDeltaY);
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            bool isClick = (type == kCGEventLeftMouseDown);
            if (isClick || (now - g_eventTapLastDispatchAt) >= 0.012) {
                double dx = g_eventTapAccumDx;
                double dy = g_eventTapAccumDy;
                g_eventTapAccumDx = 0.0;
                g_eventTapAccumDy = 0.0;
                g_eventTapLastDispatchAt = now;
                CGPoint pt = CGEventGetLocation(event);
                uint64_t epoch = g_privacyModeEpochAtomic.load(std::memory_order_acquire);
                dispatch_async(dispatch_get_main_queue(), ^{
                    HandleLocalPhysicalMouseOnMainThread(isClick, pt, dx, dy, epoch);
                });
            }
        }
        return NULL;
    }
    return event;
}

static void JoinAndDeleteEventTapThread() {
    if (g_eventTapThread != nullptr) {
        if (g_eventTapThread->joinable()) {
            g_eventTapThread->join();
        }
        delete g_eventTapThread;
        g_eventTapThread = nullptr;
    }
}

// Helper function to set up the Privacy Mode EventTap on a dedicated
// USER_INTERACTIVE CFRunLoop thread (decoupled from CFRunLoopGetMain() so
// main-queue input processing and modifier settle waits cannot stall HID tap
// replies or cause same-thread wait inversion).
// Caller must hold g_privacyModeMutex.
static bool SetupEventTapOnMainThread() {
    if (g_eventTap.load(std::memory_order_acquire) != NULL) {
        return true;
    }
    JoinAndDeleteEventTapThread();

    g_eventTapAccumDx = 0.0;
    g_eventTapAccumDy = 0.0;
    g_eventTapLastDispatchAt = 0.0;

    struct TapStartupState {
        std::mutex mtx;
        std::condition_variable cv;
        bool ready = false;
        bool success = false;
    };
    auto startup = std::make_shared<TapStartupState>();

    try {
        g_eventTapThread = new std::thread([startup]() {
            @autoreleasepool {
                pthread_setname_np("kapidesk-privacy-tap");
                pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

                // Note: kCGEventTapDisabledByTimeout and kCGEventTapDisabledByUserInput are special
                // notification types (0xFFFFFFFE and 0xFFFFFFFF) that are delivered via the callback's
                // type parameter, not through the event mask. They should NOT be included in eventMask
                // as bit-shifting by these values causes undefined behavior.
                CGEventMask eventMask = (1 << kCGEventKeyDown) | (1 << kCGEventKeyUp) |
                                        (1 << kCGEventLeftMouseDown) | (1 << kCGEventLeftMouseUp) |
                                        (1 << kCGEventRightMouseDown) | (1 << kCGEventRightMouseUp) |
                                        (1 << kCGEventOtherMouseDown) | (1 << kCGEventOtherMouseUp) |
                                        (1 << kCGEventLeftMouseDragged) | (1 << kCGEventRightMouseDragged) |
                                        (1 << kCGEventOtherMouseDragged) |
                                        (1 << kCGEventMouseMoved) | (1 << kCGEventScrollWheel);

                CFMachPortRef tap = CGEventTapCreate(
                    kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                    eventMask, MyEventTapCallback, NULL);
                if (!tap) {
                    NSLog(@"MacSetPrivacyMode: Failed to create CGEventTap; input blocking not enabled.");
                    std::lock_guard<std::mutex> lk(startup->mtx);
                    startup->ready = true;
                    startup->success = false;
                    startup->cv.notify_one();
                    return;
                }

                CFRunLoopSourceRef source =
                    CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
                if (!source) {
                    CFMachPortInvalidate(tap);
                    CFRelease(tap);
                    NSLog(@"MacSetPrivacyMode: Failed to create CFRunLoopSource for CGEventTap.");
                    std::lock_guard<std::mutex> lk(startup->mtx);
                    startup->ready = true;
                    startup->success = false;
                    startup->cv.notify_one();
                    return;
                }

                CFRunLoopRef rl = CFRunLoopGetCurrent();
                CFRetain(rl);
                g_eventTapRunLoop = rl;
                g_runLoopSource = source;
                g_eventTap.store(tap, std::memory_order_release);

                CFRunLoopAddSource(rl, source, kCFRunLoopCommonModes);
                CGEventTapEnable(tap, true);

                // Signal readiness only once CFRunLoopRun() is actively executing so an
                // immediate TeardownEventTapOnMainThread() cannot race ahead of CFRunLoopRun().
                CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
                    std::lock_guard<std::mutex> lk(startup->mtx);
                    startup->ready = true;
                    startup->success = true;
                    startup->cv.notify_one();
                });
                CFRunLoopWakeUp(rl);
                CFRunLoopRun();

                // Failsafe if the runloop exited unexpectedly before running the startup block.
                {
                    std::lock_guard<std::mutex> lk(startup->mtx);
                    if (!startup->ready) {
                        startup->ready = true;
                        startup->success = false;
                        startup->cv.notify_one();
                    }
                }
            }
        });
    } catch (...) {
        NSLog(@"MacSetPrivacyMode: Failed to spawn EventTap thread.");
        g_eventTapThread = nullptr;
        return false;
    }

    bool success = false;
    {
        std::unique_lock<std::mutex> lk(startup->mtx);
        startup->cv.wait(lk, [&]() { return startup->ready; });
        success = startup->success;
    }

    if (!success) {
        JoinAndDeleteEventTapThread();
        CFMachPortRef tap = g_eventTap.exchange(NULL, std::memory_order_acq_rel);
        CFRunLoopRef rl = g_eventTapRunLoop;
        if (g_runLoopSource) {
            if (rl) {
                CFRunLoopRemoveSource(rl, g_runLoopSource, kCFRunLoopCommonModes);
            }
            CFRelease(g_runLoopSource);
            g_runLoopSource = NULL;
        }
        if (tap) {
            CGEventTapEnable(tap, false);
            CFMachPortInvalidate(tap);
            CFRelease(tap);
        }
        if (rl) {
            CFRelease(rl);
            g_eventTapRunLoop = NULL;
        }
    }

    return success;
}

static bool SetupEventTapOnMainThread();
extern "C" bool MacIsScreenLocked();

// Schedules bounded main-queue retries to attach CGEventTap when privacy mode
// was activated while macOS Lock Screen Secure Event Input temporarily blocked
// CGEventTapCreate. Always called on main thread; uses try_to_lock for safety.
static void ScheduleEventTapRetryOnMainThread(uint64_t epoch, uint32_t remainingAttempts) {
    if (remainingAttempts == 0) {
        NSLog(@"MacSetPrivacyMode: Deferred CGEventTap retry limit reached");
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)),
        dispatch_get_main_queue(),
        ^{
            std::unique_lock<std::mutex> lock(g_privacyModeMutex, std::try_to_lock);
            if (!lock.owns_lock()) {
                ScheduleEventTapRetryOnMainThread(epoch, remainingAttempts);
                return;
            }
            if (!g_privacyModeActive || g_privacyModeEpoch != epoch || g_eventTap != NULL) {
                return;
            }
            if (SetupEventTapOnMainThread()) {
                NSLog(@"MacSetPrivacyMode: Deferred CGEventTap attached after unlock");
            } else {
                lock.unlock();
                ScheduleEventTapRetryOnMainThread(epoch, remainingAttempts - 1);
            }
        });
}

// Helper function to tear down the dedicated Privacy Mode EventTap thread.
// Caller must hold g_privacyModeMutex.
static void TeardownEventTapOnMainThread() {
    CFRunLoopRef rl = g_eventTapRunLoop;
    CFMachPortRef tap = g_eventTap.load(std::memory_order_acquire);
    CFRunLoopSourceRef source = g_runLoopSource;

    if (rl && g_eventTapThread != nullptr && g_eventTapThread->joinable()) {
        CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
            g_eventTap.store(NULL, std::memory_order_release);
            if (tap) {
                CGEventTapEnable(tap, false);
            }
            if (source) {
                CFRunLoopRemoveSource(rl, source, kCFRunLoopCommonModes);
            }
            if (tap) {
                CFMachPortInvalidate(tap);
            }
            CFRunLoopStop(rl);
        });
        CFRunLoopWakeUp(rl);
    }
    JoinAndDeleteEventTapThread();

    g_eventTap.store(NULL, std::memory_order_release);
    if (source) {
        if (rl) {
            CFRunLoopRemoveSource(rl, source, kCFRunLoopCommonModes);
        }
        CFRelease(source);
        g_runLoopSource = NULL;
    }
    if (tap) {
        CGEventTapEnable(tap, false);
        CFMachPortInvalidate(tap);
        CFRelease(tap);
    }
    if (rl) {
        CFRelease(rl);
        g_eventTapRunLoop = NULL;
    }
    g_eventTapAccumDx = 0.0;
    g_eventTapAccumDy = 0.0;
    g_eventTapLastDispatchAt = 0.0;
}

// Applies strict Gamma blackout to EVERY online display (fail-closed if any display
// cannot be blacked out or has no UUID). Must be called on main thread while holding g_privacyModeMutex.
static bool ApplyStrictGammaBlackoutLocked() {
    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    std::vector<CGDirectDisplayID> displays(count);
    CGGetOnlineDisplayList(count, displays.data(), &count);

    uint32_t blackoutSuccessCount = 0;
    uint32_t blackoutAttemptCount = 0;

    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        std::string uuid = GetDisplayUUID(d);

        if (uuid.empty()) {
            NSLog(@"MacSetPrivacyMode: Failed to get UUID for display %u, privacy mode requires all displays", (unsigned)d);
            if (!RestoreAllGammas()) {
                CGDisplayRestoreColorSyncSettings();
            }
            g_originalGammas.clear();
            return false;
        }

        if (g_originalGammas.find(uuid) == g_originalGammas.end()) {
            uint32_t capacity = CGDisplayGammaTableCapacity(d);
            if (capacity > 0) {
                std::vector<CGGammaValue> red(capacity), green(capacity), blue(capacity);
                uint32_t sampleCount = 0;
                if (CGGetDisplayTransferByTable(d, capacity, red.data(), green.data(), blue.data(), &sampleCount) == kCGErrorSuccess) {
                    std::vector<CGGammaValue> all;
                    all.insert(all.end(), red.begin(), red.begin() + sampleCount);
                    all.insert(all.end(), green.begin(), green.begin() + sampleCount);
                    all.insert(all.end(), blue.begin(), blue.begin() + sampleCount);
                    g_originalGammas[uuid] = all;
                } else {
                    NSLog(@"MacSetPrivacyMode: Failed to get gamma table for display %u (UUID: %s)", (unsigned)d, uuid.c_str());
                }
            } else {
                NSLog(@"MacSetPrivacyMode: Display %u (UUID: %s) has zero gamma table capacity, not supported", (unsigned)d, uuid.c_str());
            }
        }

        if (g_originalGammas.find(uuid) != g_originalGammas.end()) {
            uint32_t capacity = CGDisplayGammaTableCapacity(d);
            if (capacity > 0) {
                std::vector<CGGammaValue> zeros(capacity, 0.0f);
                blackoutAttemptCount++;
                CGError error = CGSetDisplayTransferByTable(d, capacity, zeros.data(), zeros.data(), zeros.data());
                if (error != kCGErrorSuccess) {
                    NSLog(@"MacSetPrivacyMode: Failed to blackout display (ID: %u, UUID: %s, error: %d)", (unsigned)d, uuid.c_str(), error);
                } else {
                    blackoutSuccessCount++;
                }
            } else {
                NSLog(@"MacSetPrivacyMode: Display %u (UUID: %s) has zero gamma table capacity for blackout", (unsigned)d, uuid.c_str());
            }
        }
    }

    if (count == 0 || blackoutAttemptCount != count || blackoutSuccessCount != count) {
        NSLog(@"MacSetPrivacyMode: Failed to blackout all online displays (%u/%u succeeded, count=%u)", blackoutSuccessCount, blackoutAttemptCount, count);
        if (!RestoreAllGammas()) {
            CGDisplayRestoreColorSyncSettings();
        }
        g_originalGammas.clear();
        return false;
    }
    return true;
}

static void ScheduleWallpaperUpgradeRetry(uint64_t epoch,
                                          uint64_t expectedGen,
                                          uint32_t nextRetries) {
    if (nextRetries == 0) {
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
        dispatch_get_main_queue(),
        ^{
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive || g_privacyModeEpoch != epoch ||
                g_wallpaperGeneration != expectedGen || g_deferWallpaperUpgradeForLockSettle) {
                return;
            }
            ScheduleWallpaperUpgradeFromBlackout(epoch, nextRetries);
        });
}

// Upgrades an active Gamma-blackout privacy session into custom wallpaper mode without
// any desktop flash: creates alpha=0.005 overlays while displays remain blacked out,
// excludes them from ScreenCaptureKit on the serial exclusion queue, verifies generation and
// complete display coverage, sets alpha=1.0, flushes, and only then restores original gamma.
// Must be called on main thread while holding g_privacyModeMutex.
static void ScheduleWallpaperUpgradeFromBlackout(uint64_t epoch, uint32_t retryAttempts) {
    if (g_wallpaperUpgradeInFlight || g_deferWallpaperUpgradeForLockSettle ||
        !g_privacyModeActive || g_privacyModeEpoch != epoch ||
        g_privacyModeUsingWallpaper || !g_privacyModeWantsWallpaper ||
        !KapiScrapIsSckOsSupported()) {
        return;
    }
    if (MacIsScreenLocked() || !KapiScrapIsSckSupported()) {
        StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
        return;
    }
    uint64_t curGen = g_wallpaperGeneration;
    // Ensure CGEventTap is active before revealing wallpaper over unlocked desktop.
    if (g_eventTap == NULL && !SetupEventTapOnMainThread()) {
        if (retryAttempts > 0) {
            ScheduleWallpaperUpgradeRetry(epoch, curGen, retryAttempts - 1);
        }
        return;
    }
    std::vector<uint32_t> windowIDs;
    if (!CreateWallpaperWindowsOnMainThreadLocked(windowIDs)) {
        UpdateWallpaperActiveOrPendingLocked();
        if (retryAttempts > 0) {
            ScheduleWallpaperUpgradeRetry(epoch, g_wallpaperGeneration, retryAttempts - 1);
        }
        return;
    }
    uint64_t expectedGen = g_wallpaperGeneration;
    g_wallpaperUpgradeInFlight = true;
    UpdateWallpaperActiveOrPendingLocked();

    dispatch_async(GetPrivacyExclusionQueue(), ^{
        bool excludedOk = ExcludeWallpaperWindowsWithRetry(windowIDs, expectedGen);
        dispatch_async(dispatch_get_main_queue(), ^{
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive || g_privacyModeEpoch != epoch ||
                g_wallpaperGeneration != expectedGen) {
                // Superseded by display reconfig, fallback, or turn-off; leave newer generation intact.
                if (g_wallpaperGeneration == expectedGen) {
                    g_wallpaperUpgradeInFlight = false;
                }
                UpdateWallpaperActiveOrPendingLocked();
                return;
            }
            g_wallpaperUpgradeInFlight = false;
            if (!excludedOk || MacIsScreenLocked() || !AllOnlineDisplaysCoveredByWallpaperLocked() ||
                !KapiScrapIsSckSupported()) {
                DestroyWallpaperWindowsOnMainThreadLocked();
                uint64_t clearGen = BumpWallpaperGenerationLocked();
                UpdateWallpaperActiveOrPendingLocked();
                ClearExcludedWindowsAsync(clearGen);
                if (MacIsScreenLocked()) {
                    ApplyBlackoutToAllDisplays();
                    ScheduleDelayedBlackoutReapplication("screen locked during wallpaper exclusion");
                    if (!g_deferWallpaperUpgradeForLockSettle && g_privacyModeWantsWallpaper &&
                        KapiScrapIsSckOsSupported()) {
                        StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
                    }
                } else if (!KapiScrapIsSckSupported()) {
                    if (!g_deferWallpaperUpgradeForLockSettle && g_privacyModeWantsWallpaper &&
                        KapiScrapIsSckOsSupported()) {
                        StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
                    }
                } else if (retryAttempts > 0 && !g_deferWallpaperUpgradeForLockSettle &&
                           g_privacyModeWantsWallpaper && KapiScrapIsSckSupported()) {
                    ScheduleWallpaperUpgradeRetry(epoch, clearGen, retryAttempts - 1);
                }
                return;
            }
            // Re-apply latest presentation before revealing overlays so any preset/image/hotkey
            // update that landed during async SCK exclusion is guaranteed to be reflected.
            ApplyPresentationToWallpaperWindowsLocked();
            for (NSWindow *win : g_wallpaperWindows) {
                if (win != nil) {
                    [win setAlphaValue:1.0];
                    [win orderFrontRegardless];
                }
            }
            [CATransaction flush];
            g_privacyModeUsingWallpaper = true;
            g_blackoutReapplicationScheduled = false;
            UpdateWallpaperActiveOrPendingLocked();
            SyncClockRefreshTimerLocked();

            // Wait one display frame for WindowServer to composite the opaque wallpaper
            // before lifting Gamma blackout, verifying generation, unlock state, and full
            // display coverage again so a newly locked or hot-plugged monitor is never exposed.
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                dispatch_get_main_queue(),
                ^{
                    std::lock_guard<std::mutex> restoreLock(g_privacyModeMutex);
                    if (!g_privacyModeActive || g_privacyModeEpoch != epoch ||
                        g_wallpaperGeneration != expectedGen || !g_privacyModeUsingWallpaper) {
                        return;
                    }
                    if (MacIsScreenLocked() || g_deferWallpaperUpgradeForLockSettle) {
                        // Lock Screen arrived during the 50ms compositor settle: keep blackout
                        // armed and tear down user-session wallpaper overlays instead of restoring gamma.
                        uint64_t revertGen = BumpWallpaperGenerationLocked();
                        DestroyWallpaperWindowsOnMainThreadLocked();
                        g_privacyModeUsingWallpaper = false;
                        UpdateWallpaperActiveOrPendingLocked();
                        ClearExcludedWindowsAsync(revertGen);
                        ApplyBlackoutToAllDisplays();
                        ScheduleDelayedBlackoutReapplication("screen locked during wallpaper reveal");
                        if (!g_deferWallpaperUpgradeForLockSettle &&
                            g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
                            StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
                        }
                        return;
                    }
                    if (AllOnlineDisplaysCoveredByWallpaperLocked()) {
                        if (!g_originalGammas.empty()) {
                            RestoreAllGammas();
                            CGDisplayRestoreColorSyncSettings();
                            g_originalGammas.clear();
                        }
                    }
                });
        });
    });
}

// Polls while at Lock Screen (or while a Lock-Screen CGDisplayStream capturer is upgrading back
// to ScreenCaptureKit) so Gamma blackout smoothly transitions into the custom wallpaper overlay.
static void ScheduleWallpaperUpgradeAfterUnlockStep(uint64_t epoch,
                                                    uint64_t expectedGen,
                                                    uint32_t remainingAttempts,
                                                    bool requestedCgUpgrade,
                                                    uint32_t cgUpgradeWaitAttempts) {
    if (remainingAttempts == 0) {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (g_privacyModeEpoch == epoch && g_wallpaperGeneration == expectedGen) {
            g_unlockUpgradePollingActive = false;
        }
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
        dispatch_get_main_queue(),
        ^{
            std::unique_lock<std::mutex> lock(g_privacyModeMutex, std::try_to_lock);
            if (!lock.owns_lock()) {
                ScheduleWallpaperUpgradeAfterUnlockStep(
                    epoch, expectedGen, remainingAttempts, requestedCgUpgrade, cgUpgradeWaitAttempts);
                return;
            }
            if (!g_privacyModeActive || g_privacyModeEpoch != epoch ||
                g_wallpaperGeneration != expectedGen || g_deferWallpaperUpgradeForLockSettle ||
                g_privacyModeUsingWallpaper || !g_privacyModeWantsWallpaper ||
                !KapiScrapIsSckOsSupported()) {
                if (g_privacyModeEpoch == epoch && g_wallpaperGeneration == expectedGen) {
                    g_unlockUpgradePollingActive = false;
                }
                return;
            }
            if (MacIsScreenLocked()) {
                lock.unlock();
                ScheduleWallpaperUpgradeAfterUnlockStep(
                    epoch, expectedGen, remainingAttempts - 1, requestedCgUpgrade, cgUpgradeWaitAttempts);
                return;
            }
            if (g_eventTap == NULL && !SetupEventTapOnMainThread()) {
                lock.unlock();
                ScheduleWallpaperUpgradeAfterUnlockStep(
                    epoch, expectedGen, remainingAttempts - 1, requestedCgUpgrade, cgUpgradeWaitAttempts);
                return;
            }
            if (!KapiScrapIsSckSupported()) {
                // OS supports ScreenCaptureKit, but a Lock-Screen fallback CGDisplayStream is
                // still active. Request a one-shot upgrade back to SCStream and wait briefly.
                if (!requestedCgUpgrade) {
                    KapiScrapRequestCgUpgradeToSck();
                    lock.unlock();
                    ScheduleWallpaperUpgradeAfterUnlockStep(
                        epoch, expectedGen, remainingAttempts - 1, true, 12);
                    return;
                }
                if (cgUpgradeWaitAttempts > 0) {
                    lock.unlock();
                    ScheduleWallpaperUpgradeAfterUnlockStep(
                        epoch, expectedGen, remainingAttempts - 1, true, cgUpgradeWaitAttempts - 1);
                    return;
                }
                g_unlockUpgradePollingActive = false;
                return;
            }
            g_unlockUpgradePollingActive = false;
            ScheduleWallpaperUpgradeFromBlackout(epoch, 10);
        });
}

// Must be called while holding g_privacyModeMutex.
static void StartWallpaperUpgradeAfterUnlockLocked(uint64_t epoch, uint32_t attempts) {
    if (attempts == 0 || g_unlockUpgradePollingActive || g_deferWallpaperUpgradeForLockSettle) {
        return;
    }
    g_unlockUpgradePollingActive = true;
    ScheduleWallpaperUpgradeAfterUnlockStep(epoch, g_wallpaperGeneration, attempts, false, 0);
}

// Called if scrap falls back to legacy CGDisplayStream at runtime while wallpaper mode is active
// or upgrading. Synchronously shields with Gamma blackout and destroys wallpaper overlays BEFORE
// CGDisplayStreamStart captures a single frame.
extern "C" void MacFallbackPrivacyWallpaperToBlackout() {
    if (!g_wallpaperActiveOrPending.load(std::memory_order_acquire)) {
        return;
    }
    void (^fallbackBlock)(void) = ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (!g_privacyModeActive) {
            UpdateWallpaperActiveOrPendingLocked();
            return;
        }
        bool screenLocked = MacIsScreenLocked();
        if (!g_privacyModeUsingWallpaper && g_wallpaperWindows.empty() && !g_wallpaperUpgradeInFlight) {
            if (!screenLocked) {
                g_privacyModeWantsWallpaper = false;
            }
            UpdateWallpaperActiveOrPendingLocked();
            return;
        }
        NSLog(@"KapiPrivacyWallpaper: Falling back to Gamma blackout because CGDisplayStream became active");
        uint64_t gen = BumpWallpaperGenerationLocked();
        if (!screenLocked) {
            g_privacyModeWantsWallpaper = false;
        }
        g_wallpaperUpgradeInFlight = false;
        if (ApplyStrictGammaBlackoutLocked()) {
            DestroyWallpaperWindowsOnMainThreadLocked();
            g_privacyModeUsingWallpaper = false;
            UpdateWallpaperActiveOrPendingLocked();
            ClearExcludedWindowsAsync(gen);
            ScheduleDelayedBlackoutReapplication("fallback from wallpaper to blackout");
            if (screenLocked && g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
                StartWallpaperUpgradeAfterUnlockLocked(g_privacyModeEpoch, 240);
            }
        } else {
            // Keep existing wallpaper shield & EventTap active while Rust performs fail-closed
            // shutdown (locking screen first if auto-unlocked) and syncs remote controller state.
            UpdateWallpaperActiveOrPendingLocked();
            ScheduleAsyncPrivacyModeShutdown("fallback blackout failed");
        }
    };
    if ([NSThread isMainThread]) {
        fallbackBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), fallbackBlock);
    }
}

// Internal function to turn off privacy mode without acquiring the mutex
// Must be called on the main thread while holding g_privacyModeMutex
static bool TurnOffPrivacyModeInternal() {
    if (!g_privacyModeActive) {
        return true;
    }

    // 1. Unregister display reconfiguration callback
    CGDisplayRemoveReconfigurationCallback(DisplayReconfigurationCallback, NULL);

    // 2. Input - restore (tear down EventTap on main thread)
    TeardownEventTapOnMainThread();

    // 3. Tear down any wallpaper overlay windows
    DestroyWallpaperWindowsOnMainThreadLocked();
    uint64_t clearGen = BumpWallpaperGenerationLocked();

    // 4. Gamma - restore if blackout was active or saved
    bool restoreSuccess = true;
    if (!g_originalGammas.empty() || !g_privacyModeUsingWallpaper) {
        restoreSuccess = RestoreAllGammas();
        CGDisplayRestoreColorSyncSettings();
    }

    // Clean up
    g_originalGammas.clear();
    g_privacyModeActive = false;
    g_privacyModeUsingWallpaper = false;
    g_wallpaperUpgradeInFlight = false;
    g_unlockUpgradePollingActive = false;
    g_deferWallpaperUpgradeForLockSettle = false;
    g_privacyModeEpoch++;
    g_privacyModeEpochAtomic.store(g_privacyModeEpoch, std::memory_order_release);
    g_privacyModeShutdownRequested = false;
    g_lastReconfigTimestamp = 0;
    g_blackoutReapplicationScheduled = false;
    UpdateWallpaperActiveOrPendingLocked();

    // Always clear any residual ScreenCaptureKit window exclusions on privacy teardown.
    ClearExcludedWindowsAsync(clearGen);

    return restoreSuccess;
}

// Unified main-thread activation path: enforces Gamma blackout immediately (<10ms, zero blocking
// on ScreenCaptureKit or PRIVACY_MODE mutex) and kicks off the async zero-flash wallpaper upgrade
// pipeline when wallpaper mode + ScreenCaptureKit are available.
static bool EnablePrivacyModeOnMainThreadLocked() {
    if (g_privacyModeActive) {
        return true;
    }
    bool tapReady = SetupEventTapOnMainThread();
    bool locked = MacIsScreenLocked();
    if (!tapReady) {
        bool axTrusted = AXIsProcessTrusted();
        if (!locked || !axTrusted) {
            NSLog(@"MacSetPrivacyMode: CGEventTap failed (locked=%d, axTrusted=%d); aborting privacy mode",
                  locked ? 1 : 0, axTrusted ? 1 : 0);
            return false;
        }
        NSLog(@"MacSetPrivacyMode: CGEventTap unavailable at Lock Screen (Secure Input); continuing with Gamma blackout and deferred EventTap retry");
    }

    CGDisplayRegisterReconfigurationCallback(DisplayReconfigurationCallback, NULL);
    if (!ApplyStrictGammaBlackoutLocked()) {
        CGDisplayRemoveReconfigurationCallback(DisplayReconfigurationCallback, NULL);
        TeardownEventTapOnMainThread();
        return false;
    }

    g_privacyModeActive = true;
    g_privacyModeUsingWallpaper = false;
    g_privacyModeWantsWallpaper = g_privacyPrefUseWallpaper;
    g_wallpaperUpgradeInFlight = false;
    g_unlockUpgradePollingActive = false;
    bool deferForLockSettle = !locked && KapiIsWithinLockOnCloseSettleWindow();
    g_deferWallpaperUpgradeForLockSettle = deferForLockSettle;
    g_privacyModeEpoch++;
    g_privacyModeEpochAtomic.store(g_privacyModeEpoch, std::memory_order_release);
    uint64_t initGen = BumpWallpaperGenerationLocked();
    UpdateWallpaperActiveOrPendingLocked();

    ScheduleDelayedBlackoutReapplication("after privacy mode enabled");
    if (!tapReady) {
        ScheduleEventTapRetryOnMainThread(g_privacyModeEpoch, 120);
    }
    if (deferForLockSettle) {
        // Schedule unconditionally (even in black mode) so `g_deferWallpaperUpgradeForLockSettle`
        // always clears after LOCK_ON_CLOSE_SETTLE_WINDOW and live Black->Wallpaper switching works.
        ScheduleDeferredLockSettleResume(g_privacyModeEpoch, initGen, 1400);
    } else if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
        if (locked || !KapiScrapIsSckSupported()) {
            StartWallpaperUpgradeAfterUnlockLocked(g_privacyModeEpoch, 240);
        } else {
            ScheduleWallpaperUpgradeFromBlackout(g_privacyModeEpoch, 8);
        }
    }
    return true;
}

extern "C" bool MacSetPrivacyMode(bool on) {
    if (!on) {
        if (![NSThread isMainThread]) {
            {
                std::lock_guard<std::mutex> lock(g_privacyModeMutex);
                if (!g_privacyModeActive) {
                    return true;
                }
            }
            __block bool result = false;
            dispatch_sync(dispatch_get_main_queue(), ^{
                std::lock_guard<std::mutex> lock(g_privacyModeMutex);
                result = TurnOffPrivacyModeInternal();
            });
            return result;
        }
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        return TurnOffPrivacyModeInternal();
    }

    if ([NSThread isMainThread]) {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        return EnablePrivacyModeOnMainThreadLocked();
    }

    __block bool result = false;
    dispatch_sync(dispatch_get_main_queue(), ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        result = EnablePrivacyModeOnMainThreadLocked();
    });
    return result;
}

extern "C" uint64_t MacGetPrivacyModeEpoch() {
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    return g_privacyModeActive ? g_privacyModeEpoch : 0;
}

static NSString *const kKapiAutoUnlockKeychainService = @"work.kapi.kapidesk.auto-unlock";

static void ZeroizeBuffer(void *buf, size_t len) {
    if (buf == NULL || len == 0) return;
    volatile uint8_t *p = static_cast<volatile uint8_t *>(buf);
    for (size_t i = 0; i < len; i++) {
        p[i] = 0;
    }
    std::atomic_signal_fence(std::memory_order_seq_cst);
}

extern "C" bool MacWakeDisplay() {
    IOPMAssertionID assertionID = 0;
    IOReturn ret = IOPMAssertionDeclareUserActivity(
        CFSTR("KapiDesk Privacy Guard Display Wake"),
        kIOPMUserActiveLocal,
        &assertionID);
    if (ret == kIOReturnSuccess) {
        if (assertionID != 0) {
            IOPMAssertionRelease(assertionID);
        }
        return true;
    }
    return false;
}

static id g_kapiAppNapActivity = nil;

extern "C" void MacDisableAppNapAndTermination() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            NSProcessInfo *pi = [NSProcessInfo processInfo];
            [pi disableSuddenTermination];
            [pi disableAutomaticTermination:@"KapiDesk background remote desktop service"];
            NSActivityOptions opts =
                NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical;
            g_kapiAppNapActivity =
                [[pi beginActivityWithOptions:opts
                                       reason:@"KapiDesk background remote desktop service"] retain];
        }
    });
}

extern "C" void MacElevateMediaWorkerPriority() {
    (void)setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT);
    (void)setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_IMPORTANT);
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

extern "C" void MacElevateNativeServerPriority() {
    // launchd can set Nice even when the logged-in user cannot.
    (void)setpriority(PRIO_PROCESS, 0, -10);
    MacElevateMediaWorkerPriority();
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < 4096) {
        files.rlim_cur = files.rlim_max < 4096 ? files.rlim_max : 4096;
        (void)setrlimit(RLIMIT_NOFILE, &files);
    }
}

static std::atomic<bool> g_kapiMediaWorkerStopRequested{false};

extern "C" void MacPrepareMainRunLoop() {
    g_kapiMediaWorkerStopRequested.store(false, std::memory_order_release);
}

extern "C" void MacRunMainRunLoop() {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        // Accessory: zero Dock icon, zero menu bar, zero Cmd-Tab presence,
        // while legally supporting NSWindow overlays (KapiPrivacyWallpaperWindow)
        // and keeping main-queue dispatch alive.
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        if (g_kapiMediaWorkerStopRequested.load(std::memory_order_acquire)) {
            return;
        }
        [app run];
    }
}

extern "C" void MacStopMainRunLoop() {
    g_kapiMediaWorkerStopRequested.store(true, std::memory_order_release);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (NSApp != nil) {
                [NSApp stop:nil];
                NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                                   location:NSZeroPoint
                                              modifierFlags:0
                                                  timestamp:0.0
                                               windowNumber:0
                                                    context:nil
                                                    subtype:0
                                                      data1:0
                                                      data2:0];
                if (wake != nil) {
                    [NSApp postEvent:wake atStart:YES];
                }
            }
            CFRunLoopStop(CFRunLoopGetMain());
        }
    });
}

extern "C" uint32_t MacCreateIdleSleepAssertion(const char *reason) {
    @autoreleasepool {
        CFStringRef cfReason = NULL;
        if (reason != NULL && reason[0] != '\0') {
            cfReason = CFStringCreateWithCString(kCFAllocatorDefault, reason, kCFStringEncodingUTF8);
        }
        if (cfReason == NULL) {
            cfReason = (CFStringRef)CFRetain(CFSTR("KapiDesk Unattended Host Keepalive"));
        }
        IOPMAssertionID assertionID = 0;
        IOReturn ret = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep,
            kIOPMAssertionLevelOn,
            cfReason,
            &assertionID);
        CFRelease(cfReason);
        if (ret == kIOReturnSuccess) {
            return (uint32_t)assertionID;
        }
        return 0;
    }
}

extern "C" void MacReleasePowerAssertion(uint32_t assertion_id) {
    if (assertion_id != 0) {
        IOPMAssertionRelease((IOPMAssertionID)assertion_id);
    }
}

extern "C" bool MacIsOnACPower() {
    @autoreleasepool {
        CFTypeRef blob = IOPSCopyPowerSourcesInfo();
        if (blob == NULL) {
            return true;
        }
        CFStringRef sourceType = IOPSGetProvidingPowerSourceType(blob);
        bool onAC = true;
        if (sourceType != NULL &&
            CFStringCompare(sourceType, CFSTR(kIOPMBatteryPowerKey), 0) == kCFCompareEqualTo) {
            onAC = false;
        }
        CFRelease(blob);
        return onAC;
    }
}

extern "C" bool MacIsScreenLocked() {
    @autoreleasepool {
        CFDictionaryRef sessionDict = CGSessionCopyCurrentDictionary();
        if (sessionDict == NULL) {
            return false;
        }
        NSDictionary *dict = (NSDictionary *)sessionDict;
        NSNumber *locked = dict[@"CGSSessionScreenIsLocked"];
        bool isLocked = [locked boolValue];
        CFRelease(sessionDict);
        return isLocked;
    }
}

extern "C" bool MacLockScreenImmediate() {
    static void (*lockFn)(void) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY);
        if (handle != NULL) {
            lockFn = (void (*)(void))dlsym(handle, "SACLockScreenImmediate");
        }
    });
    if (lockFn == NULL) {
        return false;
    }
    lockFn();
    return true;
}

extern "C" bool MacGetCurrentUsername(char *buf, size_t bufLen) {
    @autoreleasepool {
        if (buf == NULL || bufLen == 0) {
            return false;
        }
        buf[0] = '\0';
        NSString *username = NSUserName();
        if (username == nil || username.length == 0) {
            return false;
        }
        const char *utf8 = [username UTF8String];
        if (utf8 == NULL) {
            return false;
        }
        size_t len = strlen(utf8);
        if (len == 0 || len + 1 > bufLen) {
            return false;
        }
        memcpy(buf, utf8, len + 1);
        return true;
    }
}

// Verifies password against the current local macOS user via OpenDirectory.
// Returns: 0 = ok, 1 = invalid input, 2 = wrong password, 4 = OD error.
static int32_t VerifyLocalUserPasswordOD(NSString *username,
                                         const char *passwordUtf8,
                                         size_t rawLen) {
    if (username == nil || username.length == 0) {
        return 4;
    }
    if (passwordUtf8 == NULL || rawLen == 0) {
        return 1;
    }
    NSString *pwd = [[[NSString alloc] initWithBytes:passwordUtf8
                                              length:rawLen
                                            encoding:NSUTF8StringEncoding] autorelease];
    if (pwd == nil || pwd.length == 0) {
        return 1;
    }
    NSError *odErr = nil;
    ODNode *node = [ODNode nodeWithSession:[ODSession defaultSession]
                                      name:@"/Local/Default"
                                     error:&odErr];
    if (node == nil) {
        return 4;
    }
    ODRecord *record = [node recordWithRecordType:kODRecordTypeUsers
                                             name:username
                                       attributes:nil
                                            error:&odErr];
    if (record == nil) {
        return 4;
    }
    BOOL verified = [record verifyPassword:pwd error:&odErr];
    return verified ? 0 : 2;
}

// Verifies password against the current local macOS user via OpenDirectory without
// persisting to Keychain (used for one-shot remote unlock without saving).
// Returns: 0 = ok, 1 = invalid input, 2 = wrong password, 4 = OD error.
extern "C" int32_t MacVerifyAutoUnlockPasswordOnly(const char *passwordUtf8) {
    @autoreleasepool {
        if (passwordUtf8 == NULL || passwordUtf8[0] == '\0') {
            return 1;
        }
        NSString *username = NSUserName();
        size_t rawLen = strlen(passwordUtf8);
        return VerifyLocalUserPasswordOD(username, passwordUtf8, rawLen);
    }
}

// Verifies password against the current local macOS user via OpenDirectory before
// saving exclusively in the user's local macOS Login Keychain.
// Returns: 0 = ok, 1 = invalid input, 2 = wrong password, 3 = keychain write failed, 4 = OD error.
extern "C" int32_t MacVerifyAndStoreAutoUnlockPassword(const char *passwordUtf8) {
    @autoreleasepool {
        if (passwordUtf8 == NULL || passwordUtf8[0] == '\0') {
            return 1;
        }
        NSString *username = NSUserName();
        if (username == nil || username.length == 0) {
            return 4;
        }
        size_t rawLen = strlen(passwordUtf8);
        int32_t verifyRc = VerifyLocalUserPasswordOD(username, passwordUtf8, rawLen);
        if (verifyRc != 0) {
            return verifyRc;
        }

        NSMutableData *secretData = [[NSMutableData alloc] initWithBytes:passwordUtf8 length:rawLen];
        if (secretData == nil || secretData.length == 0) {
            [secretData release];
            return 1;
        }
        NSDictionary *query = @{
            (id)kSecClass: (id)kSecClassGenericPassword,
            (id)kSecAttrService: kKapiAutoUnlockKeychainService,
            (id)kSecAttrAccount: username,
            (id)kSecUseAuthenticationUI: (id)kSecUseAuthenticationUIFail,
        };
        NSDictionary *attrs = @{
            (id)kSecValueData: secretData,
            (id)kSecAttrAccessible: (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        };
        OSStatus status = SecItemUpdate((CFDictionaryRef)query,
                                        (CFDictionaryRef)attrs);
        if (status == errSecItemNotFound) {
            NSMutableDictionary *addQuery = [[query mutableCopy] autorelease];
            [addQuery addEntriesFromDictionary:attrs];
            status = SecItemAdd((CFDictionaryRef)addQuery, NULL);
        }
        ZeroizeBuffer(secretData.mutableBytes, secretData.length);
        [secretData release];
        return (status == errSecSuccess) ? 0 : 3;
    }
}

extern "C" bool MacClearAutoUnlockPassword() {
    @autoreleasepool {
        NSString *username = NSUserName();
        if (username == nil || username.length == 0) {
            return false;
        }
        NSDictionary *query = @{
            (id)kSecClass: (id)kSecClassGenericPassword,
            (id)kSecAttrService: kKapiAutoUnlockKeychainService,
            (id)kSecAttrAccount: username,
        };
        OSStatus status = SecItemDelete((CFDictionaryRef)query);
        return status == errSecSuccess || status == errSecItemNotFound;
    }
}

extern "C" bool MacHasAutoUnlockPassword() {
    @autoreleasepool {
        NSString *username = NSUserName();
        if (username == nil || username.length == 0) {
            return false;
        }
        NSDictionary *query = @{
            (id)kSecClass: (id)kSecClassGenericPassword,
            (id)kSecAttrService: kKapiAutoUnlockKeychainService,
            (id)kSecAttrAccount: username,
            (id)kSecReturnAttributes: @YES,
            (id)kSecMatchLimit: (id)kSecMatchLimitOne,
            (id)kSecUseAuthenticationUI: (id)kSecUseAuthenticationUIFail,
        };
        CFTypeRef result = NULL;
        OSStatus status = SecItemCopyMatching((CFDictionaryRef)query, &result);
        if (result != NULL) {
            CFRelease(result);
        }
        return status == errSecSuccess;
    }
}

static bool IsAutoUnlockStillSafe(uint64_t expectedEpoch) {
    if (expectedEpoch == 0 || !MacIsScreenLocked()) {
        return false;
    }
    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
    return g_privacyModeActive && g_privacyModeEpoch == expectedEpoch &&
           !g_privacyModeUsingWallpaper && !g_originalGammas.empty();
}

static bool AllOnlineDisplaysBlackedOutLocked() {
    uint32_t count = 0;
    CGGetOnlineDisplayList(0, NULL, &count);
    if (count == 0) {
        return false;
    }
    std::vector<CGDirectDisplayID> displays(count);
    CGGetOnlineDisplayList(count, displays.data(), &count);
    if (count == 0) {
        return false;
    }
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        std::string uuid = GetDisplayUUID(d);
        if (uuid.empty() || g_originalGammas.find(uuid) == g_originalGammas.end()) {
            return false;
        }
        uint32_t capacity = CGDisplayGammaTableCapacity(d);
        if (capacity == 0) {
            return false;
        }
        std::vector<CGGammaValue> red(capacity), green(capacity), blue(capacity);
        uint32_t sampleCount = 0;
        if (CGGetDisplayTransferByTable(
                d, capacity, red.data(), green.data(), blue.data(), &sampleCount) != kCGErrorSuccess ||
            sampleCount == 0) {
            return false;
        }
        for (uint32_t j = 0; j < sampleCount; j++) {
            if (red[j] > 0.01f || green[j] > 0.01f || blue[j] > 0.01f) {
                return false;
            }
        }
    }
    return true;
}

static void ScheduleDeferredLockSettleResume(uint64_t epoch,
                                             uint64_t expectedGen,
                                             uint32_t delayMs) {
    uint32_t clampedMs = (delayMs > 2000) ? 2000 : delayMs;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)clampedMs * NSEC_PER_MSEC),
        dispatch_get_main_queue(),
        ^{
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive || g_privacyModeEpoch != epoch ||
                g_wallpaperGeneration != expectedGen ||
                !g_deferWallpaperUpgradeForLockSettle) {
                return;
            }
            // If a fresh lock-on-close settle window is still active, defer again rather than
            // lifting Gamma blackout before SACLockScreenImmediate finishes locking.
            if (KapiIsWithinLockOnCloseSettleWindow() && !MacIsScreenLocked()) {
                ScheduleDeferredLockSettleResume(epoch, expectedGen, 300);
                return;
            }
            g_deferWallpaperUpgradeForLockSettle = false;
            if (g_privacyModeUsingWallpaper || !g_privacyModeWantsWallpaper ||
                !KapiScrapIsSckOsSupported()) {
                return;
            }
            if (!MacIsScreenLocked() && !g_wallpaperUpgradeInFlight &&
                (g_eventTap != NULL || SetupEventTapOnMainThread()) &&
                KapiScrapIsSckSupported()) {
                g_unlockUpgradePollingActive = false;
                ScheduleWallpaperUpgradeFromBlackout(epoch, 10);
            } else {
                StartWallpaperUpgradeAfterUnlockLocked(epoch, 240);
            }
        });
}

// Ensures physical Gamma blackout is active (tearing down user-session wallpaper overlays,
// which cannot cover macOS loginwindow's Lock Screen) while preserving `g_privacyModeWantsWallpaper`
// so wallpaper mode seamlessly resumes after unlock.
// When `scheduleUpgradeAfterUnlock` is false (preemptive call before Lock Screen finishes
// appearing), always bumps `g_wallpaperGeneration`, sets `g_deferWallpaperUpgradeForLockSettle`,
// and arms a generation-bound 1400ms failsafe timer so stale timers from earlier settles cannot
// lift Gamma blackout prematurely.
extern "C" bool MacEnsureBlackoutForLockScreen(uint64_t expectedEpoch,
                                               bool scheduleUpgradeAfterUnlock) {
    if (expectedEpoch == 0) {
        return false;
    }
    auto isAlreadyCompliantForConfirmedLockLocked = [&]() -> bool {
        if (!scheduleUpgradeAfterUnlock ||
            g_privacyModeUsingWallpaper || !g_wallpaperWindows.empty() ||
            g_wallpaperUpgradeInFlight || g_originalGammas.empty() ||
            !g_blackoutReapplicationScheduled || g_deferWallpaperUpgradeForLockSettle) {
            return false;
        }
        if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported() &&
            !g_unlockUpgradePollingActive) {
            return false;
        }
        return AllOnlineDisplaysBlackedOutLocked();
    };
    if (scheduleUpgradeAfterUnlock) {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (!g_privacyModeActive || g_privacyModeEpoch != expectedEpoch) {
            return false;
        }
        if (isAlreadyCompliantForConfirmedLockLocked()) {
            return true;
        }
    }
    __block bool ok = false;
    void (^blackoutBlock)(void) = ^{
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (!g_privacyModeActive || g_privacyModeEpoch != expectedEpoch) {
            ok = false;
            return;
        }
        if (isAlreadyCompliantForConfirmedLockLocked()) {
            ok = true;
            return;
        }
        // If 0 displays are currently online (e.g. clamshell sleep before wake), return false
        // without calling ApplyStrictGammaBlackoutLocked() so existing saved gammas or active
        // state are not rolled back before wake_display() runs.
        uint32_t onlineCount = 0;
        CGGetOnlineDisplayList(0, NULL, &onlineCount);
        if (onlineCount == 0) {
            ok = false;
            return;
        }
        uint64_t gen = BumpWallpaperGenerationLocked();
        g_wallpaperUpgradeInFlight = false;
        g_unlockUpgradePollingActive = false;
        g_deferWallpaperUpgradeForLockSettle = !scheduleUpgradeAfterUnlock;
        if (!ApplyStrictGammaBlackoutLocked()) {
            g_deferWallpaperUpgradeForLockSettle = false;
            if (!g_privacyModeUsingWallpaper) {
                DestroyWallpaperWindowsOnMainThreadLocked();
                ClearExcludedWindowsAsync(gen);
            }
            UpdateWallpaperActiveOrPendingLocked();
            ScheduleAsyncPrivacyModeShutdown("ensure blackout for lock screen failed");
            ok = false;
            return;
        }
        DestroyWallpaperWindowsOnMainThreadLocked();
        g_privacyModeUsingWallpaper = false;
        UpdateWallpaperActiveOrPendingLocked();
        ClearExcludedWindowsAsync(gen);
        ScheduleDelayedBlackoutReapplication("re-enforce blackout for lock screen");
        if (scheduleUpgradeAfterUnlock) {
            if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
                StartWallpaperUpgradeAfterUnlockLocked(expectedEpoch, 240);
            }
        } else {
            // Schedule unconditionally (bound to `gen`) so a same-epoch handover or Black->Wallpaper
            // live toggle after LOCK_ON_CLOSE_SETTLE_WINDOW cannot stay permanently suppressed.
            ScheduleDeferredLockSettleResume(expectedEpoch, gen, 1400);
        }
        ok = true;
    };
    if ([NSThread isMainThread]) {
        blackoutBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), blackoutBlock);
    }
    return ok;
}

// Resumes Wallpaper Mode after a preemptive lock-screen blackout if the screen never became
// locked (or already unlocked) after the bounded `delayMs` settle period.
extern "C" void MacResumeWallpaperUpgradeIfUnlocked(uint64_t expectedEpoch, uint32_t delayMs) {
    if (expectedEpoch == 0) {
        return;
    }
    uint64_t curGen = 0;
    {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (!g_privacyModeActive || g_privacyModeEpoch != expectedEpoch ||
            !g_deferWallpaperUpgradeForLockSettle) {
            return;
        }
        curGen = g_wallpaperGeneration;
    }
    ScheduleDeferredLockSettleResume(expectedEpoch, curGen, delayMs);
}

static void PostKapiTaggedKey(CGEventSourceRef src, CGKeyCode keyCode, CGEventFlags flags, bool keyDown) {
    CGEventRef ev = CGEventCreateKeyboardEvent(src, keyCode, keyDown);
    if (ev == NULL) return;
    CGEventSetFlags(ev, flags);
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, ENIGO_INPUT_EXTRA_VALUE);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

static void PostKapiTaggedUnicodeUnits(CGEventSourceRef src, const UniChar *units, UniCharCount count) {
    CGEventRef down = CGEventCreateKeyboardEvent(src, 0, true);
    if (down != NULL) {
        CGEventSetFlags(down, 0);
        CGEventKeyboardSetUnicodeString(down, count, units);
        CGEventSetIntegerValueField(down, kCGEventSourceUserData, ENIGO_INPUT_EXTRA_VALUE);
        CGEventPost(kCGHIDEventTap, down);
        CFRelease(down);
    }
    CGEventRef up = CGEventCreateKeyboardEvent(src, 0, false);
    if (up != NULL) {
        CGEventSetFlags(up, 0);
        CGEventKeyboardSetUnicodeString(up, count, units);
        CGEventSetIntegerValueField(up, kCGEventSourceUserData, ENIGO_INPUT_EXTRA_VALUE);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(up);
    }
}

// Shared Lock Screen password injection core. Always verifies Lock Screen state
// before every keystroke and zeroizes all password buffers before returning.
// Returns:
//   2 = already unlocked before Return was submitted
//   1 = unlocked after Return was submitted (MacIsScreenLocked() == false verified)
//   0 = password & Return submitted, screen remained locked after grace wait (likely changed/wrong password)
//  -1 = aborted BEFORE Return was submitted (privacy guard ended, epoch changed, or invalid input)
//  -2 = aborted AFTER Return was submitted (privacy guard ended / epoch changed while waiting for unlock)
static int32_t PerformLockScreenUnlockWithUtf8(uint64_t expectedEpoch,
                                               bool requirePrivacyShield,
                                               std::vector<uint8_t> &utf8Buf,
                                               uint32_t preKeyDelayMs,
                                               uint32_t unlockWaitBudgetMs) {
    @autoreleasepool {
        auto zeroizeInput = [&]() {
            if (!utf8Buf.empty()) {
                ZeroizeBuffer(utf8Buf.data(), utf8Buf.size());
                utf8Buf.clear();
            }
        };
        auto isEpochStillActive = [&]() -> bool {
            if (!requirePrivacyShield) {
                return true;
            }
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            return g_privacyModeActive && g_privacyModeEpoch == expectedEpoch;
        };
        auto isStillSafeToType = [&]() -> bool {
            if (requirePrivacyShield) {
                return IsAutoUnlockStillSafe(expectedEpoch);
            }
            return MacIsScreenLocked();
        };
        auto preReturnAbortCode = [&]() -> int32_t {
            if (!isEpochStillActive()) {
                return -1;
            }
            return !MacIsScreenLocked() ? 2 : -1;
        };

        if (utf8Buf.empty()) {
            return -1;
        }
        if (requirePrivacyShield && (expectedEpoch == 0 || !isEpochStillActive())) {
            zeroizeInput();
            return -1;
        }
        if (!MacIsScreenLocked()) {
            zeroizeInput();
            return 2;
        }
        if (requirePrivacyShield) {
            // Fail closed: if Wallpaper Mode was carried over onto Lock Screen (e.g. rapid
            // same-session reconnect during on_close's lock wait), re-enforce Gamma blackout
            // BEFORE waking the display or posting any keystrokes so bystanders never see Lock Screen.
            if (!MacEnsureBlackoutForLockScreen(expectedEpoch, true)) {
                zeroizeInput();
                return -1;
            }
        }

        CFStringRef cfPwd = CFStringCreateWithBytes(
            kCFAllocatorDefault,
            utf8Buf.data(),
            (CFIndex)utf8Buf.size(),
            kCFStringEncodingUTF8,
            false);
        zeroizeInput();
        if (cfPwd == NULL) {
            return -1;
        }
        CFIndex charCount = CFStringGetLength(cfPwd);
        std::vector<UniChar> chars((size_t)(charCount > 0 ? charCount : 0));
        if (charCount > 0) {
            CFStringGetCharacters(cfPwd, CFRangeMake(0, charCount), chars.data());
        }
        CFRelease(cfPwd);
        if (chars.empty()) {
            return -1;
        }

        // Wake the display and wait in cancellable 50ms slices for Lock Screen input readiness.
        MacWakeDisplay();
        uint32_t clampedDelay = (preKeyDelayMs < 150) ? 150 : ((preKeyDelayMs > 1000) ? 1000 : preKeyDelayMs);
        uint32_t waitedDelay = 0;
        while (waitedDelay < clampedDelay) {
            uint32_t step = (clampedDelay - waitedDelay < 50) ? (clampedDelay - waitedDelay) : 50;
            usleep((useconds_t)step * 1000);
            waitedDelay += step;
            if (!isEpochStillActive()) {
                ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
                return -1;
            }
            if (!MacIsScreenLocked()) {
                ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
                return 2;
            }
        }

        if (!isStillSafeToType()) {
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return preReturnAbortCode();
        }

        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
        if (src == NULL) {
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return -1;
        }

        // Clear any stray partial characters in the Lock Screen password field (Cmd+A, Backspace),
        // re-verifying Lock Screen (+ active Privacy Guard epoch when required) before each step.
        if (!isStillSafeToType()) {
            CFRelease(src);
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return preReturnAbortCode();
        }
        PostKapiTaggedKey(src, 0x00 /* kVK_ANSI_A */, kCGEventFlagMaskCommand, true);
        PostKapiTaggedKey(src, 0x00 /* kVK_ANSI_A */, kCGEventFlagMaskCommand, false);
        usleep(10000);

        if (!isStillSafeToType()) {
            CFRelease(src);
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return preReturnAbortCode();
        }
        PostKapiTaggedKey(src, 0x33 /* kVK_Delete */, 0, true);
        PostKapiTaggedKey(src, 0x33 /* kVK_Delete */, 0, false);
        usleep(15000);

        for (size_t i = 0; i < chars.size(); i++) {
            if (!isStillSafeToType()) {
                CFRelease(src);
                ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
                return preReturnAbortCode();
            }
            UniChar ch = chars[i];
            if (ch >= 0xD800 && ch <= 0xDBFF && (i + 1) < chars.size()) {
                UniChar next = chars[i + 1];
                if (next >= 0xDC00 && next <= 0xDFFF) {
                    UniChar pair[2] = { ch, next };
                    PostKapiTaggedUnicodeUnits(src, pair, 2);
                    i++;
                    usleep(3000);
                    continue;
                }
            }
            PostKapiTaggedUnicodeUnits(src, &ch, 1);
            usleep(3000);
        }
        ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));

        usleep(15000);
        if (!isStillSafeToType()) {
            CFRelease(src);
            return preReturnAbortCode();
        }
        PostKapiTaggedKey(src, 0x24 /* kVK_Return */, 0, true);
        PostKapiTaggedKey(src, 0x24 /* kVK_Return */, 0, false);
        CFRelease(src);

        // Wait up to unlockWaitBudgetMs in 50ms slices for macOS to transition off Lock Screen
        // so video streaming starts directly on the unlocked Aqua desktop (zero password-box frames,
        // zero Lock-Screen -> Aqua SCStream transition stall) and wallpaper upgrades immediately.
        uint32_t waitBudget = (unlockWaitBudgetMs < 500) ? 500 : ((unlockWaitBudgetMs > 4000) ? 4000 : unlockWaitBudgetMs);
        uint32_t waitedUnlock = 0;
        bool unlocked = false;
        while (waitedUnlock < waitBudget) {
            usleep(50000);
            waitedUnlock += 50;
            if (!MacIsScreenLocked()) {
                unlocked = true;
                break;
            }
            if (!isEpochStillActive()) {
                return -2;
            }
        }

        if (requirePrivacyShield) {
            // Capture current generation AFTER MacWakeDisplay() and unlock polling (while still
            // holding AUTO_UNLOCK_EXEC_LOCK) so display reconfigurations caused by waking the monitor
            // do not suppress the post-unlock blackout monitor re-arm and instant wallpaper upgrade,
            // while any subsequent preemptive lock-settle blackout still invalidates this block.
            uint64_t postUnlockGen = 0;
            bool postUnlockSafe = false;
            {
                std::lock_guard<std::mutex> lock(g_privacyModeMutex);
                if (g_privacyModeActive && g_privacyModeEpoch == expectedEpoch &&
                    !g_deferWallpaperUpgradeForLockSettle && !g_privacyModeUsingWallpaper) {
                    postUnlockGen = g_wallpaperGeneration;
                    postUnlockSafe = true;
                }
            }
            if (postUnlockSafe) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    std::lock_guard<std::mutex> lock(g_privacyModeMutex);
                    if (g_privacyModeActive && g_privacyModeEpoch == expectedEpoch &&
                        g_wallpaperGeneration == postUnlockGen &&
                        !g_deferWallpaperUpgradeForLockSettle && !g_privacyModeUsingWallpaper) {
                        ScheduleDelayedBlackoutReapplication("after auto-unlock transition");
                        if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
                            if (unlocked && !MacIsScreenLocked() && !g_wallpaperUpgradeInFlight &&
                                (g_eventTap != NULL || SetupEventTapOnMainThread()) &&
                                KapiScrapIsSckSupported()) {
                                g_unlockUpgradePollingActive = false;
                                ScheduleWallpaperUpgradeFromBlackout(expectedEpoch, 10);
                            } else {
                                StartWallpaperUpgradeAfterUnlockLocked(expectedEpoch, 80);
                            }
                        }
                    }
                });
            }
        }

        if (unlocked) {
            // Brief settle for WindowServer Aqua compositor + immediate wallpaper exclusion
            // before Rust starts ScreenCaptureKit capture.
            usleep(100000);
            return 1;
        }
        return 0;
    }
}

extern "C" int32_t MacPerformAutoUnlockFromKeychain(uint64_t expectedEpoch,
                                                    uint32_t preKeyDelayMs,
                                                    uint32_t unlockWaitBudgetMs) {
    @autoreleasepool {
        if (expectedEpoch == 0) {
            return -1;
        }
        {
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (!g_privacyModeActive || g_privacyModeEpoch != expectedEpoch) {
                return -1;
            }
        }
        if (!MacIsScreenLocked()) {
            return 2;
        }
        NSString *username = NSUserName();
        if (username == nil || username.length == 0) {
            return -1;
        }
        NSDictionary *query = @{
            (id)kSecClass: (id)kSecClassGenericPassword,
            (id)kSecAttrService: kKapiAutoUnlockKeychainService,
            (id)kSecAttrAccount: username,
            (id)kSecReturnData: @YES,
            (id)kSecMatchLimit: (id)kSecMatchLimitOne,
            (id)kSecUseAuthenticationUI: (id)kSecUseAuthenticationUIFail,
        };
        CFTypeRef rawResult = NULL;
        OSStatus status = SecItemCopyMatching((CFDictionaryRef)query, &rawResult);
        if (status != errSecSuccess || rawResult == NULL) {
            if (rawResult != NULL) {
                CFRelease(rawResult);
            }
            return -1;
        }
        CFDataRef secretRef = (CFDataRef)rawResult;
        CFIndex byteLen = CFDataGetLength(secretRef);
        if (byteLen <= 0) {
            CFRelease(secretRef);
            return -1;
        }
        std::vector<uint8_t> utf8Buf((size_t)byteLen);
        CFDataGetBytes(secretRef, CFRangeMake(0, byteLen), utf8Buf.data());
        CFRelease(secretRef);

        int32_t rc = PerformLockScreenUnlockWithUtf8(
            expectedEpoch,
            true,
            utf8Buf,
            preKeyDelayMs,
            unlockWaitBudgetMs);
        if (!utf8Buf.empty()) {
            ZeroizeBuffer(utf8Buf.data(), utf8Buf.size());
        }
        return rc;
    }
}

extern "C" int32_t MacPerformOneShotUnlockWithPassword(uint64_t expectedEpoch,
                                                       bool requirePrivacyShield,
                                                       const char *passwordUtf8,
                                                       uint32_t preKeyDelayMs,
                                                       uint32_t unlockWaitBudgetMs) {
    if (passwordUtf8 == NULL || passwordUtf8[0] == '\0') {
        return -1;
    }
    size_t len = strlen(passwordUtf8);
    if (len == 0) {
        return -1;
    }
    std::vector<uint8_t> utf8Buf((const uint8_t *)passwordUtf8, (const uint8_t *)passwordUtf8 + len);
    int32_t rc = PerformLockScreenUnlockWithUtf8(
        expectedEpoch,
        requirePrivacyShield,
        utf8Buf,
        preKeyDelayMs,
        unlockWaitBudgetMs);
    if (!utf8Buf.empty()) {
        ZeroizeBuffer(utf8Buf.data(), utf8Buf.size());
    }
    return rc;
}

// Cooperatively hands macOS foreground activation from the --server / tray helper
// to a sibling GUI process (including a freshly spawned child still registering with
// WindowServer). Bounded to 25 attempts (~2.0s total) with zero retained state.
static void AttemptActivateProcessOnMain(pid_t pid, int remainingAttempts) {
    @autoreleasepool {
        NSRunningApplication *target =
            [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (target == nil) {
            if (remainingAttempts > 0) {
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)),
                    dispatch_get_main_queue(),
                    ^{
                        AttemptActivateProcessOnMain(pid, remainingAttempts - 1);
                    });
            }
            return;
        }
        if (target.terminated) {
            return;
        }
        if (@available(macOS 14.0, *)) {
            if (NSApp != nil && target.processIdentifier != getpid()) {
                [NSApp yieldActivationToApplication:target];
            }
            [target activateWithOptions:NSApplicationActivateAllWindows];
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [target activateWithOptions:(NSApplicationActivateAllWindows |
                                         NSApplicationActivateIgnoringOtherApps)];
#pragma clang diagnostic pop
        }
    }
}

extern "C" void MacActivateProcessByPid(int32_t pid) {
    if (pid <= 0) {
        return;
    }
    pid_t targetPid = (pid_t)pid;
    if ([NSThread isMainThread]) {
        AttemptActivateProcessOnMain(targetPid, 25);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            AttemptActivateProcessOnMain(targetPid, 25);
        });
    }
}
