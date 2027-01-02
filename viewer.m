// The viewer: a window of its own for the pictures, videos and documents in a note. It grows out of
// the picture that was clicked, and opens at the size it was last given.
#import <AppKit/AppKit.h>
#import <AVKit/AVKit.h>
#import <Quartz/Quartz.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

extern CGImageRef chum_decode(NSURL *, int) CF_RETURNS_RETAINED;
static NSString *const SIZE_KEY = @"ChumViewerSize";
static const NSSize LEAST = { 360, 280 };
// How far two fingers go sideways to reach the next picture.
static const CGFloat FLICK = 50.0;

// Holds a picture at the size of the window. Pinching or a double-click goes closer.
@interface ChumStage : NSScrollView
@end
@implementation ChumStage
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    self.magnification = 1;
    self.documentView.frame = NSMakeRect(0, 0, size.width, size.height);
}
@end

// Dragging a picture moves the window.
@interface ChumPicture : NSImageView
@end
@implementation ChumPicture
- (BOOL)mouseDownCanMoveWindow { return YES; }
@end

@interface ChumViewer : NSPanel <NSWindowDelegate>
@property(nonatomic, copy) NSArray<NSURL *> *files;
@property(nonatomic) NSUInteger at;
@property(nonatomic, strong) NSView *media;
@property(nonatomic, strong) NSSegmentedControl *arrows;
@property(nonatomic, copy) void (^closed)(void);
@property(nonatomic, strong) id watch;
@property(nonatomic) NSSize given;
@property(nonatomic) BOOL opening, flicked;
@property(nonatomic) NSTimeInterval since;
@property(nonatomic) CGFloat across;
@end

static ChumViewer *viewer;

static BOOL is_video(NSURL *url) {
    return [[UTType typeWithFilenameExtension:url.pathExtension] conformsToType:UTTypeMovie];
}

static NSImage *picture(NSURL *url) {
    // Only these move, and they need every frame.
    if ([url.pathExtension.lowercaseString isEqualToString:@"gif"]) return [[NSImage alloc] initWithContentsOfURL:url];
    CGImageRef pixels = chum_decode(url, 8192);
    if (!pixels) return nil;
    NSImage *image = [[NSImage alloc] initWithCGImage:pixels size:NSZeroSize];
    CGImageRelease(pixels);
    return image;
}

@implementation ChumViewer
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)windowShouldClose:(NSWindow *)sender { (void)sender; [self dismiss]; return NO; }

- (void)clear {
    if ([self.media isKindOfClass:AVPlayerView.class]) [((AVPlayerView *)self.media).player pause];
    if ([self.media isKindOfClass:QLPreviewView.class]) [(QLPreviewView *)self.media close];
    [self.media removeFromSuperview];
    self.media = nil;
}

// Returns the shape of what it shows, or zero if that's unknown.
- (NSSize)show:(NSUInteger)i {
    [self clear];
    self.at = i;
    NSURL *url = self.files[i];
    NSRect all = self.contentView.bounds;
    NSSize shape = NSZeroSize;
    NSImage *image = is_video(url) ? nil : picture(url);
    if (is_video(url)) {
        AVPlayerView *view = [[AVPlayerView alloc] initWithFrame:all];
        view.player = [AVPlayer playerWithURL:url];
        view.controlsStyle = AVPlayerViewControlsStyleFloating;
        view.showsFullScreenToggleButton = YES;
        [view.player play];
        self.media = view;
    } else if (image) {
        ChumPicture *view = [[ChumPicture alloc] initWithFrame:all];
        view.image = image;
        view.animates = YES;
        // A tiny icon stays sharp instead of filling the window.
        shape = image.size;
        view.imageScaling = MAX(shape.width, shape.height) < 400 ? NSImageScaleProportionallyDown : NSImageScaleProportionallyUpOrDown;
        ChumStage *stage = [[ChumStage alloc] initWithFrame:all];
        stage.drawsBackground = NO;
        stage.allowsMagnification = YES;
        stage.minMagnification = 1;
        stage.maxMagnification = 8;
        stage.documentView = view;
        self.media = stage;
    } else {
        QLPreviewView *view = [[QLPreviewView alloc] initWithFrame:all style:QLPreviewViewStyleNormal];
        // `clear` closes it. Quick Look stops the app if the window does as well.
        view.shouldCloseWithWindow = NO;
        view.previewItem = url;
        self.media = view;
    }
    self.media.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.contentView addSubview:self.media];
    self.title = self.files.count > 1 ? [NSString stringWithFormat:@"%lu of %lu", i + 1, self.files.count] : url.lastPathComponent;
    [self.arrows setEnabled:i > 0 forSegment:0];
    [self.arrows setEnabled:i + 1 < self.files.count forSegment:1];
    return shape;
}

