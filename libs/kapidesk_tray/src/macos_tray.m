// The tray owns the UI only. The native host owns every remote session.
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <stdint.h>
#include <string.h>

typedef char *(*kapi_tray_poll_cb)(void);
typedef void (*kapi_tray_action_cb)(void);
typedef void (*kapi_tray_disconnect_cb)(int32_t conn_id);
extern void kapi_tray_free_string(char *raw);

static NSColor *Primary(void) {
    return [NSColor colorWithWhite:0.98 alpha:1.0];
}

static NSColor *Secondary(void) {
    return [NSColor colorWithWhite:0.79 alpha:1.0];
}

static NSColor *Accent(NSString *state) {
    if ([state isEqual:@"连接中"]) return [NSColor colorWithSRGBRed:1 green:.80 blue:.37 alpha:1];
    if ([state isEqual:@"隐私屏"]) return [NSColor colorWithSRGBRed:.84 green:.71 blue:1 alpha:1];
    if ([state isEqual:@"仅观看"]) return [NSColor colorWithSRGBRed:.52 green:.80 blue:1 alpha:1];
    if ([state isEqual:@"协同控制"]) return [NSColor colorWithSRGBRed:.35 green:.92 blue:.93 alpha:1];
    if ([state isEqual:@"文件传输"]) return [NSColor colorWithSRGBRed:1 green:.68 blue:.50 alpha:1];
    return [NSColor colorWithSRGBRed:.40 green:.94 blue:.66 alpha:1];
}

@interface KapiList : NSView
@end
@implementation KapiList
- (BOOL)isFlipped { return YES; }
@end

@interface KapiSurface : KapiList
@end
@implementation KapiSurface
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, .5, .5)
                                                         xRadius:16 yRadius:16];
    [[NSColor colorWithSRGBRed:.085 green:.102 blue:.132 alpha:.97] setFill];
    [shape fill];
    [[NSColor colorWithWhite:1 alpha:.18] setStroke];
    [shape stroke];
}
@end

@interface KapiButton : NSButton
@property(nonatomic) BOOL destructive;
@end
@implementation KapiButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    NSColor *color = self.destructive ? [NSColor colorWithSRGBRed:1 green:.49 blue:.49 alpha:1] : Primary();
    CGFloat alpha = self.highlighted ? .28 : (self.destructive ? .14 : .085);
    [[color colorWithAlphaComponent:alpha] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:8 yRadius:8] fill];
    NSDictionary *attrs = @{NSFontAttributeName:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium],
                            NSForegroundColorAttributeName:color};
    NSSize size = [self.title sizeWithAttributes:attrs];
    [self.title drawAtPoint:NSMakePoint(round(NSMidX(self.bounds) - size.width / 2),
                                        round(NSMidY(self.bounds) - size.height / 2))
             withAttributes:attrs];
}
@end

static NSTextField *Label(NSView *parent, NSString *text, NSRect frame,
                          CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *field = [NSTextField labelWithString:text ?: @""];
    field.frame = frame;
    field.font = [NSFont systemFontOfSize:size weight:weight];
    field.textColor = color;
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    field.maximumNumberOfLines = 1;
    [parent addSubview:field];
    return field;
}

static void Badge(NSView *parent, NSString *title, NSRect frame, NSColor *color) {
    NSBox *box = [[NSBox alloc] initWithFrame:frame];
    box.boxType = NSBoxCustom;
    box.borderWidth = 0;
    box.cornerRadius = 5;
    box.fillColor = [color colorWithAlphaComponent:.13];
    [parent addSubview:box];
    NSTextField *label = Label(parent, title, NSInsetRect(frame, 1, 2), 11, NSFontWeightMedium, color);
    label.alignment = NSTextAlignmentCenter;
}

static void Divider(NSView *parent, CGFloat y, CGFloat width) {
    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(16, y, width - 32, 1)];
    line.boxType = NSBoxCustom;
    line.borderWidth = 0;
    line.fillColor = [NSColor colorWithWhite:1 alpha:.1];
    [parent addSubview:line];
}

