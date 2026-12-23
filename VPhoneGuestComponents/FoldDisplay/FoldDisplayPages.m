// backboardd: the frames a render display has finished, for another process to
// show. Two displays need it:
// - the inner display, which SpringBoard shows on the shared panel
//   (FoldDisplayPanel.m);
// - the external display, which vphoned hands to the Mac
//   (vphoned_external_display.m).
//
// Both are CAWindowServerVirtualDisplays. The render server draws one like any
// display: only when one of its contexts commits, only the damaged area, into
// three pages it takes turns with. CARenderServerRenderDisplay is no substitute
// for those pages:
// - It is a second, full render. For the inner display on every panel frame
//   that was 120 times a second, blurs included, on the render server's one
//   thread, idle or not. It kept backboardd near a core and held up every
//   display's frames.
// - It draws the contexts of the display it is asked for. A display that
//   mirrors another has none: the render server copies the other's finished
//   frame into the mirror's page (VirtualDisplay::clone_update). So it draws
//   an external display black whenever iOS mirrors on it.
//
// So backboardd shows the page a display last finished in a layer of a context
// of its own, and the other process hosts or draws that context. It commits
// only when the display has finished a new page, so an idle display costs
// nothing. The page being drawn is never the one shown: it is the one finished
// two pages before.
//
// No API hands out a display's pages; acquireFrozenSurface, the nearest,
// answers only for hardware displays. They are read the way QuartzCore reads
// them, each step taken from QuartzCore and checked before use:
// - the CAWindowServerDisplay's _impl, whose type encoding puts the Server
//   right after the impl's mutex;
// - -[CAWindowServerDisplay acquireFrozenSurface], which loads the server
//   from the impl, locks the server's mutex and loads the C++ display from
//   the server: the offsets come from those instructions;
// - the C++ display's virtual displayed_surface(bool), the one function in
//   its vtable with that body (load the shown page's index, load the page,
//   load its surface), which returns the shown page's CA::WindowServer::
//   IOSurface;
// - that surface's virtual iosurface() and id(), the one pair of getters for
//   an object and a 32-bit value right after it, checked against each other
//   with IOSurfaceGetID before the first use.
// Both mutexes are held while the page is read, as acquireFrozenSurface holds
// them. If a step does not match, backboardd publishes no context and the other
// process has the render server draw the display.

#import "FoldDisplayPrivate.h"
#include <notify.h>
#include <pthread.h>
#include <ptrauth.h>

typedef struct __IOSurface *VPSurfaceRef;

// MARK: - instruction shapes

static const uint32_t vpReturn = 0xD65F03C0u;

// ldr xt, [xn, #offset]
static BOOL vpLoad64(uint32_t word, unsigned *rt, unsigned *rn, unsigned *offset) {
    if ((word & 0xFFC00000u) != 0xF9400000u) return NO;
    *rt = word & 31;
    *rn = (word >> 5) & 31;
    *offset = ((word >> 10) & 0xFFF) * 8;
    return YES;
}

// add xd, xn, #value
static BOOL vpAdd64(uint32_t word, unsigned *rd, unsigned *rn, unsigned *value) {
    if ((word & 0xFF800000u) != 0x91000000u) return NO;
    *rd = word & 31;
    *rn = (word >> 5) & 31;
    *value = ((word >> 10) & 0xFFF) << ((word >> 22) & 1 ? 12 : 0);
    return YES;
}

// mov wd, #value
static BOOL vpMove32(uint32_t word, unsigned rd, unsigned *value) {
    if ((word & 0xFFE0001Fu) != (0x52800000u | rd)) return NO;
    *value = (word >> 5) & 0xFFFF;
    return YES;
}

// ldr w0|x0, [x0, #offset]; ret
static BOOL vpGetter(const uint32_t *code, BOOL wide, unsigned *offset) {
    if ((code[0] & 0xFFC003FFu) != (wide ? 0xF9400000u : 0xB9400000u) || code[1] != vpReturn) return NO;
    *offset = ((code[0] >> 10) & 0xFFF) * (wide ? 8 : 4);
    return YES;
}

