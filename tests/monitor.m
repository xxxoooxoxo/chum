// Checks that Chum takes over a resize only when someone holds an edge. macOS starts one as well when
// it fits a dragged window to another monitor. Also checks which swipes carry the window, and that they
// can take it to a monitor above. It moves no real window or pointer and needs no second monitor.
#include "../mac.m"

static int g_sizes;
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    (void)host; (void)kind; (void)mods; (void)b;
    g_sizes += a == HOTKEY_SPREAD ? 1 : a == HOTKEY_PINCHED ? -1 : 0;
    return 0;
}
void chum_install_drops(NSWindow *w, uint64_t host) { (void)w; (void)host; }
BOOL chum_paste_has_file(NSPasteboard *board) { (void)board; return NO; }

// Stand-ins for the mouse: the left button is down, no keys are held, and `g_now` is the event.
static NSEvent *g_now;
static int g_ups, g_failed;
static NSUInteger button_down(id s, SEL c) { (void)s; (void)c; return 1; }
static NSEventModifierFlags no_keys(id s, SEL c) { (void)s; (void)c; return 0; }
static NSEvent *current(id s, SEL c) { (void)s; (void)c; return g_now; }
static void post(id s, SEL c, NSEvent *e, BOOL first) { (void)s; (void)c; (void)first; g_ups += e.type == NSEventTypeLeftMouseUp; }

static void check(const char *what, NSWindow *w, NSEvent *e, BOOL takes) {
    g_now = e; g_edges = 0; g_ups = 0;
    g_grab = NSMakePoint(NSMaxX(w.frame) - 1, NSMidY(w.frame));
    NSString *why = nil;
    @try { [NSNotificationCenter.defaultCenter postNotificationName:NSWindowWillStartLiveResizeNotification object:w]; }
    @catch (NSException *x) { why = x.reason; }
    BOOL ok = !why && (g_edges == EDGE_RIGHT) == takes && g_ups == takes;
    g_failed += !ok;
    printf("%s %s%s%s\n", ok ? "PASS" : "FAIL", what, why ? ": " : "", why.UTF8String ?: "");
}

// A MacBook with a wider monitor above it, and a pointer that only exists here.
@interface Monitor : NSObject
@property(nonatomic) NSRect frame, visibleFrame;
@end
@implementation Monitor
@end
// A window that goes where it's put, without asking macOS, which doesn't know these monitors.
static NSRect g_at;
@interface Loose : NSWindow
@end
@implementation Loose
- (NSRect)frame { return g_at; }
- (void)setFrameTopLeftPoint:(NSPoint)p { g_at.origin = NSMakePoint(p.x, p.y - NSHeight(g_at)); }
@end
static NSArray *g_monitors;
static NSPoint g_pointer;
static NSArray *monitors(id s, SEL c) { (void)s; (void)c; return g_monitors; }
static NSPoint pointer(id s, SEL c) { (void)s; (void)c; return g_pointer; }
CGError CGWarpMouseCursorPosition(CGPoint p) { g_pointer = NSMakePoint(p.x, 1117 - p.y); return kCGErrorSuccess; }

static Monitor *monitor(NSRect all, CGFloat menu) {
    Monitor *m = [Monitor new];
    m.frame = all;
    m.visibleFrame = NSMakeRect(NSMinX(all), NSMinY(all), NSWidth(all), NSHeight(all) - menu);
    return m;
}

@interface Touch : NSObject
@property(nonatomic) NSEventType type;
@property(nonatomic) NSEventPhase phase, momentumPhase;
@property(nonatomic) NSEventModifierFlags modifierFlags;
@property(nonatomic) NSWindow *window;
@property(nonatomic) NSPoint locationInWindow;
@property(nonatomic) CGFloat scrollingDeltaX, scrollingDeltaY, magnification;
@property(nonatomic, getter=isDirectionInvertedFromDevice) BOOL directionInvertedFromDevice;
@end
@implementation Touch
@end

static BOOL touch(NSWindow *w, NSEventPhase phase, NSEventPhase glide, NSEventModifierFlags keys, CGFloat x, CGFloat y, CGFloat spread) {
    Touch *t = [Touch new];
    t.type = spread != 0 ? NSEventTypeMagnify : NSEventTypeScrollWheel;
    t.phase = phase; t.momentumPhase = glide; t.modifierFlags = keys; t.window = w;
    t.locationInWindow = NSMakePoint(g_pointer.x - NSMinX(w.frame), g_pointer.y - NSMinY(w.frame));
    t.scrollingDeltaX = x; t.scrollingDeltaY = y; t.magnification = spread; t.directionInvertedFromDevice = YES;
    return took_touch((NSEvent *)(id)t);
}

// Starts a swipe `down` points below the window's top edge and moves it by `x`, `y`. Says whether it was taken.
static BOOL swipe(NSWindow *w, CGFloat down, NSEventModifierFlags keys, CGFloat x, CGFloat y) {
    g_pointer = NSMakePoint(NSMinX(w.frame) + 200, NSMaxY(w.frame) - down);
    (void)touch(w, NSEventPhaseBegan, 0, keys, 0, 0, 0);
    BOOL took = YES;
    for (int i = 0; i < 20; i++) took &= touch(w, NSEventPhaseChanged, 0, keys, x / 20, y / 20, 0);
    (void)touch(w, NSEventPhaseEnded, 0, keys, 0, 0, 0);
    return took;
}

static void expect(const char *what, BOOL ok) {
    g_failed += !ok;
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
}