@interface KapiTrayDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property(strong, nonatomic) NSStatusItem *statusItem;
@property(strong, nonatomic) NSData *iconData;
@property(strong, nonatomic) NSTimer *pollTimer;
@property(strong, nonatomic) dispatch_queue_t rpcQueue;
@property(assign, nonatomic) kapi_tray_poll_cb pollCb;
@property(assign, nonatomic) kapi_tray_disconnect_cb disconnectSessionCb;
@property(assign, nonatomic) kapi_tray_action_cb disconnectAllCb;
@property(assign, nonatomic) kapi_tray_action_cb openCb;
@property(assign, nonatomic) kapi_tray_action_cb stopCb;
@property(strong, nonatomic) NSDictionary *model;
@property(strong, nonatomic) NSPanel *panel;
@property(weak, nonatomic) NSScrollView *list;
@property(strong, nonatomic) NSArray<NSTextField *> *clocks;
@property(nonatomic) BOOL expanded;
@property(nonatomic) BOOL menuOpen;
@property(nonatomic) BOOL userHiddenToMenuBar;
@property(nonatomic) BOOL launched;
@end

@implementation KapiTrayDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSProcessInfo.processInfo disableAutomaticTermination:@"KapiDesk tray helper"];
    [NSProcessInfo.processInfo disableSuddenTermination];
    self.rpcQueue = dispatch_queue_create("work.kapi.kapidesk.tray.rpc", DISPATCH_QUEUE_SERIAL);
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *image = [[NSImage alloc] initWithData:self.iconData];
    image.size = NSMakeSize(18, 18);
    image.template = YES;
    self.statusItem.button.image = image;
    self.statusItem.button.imagePosition = NSImageLeft;
    self.statusItem.button.toolTip = @"KapiDesk";
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"KapiDesk"];
    menu.delegate = self;
    menu.autoenablesItems = NO;
    self.statusItem.menu = menu;
    [self rebuildMenu];
    self.launched = YES;
    [self pollStatusNow];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)pollStatusNow {
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    kapi_tray_poll_cb callback = self.pollCb;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.rpcQueue, ^{
        @autoreleasepool {
            char *raw = callback();
            NSData *data = raw ? [NSData dataWithBytes:raw length:strlen(raw)] : nil;
            kapi_tray_free_string(raw);
            NSDictionary *next = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                KapiTrayDelegate *tray = weakSelf;
                if (!tray) return;
                if ([next isKindOfClass:NSDictionary.class]) [tray updateModel:next];
                [tray.pollTimer invalidate];
                NSTimeInterval interval = [tray.model[@"total_count"] integerValue] ? 1.0 : 3.0;
                tray.pollTimer = [NSTimer timerWithTimeInterval:interval repeats:NO block:^(NSTimer *timer) {
                    [weakSelf pollStatusNow];
                }];
                [NSRunLoop.mainRunLoop addTimer:tray.pollTimer forMode:NSRunLoopCommonModes];
            });
        }
    });
}

- (NSMenuItem *)addItem:(NSString *)title to:(NSMenu *)menu action:(SEL)action {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    item.enabled = (action != NULL);
    return item;
}