// mov w8, #pages; add x8, x0, x8; mov w9, #index; add x9, x0, x9;
// ldrb w9, [x9]; mov w10, #8; orr x9, x10, x9, lsl #4; ldr x8, [x8, x9];
// cbz x8, 1f; ldr x0, [x8, #surface]; ret
static BOOL vpDisplayedSurfaceBody(const uint32_t *code) {
    unsigned pages, index, rt, rn, surface;
    return vpMove32(code[0], 8, &pages) && code[1] == 0x8B080008u && vpMove32(code[2], 9, &index) &&
        code[3] == 0x8B090009u && code[4] == 0x39400129u && code[5] == 0x5280010Au && code[6] == 0xAA091149u &&
        code[7] == 0xF8696908u && code[8] == 0xB4000068u && vpLoad64(code[9], &rt, &rn, &surface) && rt == 0 &&
        rn == 8 && code[10] == vpReturn;
}

// MARK: - code pointers

static BOOL vpInQuartzCore(const void *address) {
    Dl_info info;
    return dladdr(address, &info) && info.dli_fname && strstr(info.dli_fname, "/QuartzCore");
}

static const uint32_t *vpCode(const void *pointer) {
    return ptrauth_strip((const uint32_t *)pointer, ptrauth_key_function_pointer);
}

static void **vpVirtualTable(void *object) {
    return ptrauth_strip(*(void ***)object, ptrauth_key_process_independent_data);
}

static BOOL vpVirtualSlot(void **table, int slot) {
    return table[slot] && vpInQuartzCore(vpCode(table[slot]));
}

static void *vpCallable(const uint32_t *code) {
    return ptrauth_sign_unauthenticated((void *)code, ptrauth_key_function_pointer, 0);
}

static uint32_t (*vpSurfaceGetID)(VPSurfaceRef);

// MARK: - one display's pages

@interface VPhoneDisplayPages : NSObject
/// A page could not be read; there is no use in asking again.
@property (readonly) BOOL unreadable;
- (instancetype)initWithDisplay:(id)display label:(NSString *)label;
/// The page the display last finished, retained; NULL before its first.
- (VPSurfaceRef)copyShownPage;
@end

@implementation VPhoneDisplayPages {
    NSString *_label;
    pthread_mutex_t *_implLock, *_serverLock;
    void *_display;
    void *(*_displayedSurface)(void *, bool);
    VPSurfaceRef (*_surfaceIOSurface)(void *);
}

- (instancetype)initWithDisplay:(id)display label:(NSString *)label {
    if (!(self = [super init])) return nil;
    _label = [label copy];
    void *iosurface = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_NOW);
    vpSurfaceGetID = iosurface ? dlsym(iosurface, "IOSurfaceGetID") : NULL;
    if (!vpSurfaceGetID) return nil;
    return [self resolveDisplay:display] ? self : nil;
}

- (void)log:(NSString *)line {
    vpFoldDisplayLog([NSString stringWithFormat:@"%@ pages: %@", _label, line]);
}