- (void)step:(NSInteger)by {
    NSInteger to = (NSInteger)self.at + by;
    if (to >= 0 && to < (NSInteger)self.files.count) (void)[self show:(NSUInteger)to];
}
- (void)arrow:(NSSegmentedControl *)sender { [self step:sender.selectedSegment == 0 ? -1 : 1]; }

- (void)dismiss {
    if (viewer != self) return;
    viewer = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self.watch];
    // A size that isn't the one it opened at is one somebody chose.
    if (!self.opening && !NSEqualSizes(self.frame.size, self.given))
        [NSUserDefaults.standardUserDefaults setObject:NSStringFromSize(self.frame.size) forKey:SIZE_KEY];
    if ([self.media isKindOfClass:AVPlayerView.class]) [((AVPlayerView *)self.media).player pause];
    // Typing goes back to the note at once, while the window fades.
    self.closed();
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = 0.12;
        self.animator.alphaValue = 0;
    } completionHandler:^{
        [self clear];
        [self close];
    }];
}

- (BOOL)takes:(NSEvent *)e {
    ChumStage *stage = [self.media isKindOfClass:ChumStage.class] ? (ChumStage *)self.media : nil;
    BOOL close_up = stage.magnification > 1.01;
    if (e.type == NSEventTypeKeyDown) {
        unsigned short key = e.keyCode;
        AVPlayer *player = [self.media isKindOfClass:AVPlayerView.class] ? ((AVPlayerView *)self.media).player : nil;
        // Space plays and pauses a video, and closes anything else. So do Escape, Return and Command-W.
        if (key == 49 && player) { if (player.rate > 0) [player pause]; else [player play]; return YES; }
        if (key == 53 || key == 49 || key == 36 || key == 76 || (key == 13 && (e.modifierFlags & NSEventModifierFlagCommand))) { [self dismiss]; return YES; }
        if (key == 123 || key == 124) { [self step:key == 123 ? -1 : 1]; return YES; }
    }
    if (e.type == NSEventTypeLeftMouseDown && e.clickCount == 2 && stage && NSPointInRect(e.locationInWindow, self.contentView.frame)) {
        // The second half of the double-click that opened it.
        if (e.timestamp - self.since < NSEvent.doubleClickInterval) return YES;
        NSPoint p = [stage.documentView convertPoint:e.locationInWindow fromView:nil];
        [stage.animator setMagnification:close_up ? 1 : 2.5 centeredAtPoint:p];
        return YES;
    }
    if (e.type == NSEventTypeScrollWheel && !close_up && self.files.count > 1) {
        // One swipe moves one picture, however long it is.
        if (e.phase == NSEventPhaseBegan) { self.across = 0; self.flicked = NO; }
        if (e.phase != NSEventPhaseNone && !self.flicked) {
            self.across += e.directionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX;
            if (fabs(self.across) >= FLICK) { self.flicked = YES; [self step:self.across < 0 ? 1 : -1]; }
        }
        return YES;
    }
    return NO;
}
- (void)sendEvent:(NSEvent *)e { if (![self takes:e]) [super sendEvent:e]; }
@end

// Where it opens: in the middle of the note's screen, at the size it was last given or a large one
// in the shape of what it shows.
static NSSize opening_size(NSSize shape, NSSize room, CGFloat bar) {
    NSSize size = NSSizeFromString([NSUserDefaults.standardUserDefaults stringForKey:SIZE_KEY] ?: @"");
    if (size.width < 1 || size.height < 1) {
        NSSize most = NSMakeSize(room.width * 0.85, room.height * 0.88 - bar);
        CGFloat fit = MIN(most.width / shape.width, most.height / shape.height);
        size = NSMakeSize(round(shape.width * fit), round(shape.height * fit) + bar);
    }
    return NSMakeSize(MIN(room.width, MAX(LEAST.width, size.width)), MIN(room.height, MAX(LEAST.height, size.height)));
}