- (void)rebuildMenu {
    if (self.menuOpen) return;
    NSMenu *menu = self.statusItem.menu;
    [menu removeAllItems];
    [self addItem:self.model[@"menu_header"] ?: @"KapiDesk · 连接中…" to:menu action:NULL];
    NSArray *sessions = self.model[@"sessions"];
    for (NSDictionary *row in sessions) {
        NSMenuItem *item = [self addItem:row[@"menu_row_title"] to:menu action:NULL];
        NSMenu *sub = [[NSMenu alloc] initWithTitle:row[@"display_name"]];
        sub.autoenablesItems = NO;
        NSString *subtitle = [row[@"subtitle"] length] ? row[@"subtitle"] : @"—";
        [self addItem:[@"ID / 来源: " stringByAppendingString:subtitle] to:sub action:NULL];
        NSString *state = row[@"state_label"];
        if ([row[@"transport_label"] length]) state = [state stringByAppendingFormat:@" · %@", row[@"transport_label"]];
        [self addItem:[@"状态: " stringByAppendingString:state] to:sub action:NULL];
        [sub addItem:NSMenuItem.separatorItem];
        NSMenuItem *disconnect = [self addItem:@"断开此控制端" to:sub action:@selector(disconnectSession:)];
        disconnect.representedObject = row[@"conn_id"];
        item.submenu = sub;
        item.enabled = YES;
    }
    if (sessions.count) {
        [menu addItem:NSMenuItem.separatorItem];
        [self addItem:self.userHiddenToMenuBar ? @"显示状态悬浮条" : @"隐藏状态悬浮条"
                   to:menu action:@selector(togglePanel:)];
        [self addItem:[NSString stringWithFormat:@"断开全部远控 (%lu)", (unsigned long)sessions.count]
                   to:menu action:@selector(disconnectAll:)];
    }
    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:@"打开 KapiDesk" to:menu action:@selector(handleOpen:)];
    [self addItem:@"停止后台服务" to:menu action:@selector(handleStop:)];
}

- (void)menuWillOpen:(NSMenu *)menu {
    [self rebuildMenu];
    self.menuOpen = YES;
}

- (void)menuDidClose:(NSMenu *)menu {
    self.menuOpen = NO;
}

- (void)disconnectSession:(id)sender {
    int32_t connID = [sender isKindOfClass:NSMenuItem.class]
        ? [[sender representedObject] intValue] : (int32_t)[sender tag];
    kapi_tray_disconnect_cb callback = self.disconnectSessionCb;
    dispatch_async(self.rpcQueue, ^{ callback(connID); });
    // The serial queue orders this poll after the disconnect acknowledgement.
    [self pollStatusNow];
}

- (void)disconnectAll:(id)sender {
    kapi_tray_action_cb callback = self.disconnectAllCb;
    dispatch_async(self.rpcQueue, ^{ callback(); });
    [self pollStatusNow];
}

- (void)togglePanel:(id)sender {
    self.userHiddenToMenuBar = !self.userHiddenToMenuBar;
    [self showPanel];
    [self rebuildMenu];
}

- (void)toggleDetails:(id)sender {
    self.expanded = !self.expanded;
    [self showPanel];
}

- (void)updateModel:(NSDictionary *)model {
    NSArray *old = self.model[@"sessions"];
    NSArray *rows = model[@"sessions"];
    self.model = model;
    self.statusItem.button.title = model[@"badge_text"];
    self.statusItem.button.toolTip = model[@"tooltip_text"];
    [self rebuildMenu];
    if (rows.count == 0) {
        [self.panel orderOut:nil];
        self.panel = nil;
        self.clocks = nil;
        self.expanded = NO;
        return;
    }
    if (!old.count) self.userHiddenToMenuBar = NO;
    if (self.userHiddenToMenuBar) return;

    // Keep the scroll view, button targets and dragged position intact on clock ticks.
    if (self.panel.visible && old.count == rows.count) {
        BOOL unchanged = YES;
        for (NSUInteger i = 0; i < rows.count && unchanged; ++i) {
            for (NSString *key in @[@"conn_id", @"display_name", @"platform_tag", @"subtitle",
                                     @"state_label", @"transport_label"]) {
                if (![rows[i][key] isEqual:old[i][key]]) {
                    unchanged = NO;
                    break;
                }
            }
        }
        if (unchanged) {
            for (NSUInteger i = 0; i < MIN(self.clocks.count, rows.count); ++i) {
                self.clocks[i].stringValue = rows[i][@"duration_text"] ?: @"";
            }
            return;
        }
    }
    [self showPanel];
}

- (KapiButton *)button:(NSString *)title in:(NSView *)parent frame:(NSRect)frame action:(SEL)action {
    KapiButton *button = [[KapiButton alloc] initWithFrame:frame];
    button.bordered = NO;
    button.title = title;
    button.target = self;
    button.action = action;
    button.destructive = action == @selector(disconnectSession:) || action == @selector(disconnectAll:);
    [parent addSubview:button];
    return button;
}