static void check_swipes(NSWindow *w) {
    object_setClass(w, Loose.class);
    method_setImplementation(class_getInstanceMethod(object_getClass(NSScreen.class), @selector(screens)), (IMP)monitors);
    method_setImplementation(class_getInstanceMethod(object_getClass(NSEvent.class), @selector(mouseLocation)), (IMP)pointer);
    Monitor *book = monitor(NSMakeRect(0, 0, 1728, 1117), 37), *above = monitor(NSMakeRect(-400, 1117, 2560, 1080), 30);
    NSUInteger opt = NSEventModifierFlagOption;
    g_monitors = @[book];
    g_at = NSMakeRect(500, 400, 500, 428);
    NSRect a = w.frame;
    chum_mac_scrolls(1);
    expect("a swipe over a long note is left to scroll it", !swipe(w, 200, 0, 0, 60) && NSEqualRects(w.frame, a));
    expect("even one that leans sideways", !swipe(w, 200, 0, 60, 50) && NSEqualRects(w.frame, a));
    (void)swipe(w, 200, 0, 100, 0);
    expect("one that starts sideways carries the window", NSMinX(w.frame) - NSMinX(a) >= 90);
    (void)touch(w, NSEventPhaseBegan, 0, 0, 0, 0, 0);
    for (int i = 0; i < 4; i++) (void)touch(w, NSEventPhaseChanged, 0, 0, 5, 0, 0);
    a = w.frame;
    expect("and then goes any way", touch(w, NSEventPhaseChanged, 0, 0, 0, 30, 0) && NSMinY(w.frame) == NSMinY(a) - 30);
    [w setFrameTopLeftPoint:NSMakePoint(500, 828)];
    a = w.frame;
    chum_mac_scrolls(0);
    expect("with nothing to scroll, any swipe does", swipe(w, 200, 0, 0, 60) && NSEqualRects(w.frame, NSOffsetRect(a, 0, -60)));
    [w setFrameTopLeftPoint:NSMakePoint(500, 828)];
    a = w.frame;
    chum_mac_scrolls(1);
    expect("a mouse wheel scrolls, even with Option", !touch(w, 0, 0, opt, 0, 40, 0) && NSEqualRects(w.frame, a));
    expect("one on the top bar carries the window", swipe(w, 15, 0, 60, 40) && NSEqualRects(w.frame, NSOffsetRect(a, 60, -40)));
    a = w.frame;
    expect("the glide after it goes nowhere", touch(w, 0, NSEventPhaseChanged, 0, 30, 30, 0) && NSEqualRects(w.frame, a));
    expect("with no monitor above, it stops under the menu bar", swipe(w, 200, opt, 0, -2000) && NSMaxY(w.frame) == 1080);
    (void)touch(w, NSEventPhaseChanged, 0, opt, 0, 25, 0);
    expect("and comes straight back in the same swipe", NSMaxY(w.frame) == 1055);
    g_monitors = @[book, above];
    expect("a short pull past the menu bar stays below it", swipe(w, 200, opt, 0, -120) && NSMaxY(w.frame) == 1080);
    expect("a longer one reaches the monitor above", swipe(w, 200, opt, 0, -500) && NSMinY(w.frame) >= 1117 && NSPointInRect(g_pointer, above.frame));
    expect("where the pointer still holds the same spot", NSMaxY(w.frame) - g_pointer.y == 200 && g_pointer.x - NSMinX(w.frame) == 200);
    expect("and back down again", swipe(w, 15, 0, 0, 700) && NSMaxY(w.frame) <= 1080 && NSPointInRect(g_pointer, book.frame));
    g_full = 1;
    expect("a window that fills the screen stays put", !swipe(w, 15, opt, 50, 50));
    g_full = 0;
    g_sizes = 0;
    (void)touch(w, NSEventPhaseBegan, 0, 0, 0, 0, 0.001);
    for (int i = 0; i < 10; i++) (void)touch(w, NSEventPhaseChanged, 0, 0, 0, 0, 0.031);
    expect("a pinch adds up to whole steps", g_sizes == 5);
    for (int i = 0; i < 10; i++) (void)touch(w, NSEventPhaseChanged, 0, 0, 0, 0, -0.031);
    // Turning back takes a whole step, so fingers that tremble don't make the text flicker.
    expect("and takes them back, to within one", g_sizes >= 0 && g_sizes <= 1);
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 500, 400)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:YES];
        watch_edges(w);
        Class events = object_getClass(NSEvent.class);
        method_setImplementation(class_getInstanceMethod(events, @selector(pressedMouseButtons)), (IMP)button_down);
        method_setImplementation(class_getInstanceMethod(events, @selector(modifierFlags)), (IMP)no_keys);
        method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(currentEvent)), (IMP)current);
        method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(postEvent:atStart:)), (IMP)post);
        NSEvent *(^mouse)(NSEventType) = ^(NSEventType t) {
            return [NSEvent mouseEventWithType:t location:NSMakePoint(499, 200) modifierFlags:0 timestamp:1
                windowNumber:w.windowNumber context:nil eventNumber:7 clickCount:1 pressure:1];
        };
        check("a window crossing to another monitor is left to macOS", w,
            [NSEvent otherEventWithType:NSEventTypeAppKitDefined location:NSZeroPoint modifierFlags:0 timestamp:1
                windowNumber:w.windowNumber context:nil subtype:NSEventSubtypeWindowMoved data1:0 data2:0], NO);
        check("so is a resize with no event", w, nil, NO);
        check("pressing an edge takes hold of it", w, mouse(NSEventTypeLeftMouseDown), YES);
        check("so does dragging one", w, mouse(NSEventTypeLeftMouseDragged), YES);
        check_swipes(w);
    }
    return g_failed ? 1 : 0;
}