- (BOOL)resolveDisplay:(id)display {
    Ivar implIvar = class_getInstanceVariable(objc_getClass("CAWindowServerDisplay"), "_impl");
    const char *implType = implIvar ? ivar_getTypeEncoding(implIvar) : "missing";
    static const char serverAfterMutex[] = "^{CAWindowServerDisplayImpl={Mutex={_opaque_pthread_mutex_t=q[56c]}}^{Server}";
    if (strncmp(implType, serverAfterMutex, sizeof(serverAfterMutex) - 1) != 0) {
        [self log:[NSString stringWithFormat:@"impl layout unavailable (%.120s)", implType]];
        return NO;
    }
    Method acquire = class_getInstanceMethod(
        objc_getClass("CAWindowServerDisplay"),
        sel_registerName("acquireFrozenSurface")
    );
    if (!acquire || strcmp(method_getTypeEncoding(acquire), "^{__IOSurface=}16@0:8") != 0) {
        [self log:@"acquireFrozenSurface unavailable"];
        return NO;
    }
    const uint32_t *code = vpCode((void *)method_getImplementation(acquire));
    unsigned server = 32, lockOffset = 0, displayOffset = 0;
    for (int index = 0; index < 32 && !displayOffset; index++) {
        unsigned rt, rn, value;
        if (server == 32 && vpLoad64(code[index], &rt, &rn, &value) && value == sizeof(pthread_mutex_t))
            server = rt;
        else if (server != 32 && !lockOffset && vpAdd64(code[index], &rt, &rn, &value) && rt == 0 && rn == server)
            lockOffset = value;
        else if (server != 32 && lockOffset && vpLoad64(code[index], &rt, &rn, &value) && rt == 0 && rn == server)
            displayOffset = value;
    }
    if (!displayOffset) {
        [self log:@"server path not found in acquireFrozenSurface"];
        return NO;
    }
    uint8_t *impl = *(uint8_t **)((uint8_t *)(__bridge void *)display + ivar_getOffset(implIvar));
    uint8_t *serverObject = impl ? *(uint8_t **)(impl + sizeof(pthread_mutex_t)) : NULL;
    void *cppDisplay = serverObject ? *(void **)(serverObject + displayOffset) : NULL;
    if (!cppDisplay || !vpInQuartzCore(vpVirtualTable(cppDisplay))) {
        [self log:@"display object unavailable"];
        return NO;
    }
    void **table = vpVirtualTable(cppDisplay);
    int matches = 0, found = -1, slot = 0;
    for (; slot < 512 && vpVirtualSlot(table, slot); slot++)
        if (vpDisplayedSurfaceBody(vpCode(table[slot]))) { found = slot; matches++; }
    if (matches != 1) {
        [self log:[NSString stringWithFormat:@"%d displayed-surface functions in %d slots", matches, slot]];
        return NO;
    }
    _implLock = (pthread_mutex_t *)impl;
    _serverLock = (pthread_mutex_t *)(serverObject + lockOffset);
    _display = cppDisplay;
    _displayedSurface = vpCallable(vpCode(table[found]));
    [self log:[NSString stringWithFormat:@"display at server +0x%x, lock +0x%x, displayed surface slot %d",
        displayOffset, lockOffset, found]];
    return YES;
}

// Under both locks, with the first page the display shows.
- (BOOL)resolveSurfaceGetter:(void *)surface {
    void **table = vpVirtualTable(surface);
    int pairs = 0, objectSlot = -1, identifierSlot = -1;
    for (int slot = 0; slot < 256 && vpVirtualSlot(table, slot); slot++) {
        unsigned objectOffset, identifierOffset;
        if (!vpGetter(vpCode(table[slot]), YES, &objectOffset)) continue;
        for (int other = 0; other < 256 && vpVirtualSlot(table, other); other++)
            if (vpGetter(vpCode(table[other]), NO, &identifierOffset) && identifierOffset == objectOffset + 8) {
                objectSlot = slot;
                identifierSlot = other;
                pairs++;
            }
    }
    if (pairs != 1) {
        [self log:[NSString stringWithFormat:@"%d surface getter pairs", pairs]];
        return NO;
    }
    VPSurfaceRef (*object)(void *) = vpCallable(vpCode(table[objectSlot]));
    uint32_t (*identifier)(void *) = vpCallable(vpCode(table[identifierSlot]));
    VPSurfaceRef iosurface = object(surface);
    if (!iosurface || vpSurfaceGetID(iosurface) != identifier(surface)) {
        [self log:@"surface getters disagree"];
        return NO;
    }
    _surfaceIOSurface = object;
    [self log:[NSString stringWithFormat:@"surface getters at slots %d and %d", objectSlot, identifierSlot]];
    return YES;
}