// Shows `files[at]` over `note`. `from` is where its picture is on screen, or empty.
void chum_show_viewer(NSWindow *note, NSArray<NSURL *> *files, NSUInteger at, NSRect from, void (^closed)(void)) {
    if (viewer) { [viewer makeKeyAndOrderFront:nil]; return; }
    ChumViewer *w = [[ChumViewer alloc] initWithContentRect:NSMakeRect(0, 0, LEAST.width, LEAST.height)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    w.releasedWhenClosed = NO;
    w.hidesOnDeactivate = NO;
    w.delegate = w;
    w.accessibilityIdentifier = @"viewer";
    w.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    w.backgroundColor = [NSColor colorWithWhite:0.09 alpha:1];
    w.titlebarAppearsTransparent = YES;
    w.movableByWindowBackground = YES;
    w.animationBehavior = NSWindowAnimationBehaviorNone;
    w.contentMinSize = LEAST;
    w.level = note.level;
    w.collectionBehavior = note.collectionBehavior | NSWindowCollectionBehaviorFullScreenAuxiliary;
    for (NSNumber *b in @[@(NSWindowMiniaturizeButton), @(NSWindowZoomButton)]) [w standardWindowButton:(NSWindowButton)b.integerValue].hidden = YES;
    w.files = files;
    w.closed = closed;
    if (files.count > 1) {
        NSArray *icons = @[[NSImage imageWithSystemSymbolName:@"chevron.left" accessibilityDescription:@"Previous"],
                           [NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:@"Next"]];
        w.arrows = [NSSegmentedControl segmentedControlWithImages:icons trackingMode:NSSegmentSwitchTrackingMomentary target:w action:@selector(arrow:)];
        NSTitlebarAccessoryViewController *side = [NSTitlebarAccessoryViewController new];
        side.layoutAttribute = NSLayoutAttributeRight;
        NSSize size = w.arrows.fittingSize;
        side.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width + 10, size.height + 8)];
        w.arrows.frame = NSMakeRect(0, 4, size.width, size.height);
        [side.view addSubview:w.arrows];
        [w addTitlebarAccessoryViewController:side];
    }
    NSSize shape = [w show:at];
    if (shape.width < 1 || shape.height < 1) shape = is_video(files[at]) ? (from.size.height > 0 ? from.size : NSMakeSize(16, 9)) : NSMakeSize(4, 5);
    NSRect room = (note.screen ?: NSScreen.mainScreen).visibleFrame;
    CGFloat bar = w.frame.size.height - w.contentView.frame.size.height;
    w.given = opening_size(shape, room.size, bar);
    NSRect to = NSMakeRect(round(NSMidX(room) - w.given.width / 2), round(NSMidY(room) - w.given.height / 2), w.given.width, w.given.height);
    // Nothing grows with Reduce Motion on, or out of a picture that isn't in view.
    BOOL grows = !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion && NSIntersectsRect(from, note.frame);
    w.opening = YES;
    w.since = NSProcessInfo.processInfo.systemUptime;
    w.alphaValue = 0;
    [w setFrame:grows ? from : to display:NO];
    viewer = w;
    [w makeKeyAndOrderFront:nil];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = grows ? 0.24 : 0.12;
        c.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22 :1 :0.36 :1];
        w.animator.alphaValue = 1;
        if (grows) [w.animator setFrame:to display:YES];
    } completionHandler:^{ w.opening = NO; }];
    // Going back to the note puts the viewer away, unless it's the second half of a double-click.
    __weak ChumViewer *weak = w;
    w.watch = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification object:note queue:nil usingBlock:^(NSNotification *n) {
        (void)n;
        if (NSProcessInfo.processInfo.systemUptime - weak.since < NSEvent.doubleClickInterval) [weak makeKeyWindow];
        else [weak dismiss];
    }];
}
