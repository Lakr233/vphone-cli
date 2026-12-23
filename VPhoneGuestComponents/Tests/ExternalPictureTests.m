// What the Mac is shown of the Duo's external display: an app's scene as it is,
// a mirror upright and with black around it. The component's code runs against
// stand-ins for the window server's displays, and Core Animation draws its
// layers. The pages come from a stand-in reader: the real one follows
// QuartzCore's instructions, which only the guest has.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#undef NDEBUG
#include "../FoldDisplay/FoldDisplayPages.m"

static BOOL innerPanelIsActive = YES;
BOOL vpInnerPanelIsActive(void) { return innerPanelIsActive; }

@interface FixtureDisplay : NSObject
@property CGRect bounds;
@property NSString *orientation;
@property FixtureDisplay *cloneMaster;
@end
@implementation FixtureDisplay
@end

@interface FixturePages : VPhoneDisplayPages
@property id image;
@end
@implementation FixturePages
- (VPSurfaceRef)copyShownPage { return (__bridge_retained void *)self.image; }
@end

// MARK: - pictures

enum { red, green, blue, white, black, grey, colors };
static const uint8_t components[colors][3] = {{255, 0, 0}, {0, 255, 0}, {0, 0, 255}, {255, 255, 255}, {0, 0, 0}, {90, 90, 90}};

static CGContextRef canvas(CGSize size) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        NULL, size.width, size.height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast
    );
    CGColorSpaceRelease(space);
    // The guest's coordinates: the origin is at the top.
    CGContextTranslateCTM(context, 0, size.height);
    CGContextScaleCTM(context, 1, -1);
    return context;
}
static void fill(CGContextRef context, CGRect rect, int color) {
    const uint8_t *c = components[color];
    CGContextSetRGBFillColor(context, c[0] / 255.0, c[1] / 255.0, c[2] / 255.0, 1);
    CGContextFillRect(context, rect);
}
// Red, green, blue and white from the top left, clockwise, in the middle of a
// page whose rest is left over from an earlier picture.
static id page(CGSize size, CGRect picture) {
    CGContextRef context = canvas(size);
    fill(context, (CGRect){CGPointZero, size}, grey);
    CGFloat w = picture.size.width / 2, h = picture.size.height / 2, x = picture.origin.x, y = picture.origin.y;
    fill(context, CGRectMake(x, y, w, h), red);
    fill(context, CGRectMake(x + w, y, w, h), green);
    fill(context, CGRectMake(x + w, y + h, w, h), blue);
    fill(context, CGRectMake(x, y + h, w, h), white);
    id image = CFBridgingRelease(CGBitmapContextCreateImage(context));
    CGContextRelease(context);
    return image;
}
static int colorAt(CGContextRef context, CGFloat x, CGFloat y) {
    const uint8_t *pixel = (uint8_t *)CGBitmapContextGetData(context) +
        (size_t)y * CGBitmapContextGetBytesPerRow(context) + (size_t)x * 4;
    for (int color = 0; color < colors; color++)
        if (abs(pixel[0] - components[color][0]) < 12 && abs(pixel[1] - components[color][1]) < 12 &&
            abs(pixel[2] - components[color][2]) < 12) return color;
    return -1;
}

typedef struct { int topLeft, topRight, bottomRight, bottomLeft, left, right; } Shown;

// Draws the picture with the component's layers and names the colors in the
// corners of the part that shows it, `width` wide, and next to that part.
static Shown show(VPPicture picture, CGSize size, CGFloat width) {
    VPhoneSharedPicture *shared = [VPhoneSharedPicture alloc];
    CALayer *root = [CALayer new], *image = [CALayer new];
    root.frame = (CGRect){CGPointZero, size};
    root.geometryFlipped = YES;
    root.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    [root addSublayer:image];
    [shared setValue:root forKey:@"_root"];
    [shared setValue:image forKey:@"_image"];
    [shared setValue:[NSValue valueWithSize:size] forKey:@"_size"];
    [shared show:picture];
    CGContextRef context = canvas(size);
    [root renderInContext:context];
    CGFloat left = (size.width - width) / 2, right = left + width, inset = 40;
    Shown shown = {
        colorAt(context, left + inset, inset), colorAt(context, right - inset, inset),
        colorAt(context, right - inset, size.height - inset), colorAt(context, left + inset, size.height - inset),
        left > inset ? colorAt(context, left - inset, size.height / 2) : black,
        left > inset ? colorAt(context, right + inset, size.height / 2) : black,
    };
    CGContextRelease(context);
    return shown;
}
static BOOL same(Shown a, Shown b) { return memcmp(&a, &b, sizeof(a)) == 0; }

static FixtureDisplay *display(CGFloat width, CGFloat height, NSString *orientation) {
    FixtureDisplay *display = [FixtureDisplay new];
    display.bounds = CGRectMake(0, 0, width, height);
    display.orientation = orientation;
    return display;
}

int main(void) {
    @autoreleasepool {
        CGSize hd = {1920, 1080}, uhd = {3840, 2160};
        CGSize sizes[] = {hd, uhd};
        for (int index = 0; index < 2; index++) {
            CGSize size = sizes[index];
            FixtureDisplay *external = display(size.width, size.height, @"portrait");
            FixtureDisplay *cover = display(1398, 2034, @"portrait"), *inner = display(2007, 2853, @"landscapeLeft");
            FixturePages *pages = [FixturePages alloc], *innerPages = [FixturePages alloc];
            vpInnerDisplay = inner;
            vpInnerPages = innerPages;
            innerPages.image = page(inner.bounds.size, inner.bounds);
            BOOL stopped = NO;

            pages.image = page(size, external.bounds);
            Shown scene = show(vpExternalPicture(external, pages, size, &stopped), size, size.width);
            assert(same(scene, (Shown){red, green, blue, white, black, black}) && "an app's scene fills the monitor");

            // The render server's mirror of the cover, in the middle of a page
            // that still has an app's scene around it.
            CGFloat height = size.height, coverWidth = height * 1398 / 2034;
            pages.image = page(size, CGRectMake((size.width - coverWidth) / 2, 0, coverWidth, height));
            external.cloneMaster = cover;
            Shown mirror = show(vpExternalPicture(external, pages, size, &stopped), size, coverWidth);
            assert(same(mirror, (Shown){red, green, blue, white, black, black}) && "nothing old beside the mirror");
            CGFloat turnedWidth = height * 2034 / 1398;
            cover.orientation = @"landscapeLeft";
            mirror = show(vpExternalPicture(external, pages, size, &stopped), size, turnedWidth);
            assert(same(mirror, (Shown){white, red, green, blue, black, black}) && "turned with the interface, clockwise");
            cover.orientation = @"landscapeRight";
            mirror = show(vpExternalPicture(external, pages, size, &stopped), size, turnedWidth);
            assert(same(mirror, (Shown){green, blue, white, red, black, black}));

            // Open, iOS mirrors the inner display, whose own pages are read.
            external.cloneMaster = inner;
            VPPicture open = vpExternalPicture(external, pages, size, &stopped);
            assert(CGSizeEqualToSize(open.pageSize, inner.bounds.size) && "the inner display's own page, not its copy");
            mirror = show(open, size, height * 2853 / 2007);
            assert(same(mirror, (Shown){white, red, green, blue, black, black}));
            inner.orientation = @"portraitUpsideDown";
            mirror = show(vpExternalPicture(external, pages, size, &stopped), size, height * 2007 / 2853);
            assert(same(mirror, (Shown){blue, white, red, green, black, black}));
            assert(!stopped);
        }
        puts("external picture: passed");
    }
    return 0;
}