// The page the display last finished, retained; NULL before its first.
- (VPSurfaceRef)copyShownPage {
    pthread_mutex_lock(_implLock);
    pthread_mutex_lock(_serverLock);
    void *surface = _displayedSurface(_display, false);
    if (surface && !_surfaceIOSurface && !_unreadable) _unreadable = ![self resolveSurfaceGetter:surface];
    VPSurfaceRef page = surface && _surfaceIOSurface ? _surfaceIOSurface(surface) : NULL;
    if (page) CFRetain(page);
    pthread_mutex_unlock(_serverLock);
    pthread_mutex_unlock(_implLock);
    return page;
}

@end

// MARK: - the context another process shows

// What the context shows of a page: the part `crop`, in the page's pixels,
// turned clockwise by quarter turns and as large as fits the context.
typedef struct {
    VPSurfaceRef page;
    CGSize pageSize;
    CGRect crop;
    unsigned turns;
} VPPicture;

// How often the pages are looked at. The full rate is for a display that is
// drawing; one that has not drawn for a while is looked at less often, so
// backboardd does not take the render server's mutex for nothing.
typedef struct { uint64_t interval, leeway; } VPCadence;
static const VPCadence vpSlowCadence = {NSEC_PER_SEC / 30, 4 * NSEC_PER_MSEC};
static const VPCadence vpIdleCadence = {50 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC};
static const VPCadence vpDarkCadence = {250 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC};
// Until the next wake.
static const VPCadence vpNoCadence = {DISPATCH_TIME_FOREVER, 0};

// notifyd forgets a state with the last registration of its name, so the token stays.
static int vpStateToken(const char *name) {
    int token = NOTIFY_TOKEN_INVALID;
    if (name) notify_register_check(name, &token);
    return token;
}

@interface VPhoneSharedPicture : NSObject
/// `contextState` gets the context's id. With a `layerState`, which gets its
/// layer's render id, the picture is a monitor's: it has black around it, and
/// nothing is looked at or published while the monitor is not connected.
- (instancetype)initWithSize:(CGSize)size label:(NSString *)label contextState:(const char *)contextState
                  layerState:(const char *)layerState fullRate:(uint64_t)fullRate;
/// Both blocks run on the picture's own queue. `next` hands over its page
/// retained; `stopped` says there will never be one.
- (void)startWhileActive:(BOOL (^)(void))active next:(VPPicture (^)(BOOL *stopped))next;
- (void)wake;
@end

@implementation VPhoneSharedPicture {
    NSString *_label;
    CGSize _size;
    const char *_contextState, *_layerState;
    int _contextToken, _layerToken;
    BOOL (^_active)(void);
    VPPicture (^_next)(BOOL *);

    id _context, _root, _image;
    uint64_t _layerId;
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    VPPicture _shown;
    BOOL _published;
    VPCadence _full;
    uint64_t _interval;
    unsigned _idleTicks;
}

- (void)log:(NSString *)line {
    vpFoldDisplayLog([NSString stringWithFormat:@"%@ pages: %@", _label, line]);
}