- (void)showPanel {
    NSArray *rows = self.model[@"sessions"];
    if (!rows.count || self.userHiddenToMenuBar) {
        [self.panel orderOut:nil];
        return;
    }
    NSRect screen = (self.panel.screen ?: NSScreen.mainScreen).visibleFrame;
    if (NSIsEmptyRect(screen)) return;
    CGFloat w = MIN(self.expanded ? 460 : 438, screen.size.width - 24);
    const CGFloat rowHeight = 86;
    CGFloat maxList = MAX(rowHeight, MIN(320, screen.size.height - 152));
    CGFloat listHeight = MIN(rowHeight * rows.count, maxList);
    CGFloat h = self.expanded ? listHeight + 128 : 48;
    CGFloat right = self.panel ? NSMaxX(self.panel.frame) : NSMaxX(screen) - 16;
    CGFloat top = self.panel ? NSMaxY(self.panel.frame) : NSMaxY(screen) - 14;
    CGFloat x = MAX(NSMinX(screen), MIN(NSMaxX(screen), right) - w);
    CGFloat y = MAX(NSMinY(screen), MIN(NSMaxY(screen), top) - h);
    NSRect frame = NSMakeRect(x, y, w, h);
    if (!self.panel) {
        self.panel = [[NSPanel alloc] initWithContentRect:frame
            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        self.panel.sharingType = NSWindowSharingNone;
        self.panel.level = NSFloatingWindowLevel;
        self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                        NSWindowCollectionBehaviorFullScreenAuxiliary;
        self.panel.becomesKeyOnlyIfNeeded = YES;
        self.panel.hidesOnDeactivate = NO;
        self.panel.movableByWindowBackground = YES;
        self.panel.opaque = NO;
        self.panel.backgroundColor = NSColor.clearColor;
        self.panel.hasShadow = YES;
        self.panel.releasedWhenClosed = NO;
        self.panel.excludedFromWindowsMenu = YES;
        self.panel.title = @"KapiDesk";
    }
    CGFloat offset = self.list.contentView.bounds.origin.y;
    [self.panel setFrame:frame display:NO];
    KapiSurface *surface = [[KapiSurface alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    self.panel.contentView = surface;
    self.clocks = nil;
    NSColor *green = Accent(@"控制中");
    Label(surface, @"●", NSMakeRect(15, 15, 13, 18), 13, NSFontWeightMedium, green);
    if (!self.expanded) {
        Label(surface, self.model[@"pill_summary"], NSMakeRect(33, 14, w - 221, 20),
              13, NSFontWeightMedium, Primary());
        [self button:@"详情 ▾" in:surface frame:NSMakeRect(w-183, 10, 62, 28) action:@selector(toggleDetails:)];
        [self button:@"收起" in:surface frame:NSMakeRect(w-115, 10, 49, 28) action:@selector(togglePanel:)];
        SEL action = rows.count == 1 ? @selector(disconnectSession:) : @selector(disconnectAll:);
        KapiButton *disconnect = [self button:@"断开" in:surface frame:NSMakeRect(w-60, 10, 50, 28) action:action];
        disconnect.tag = [rows[0][@"conn_id"] intValue];
    } else {
        NSString *heading = [NSString stringWithFormat:@"正在被 %lu 台设备远控", (unsigned long)rows.count];
        Label(surface, heading, NSMakeRect(34, 13, w - 218, 21), 15, NSFontWeightSemibold, Primary());
        Label(surface, self.model[@"breakdown"], NSMakeRect(16, 39, w - 32, 18),
              12, NSFontWeightRegular, Secondary());
        [self button:@"收起 ▴" in:surface frame:NSMakeRect(w-179, 10, 62, 26) action:@selector(toggleDetails:)];
        [self button:@"收起到菜单栏" in:surface frame:NSMakeRect(w-111, 10, 97, 26) action:@selector(togglePanel:)];
        Divider(surface, 65, w);
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 66, w, listHeight)];
        scroll.drawsBackground = NO;
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;
        scroll.verticalScrollElasticity = NSScrollElasticityNone;
        KapiList *document = [[KapiList alloc] initWithFrame:NSMakeRect(0, 0, w - 16, rowHeight * rows.count)];
        NSMutableArray *clocks = [NSMutableArray arrayWithCapacity:rows.count];
        CGFloat dy = 0;
        for (NSDictionary *row in rows) {
            Label(document, row[@"display_name"], NSMakeRect(16, dy+10, w-193, 21),
                  14, NSFontWeightSemibold, Primary());
            Badge(document, row[@"platform_tag"], NSMakeRect(w-171, dy+9, 66, 19), Secondary());
            Label(document, row[@"subtitle"], NSMakeRect(16, dy+32, w-118, 18),
                  12, NSFontWeightRegular, Secondary());
            Badge(document, row[@"state_label"], NSMakeRect(16, dy+55, 62, 19), Accent(row[@"state_label"]));
            Label(document, row[@"transport_label"], NSMakeRect(88, dy+56, 70, 18),
                  12, NSFontWeightRegular, Secondary());
            NSTextField *clock = Label(document, row[@"duration_text"], NSMakeRect(164, dy+56, 98, 18),
                                       12, NSFontWeightRegular, Secondary());
            clock.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
            [clocks addObject:clock];
            KapiButton *disconnect = [self button:@"断开" in:document frame:NSMakeRect(w-83, dy+27, 56, 30)
                                           action:@selector(disconnectSession:)];
            disconnect.tag = [row[@"conn_id"] intValue];
            [disconnect setAccessibilityLabel:[@"断开 " stringByAppendingString:row[@"display_name"]]];
            dy += rowHeight;
            if (row != rows.lastObject) Divider(document, dy-1, w-12);
        }
        self.clocks = clocks;
        scroll.documentView = document;
        [surface addSubview:scroll];
        self.list = scroll;
        [scroll.contentView scrollToPoint:NSMakePoint(0, MAX(0, MIN(offset, dy-listHeight)))];
        [scroll reflectScrolledClipView:scroll.contentView];
        Divider(surface, h-62, w);
        [self button:@"全部断开" in:surface frame:NSMakeRect(w-109, h-47, 93, 32) action:@selector(disconnectAll:)];
    }
    if (!self.panel.visible) {
        [self.panel orderFrontRegardless];
        // Ask the host to refresh its window snapshot after WindowServer sees the panel.
        // This one-shot Status must not update the model or rearm the polling timer.
        kapi_tray_poll_cb poll = self.pollCb;
        dispatch_async(self.rpcQueue, ^{
            @autoreleasepool {
                kapi_tray_free_string(poll());
            }
        });
    }
}

- (void)handleOpen:(id)sender {
    kapi_tray_action_cb cb = self.openCb;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ cb(); });
}

- (void)handleStop:(id)sender {
    kapi_tray_action_cb cb = self.stopCb;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ cb(); });
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    if (self.launched) [self handleOpen:nil];
    return NO;
}

- (BOOL)applicationShouldOpenUntitledFile:(NSApplication *)sender {
    if (self.launched) [self handleOpen:nil];
    return NO;
}
@end

void kapi_tray_activate_pid(int32_t pid) {
    if (pid <= 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
    });
}

int kapi_tray_run(const uint8_t *icon_bytes, size_t icon_len, kapi_tray_poll_cb poll_cb,
                  kapi_tray_disconnect_cb disconnect_session_cb, kapi_tray_action_cb disconnect_all_cb,
                  kapi_tray_action_cb open_cb, kapi_tray_action_cb stop_cb) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime))
        KapiTrayDelegate *delegate = [[KapiTrayDelegate alloc] init];
        delegate.iconData = [NSData dataWithBytes:icon_bytes length:icon_len];
        delegate.pollCb = poll_cb;
        delegate.disconnectSessionCb = disconnect_session_cb;
        delegate.disconnectAllCb = disconnect_all_cb;
        delegate.openCb = open_cb;
        delegate.stopCb = stop_cb;
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
