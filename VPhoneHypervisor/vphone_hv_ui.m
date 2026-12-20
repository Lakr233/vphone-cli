#import "vphone_hv_ui.h"
#import "vphone_hv_gpu_internal.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <math.h>
#import <stdatomic.h>

/* ---------- Interactive AppKit Metal Window (vphone_hv_ui.h) ---------- */

/* macOS virtual keycode (kVK_*) -> Linux evdev keycode (KEY_*). Returns 0 if unmapped. */
static uint16_t vphone_macos_vk_to_linux(uint16_t vk) {
    switch (vk) {
        case 0x00: return 30;  /* A */
        case 0x01: return 31;  /* S */
        case 0x02: return 32;  /* D */
        case 0x03: return 33;  /* F */
        case 0x04: return 35;  /* H */
        case 0x05: return 34;  /* G */
        case 0x06: return 44;  /* Z */
        case 0x07: return 45;  /* X */
        case 0x08: return 46;  /* C */
        case 0x09: return 47;  /* V */
        case 0x0A: return 86;  /* ISO Section -> KEY_102ND */
        case 0x0B: return 48;  /* B */
        case 0x0C: return 16;  /* Q */
        case 0x0D: return 17;  /* W */
        case 0x0E: return 18;  /* E */
        case 0x0F: return 19;  /* R */
        case 0x10: return 21;  /* Y */
        case 0x11: return 20;  /* T */
        case 0x12: return 2;   /* 1 */
        case 0x13: return 3;   /* 2 */
        case 0x14: return 4;   /* 3 */
        case 0x15: return 5;   /* 4 */
        case 0x16: return 7;   /* 6 */
        case 0x17: return 6;   /* 5 */
        case 0x18: return 13;  /* = */
        case 0x19: return 10;  /* 9 */
        case 0x1A: return 8;   /* 7 */
        case 0x1B: return 12;  /* - */
        case 0x1C: return 9;   /* 8 */
        case 0x1D: return 11;  /* 0 */
        case 0x1E: return 27;  /* ] */
        case 0x1F: return 24;  /* O */
        case 0x20: return 22;  /* U */
        case 0x21: return 26;  /* [ */
        case 0x22: return 23;  /* I */
        case 0x23: return 25;  /* P */
        case 0x24: return 28;  /* Return -> KEY_ENTER */
        case 0x25: return 38;  /* L */
        case 0x26: return 36;  /* J */
        case 0x27: return 40;  /* ' */
        case 0x28: return 37;  /* K */
        case 0x29: return 39;  /* ; */
        case 0x2A: return 43;  /* \ */
        case 0x2B: return 51;  /* , */
        case 0x2C: return 53;  /* / */
        case 0x2D: return 49;  /* N */
        case 0x2E: return 50;  /* M */
        case 0x2F: return 52;  /* . */
        case 0x30: return 15;  /* Tab */
        case 0x31: return 57;  /* Space */
        case 0x32: return 41;  /* ` */
        case 0x33: return 14;  /* Delete -> KEY_BACKSPACE */
        case 0x35: return 1;   /* Escape */
        case 0x36: return 126; /* Right Command -> KEY_RIGHTMETA */
        case 0x37: return 125; /* Left Command -> KEY_LEFTMETA */
        case 0x38: return 42;  /* Left Shift */
        case 0x39: return 58;  /* CapsLock */
        case 0x3A: return 56;  /* Left Option -> KEY_LEFTALT */
        case 0x3B: return 29;  /* Left Control */
        case 0x3C: return 54;  /* Right Shift */
        case 0x3D: return 100; /* Right Option -> KEY_RIGHTALT */
        case 0x3E: return 97;  /* Right Control */
        case 0x41: return 83;  /* KP . */
        case 0x43: return 55;  /* KP * */
        case 0x45: return 78;  /* KP + */
        case 0x47: return 69;  /* KP Clear -> KEY_NUMLOCK */
        case 0x48: return 115; /* Volume Up */
        case 0x49: return 114; /* Volume Down */
        case 0x4A: return 113; /* Mute */
        case 0x4B: return 98;  /* KP / */
        case 0x4C: return 96;  /* KP Enter */
        case 0x4E: return 74;  /* KP - */
        case 0x51: return 117; /* KP = */
        case 0x52: return 82;  /* KP 0 */
        case 0x53: return 79;  /* KP 1 */
        case 0x54: return 80;  /* KP 2 */
        case 0x55: return 81;  /* KP 3 */
        case 0x56: return 75;  /* KP 4 */
        case 0x57: return 76;  /* KP 5 */
        case 0x58: return 77;  /* KP 6 */
        case 0x59: return 71;  /* KP 7 */
        case 0x5B: return 72;  /* KP 8 */
        case 0x5C: return 73;  /* KP 9 */
        case 0x60: return 63;  /* F5 */
        case 0x61: return 64;  /* F6 */
        case 0x62: return 65;  /* F7 */
        case 0x63: return 61;  /* F3 */
        case 0x64: return 66;  /* F8 */
        case 0x65: return 67;  /* F9 */
        case 0x67: return 87;  /* F11 */
        case 0x6D: return 68;  /* F10 */
        case 0x6F: return 88;  /* F12 */
        case 0x72: return 110; /* Help / Insert */
        case 0x73: return 102; /* Home */
        case 0x74: return 104; /* PageUp */
        case 0x75: return 111; /* Forward Delete */
        case 0x76: return 62;  /* F4 */
        case 0x77: return 107; /* End */
        case 0x78: return 60;  /* F2 */
        case 0x79: return 109; /* PageDown */
        case 0x7A: return 59;  /* F1 */
        case 0x7B: return 105; /* Left */
        case 0x7C: return 106; /* Right */
        case 0x7D: return 108; /* Down */
        case 0x7E: return 103; /* Up */
        default:   return 0;
    }
}