// From the main queue once the render server runs, never from its display
// detection: the context is a client of that server.
- (instancetype)initWithSize:(CGSize)size label:(NSString *)label contextState:(const char *)contextState
                  layerState:(const char *)layerState fullRate:(uint64_t)fullRate {
    if (!(self = [super init])) return nil;
    _size = size;
    _label = [label copy];
    _contextState = contextState;
    _layerState = layerState;
    _contextToken = vpStateToken(contextState);
    _layerToken = vpStateToken(layerState);
    _full = (VPCadence){NSEC_PER_SEC / fullRate, NSEC_PER_SEC / fullRate / 10};
    // notifyd keeps the state of a backboardd that is gone.
    [self publish:NO];
    Method create = class_getClassMethod(objc_getClass("CAContext"), sel_registerName("remoteContextWithOptions:"));
    uint64_t (*renderId)(id) = dlsym(RTLD_DEFAULT, "CALayerGetRenderId");
    if (!create || strcmp(method_getTypeEncoding(create), "@24@0:8@16") != 0 || (layerState && !renderId)) {
        [self log:@"context ABI unavailable"];
        return nil;
    }
    // Hosted only: never drawn on a display by itself, never hit-tested.
    CFStringRef *displayable = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
    CFStringRef *ignoresHitTest = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    if (displayable) options[(__bridge NSString *)*displayable] = @NO;
    if (ignoresHitTest) options[(__bridge NSString *)*ignoresHitTest] = @YES;
    _context = ((id (*)(id, SEL, id))objc_msgSend)(
        objc_getClass("CAContext"), sel_registerName("remoteContextWithOptions:"), options
    );
    // In the display's pixels; whoever hosts it scales and turns them.
    _root = [objc_getClass("CALayer") new];
    ((void (*)(id, SEL, CGRect))objc_msgSend)(_root, sel_registerName("setFrame:"), (CGRect){CGPointZero, size});
    _image = _root;
    if (layerState) {
        _image = [objc_getClass("CALayer") new];
        ((void (*)(id, SEL, id))objc_msgSend)(_root, sel_registerName("addSublayer:"), _image);
        CGColorRef black = CGColorCreateSRGB(0, 0, 0, 1);
        ((void (*)(id, SEL, CGColorRef))objc_msgSend)(_root, sel_registerName("setBackgroundColor:"), black);
        CGColorRelease(black);
        _layerId = renderId(_root);
    }
    ((void (*)(id, SEL, id))objc_msgSend)(_context, sel_registerName("setLayer:"), _root);
    [self log:[NSString stringWithFormat:@"sharing {%.0f, %.0f}, %lu context options",
        size.width, size.height, (unsigned long)options.count]];
    NSString *queue = [@"com.vphone.folddisplay.pages." stringByAppendingString:label];
    _queue = dispatch_queue_create(queue.UTF8String, DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)startWhileActive:(BOOL (^)(void))active next:(VPPicture (^)(BOOL *))next {
    _active = [active copy];
    _next = [next copy];
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    _interval = _full.interval;
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, _full.interval, _full.leeway);
    dispatch_source_set_event_handler(_timer, ^{ [self showNewest]; });
    dispatch_resume(_timer);
}

- (void)setCadence:(VPCadence)cadence {
    if (_interval == cadence.interval) return;
    _interval = cadence.interval;
    dispatch_time_t next = cadence.interval == DISPATCH_TIME_FOREVER
        ? DISPATCH_TIME_FOREVER
        : dispatch_time(DISPATCH_TIME_NOW, (int64_t)cadence.interval);
    dispatch_source_set_timer(_timer, next, cadence.interval, cadence.leeway);
}

- (void)wake {
    dispatch_async(_queue, ^{
        self->_idleTicks = 0;
        [self setCadence:self->_full];
        [self showNewest];
    });
}

- (void)publish:(BOOL)published {
    _published = published;
    uint32_t contextId = published
        ? ((uint32_t (*)(id, SEL))objc_msgSend)(_context, sel_registerName("contextId"))
        : 0;
    if (_layerState) notify_set_state(_layerToken, published ? _layerId : 0);
    notify_set_state(_contextToken, contextId);
    notify_post(_contextState);
    if (published) [self log:[NSString stringWithFormat:@"context %u published", contextId]];
}

