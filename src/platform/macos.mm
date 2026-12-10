#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <OpenDirectory/OpenDirectory.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>

#include <CoreGraphics/CoreGraphics.h>
#include <atomic>
#include <dlfcn.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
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
    uint32_t allModeCount = CFArrayGetCount(allModes);
    uint32_t realNum = 0;
    for (uint32_t i = 0; i < allModeCount && realNum < max; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (CGDisplayModeGetRefreshRate(currentMode) == CGDisplayModeGetRefreshRate(mode) &&
            bitDepth(currentMode) == bitDepth(mode)) {
            widths[realNum] = (uint32_t)CGDisplayModeGetWidth(mode);
            heights[realNum] = (uint32_t)CGDisplayModeGetHeight(mode);
            hidpis[realNum] = isHiDPIMode(mode);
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

static bool setDisplayToMode(CGDirectDisplayID display, CGDisplayModeRef mode) {
    CGError rc;
    CGDisplayConfigRef config;
    rc = CGBeginDisplayConfiguration(&config);
    if (rc != kCGErrorSuccess) {
        return false;
    }
    rc = CGConfigureDisplayWithDisplayMode(config, display, mode, NULL);
    if (rc != kCGErrorSuccess) {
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
// If `tryHiDPI` is true, it will try to set the display to a HiDPI mode if available.
// If no HiDPI mode is available, it will fall back to a non-HiDPI mode with the same resolution.
// If `tryHiDPI` is false, it sets the display to the first mode with the same resolution, no matter if it's HiDPI or not.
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
                break;
            } else {
                fallbackMode = mode;
                if (!tryHiDPI) {
                    break;
                }
            }
        }
    }

    if (preferredHiDPIMode) {
        ret = setDisplayToMode(display, preferredHiDPIMode);
    } else if (fallbackMode) {
        ret = setDisplayToMode(display, fallbackMode);
    }

    CGDisplayModeRelease(currentMode);
    CFRelease(allModes);
    return ret;
}

static CFMachPortRef g_eventTap = NULL;
static CFRunLoopSourceRef g_runLoopSource = NULL;
static std::mutex g_privacyModeMutex;
static bool g_privacyModeActive = false;
static bool g_privacyModeUsingWallpaper = false;
static bool g_privacyModeWantsWallpaper = true;
static bool g_privacyPrefUseWallpaper = true;
static std::string g_privacyWallpaperPath;
static std::string g_privacyHotkeyLabel = "⌃⌥⌘P";
static NSImage *g_cachedWallpaperImage = nil;
static std::string g_cachedWallpaperImagePath;
static std::vector<NSWindow *> g_wallpaperWindows;
static std::vector<CGDirectDisplayID> g_wallpaperCoveredDisplays;
static bool g_wallpaperUpgradeInFlight = false;
static bool g_unlockUpgradePollingActive = false;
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
extern "C" void KapiOnNativePrivacyModeErrorShutdown(uint64_t epoch);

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
    g_wallpaperGenerationAtomic.store(g_wallpaperGeneration, std::memory_order_release);
    return g_wallpaperGeneration;
}

static void UpdateWallpaperActiveOrPendingLocked() {
    bool active = g_privacyModeActive &&
                  (g_privacyModeUsingWallpaper || g_wallpaperUpgradeInFlight || !g_wallpaperWindows.empty());
    g_wallpaperActiveOrPending.store(active, std::memory_order_release);
}

static NSImage *LoadValidatedWallpaperImageOffMainThread(const std::string &path) {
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
    @autoreleasepool {
        NSData *data = [[NSData alloc] initWithBytes:bytes.data() length:bytes.size()];
        if (data != nil) {
            NSImage *img = [[NSImage alloc] initWithData:data];
            [data release];
            if (img != nil && img.size.width > 0 && img.size.height > 0) {
                result = img; // +1 retained
            } else {
                [img release];
            }
        }
    }
    return result;
}

@interface KapiPrivacyWallpaperView : NSView {
    NSImage *_image;
    NSString *_hotkeyHint;
}
- (instancetype)initWithFrame:(NSRect)frameRect
                        image:(NSImage *)image
                   hotkeyHint:(NSString *)hotkeyHint;