@interface VPhoneMetalView : NSView {
@public
    __weak VPhonePGBridgeObj *_pg;
    vphone_ui_touch_fn _touchCb;
    vphone_ui_key_fn _keyCb;
    void *_ctx;
    uint32_t _guestWidth;
    uint32_t _guestHeight;
    BOOL _touchActive;
    NSEventModifierFlags _lastModFlags;
}
@property (nonatomic, readonly) CAMetalLayer *metalLayer;
- (void)updateGuestSizeWithWidth:(uint32_t)w height:(uint32_t)h;
@end

@implementation VPhoneMetalView

- (instancetype)initWithFrame:(NSRect)frameRect {
    if ((self = [super initWithFrame:frameRect])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        _guestWidth = 1488U;
        _guestHeight = 2266U;
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = NO;
    layer.contentsGravity = kCAGravityResizeAspect;
    layer.displaySyncEnabled = YES;
    layer.backgroundColor = [NSColor colorWithSRGBRed:(CGFloat)0x1a / 255.0
                                                green:(CGFloat)0x1a / 255.0
                                                 blue:(CGFloat)0x1a / 255.0
                                                alpha:1.0].CGColor;
    return layer;
}

- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (CAMetalLayer *)metalLayer {
    return (CAMetalLayer *)self.layer;
}

- (void)updateGuestSizeWithWidth:(uint32_t)w height:(uint32_t)h {
    if (w == 0U || h == 0U) return;
    _guestWidth = w;
    _guestHeight = h;
    CAMetalLayer *ml = self.metalLayer;
    if (ml) ml.drawableSize = CGSizeMake((CGFloat)w, (CGFloat)h);
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    CAMetalLayer *ml = self.metalLayer;
    if (ml && self.window) ml.contentsScale = self.window.backingScaleFactor;
}

- (void)emitTouchEvent:(NSEvent *)event down:(BOOL)down {
    if (!_touchCb) return;
    NSRect bounds = self.bounds;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) return;

    double gw = (double)(_guestWidth ? _guestWidth : 1488U);
    double gh = (double)(_guestHeight ? _guestHeight : 2266U);
    double srcAspect = gw / gh;
    double viewW = (double)bounds.size.width;
    double viewH = (double)bounds.size.height;
    double viewAspect = viewW / viewH;

    double drawW, drawH, drawX, drawY;
    if (viewAspect > srcAspect) {
        drawH = viewH;
        drawW = viewH * srcAspect;
        drawX = (viewW - drawW) * 0.5;
        drawY = 0.0;
    } else {
        drawW = viewW;
        drawH = viewW / srcAspect;
        drawX = 0.0;
        drawY = (viewH - drawH) * 0.5;
    }

    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    double nx = ((double)p.x - drawX) / drawW;
    double ny = 1.0 - (((double)p.y - drawY) / drawH);
    if (nx < 0.0) nx = 0.0; else if (nx > 1.0) nx = 1.0;
    if (ny < 0.0) ny = 0.0; else if (ny > 1.0) ny = 1.0;

    uint16_t ax = (uint16_t)llround(nx * 32767.0);
    uint16_t ay = (uint16_t)llround(ny * 32767.0);
    _touchCb(ax, ay, down ? true : false, _ctx);
}

- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    _touchActive = YES;
    [self emitTouchEvent:event down:YES];
}

- (void)mouseDragged:(NSEvent *)event {
    if (_touchActive) [self emitTouchEvent:event down:YES];
}

- (void)mouseUp:(NSEvent *)event {
    if (!_touchActive) return;
    _touchActive = NO;
    [self emitTouchEvent:event down:NO];
}

- (void)keyDown:(NSEvent *)event {
    if (!_keyCb || event.isARepeat) return;
    uint16_t code = vphone_macos_vk_to_linux(event.keyCode);
    if (code) _keyCb(code, true, _ctx);
}

- (void)keyUp:(NSEvent *)event {
    if (!_keyCb) return;
    uint16_t code = vphone_macos_vk_to_linux(event.keyCode);
    if (code) _keyCb(code, false, _ctx);
}

- (void)flagsChanged:(NSEvent *)event {
    if (!_keyCb) return;
    NSEventModifierFlags flags = event.modifierFlags;
    uint16_t vk = event.keyCode;
    uint16_t code = vphone_macos_vk_to_linux(vk);
    if (!code) { _lastModFlags = flags; return; }

    NSEventModifierFlags mask = 0;
    switch (vk) {
        case 0x38: case 0x3C: mask = NSEventModifierFlagShift; break;
        case 0x3B: case 0x3E: mask = NSEventModifierFlagControl; break;
        case 0x3A: case 0x3D: mask = NSEventModifierFlagOption; break;
        case 0x37: case 0x36: mask = NSEventModifierFlagCommand; break;
        case 0x39:            mask = NSEventModifierFlagCapsLock; break;
        default: break;
    }
    if (mask) {
        BOOL wasDown = (_lastModFlags & mask) != 0;
        BOOL isDown  = (flags & mask) != 0;
        if (isDown != wasDown) _keyCb(code, isDown ? true : false, _ctx);
    }
    _lastModFlags = flags;
}

@end

@interface VPhoneUIController : NSObject <NSApplicationDelegate, NSWindowDelegate> {
@public
    __weak VPhonePGBridgeObj *_pg;
    NSWindow *_window;
    VPhoneMetalView *_view;
    vphone_ui_button_fn _btnCb;
    vphone_ui_close_fn _closeCb;
    void *_ctx;
    BOOL _closed;
}
- (void)detachAndCloseNotify:(BOOL)notify;
@end

static bool g_ui_running = false;
static _Atomic bool g_ui_stop_requested = false;
static VPhoneUIController *g_ui_controller = nil;

static void vphone_ui_stop_runloop_main(void) {
    [NSApp stop:nil];
    NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                     location:NSZeroPoint
                                modifierFlags:0
                                    timestamp:0
                                 windowNumber:0
                                      context:nil
                                      subtype:0
                                        data1:0
                                        data2:0];
    if (ev) [NSApp postEvent:ev atStart:YES];
}

@implementation VPhoneUIController

- (void)pulseButton:(uint8_t)pin {
    vphone_ui_button_fn cb = _btnCb;
    void *ctx = _ctx;
    if (!cb || _closed) return;
    cb(pin, true, ctx);
    __weak VPhoneUIController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        VPhoneUIController *s = weakSelf;
        if (s && !s->_closed && s->_btnCb) s->_btnCb(pin, false, s->_ctx);
    });
}

- (void)actionHome:(id)sender    { (void)sender; [self pulseButton:VPHONE_UI_BTN_HOME]; }
- (void)actionPower:(id)sender   { (void)sender; [self pulseButton:VPHONE_UI_BTN_POWER]; }
- (void)actionVolUp:(id)sender   { (void)sender; [self pulseButton:VPHONE_UI_BTN_VOL_UP]; }
- (void)actionVolDown:(id)sender { (void)sender; [self pulseButton:VPHONE_UI_BTN_VOL_DOWN]; }