- (void)place:(VPPicture)picture {
    CGRect crop = picture.crop;
    CGSize upright = picture.turns % 2 ? CGSizeMake(crop.size.height, crop.size.width) : crop.size;
    CGFloat scale = MIN(_size.width / upright.width, _size.height / upright.height);
    ((void (*)(id, SEL, CGRect))objc_msgSend)(_image, sel_registerName("setBounds:"), (CGRect){CGPointZero, crop.size});
    ((void (*)(id, SEL, CGPoint))objc_msgSend)(
        _image, sel_registerName("setPosition:"), CGPointMake(_size.width / 2, _size.height / 2)
    );
    ((void (*)(id, SEL, CGRect))objc_msgSend)(_image, sel_registerName("setContentsRect:"), CGRectMake(
        crop.origin.x / picture.pageSize.width, crop.origin.y / picture.pageSize.height,
        crop.size.width / picture.pageSize.width, crop.size.height / picture.pageSize.height
    ));
    ((void (*)(id, SEL, CGAffineTransform))objc_msgSend)(_image, sel_registerName("setAffineTransform:"),
        CGAffineTransformScale(CGAffineTransformMakeRotation(picture.turns * M_PI_2), scale, scale));
}

// Takes over the picture's page.
- (void)show:(VPPicture)picture {
    Class transaction = objc_getClass("CATransaction");
    ((void (*)(id, SEL))objc_msgSend)(transaction, sel_registerName("begin"));
    ((void (*)(id, SEL, BOOL))objc_msgSend)(transaction, sel_registerName("setDisableActions:"), YES);
    if (_image != _root && picture.page && ![self isPlacedAs:picture]) [self place:picture];
    ((void (*)(id, SEL, id))objc_msgSend)(_image, sel_registerName("setContents:"), (__bridge id)picture.page);
    ((void (*)(id, SEL))objc_msgSend)(transaction, sel_registerName("commit"));
    if (_shown.page) CFRelease(_shown.page);
    _shown = picture;
}

- (BOOL)isPlacedAs:(VPPicture)picture {
    return picture.turns == _shown.turns && CGRectEqualToRect(picture.crop, _shown.crop) &&
        CGSizeEqualToSize(picture.pageSize, _shown.pageSize);
}

- (void)showNewest {
    if (!_active()) {
        _idleTicks = 0;
        [self setCadence:_layerState ? vpNoCadence : vpDarkCadence];
        // The panel goes on with its last page, a monitor is gone.
        if (_layerState && _published) {
            [self publish:NO];
            [self show:(VPPicture){0}];
        }
        return;
    }
    BOOL stopped = NO;
    VPPicture picture = _next(&stopped);
    if (stopped) {
        if (picture.page) CFRelease(picture.page);
        dispatch_source_cancel(_timer);
        if (_published) [self publish:NO];
        return;
    }
    if (!picture.page || (picture.page == _shown.page && [self isPlacedAs:picture])) {
        if (picture.page) CFRelease(picture.page);
        if (_idleTicks < 240) _idleTicks++;
        if (_idleTicks >= 120) [self setCadence:vpIdleCadence];
        else if (_idleTicks >= 60) [self setCadence:vpSlowCadence];
        return;
    }
    _idleTicks = 0;
    [self setCadence:_full];
    [self show:picture];
    if (!_published) [self publish:YES];
}
@end

// MARK: - the inner display, for the shared panel

static id vpInnerDisplay;
static VPhoneDisplayPages *vpInnerPages;
static VPhoneSharedPicture *vpInnerPicture;

static CGSize vpDisplaySize(id display) {
    return ((CGRect (*)(id, SEL))objc_msgSend)(display, sel_registerName("bounds")).size;
}

void vpShareInnerDisplayPages(id display) {
    vpInnerDisplay = display;
    VPhoneSharedPicture *picture = [[VPhoneSharedPicture alloc] initWithSize:vpDisplaySize(display) label:@"inner"
        contextState:vpInnerPagesNotification layerState:NULL fullRate:120];
    vpInnerPages = [[VPhoneDisplayPages alloc] initWithDisplay:display label:@"inner"];
    if (!vpInnerPages || !picture) return;
    vpInnerPicture = picture;
    [picture startWhileActive:^{ return vpInnerPanelIsActive(); } next:^(BOOL *stopped) {
        VPPicture next = {.page = [vpInnerPages copyShownPage]};
        *stopped = vpInnerPages.unreadable;
        return next;
    }];
    static int token;
    notify_register_dispatch(vpPanelDarkNotification, &token, dispatch_get_main_queue(), ^(int unused) {
        [vpInnerPicture wake];
    });
}