- (void)updateImage:(NSImage *)image hotkeyHint:(NSString *)hotkeyHint;
@end

@implementation KapiPrivacyWallpaperView

- (instancetype)initWithFrame:(NSRect)frameRect
                        image:(NSImage *)image
                   hotkeyHint:(NSString *)hotkeyHint {
    self = [super initWithFrame:frameRect];
    if (self) {
        _image = [image retain];
        _hotkeyHint = [hotkeyHint copy];
    }
    return self;
}

- (void)updateImage:(NSImage *)image hotkeyHint:(NSString *)hotkeyHint {
    if (_image != image) {
        [_image release];
        _image = [image retain];
    }
    NSString *nextHint = [hotkeyHint copy];
    [_hotkeyHint release];
    _hotkeyHint = nextHint;
    [self setNeedsDisplay:YES];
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
    [[NSColor colorWithCalibratedRed:0.043 green:0.063 blue:0.125 alpha:1.0] setFill];
    NSRectFill(bounds);

    if (_image != nil && _image.size.width > 0 && _image.size.height > 0) {
        // Aspect-fill crop so the custom wallpaper covers 100% of the screen cleanly.
        NSSize imgSize = _image.size;
        CGFloat scaleX = bounds.size.width / imgSize.width;
        CGFloat scaleY = bounds.size.height / imgSize.height;
        CGFloat scale = (scaleX > scaleY) ? scaleX : scaleY;
        CGFloat drawW = imgSize.width * scale;
        CGFloat drawH = imgSize.height * scale;
        NSRect destRect = NSMakeRect(
            (bounds.size.width - drawW) * 0.5,
            (bounds.size.height - drawH) * 0.5,
            drawW,
            drawH);
        [NSGraphicsContext saveGraphicsState];
        [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationHigh];
        [_image drawInRect:destRect
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver
                  fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];
    } else {
        // Sleek built-in KapiDesk privacy shield gradient wallpaper.
        NSGradient *gradient = [[NSGradient alloc]
            initWithStartingColor:[NSColor colorWithCalibratedRed:0.043 green:0.067 blue:0.137 alpha:1.0]
                      endingColor:[NSColor colorWithCalibratedRed:0.086 green:0.129 blue:0.239 alpha:1.0]];
        [gradient drawInRect:bounds angle:135.0];
        [gradient release];

        NSString *title = @"KapiDesk 防窥保护中";
        NSDictionary *titleAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:26 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.92],
        };
        NSSize titleSize = [title sizeWithAttributes:titleAttrs];
        NSPoint titlePt = NSMakePoint(
            (bounds.size.width - titleSize.width) * 0.5,
            (bounds.size.height - titleSize.height) * 0.5 + 14.0);
        [title drawAtPoint:titlePt withAttributes:titleAttrs];
    }

    if (_hotkeyHint != nil && _hotkeyHint.length > 0) {
        NSString *hintText = [NSString stringWithFormat:@"按 %@ 解除防窥", _hotkeyHint];
        NSDictionary *hintAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.78],
        };
        NSSize textSize = [hintText sizeWithAttributes:hintAttrs];
        CGFloat padX = 16.0;
        CGFloat padY = 7.0;
        NSRect pillRect = NSMakeRect(
            (bounds.size.width - textSize.width) * 0.5 - padX,
            42.0,
            textSize.width + padX * 2.0,
            textSize.height + padY * 2.0);
        NSBezierPath *pillPath = [NSBezierPath bezierPathWithRoundedRect:pillRect
                                                                 xRadius:pillRect.size.height * 0.5
                                                                 yRadius:pillRect.size.height * 0.5];
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.42] setFill];
        [pillPath fill];
        [hintText drawAtPoint:NSMakePoint(pillRect.origin.x + padX, pillRect.origin.y + padY)
               withAttributes:hintAttrs];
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
static void DestroyWallpaperWindowsOnMainThreadLocked() {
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
                                                const char *wallpaperPathUtf8,
                                                const char *hotkeyLabelUtf8) {
    uint64_t mySeq = g_privacyPresentationSeq.fetch_add(1, std::memory_order_acq_rel) + 1;
    std::string nextPath = (wallpaperPathUtf8 != NULL) ? std::string(wallpaperPathUtf8) : std::string();
    std::string nextLabel = (hotkeyLabelUtf8 != NULL) ? std::string(hotkeyLabelUtf8) : std::string();

    // Load & validate any custom wallpaper bytes off the main thread and outside g_privacyModeMutex
    // (using O_NOFOLLOW + fstat regular-file <=20MiB check to prevent TOCTOU/main-thread I/O).
    bool shouldReloadImage = false;
    {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        shouldReloadImage = (nextPath != g_cachedWallpaperImagePath) ||
                            (!nextPath.empty() && g_cachedWallpaperImage == nil);
    }
    NSImage *loadedImage = nil;
    if (shouldReloadImage && !nextPath.empty()) {
        loadedImage = LoadValidatedWallpaperImageOffMainThread(nextPath);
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
            g_privacyPrefUseWallpaper = useWallpaper;
            g_privacyWallpaperPath = nextPath;
            g_privacyHotkeyLabel = nextLabel;
            if (shouldReloadImage || nextPath != g_cachedWallpaperImagePath) {
                oldImageToRelease = g_cachedWallpaperImage;
                g_cachedWallpaperImage = loadedImage;
                loadedImage = nil;
                g_cachedWallpaperImagePath = nextPath;
            }
            if (g_privacyModeActive) {
                g_privacyModeWantsWallpaper = useWallpaper;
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

            // Live switch: wallpaper mode enabled.
            if (g_privacyModeUsingWallpaper && !g_wallpaperWindows.empty()) {
                NSImage *img = (g_cachedWallpaperImage != nil) ? [g_cachedWallpaperImage retain] : nil;
                NSString *hint = !g_privacyHotkeyLabel.empty()
                    ? [[NSString alloc] initWithUTF8String:g_privacyHotkeyLabel.c_str()]
                    : nil;
                for (NSWindow *win : g_wallpaperWindows) {
                    NSView *cv = [win contentView];
                    if ([cv isKindOfClass:[KapiPrivacyWallpaperView class]]) {
                        [(KapiPrivacyWallpaperView *)cv updateImage:img hotkeyHint:hint];
                    }
                }
                [img release];
                [hint release];
            } else if (!g_wallpaperUpgradeInFlight && KapiScrapIsSckOsSupported()) {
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
static void ScheduleWallpaperUpgradeRetry(uint64_t epoch, uint32_t nextRetries);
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
            if (g_privacyModeWantsWallpaper && KapiScrapIsSckSupported() && !MacIsScreenLocked()) {
                // Defer slightly so AppKit updates [NSScreen screens] before rebuilding overlays.
                ScheduleWallpaperUpgradeRetry(epoch, 12);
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

    if (g_privacyModeWantsWallpaper && KapiScrapIsSckSupported() && !MacIsScreenLocked()) {
        ScheduleWallpaperUpgradeRetry(epoch, 12);
    }
}

CGEventRef MyEventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    
    // Handle EventTap being disabled by system timeout
    if (type == kCGEventTapDisabledByTimeout) {
        NSLog(@"EventTap was disabled by timeout, re-enabling");
        if (g_eventTap) {
            CGEventTapEnable(g_eventTap, true);
        }
        return event;
    }
    
    // Handle EventTap being disabled by user input
    if (type == kCGEventTapDisabledByUserInput) {
        NSLog(@"EventTap was disabled by user input, re-enabling");
        if (g_eventTap) {
            CGEventTapEnable(g_eventTap, true);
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
    // Block local physical HID input.
    if (CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState) {
        return NULL;
    }
    return event;
}

// Helper function to set up EventTap on the main thread
// Returns true if EventTap was successfully created and enabled
static bool SetupEventTapOnMainThread() {
    __block bool success = false;
    
    void (^setupBlock)(void) = ^{
        if (g_eventTap) {
            // Already set up
            success = true;
            return;
        }
        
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
        
        g_eventTap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                      eventMask, MyEventTapCallback, NULL);
        if (g_eventTap) {
            g_runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_eventTap, 0);
            CFRunLoopAddSource(CFRunLoopGetMain(), g_runLoopSource, kCFRunLoopCommonModes);
            CGEventTapEnable(g_eventTap, true);
            success = true;
        } else {
            NSLog(@"MacSetPrivacyMode: Failed to create CGEventTap; input blocking not enabled.");
            success = false;
        }
    };
    
    // Execute on main thread to ensure CFRunLoop operations are safe.
    // Use dispatch_sync if not on main thread, otherwise execute directly to avoid deadlock.
    //
    // IMPORTANT: Potential deadlock consideration:
    // Using dispatch_sync while holding g_privacyModeMutex could deadlock if the main thread
    // tries to acquire g_privacyModeMutex. Currently this is safe because:
    // 1. MacSetPrivacyMode (which holds the mutex) is only called from background threads
    // 2. The main thread never directly calls MacSetPrivacyMode
    // If this assumption changes in the future, consider releasing the mutex before dispatch_sync
    // or restructuring the locking strategy.
    if ([NSThread isMainThread]) {
        setupBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), setupBlock);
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

// Helper function to tear down EventTap on the main thread
static void TeardownEventTapOnMainThread() {
    void (^teardownBlock)(void) = ^{
        if (g_eventTap) {
            CGEventTapEnable(g_eventTap, false);
            CFRunLoopRemoveSource(CFRunLoopGetMain(), g_runLoopSource, kCFRunLoopCommonModes);
            CFRelease(g_runLoopSource);
            CFRelease(g_eventTap);
            g_eventTap = NULL;
            g_runLoopSource = NULL;
        }
    };
    
    // Execute on main thread to ensure CFRunLoop operations are safe.
    //
    // NOTE: We use dispatch_sync here instead of dispatch_async because:
    // 1. TurnOffPrivacyModeInternal() expects EventTap to be fully torn down before
    //    proceeding with gamma restoration - using async would cause race conditions.
    // 2. The caller (MacSetPrivacyMode) needs deterministic cleanup order.
    //
    // IMPORTANT: Potential deadlock consideration (same as SetupEventTapOnMainThread):
    // Using dispatch_sync while holding g_privacyModeMutex could deadlock if the main thread
    // tries to acquire g_privacyModeMutex. Currently this is safe because:
    // 1. MacSetPrivacyMode (which holds the mutex) is only called from background threads
    // 2. The main thread never directly calls MacSetPrivacyMode
    // If this assumption changes in the future, consider releasing the mutex before dispatch_sync
    // or restructuring the locking strategy.
    if ([NSThread isMainThread]) {
        teardownBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), teardownBlock);
    }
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

static void ScheduleWallpaperUpgradeRetry(uint64_t epoch, uint32_t nextRetries) {
    if (nextRetries == 0) {
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
        dispatch_get_main_queue(),
        ^{
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            ScheduleWallpaperUpgradeFromBlackout(epoch, nextRetries);
        });
}

// Upgrades an active Gamma-blackout privacy session into custom wallpaper mode without
// any desktop flash: creates alpha=0.005 overlays while displays remain blacked out,
// excludes them from ScreenCaptureKit on the serial exclusion queue, verifies generation and
// complete display coverage, sets alpha=1.0, flushes, and only then restores original gamma.
// Must be called on main thread while holding g_privacyModeMutex.
static void ScheduleWallpaperUpgradeFromBlackout(uint64_t epoch, uint32_t retryAttempts) {
    if (g_wallpaperUpgradeInFlight || !g_privacyModeActive || g_privacyModeEpoch != epoch ||
        g_privacyModeUsingWallpaper || !g_privacyModeWantsWallpaper || !KapiScrapIsSckSupported() ||
        MacIsScreenLocked()) {
        return;
    }
    // Ensure CGEventTap is active before revealing wallpaper over unlocked desktop.
    if (g_eventTap == NULL && !SetupEventTapOnMainThread()) {
        if (retryAttempts > 0) {
            ScheduleWallpaperUpgradeRetry(epoch, retryAttempts - 1);
        }
        return;
    }
    std::vector<uint32_t> windowIDs;
    if (!CreateWallpaperWindowsOnMainThreadLocked(windowIDs)) {
        UpdateWallpaperActiveOrPendingLocked();
        if (retryAttempts > 0) {
            ScheduleWallpaperUpgradeRetry(epoch, retryAttempts - 1);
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
                if (retryAttempts > 0 && !MacIsScreenLocked() &&
                    g_privacyModeWantsWallpaper && KapiScrapIsSckSupported()) {
                    ScheduleWallpaperUpgradeRetry(epoch, retryAttempts - 1);
                }
                return;
            }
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

            // Wait one display frame for WindowServer to composite the opaque wallpaper
            // before lifting Gamma blackout, verifying generation & full display coverage again
            // so a newly hot-plugged monitor is never exposed.
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                dispatch_get_main_queue(),
                ^{
                    std::lock_guard<std::mutex> restoreLock(g_privacyModeMutex);
                    if (g_privacyModeActive && g_privacyModeEpoch == epoch &&
                        g_wallpaperGeneration == expectedGen &&
                        g_privacyModeUsingWallpaper &&
                        AllOnlineDisplaysCoveredByWallpaperLocked()) {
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
                                                    uint32_t remainingAttempts,
                                                    bool requestedCgUpgrade,
                                                    uint32_t cgUpgradeWaitAttempts) {
    if (remainingAttempts == 0) {
        std::lock_guard<std::mutex> lock(g_privacyModeMutex);
        if (g_privacyModeEpoch == epoch) {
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
                    epoch, remainingAttempts, requestedCgUpgrade, cgUpgradeWaitAttempts);
                return;
            }
            if (!g_privacyModeActive || g_privacyModeEpoch != epoch ||
                g_privacyModeUsingWallpaper || !g_privacyModeWantsWallpaper ||
                !KapiScrapIsSckOsSupported()) {
                if (g_privacyModeEpoch == epoch) {
                    g_unlockUpgradePollingActive = false;
                }
                return;
            }
            if (MacIsScreenLocked()) {
                lock.unlock();
                ScheduleWallpaperUpgradeAfterUnlockStep(
                    epoch, remainingAttempts - 1, requestedCgUpgrade, cgUpgradeWaitAttempts);
                return;
            }
            if (g_eventTap == NULL && !SetupEventTapOnMainThread()) {
                lock.unlock();
                ScheduleWallpaperUpgradeAfterUnlockStep(
                    epoch, remainingAttempts - 1, requestedCgUpgrade, cgUpgradeWaitAttempts);
                return;
            }
            if (!KapiScrapIsSckSupported()) {
                // OS supports ScreenCaptureKit, but a Lock-Screen fallback CGDisplayStream is
                // still active. Request a one-shot upgrade back to SCStream and wait briefly.
                if (!requestedCgUpgrade) {
                    KapiScrapRequestCgUpgradeToSck();
                    lock.unlock();
                    ScheduleWallpaperUpgradeAfterUnlockStep(
                        epoch, remainingAttempts - 1, true, 12);
                    return;
                }
                if (cgUpgradeWaitAttempts > 0) {
                    lock.unlock();
                    ScheduleWallpaperUpgradeAfterUnlockStep(
                        epoch, remainingAttempts - 1, true, cgUpgradeWaitAttempts - 1);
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
    if (g_unlockUpgradePollingActive) {
        return;
    }
    g_unlockUpgradePollingActive = true;
    ScheduleWallpaperUpgradeAfterUnlockStep(epoch, attempts, false, 0);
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
    g_privacyModeEpoch++;
    g_privacyModeEpochAtomic.store(g_privacyModeEpoch, std::memory_order_release);
    BumpWallpaperGenerationLocked();
    UpdateWallpaperActiveOrPendingLocked();

    ScheduleDelayedBlackoutReapplication("after privacy mode enabled");
    if (!tapReady) {
        ScheduleEventTapRetryOnMainThread(g_privacyModeEpoch, 120);
    }
    if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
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
        if (!verified) {
            return 2;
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
    return g_privacyModeActive && g_privacyModeEpoch == expectedEpoch;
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

extern "C" bool MacPerformAutoUnlockFromKeychain(uint64_t expectedEpoch) {
    @autoreleasepool {
        if (!IsAutoUnlockStillSafe(expectedEpoch)) {
            return false;
        }
        NSString *username = NSUserName();
        if (username == nil || username.length == 0) {
            return false;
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
            return false;
        }
        CFDataRef secretRef = (CFDataRef)rawResult;
        CFIndex byteLen = CFDataGetLength(secretRef);
        if (byteLen <= 0) {
            CFRelease(secretRef);
            return false;
        }
        std::vector<uint8_t> utf8Buf((size_t)byteLen);
        CFDataGetBytes(secretRef, CFRangeMake(0, byteLen), utf8Buf.data());
        CFRelease(secretRef);

        CFStringRef cfPwd = CFStringCreateWithBytes(
            kCFAllocatorDefault,
            utf8Buf.data(),
            (CFIndex)utf8Buf.size(),
            kCFStringEncodingUTF8,
            false);
        ZeroizeBuffer(utf8Buf.data(), utf8Buf.size());
        if (cfPwd == NULL) {
            return false;
        }
        CFIndex charCount = CFStringGetLength(cfPwd);
        std::vector<UniChar> chars((size_t)(charCount > 0 ? charCount : 0));
        if (charCount > 0) {
            CFStringGetCharacters(cfPwd, CFRangeMake(0, charCount), chars.data());
        }
        CFRelease(cfPwd);
        if (chars.empty()) {
            return false;
        }

        // Wake the display and wait briefly for Lock Screen input field readiness.
        MacWakeDisplay();
        usleep(350000);

        if (!IsAutoUnlockStillSafe(expectedEpoch)) {
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return false;
        }

        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
        if (src == NULL) {
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return false;
        }

        // Clear any stray partial characters in the Lock Screen password field (Cmd+A, Backspace),
        // re-verifying Lock Screen + active Privacy Guard epoch before each step.
        if (!IsAutoUnlockStillSafe(expectedEpoch)) {
            CFRelease(src);
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return false;
        }
        PostKapiTaggedKey(src, 0x00 /* kVK_ANSI_A */, kCGEventFlagMaskCommand, true);
        PostKapiTaggedKey(src, 0x00 /* kVK_ANSI_A */, kCGEventFlagMaskCommand, false);
        usleep(15000);

        if (!IsAutoUnlockStillSafe(expectedEpoch)) {
            CFRelease(src);
            ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
            return false;
        }
        PostKapiTaggedKey(src, 0x33 /* kVK_Delete */, 0, true);
        PostKapiTaggedKey(src, 0x33 /* kVK_Delete */, 0, false);
        usleep(20000);

        for (size_t i = 0; i < chars.size(); i++) {
            if (!IsAutoUnlockStillSafe(expectedEpoch)) {
                CFRelease(src);
                ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));
                return false;
            }
            UniChar ch = chars[i];
            if (ch >= 0xD800 && ch <= 0xDBFF && (i + 1) < chars.size()) {
                UniChar next = chars[i + 1];
                if (next >= 0xDC00 && next <= 0xDFFF) {
                    UniChar pair[2] = { ch, next };
                    PostKapiTaggedUnicodeUnits(src, pair, 2);
                    i++;
                    usleep(12000);
                    continue;
                }
            }
            PostKapiTaggedUnicodeUnits(src, &ch, 1);
            usleep(12000);
        }
        ZeroizeBuffer(chars.data(), chars.size() * sizeof(UniChar));

        usleep(20000);
        if (!IsAutoUnlockStillSafe(expectedEpoch)) {
            CFRelease(src);
            return false;
        }
        PostKapiTaggedKey(src, 0x24 /* kVK_Return */, 0, true);
        PostKapiTaggedKey(src, 0x24 /* kVK_Return */, 0, false);
        CFRelease(src);

        // Re-enforce Gamma blackout across the Lock Screen -> Aqua Desktop ColorSync transition,
        // and transition smoothly to custom wallpaper once unlocked when enabled.
        dispatch_async(dispatch_get_main_queue(), ^{
            std::lock_guard<std::mutex> lock(g_privacyModeMutex);
            if (g_privacyModeActive && g_privacyModeEpoch == expectedEpoch && !g_privacyModeUsingWallpaper) {
                ScheduleDelayedBlackoutReapplication("after auto-unlock transition");
                if (g_privacyModeWantsWallpaper && KapiScrapIsSckOsSupported()) {
                    StartWallpaperUpgradeAfterUnlockLocked(expectedEpoch, 80);
                }
            }
        });
        return true;
    }
}