- (void)actionQuit:(id)sender {
    (void)sender;
    [self detachAndCloseNotify:YES];
    g_ui_running = false;
    g_ui_controller = nil;
    vphone_ui_stop_runloop_main();
}

- (void)detachAndCloseNotify:(BOOL)notify {
    if (_closed) return;
    _closed = YES;

    VPhonePGBridgeObj *pg = _pg;
    if (pg) {
        pthread_mutex_lock(&pg->_frameLock);
        pg->_metalLayer = nil;
        pg->_modeChangeBlock = nil;
        pthread_mutex_unlock(&pg->_frameLock);
    }

    NSWindow *w = _window;
    _window = nil;
    if (w) {
        w.delegate = nil;
        [w orderOut:nil];
        [w close];
    }
    _view = nil;

    if (notify && _closeCb) {
        vphone_ui_close_fn cb = _closeCb;
        _closeCb = NULL;
        cb(_ctx);
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self detachAndCloseNotify:YES];
    g_ui_running = false;
    g_ui_controller = nil;
    vphone_ui_stop_runloop_main();
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    (void)notification;
    VPhonePGBridgeObj *pg = _pg;
    NSWindow *w = _window;
    if (!pg || !w) return;
    bool visible = (w.occlusionState & NSWindowOcclusionStateVisible) != 0;
    atomic_store_explicit(&pg->_uiVisible, visible, memory_order_release);
    if (visible) [pg presentExistingFrame];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    [self detachAndCloseNotify:YES];
    g_ui_running = false;
    g_ui_controller = nil;
    vphone_ui_stop_runloop_main();
    return NSTerminateCancel;
}

@end

static NSMenu *vphone_ui_build_menu(VPhoneUIController *ctrl, NSString *appTitle) {
    NSMenu *bar = [[NSMenu alloc] init];

    /* App menu (intentionally omits Cmd+H Hide so Cmd+H triggers Guest Home) */
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appTitle];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Quit %@", appTitle]
                                                      action:@selector(actionQuit:)
                                               keyEquivalent:@"q"];
    quitItem.target = ctrl;
    [appMenu addItem:quitItem];
    appItem.submenu = appMenu;
    [bar addItem:appItem];

    /* Device menu */
    NSMenuItem *devItem = [[NSMenuItem alloc] init];
    NSMenu *devMenu = [[NSMenu alloc] initWithTitle:@"Device"];

    NSMenuItem *homeItem = [[NSMenuItem alloc] initWithTitle:@"Home" action:@selector(actionHome:) keyEquivalent:@"h"];
    homeItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    homeItem.target = ctrl;
    [devMenu addItem:homeItem];

    NSMenuItem *powerItem = [[NSMenuItem alloc] initWithTitle:@"Lock / Power" action:@selector(actionPower:) keyEquivalent:@"l"];
    powerItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    powerItem.target = ctrl;
    [devMenu addItem:powerItem];

    [devMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *volUpItem = [[NSMenuItem alloc] initWithTitle:@"Volume Up" action:@selector(actionVolUp:) keyEquivalent:@"="];
    volUpItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    volUpItem.target = ctrl;
    [devMenu addItem:volUpItem];

    NSMenuItem *volDownItem = [[NSMenuItem alloc] initWithTitle:@"Volume Down" action:@selector(actionVolDown:) keyEquivalent:@"-"];
    volDownItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    volDownItem.target = ctrl;
    [devMenu addItem:volDownItem];

    devItem.submenu = devMenu;
    [bar addItem:devItem];

    return bar;
}