void vpInnerPagesWake(void) {
    [vpInnerPicture wake];
}

// MARK: - an external display, for the Mac

static CGRect vpCenteredFit(CGSize content, CGSize space) {
    CGFloat scale = MIN(space.width / content.width, space.height / content.height);
    CGSize size = CGSizeMake(content.width * scale, content.height * scale);
    return CGRectMake((space.width - size.width) / 2, (space.height - size.height) / 2, size.width, size.height);
}

// How many quarters the interface on a display is turned, which backboardd
// keeps with the render server's display. CADisplay calls them rot0 to rot270.
static unsigned vpInterfaceTurns(id display) {
    NSArray *turns = @[@"portrait", @"landscapeLeft", @"portraitUpsideDown", @"landscapeRight"];
    NSUInteger found = [turns indexOfObject:vpReadObject(display, "orientation") ?: @""];
    return found == NSNotFound ? 0 : (unsigned)found;
}

// iOS decides what the display shows: its own contexts, which are an app's
// scene, or a mirror of the display that is lit, its clone master.
//
// The render server mirrors into the pages of a virtual display as a plain
// copy, scaled to fit the middle. It does not turn the picture with the
// interface, which a hardware display or an AirPlay receiver does afterwards,
// and it does not clear what was around it before. So the mirror is put
// together here: from the inner display's own pages, which are larger, or from
// the middle of this display's page for the cover.
static VPPicture vpExternalPicture(id display, VPhoneDisplayPages *pages, CGSize size, BOOL *stopped) {
    id master = vpReadObject(display, "cloneMaster");
    VPPicture picture = {.pageSize = size, .crop = {CGPointZero, size}};
    if (master) picture.turns = vpInterfaceTurns(master);
    if (master && master == vpInnerDisplay && vpInnerPages && !vpInnerPages.unreadable) {
        picture.pageSize = vpDisplaySize(master);
        picture.crop = (CGRect){CGPointZero, picture.pageSize};
        picture.page = [vpInnerPages copyShownPage];
        if (picture.page) return picture;
        picture.pageSize = size;
    }
    if (master) picture.crop = vpCenteredFit(vpDisplaySize(master), size);
    picture.page = [pages copyShownPage];
    *stopped = pages.unreadable;
    return picture;
}

static VPhoneSharedPicture *vpShareExternalDisplay(id display, NSString *label, const char *contextState,
                                                   const char *layerState, BOOL (^connected)(id)) {
    if (!display) return nil;
    CGSize size = vpDisplaySize(display);
    VPhoneSharedPicture *picture = [[VPhoneSharedPicture alloc] initWithSize:size label:label
        contextState:contextState layerState:layerState fullRate:60];
    VPhoneDisplayPages *pages = [[VPhoneDisplayPages alloc] initWithDisplay:display label:label];
    if (!picture || !pages) return nil;
    [picture startWhileActive:^{ return connected(display); } next:^(BOOL *stopped) {
        return vpExternalPicture(display, pages, size, stopped);
    }];
    return picture;
}

static VPhoneSharedPicture *vpExternal1080Picture, *vpExternal4KPicture;

void vpShareExternalDisplayPages(id display1080, id display4K, BOOL (^connected)(id display)) {
    vpExternal1080Picture = vpShareExternalDisplay(display1080, @"external 1080p",
        "com.vphone.external-display.1080p.context", "com.vphone.external-display.1080p.layer", connected);
    vpExternal4KPicture = vpShareExternalDisplay(display4K, @"external 4K",
        "com.vphone.external-display.4K.context", "com.vphone.external-display.4K.layer", connected);
}

void vpExternalPagesWake(void) {
    [vpExternal1080Picture wake];
    [vpExternal4KPicture wake];
}
