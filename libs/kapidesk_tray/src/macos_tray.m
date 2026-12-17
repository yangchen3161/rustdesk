// Independent lightweight macOS NSStatusItem menu bar tray helper.
// Subscribes to headless `kapidesk-agent` over MachServices/XPC.
// Zero Flutter, zero VideoToolbox, zero ScreenCaptureKit, zero hbbs networking.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <stdbool.h>
#include <stdint.h>

typedef void (*kapi_tray_poll_cb)(
    char *status_buf,
    size_t status_cap,
    char *tooltip_buf,
    size_t tooltip_cap);
typedef void (*kapi_tray_action_cb)(void);

@interface KapiTrayDelegate : NSObject <NSApplicationDelegate>
@property(strong, nonatomic) NSStatusItem *statusItem;
@property(strong, nonatomic) NSMenuItem *statusMenuItem;
@property(strong, nonatomic) NSData *iconData;
@property(strong, nonatomic) NSTimer *pollTimer;
@property(assign, nonatomic) kapi_tray_poll_cb pollCb;
@property(assign, nonatomic) kapi_tray_action_cb openCb;
@property(assign, nonatomic) kapi_tray_action_cb stopCb;
@property(assign, nonatomic) BOOL pollInFlight;
@property(assign, nonatomic) BOOL launched;
@end

@implementation KapiTrayDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

    // Disable App Nap / Automatic Termination for responsive status updates.
    NSProcessInfo *pi = [NSProcessInfo processInfo];
    if ([pi respondsToSelector:@selector(disableAutomaticTermination:)]) {
        [pi disableAutomaticTermination:@"KapiDesk tray helper"];
    }
    if ([pi respondsToSelector:@selector(disableSuddenTermination)]) {
        [pi disableSuddenTermination];
    }

    NSStatusBar *bar = [NSStatusBar systemStatusBar];
    self.statusItem = [bar statusItemWithLength:NSVariableStatusItemLength];
    if (self.statusItem.button != nil) {
        if (self.iconData != nil) {
            NSImage *img = [[NSImage alloc] initWithData:self.iconData];
            if (img != nil) {
                [img setSize:NSMakeSize(18.0, 18.0)];
                [img setTemplate:YES];
                self.statusItem.button.image = img;
            }
        }
        self.statusItem.button.toolTip = @"KapiDesk";
    }

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"KapiDesk"];
    self.statusMenuItem = [[NSMenuItem alloc] initWithTitle:@"KapiDesk · 连接中..."
                                                     action:nil
                                              keyEquivalent:@""];
    [self.statusMenuItem setEnabled:NO];
    [menu addItem:self.statusMenuItem];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"打开 KapiDesk"
                                                      action:@selector(handleOpen:)
                                               keyEquivalent:@""];
    [openItem setTarget:self];
    [menu addItem:openItem];

    NSMenuItem *stopItem = [[NSMenuItem alloc] initWithTitle:@"停止后台服务"
                                                      action:@selector(handleStop:)
                                               keyEquivalent:@""];
    [stopItem setTarget:self];
    [menu addItem:stopItem];

    self.statusItem.menu = menu;
    self.launched = YES;

    [self pollStatusNow];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                      target:self
                                                    selector:@selector(pollStatusNow)
                                                    userInfo:nil
                                                     repeats:YES];
}

- (void)pollStatusNow {
    if (self.pollCb == NULL || self.pollInFlight) {
        return;
    }
    self.pollInFlight = YES;
    kapi_tray_poll_cb cb = self.pollCb;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char statusBuf[256] = {0};
        char tooltipBuf[256] = {0};
        cb(statusBuf, sizeof(statusBuf), tooltipBuf, sizeof(tooltipBuf));
        NSString *statusStr = [NSString stringWithUTF8String:statusBuf];
        NSString *tooltipStr = [NSString stringWithUTF8String:tooltipBuf];
        dispatch_async(dispatch_get_main_queue(), ^{
            KapiTrayDelegate *strongSelf = weakSelf;
            if (strongSelf == nil) {
                return;
            }
            strongSelf.pollInFlight = NO;
            if (statusStr.length > 0) {
                strongSelf.statusMenuItem.title = statusStr;
            }
            if (tooltipStr.length > 0 && strongSelf.statusItem.button != nil) {
                strongSelf.statusItem.button.toolTip = tooltipStr;
            }
        });
    });
}

- (void)handleOpen:(id)sender {
    (void)sender;
    kapi_tray_action_cb cb = self.openCb;
    if (cb != NULL) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            cb();
        });
    }
}

- (void)handleStop:(id)sender {
    (void)sender;
    kapi_tray_action_cb cb = self.stopCb;
    if (cb != NULL) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            cb();
        });
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    if (self.launched) {
        [self handleOpen:nil];
    }
    return NO;
}

- (BOOL)applicationShouldOpenUntitledFile:(NSApplication *)sender {
    (void)sender;
    if (self.launched) {
        [self handleOpen:nil];
    }
    return NO;
}

@end

void kapi_tray_activate_pid(int32_t pid) {
    if (pid <= 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSRunningApplication *app =
            [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
        if (app != nil) {
            [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        }
    });
}

int kapi_tray_run(
    const uint8_t *icon_bytes,
    size_t icon_len,
    kapi_tray_poll_cb poll_cb,
    kapi_tray_action_cb open_cb,
    kapi_tray_action_cb stop_cb) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        __attribute__((objc_precise_lifetime))
        KapiTrayDelegate *delegate = [[KapiTrayDelegate alloc] init];
        if (icon_bytes != NULL && icon_len > 0) {
            delegate.iconData = [NSData dataWithBytes:icon_bytes length:icon_len];
        }
        delegate.pollCb = poll_cb;
        delegate.openCb = open_cb;
        delegate.stopCb = stop_cb;
        [app setDelegate:delegate];
        [app run];
    }
    return 0;
}