void vphone_ui_run_window(vphone_pg_bridge_t *pg, const char *title,
                          vphone_ui_touch_fn touch_cb, vphone_ui_key_fn key_cb,
                          vphone_ui_button_fn btn_cb, vphone_ui_close_fn close_cb, void *ctx) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return;

    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        uint32_t gw = 1488U, gh = 2266U;
        pthread_mutex_lock(&obj->_frameLock);
        if (obj->_width > 0U && obj->_height > 0U) { gw = obj->_width; gh = obj->_height; }
        pthread_mutex_unlock(&obj->_frameLock);

        NSRect screenFrame = [NSScreen mainScreen] ? [NSScreen mainScreen].visibleFrame : NSMakeRect(0, 0, 1440, 900);
        CGFloat maxH = floor(screenFrame.size.height * 0.78);
        CGFloat maxW = floor(screenFrame.size.width * 0.78);
        CGFloat aspect = (CGFloat)gw / (CGFloat)gh;
        CGFloat winH = maxH;
        CGFloat winW = floor(winH * aspect);
        if (winW > maxW) {
            winW = maxW;
            winH = floor(winW / aspect);
        }
        if (winW < 280.0) { winW = 280.0; winH = floor(winW / aspect); }

        NSRect contentRect = NSMakeRect(0, 0, winW, winH);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                       styleMask:style
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        window.releasedWhenClosed = NO;
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        window.backgroundColor = [NSColor colorWithSRGBRed:(CGFloat)0x1a / 255.0
                                                     green:(CGFloat)0x1a / 255.0
                                                      blue:(CGFloat)0x1a / 255.0
                                                     alpha:1.0];
        NSString *winTitle = (title && title[0] != '\0') ? [NSString stringWithUTF8String:title] : @"vPhone";
        window.title = winTitle ? winTitle : @"vPhone";
        window.contentAspectRatio = NSMakeSize((CGFloat)gw, (CGFloat)gh);
        window.contentMinSize = NSMakeSize(240.0, floor(240.0 / aspect));

        VPhoneMetalView *view = [[VPhoneMetalView alloc] initWithFrame:contentRect];
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        view->_pg = obj;
        view->_touchCb = touch_cb;
        view->_keyCb = key_cb;
        view->_ctx = ctx;

        CAMetalLayer *ml = view.metalLayer;
        ml.device = obj->_mtlDevice;
        ml.contentsScale = window.backingScaleFactor;
        [view updateGuestSizeWithWidth:gw height:gh];

        window.contentView = view;

        VPhoneUIController *ctrl = [[VPhoneUIController alloc] init];
        ctrl->_pg = obj;
        ctrl->_window = window;
        ctrl->_view = view;
        ctrl->_btnCb = btn_cb;
        ctrl->_closeCb = close_cb;
        ctrl->_ctx = ctx;

        window.delegate = ctrl;
        [NSApp setDelegate:ctrl];
        [NSApp setMainMenu:vphone_ui_build_menu(ctrl, window.title)];

        __weak VPhoneMetalView *weakView = view;
        __weak NSWindow *weakWindow = window;
        pthread_mutex_lock(&obj->_frameLock);
        obj->_metalLayer = ml;
        obj->_modeChangeBlock = ^(uint32_t nw, uint32_t nh) {
            VPhoneMetalView *sv = weakView;
            NSWindow *sw = weakWindow;
            if (sv) [sv updateGuestSizeWithWidth:nw height:nh];
            if (sw && nw > 0U && nh > 0U) sw.contentAspectRatio = NSMakeSize((CGFloat)nw, (CGFloat)nh);
        };
        pthread_mutex_unlock(&obj->_frameLock);
        atomic_store_explicit(&obj->_uiVisible, true, memory_order_release);

        g_ui_controller = ctrl;
        g_ui_running = true;

        [window center];
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:view];
        [NSApp activate];

        /* If a frame was already rendered before the window opened, display it immediately. */
        [obj presentExistingFrame];

        if (!atomic_load_explicit(&g_ui_stop_requested, memory_order_acquire)) {
            [NSApp run];
        }

        /* Ensure clean detachment if runloop exited externally. */
        if (g_ui_controller == ctrl) {
            [ctrl detachAndCloseNotify:NO];
            g_ui_controller = nil;
        }
        g_ui_running = false;
        atomic_store_explicit(&g_ui_stop_requested, false, memory_order_release);
        [NSApp setDelegate:nil];
    }
}

void vphone_ui_rebind_pg(vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    void (^apply)(void) = ^{
        VPhoneUIController *ctrl = g_ui_controller;
        if (!ctrl) return;
        ctrl->_pg = obj;
        if (ctrl->_view) ctrl->_view->_pg = obj;
    };
    if ([NSThread isMainThread]) {
        apply();
    } else {
        dispatch_async(dispatch_get_main_queue(), apply);
    }
}

void vphone_ui_stop(void) {
    atomic_store_explicit(&g_ui_stop_requested, true, memory_order_release);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_ui_running) return;
        g_ui_running = false;
        if (g_ui_controller) {
            [g_ui_controller detachAndCloseNotify:NO];
            g_ui_controller = nil;
        }
        vphone_ui_stop_runloop_main();
    });
}
