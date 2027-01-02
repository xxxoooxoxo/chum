// Native import and preview boundary. The editor only ever saves relative
// Markdown links. No path from a note is used as an import source.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <copyfile.h>
#include <fcntl.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

extern uint64_t blood_ui_post_event(uint64_t, uint64_t, uint64_t, int64_t, int64_t);
extern void chum_show_viewer(NSWindow *, NSArray<NSURL *> *, NSUInteger, NSRect, void (^)(void));
extern uint64_t blood_ui_image(uint64_t, uint64_t, const uint8_t *, uint64_t, uint64_t, uint64_t);
enum { ChumHotkey = 11, ChumDrop = 3, ChumThumbnailReady = 4 };
static __weak NSWindow *editor;
static uint64_t editorHost;

// AppKit can leave a floating editor with no key window after a modal
// session ends. Restore typing only if Chum is still the active application.
static void resumeEditing(NSResponder *responder) {
    if (!NSApp.isActive || !editor.isVisible || NSApp.modalWindow) return;
    [editor makeKeyWindow];
    if (responder) [editor makeFirstResponder:responder];
}

static NSString *string(const uint8_t *p, size_t len) {
    if (!len || memchr(p, 0, len)) return nil;
    return [[NSString alloc] initWithBytes:p length:len encoding:NSUTF8StringEncoding];
}

// Keep a directory handle for the lifetime of each operation. Refuse symlink
// substitutions, devices, pipes and directories even if the note is hand-edited.
static int folder(NSString *root, BOOL create) {
    if (!root.length) return -1;
    if (create && ![NSFileManager.defaultManager createDirectoryAtPath:root
        withIntermediateDirectories:YES attributes:nil error:nil]) return -1;
    int fd = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;
    if (create) mkdirat(fd, "Attachments", 0700);
    int sub = openat(fd, "Attachments", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    close(fd);
    return sub;
}

static int regularFile(int dir, const char *path, struct stat *info) {
    if (!path) return -1;
    int fd = openat(dir, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    if (fstat(fd, info) || !S_ISREG(info->st_mode)) { close(fd); return -1; }
    return fd;
}

static int savedFile(NSString *root, NSString *name, struct stat *info) {
    if (!name.length || [name hasPrefix:@"."] || [name containsString:@"/"] ||
        [name containsString:@"\\"] || ![name isEqualToString:name.lastPathComponent]) return -1;
    int dir = folder(root, NO);
    if (dir < 0) return -1;
    int fd = regularFile(dir, name.fileSystemRepresentation, info);
    close(dir);
    return fd;
}

// Use positional reads so ImageIO can inspect metadata and downsample without
// first materializing the entire original file in memory.
static size_t readAt(void *context, void *buffer, off_t offset, size_t size) {
    ssize_t n;
    do { n = pread((int)(intptr_t)context, buffer, size, offset); } while (n < 0 && errno == EINTR);
    return n > 0 ? (size_t)n : 0;
}

static CGImageSourceRef sourceFor(int fd, off_t size) CF_RETURNS_RETAINED {
    if (size <= 0) return NULL;
    CGDataProviderDirectCallbacks cb = { .version = 0, .getBytesAtPosition = readAt };
    CGDataProviderRef provider = CGDataProviderCreateDirect((void *)(intptr_t)fd, size, &cb);
    if (!provider) return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithDataProvider(provider,
        (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
    CGDataProviderRelease(provider);
    return source;
}

static BOOL raster(CGImageSourceRef source) {
    if (!source) return NO;
    NSString *identifier = (__bridge NSString *)CGImageSourceGetType(source);
    if (!identifier) return NO;
    UTType *type = [UTType typeWithIdentifier:identifier];
    return [type conformsToType:UTTypeImage] && ![type conformsToType:UTTypeSVG] && CGImageSourceGetCount(source) > 0;
}

// A readable filename that is a single, unambiguous Markdown URL component.
// The unslugged filename is retained separately as the visible label.
static NSString *safeComponent(NSString *s, NSUInteger limit) {
    NSMutableString *result = [NSMutableString string];
    NSCharacterSet *letters = NSCharacterSet.alphanumericCharacterSet;
    NSString *normalized = s.precomposedStringWithCanonicalMapping;
    [normalized enumerateSubstringsInRange:NSMakeRange(0, normalized.length)
        options:NSStringEnumerationByComposedCharacterSequences
        usingBlock:^(NSString *part, NSRange range, NSRange enclosing, BOOL *stop) {
            (void)range; (void)enclosing;
            if ([result lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + [part lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > limit) {
                *stop = YES; return;
            }
            if ([part rangeOfCharacterFromSet:letters].location != NSNotFound ||
                [part isEqualToString:@"_"] || ([part isEqualToString:@"."] && result.length)) {
                [result appendString:part];
            } else if (result.length && ![result hasSuffix:@"-"]) {
                [result appendString:@"-"];
            }
        }];
    return [result stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@".-"]];
}

static NSString *cleanLabel(NSString *name) {
    NSCharacterSet *bad = NSCharacterSet.controlCharacterSet;
    return [[[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL putBytes(int fd, NSData *data) {
    size_t offset = 0;
    while (offset < data.length) {
        ssize_t n = write(fd, (const uint8_t *)data.bytes + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        offset += (size_t)n;
    }
    return YES;
}

// Prefer an independent copy-on-write clone. Streaming fallback preserves
// extended attributes (including quarantine), and never sets executable bits.
static BOOL stage(int dir, const char *temp, int source, NSData *data) {
    if (source >= 0 && fclonefileat(source, dir, temp, CLONE_NOOWNERCOPY) == 0) {
        if (!fchmodat(dir, temp, 0600, 0)) return YES;
        unlinkat(dir, temp, 0);
        return NO;
    }
    int fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    BOOL ok = source >= 0 ? fcopyfile(source, fd, NULL, COPYFILE_DATA | COPYFILE_XATTR) == 0 : putBytes(fd, data);
    if (close(fd)) ok = NO;
    if (!ok) unlinkat(dir, temp, 0);
    return ok;
}

// A source is either a file URL or the bytes of a pasted image. Publish the
// complete file with an exclusive rename, never overwriting another import.
static NSDictionary *storeFile(NSString *root, id item) {
    NSString *label = nil;
    NSData *data = nil;
    BOOL image = NO;
    int src = -1;
    if ([item isKindOfClass:NSURL.class] && [item isFileURL]) {
        NSURL *url = item;
        if ((url.host.length && ![url.host.lowercaseString isEqualToString:@"localhost"]) || !url.path.isAbsolutePath) return nil;
        struct stat st;
        src = regularFile(AT_FDCWD, url.fileSystemRepresentation, &st);
        if (src < 0) return nil;
        label = cleanLabel(url.lastPathComponent);
        CGImageSourceRef source = sourceFor(src, st.st_size);
        image = raster(source);
        if (source) CFRelease(source);
    } else if ([item isKindOfClass:NSData.class]) {
        data = item;
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (raster(source)) {
            UTType *type = [UTType typeWithIdentifier:(__bridge NSString *)CGImageSourceGetType(source)];
            label = [@"Pasted Image" stringByAppendingPathExtension:type.preferredFilenameExtension ?: @"img"];
            image = YES;
        }
        if (source) CFRelease(source);
        if (!image && data.length > 5 && !memcmp(data.bytes, "%PDF-", 5)) {
            label = @"Pasted Document.pdf";
        }
        if (!label) return nil;
    } else {
        return nil;
    }
    if (!label.length) label = @"Attachment";
    NSString *stem = safeComponent(label.stringByDeletingPathExtension, 150);
    if (!stem.length) stem = image ? @"Image" : @"Attachment";
    NSString *ext = safeComponent(label.pathExtension, 30);
    NSString *suffix = ext.length ? [@"." stringByAppendingString:ext] : @"";
    NSString *temp = [@".chum-" stringByAppendingString:NSUUID.UUID.UUIDString];
    int dir = folder(root, YES);
    BOOL ready = dir >= 0 && stage(dir, temp.fileSystemRepresentation, src, data);
    if (src >= 0) close(src);
    if (!ready) { if (dir >= 0) close(dir); return nil; }
    NSDictionary *result = nil;
    for (NSUInteger n = 1; n <= 10000; n++) {
        NSString *number = n == 1 ? @"" : [NSString stringWithFormat:@"-%lu", (unsigned long)n];
        NSString *name = [NSString stringWithFormat:@"%@%@%@", stem, number, suffix];
        if (!renameatx_np(dir, temp.fileSystemRepresentation, dir, name.fileSystemRepresentation, RENAME_EXCL)) {
            result = @{@"image": @(image), @"label": label, @"name": name};
            break;
        }
        if (errno != EEXIST) break;
    }
    if (!result) unlinkat(dir, temp.fileSystemRepresentation, 0);
    close(dir);
    return result;
}

// Store a single explicit file or the next file in a picker/paste/drop batch.
// Source and destination never come from Markdown. A failed item returns zero.
static NSMutableArray *batch;
// Files that another app wrote for a drop. They're in a temporary folder, and go once they're stored.
static NSMutableSet<NSURL *> *promised;
uint64_t chum_mac_store_file(const uint8_t *dir, size_t dl, const uint8_t *path, size_t pl, uint8_t *out, size_t cap) {
    @autoreleasepool {
        id item = nil;
        if (pl) {
            NSString *from = string(path, pl);
            if (!from.isAbsolutePath) return 0;
            item = [NSURL fileURLWithPath:from isDirectory:NO];
        } else if (batch.count) {
            item = batch.lastObject;
            [batch removeLastObject];
        }
        NSDictionary *saved = storeFile(string(dir, dl), item);
        if ([promised containsObject:item]) {
            [NSFileManager.defaultManager removeItemAtURL:[item URLByDeletingLastPathComponent] error:nil];
            [promised removeObject:item];
        }
        if (!saved) return 0;
        NSData *json = [NSJSONSerialization dataWithJSONObject:saved options:0 error:nil];
        if (!json.length || json.length > cap) return 0;
        memcpy(out, json.bytes, json.length);
        return json.length;
    }
}

// Accept actual file URLs and image data. Plain text (including URLs and
// paths typed or copied as strings) continues to use Blood's text paste.
static NSArray<NSPasteboardType> *dataTypes(void) {
    return @[NSPasteboardTypePNG, @"public.jpeg", @"public.heic", @"org.webmproject.webp", @"public.webp",
             @"com.compuserve.gif", @"public.avif", NSPasteboardTypeTIFF, NSPasteboardTypePDF];
}

BOOL chum_paste_has_file(NSPasteboard *board) {
    return [board availableTypeFromArray:[dataTypes() arrayByAddingObject:NSPasteboardTypeFileURL]] != nil;
}

static NSArray *readBoard(NSPasteboard *board) {
    NSMutableArray *items = [NSMutableArray array];
    for (NSPasteboardItem *entry in board.pasteboardItems) {
        if ([entry.types containsObject:NSPasteboardTypeFileURL]) {
            NSString *address = [entry stringForType:NSPasteboardTypeFileURL];
            NSURL *url = address ? [NSURL URLWithString:address] : nil;
            [items addObject:url.isFileURL ? url : NSNull.null];
        } else {
            NSPasteboardType type = [entry availableTypeFromArray:dataTypes()];
            if ([type isEqualToString:NSPasteboardTypePDF] && [entry.types containsObject:NSPasteboardTypeString]) continue;
            if (type) [items addObject:[entry dataForType:type] ?: NSNull.null];
        }
    }
    return items;
}

// Drops are copied out of the transient pasteboard before AppKit returns to
// the editor. The drop target is the parent of Blood's Metal view, so text
// clicks, selection, scrolling and IME still go to their original receiver.
@interface ChumDropTarget : NSView
@property(nonatomic, strong) CALayer *outline;
@end

@interface ChumTransfer : NSObject
@property(nonatomic, copy) NSArray *items;
@property(nonatomic) NSPoint at;
@end
@implementation ChumTransfer
@end
static NSMutableArray<ChumTransfer *> *drops;

static BOOL landed(ChumTransfer *drop) {
    if (!drop.items.count) return NO;
    [drops addObject:drop];
    if (blood_ui_post_event(editorHost, ChumHotkey, 0, ChumDrop, 0)) return YES;
    [drops removeLastObject];
    return NO;
}

// Photos and some other apps promise a file and write it only once it's dropped. Photos may offer a
// still of a video as well, so a promised video always wins.
static NSArray<NSFilePromiseReceiver *> *promises(NSPasteboard *board) {
    NSArray<NSFilePromiseReceiver *> *all = [board readObjectsForClasses:@[NSFilePromiseReceiver.class] options:nil];
    if (!chum_paste_has_file(board)) return all;
    for (NSFilePromiseReceiver *one in all)
        for (NSString *type in one.fileTypes) if ([[UTType typeWithIdentifier:type] conformsToType:UTTypeMovie]) return all;
    return @[];
}

static void receive(ChumTransfer *drop, NSArray<NSFilePromiseReceiver *> *all) {
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    dispatch_group_t group = dispatch_group_create();
    NSMutableDictionary<NSNumber *, NSURL *> *got = [NSMutableDictionary dictionary];
    [all enumerateObjectsUsingBlock:^(NSFilePromiseReceiver *one, NSUInteger i, BOOL *stop) {
        (void)stop;
        // A folder each, so two files of one name don't meet.
        NSURL *to = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[@"chum-" stringByAppendingString:NSUUID.UUID.UUIDString]] isDirectory:YES];
        if (![NSFileManager.defaultManager createDirectoryAtURL:to withIntermediateDirectories:YES attributes:nil error:nil]) return;
        dispatch_group_enter(group);
        __block BOOL done = NO;
        [one receivePromisedFilesAtDestination:to options:@{} operationQueue:queue reader:^(NSURL *url, NSError *error) {
            if (done) return;
            done = YES;
            if (!error) got[@(i)] = url;
            dispatch_group_leave(group);
        }];
    }];
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        NSMutableArray *items = [NSMutableArray array];
        for (NSUInteger i = 0; i < all.count; i++) {
            NSURL *url = got[@(i)];
            if (url) [promised addObject:url];
            [items addObject:url ?: NSNull.null];
        }
        drop.items = items;
        (void)landed(drop);
    });
}

@implementation ChumDropTarget
- (BOOL)takes:(NSPasteboard *)board {
    return chum_paste_has_file(board) || [board canReadObjectForClasses:@[NSFilePromiseReceiver.class] options:nil];
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if (!(sender.draggingSourceOperationMask & NSDragOperationCopy) || ![self takes:sender.draggingPasteboard]) return NSDragOperationNone;
    [self.outline removeFromSuperlayer];
    self.outline = [CALayer layer];
    self.outline.frame = NSInsetRect(self.bounds, 4, 4);
    self.outline.cornerRadius = 10;
    self.outline.borderWidth = 2;
    self.outline.borderColor = NSColor.controlAccentColor.CGColor;
    self.outline.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.055].CGColor;
    self.outline.zPosition = 10;
    [self.layer addSublayer:self.outline];
    return NSDragOperationCopy;
}
- (BOOL)wantsPeriodicDraggingUpdates { return NO; }
- (void)draggingExited:(id<NSDraggingInfo>)sender { (void)sender; [self.outline removeFromSuperlayer]; }
- (void)draggingEnded:(id<NSDraggingInfo>)sender { (void)sender; [self.outline removeFromSuperlayer]; }
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender { return [self takes:sender.draggingPasteboard]; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    [self.outline removeFromSuperlayer];
    ChumTransfer *drop = [ChumTransfer new];
    NSPoint p = [self convertPoint:sender.draggingLocation fromView:nil];
    drop.at = NSMakePoint(p.x, self.isFlipped ? p.y : NSHeight(self.bounds) - p.y);
    NSArray *later = promises(sender.draggingPasteboard);
    if (later.count) { receive(drop, later); return YES; }
    drop.items = readBoard(sender.draggingPasteboard);
    return landed(drop);
}
@end

void chum_install_drops(NSWindow *window, uint64_t host) {
    if (!window || [window.contentView isKindOfClass:ChumDropTarget.class]) return;
    editor = window;
    editorHost = host;
    drops = [NSMutableArray array];
    promised = [NSMutableSet set];
    NSView *old = window.contentView;
    NSResponder *responder = window.firstResponder;
    ChumDropTarget *target = [[ChumDropTarget alloc] initWithFrame:old.frame];
    target.wantsLayer = YES;
    target.autoresizingMask = old.autoresizingMask;
    NSArray<NSView *> *children = old.subviews.copy;
    window.contentView = target;
    for (NSView *v in children) {
        [v removeFromSuperview];
        [target addSubview:v];
    }
    if (responder && responder != old) [window makeFirstResponder:responder];
    NSArray *files = [dataTypes() arrayByAddingObject:NSPasteboardTypeFileURL];
    [target registerForDraggedTypes:[files arrayByAddingObjectsFromArray:NSFilePromiseReceiver.readableDraggedTypes]];
}

// Only a real registered editor can access the system clipboard or open a
// dialog. In particular, headless tests never touch the general pasteboard.
uint64_t chum_mac_collect(uint64_t host, uint32_t kind, float *point, size_t cap) {
    @autoreleasepool {
        if (!host || host != editorHost || !editor || cap < 2) return 0;
        NSArray *items = nil;
        if (kind == 0) {
            NSOpenPanel *panel = NSOpenPanel.openPanel;
            panel.title = @"Attach Images, Videos or Files";
            panel.prompt = @"Attach";
            panel.allowsMultipleSelection = YES;
            panel.canChooseDirectories = NO;
            panel.resolvesAliases = NO;
            panel.level = NSModalPanelWindowLevel;
            NSResponder *previous = editor.firstResponder;
            NSModalResponse result = [panel runModal];
            resumeEditing(previous);
            if (result != NSModalResponseOK) return 0;
            items = panel.URLs;
        } else if (kind == 1) {
            items = readBoard(NSPasteboard.generalPasteboard);
        } else if (kind == 2 && drops.count) {
            ChumTransfer *drop = drops.firstObject;
            [drops removeObjectAtIndex:0];
            point[0] = drop.at.x;
            point[1] = drop.at.y;
            items = drop.items;
        }
        batch = items.reverseObjectEnumerator.allObjects.mutableCopy;
        return batch.count;
    }
}

// A thumbnail is for display only. Never rewrite, resize or transcode an
// imported original. Apply EXIF rotation here, not in the text layout.
static CGImageRef thumbnail(CGImageSourceRef source, int most) CF_RETURNS_RETAINED {
    if (!raster(source)) return NULL;
    NSDictionary *attrs = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    uint64_t width = [attrs[(id)kCGImagePropertyPixelWidth] unsignedLongLongValue];
    uint64_t height = [attrs[(id)kCGImagePropertyPixelHeight] unsignedLongLongValue];
    if (!width || !height || width > 100000 || height > 100000 || width * height > 120000000) return NULL;
    NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                               (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                               (id)kCGImageSourceThumbnailMaxPixelSize: @(most),
                               (id)kCGImageSourceShouldCacheImmediately: @YES};
    return CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
}

// A picture file turned the right way up, at most `most` pixels across, for the viewer.
CGImageRef chum_decode(NSURL *url, int most) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return NULL;
    CGImageRef image = thumbnail(source, most);
    CFRelease(source);
    return image;
}

// A frame from about a second into a video. The first one is often black.
static CGImageRef still(int fd) CF_RETURNS_RETAINED {
    char path[MAXPATHLEN];
    if (fcntl(fd, F_GETPATH, path)) return NULL;
    NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
    if (![[UTType typeWithFilenameExtension:url.pathExtension] conformsToType:UTTypeMovie]) return NULL;
    AVAssetImageGenerator *frames = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset assetWithURL:url]];
    frames.appliesPreferredTrackTransform = YES;
    frames.maximumSize = CGSizeMake(1280, 1280);
    __block CGImageRef got = NULL;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [frames generateCGImageAsynchronouslyForTime:CMTimeMake(1, 1) completionHandler:^(CGImageRef image, CMTime at, NSError *error) {
        (void)at; (void)error;
        got = CGImageRetain(image);
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return got;
}

// ImageIO and color conversion run on a serial queue. Only the editor
// thread touches the GPU. Closing a note discards its pending tickets, so
// even a late decode can never populate a different note or reused slot.
@interface ChumThumbnail : NSObject
@property(nonatomic) uint64_t host;
@property(nonatomic) int queuedFD;
@property(nonatomic) size_t width, height;
@property(nonatomic, strong) NSData *pixels;
@property(nonatomic) BOOL done;
@end
@implementation ChumThumbnail
@end

static NSMutableDictionary<NSNumber *, ChumThumbnail *> *jobs;
static dispatch_queue_t decoder;

static void renderThumbnail(ChumThumbnail *job, CGImageRef image) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    if (!w || !h || w > 1280 || h > 1280) return;
    size_t length = w * h * 4;
    NSMutableData *data = [NSMutableData dataWithLength:length];
    uint8_t *pixels = data.mutableBytes;
    if (!pixels) return;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(pixels, w, h, 8, 4 * w, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return;
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGContextRelease(ctx);
    // Blood's image API takes straight alpha.
    for (size_t i = 0; i < length; i += 4) {
        unsigned a = pixels[i + 3];
        if (a && a < 255) {
            for (size_t c = 0; c < 3; c++) pixels[i+c] = (uint8_t)MIN(255u, (pixels[i+c] * 255u + a/2) / a);
        }
    }
    job.width = w;
    job.height = h;
    job.pixels = data;
}

// Takes ownership of fd, including when a queued request is cancelled.
static uint64_t requestThumbnail(int fd, off_t size, uint64_t host) {
    static dispatch_once_t once;
    static uint64_t next = 0;
    dispatch_once(&once, ^{
        jobs = [NSMutableDictionary dictionary];
        decoder = dispatch_queue_create("local.chum.thumbnails",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    ChumThumbnail *job = [ChumThumbnail new];
    job.host = host;
    job.queuedFD = fd;
    NSNumber *key;
    @synchronized (jobs) { key = @(++next); jobs[key] = job; }
    dispatch_async(decoder, ^{
        @autoreleasepool {
            @synchronized (jobs) {
                if (!jobs[key]) return;
                job.queuedFD = -1;
            }
            CGImageSourceRef source = sourceFor(fd, size);
            CGImageRef thumb = source ? thumbnail(source, 1280) : NULL;
            if (source) CFRelease(source);
            if (!thumb) thumb = still(fd);
            if (thumb) { renderThumbnail(job, thumb); CGImageRelease(thumb); }
            close(fd);
            @synchronized (jobs) {
                if (!jobs[key]) return;
                job.done = YES;
            }
            (void)blood_ui_post_event(host, ChumHotkey, 0, ChumThumbnailReady, 0);
        }
    });
    return key.unsignedLongLongValue;
}

uint32_t chum_mac_file_info(uint64_t host, const uint8_t *dir, size_t dl, const uint8_t *name, size_t nl,
                           uint32_t wantImage, uint64_t *out, size_t cap) {
    @autoreleasepool {
        if (cap < 4) return 0;
        struct stat st;
        int fd = savedFile(string(dir, dl), string(name, nl), &st);
        if (fd < 0) return 0;
        out[0] = (uint64_t)st.st_size;
        out[1] = 0;
        out[2] = st.st_ino;
        out[3] = (uint64_t)st.st_mtimespec.tv_sec * 1000000000ull + (uint64_t)st.st_mtimespec.tv_nsec;
        if (wantImage && host) out[1] = requestThumbnail(fd, st.st_size, host);
        else close(fd);
        return 1;
    }
}

// Host zero cancels; a nonzero host must match the request. Never read the
// worker's pixel buffer until publication via the synchronized done flag.
uint32_t chum_mac_take_thumbnail(uint64_t host, uint64_t ticket, uint64_t *out, size_t cap) {
    @autoreleasepool {
        ChumThumbnail *job;
        @synchronized (jobs) {
            job = jobs[@(ticket)];
            if (!job || (host && host != job.host)) return 1;
            if (host && !job.done) return 0;
            if (job.queuedFD >= 0) close(job.queuedFD);
            [jobs removeObjectForKey:@(ticket)];
        }
        if (!host || cap < 3 || !job.pixels) return 1;
        uint64_t texture = blood_ui_image(host, 0, job.pixels.bytes, job.pixels.length, job.width, job.height);
        if (texture) { out[0] = job.width; out[1] = job.height; out[2] = texture; }
        return 1;
    }
}

// Opens file `at` of `names`, one per line, in the viewer. `from` is where its picture is in the
// window (left, top, width, height), or zeros.
uint32_t chum_mac_view(uint64_t host, const uint8_t *dir, size_t dl, const uint8_t *names, size_t nl, uint64_t at, const float *from, size_t n) {
    @autoreleasepool {
        if (!host || host != editorHost || !editor || n < 4) return 0;
        NSString *root = string(dir, dl), *parent = [root stringByAppendingPathComponent:@"Attachments"];
        NSMutableArray<NSURL *> *files = [NSMutableArray array];
        NSUInteger chosen = NSNotFound, i = 0;
        for (NSString *name in [string(names, nl) componentsSeparatedByString:@"\n"]) {
            struct stat st;
            int fd = savedFile(root, name, &st);
            if (fd >= 0) {
                close(fd);
                if (i == at) chosen = files.count;
                [files addObject:[NSURL fileURLWithPath:[parent stringByAppendingPathComponent:name] isDirectory:NO]];
            }
            i++;
        }
        if (chosen == NSNotFound) return 0;
        NSRect r = editor.frame;
        NSRect spot = from[2] > 0 ? NSMakeRect(NSMinX(r) + from[0], NSMaxY(r) - from[1] - from[3], from[2], from[3]) : NSZeroRect;
        NSResponder *previous = editor.firstResponder;
        chum_show_viewer(editor, files, chosen, spot, ^{ resumeEditing(previous); });
        return 1;
    }
}

uint32_t chum_mac_file_action(uint64_t host, const uint8_t *dir, size_t dl, const uint8_t *name, size_t nl, uint32_t action) {
    @autoreleasepool {
        if (!host || host != editorHost || !editor) return 0;
        NSString *root = string(dir, dl), *leaf = string(name, nl);
        struct stat st;
        int fd = savedFile(root, leaf, &st);
        if (fd < 0) return 0;
        close(fd);
        NSString *parent = [root stringByAppendingPathComponent:@"Attachments"];
        NSURL *url = [NSURL fileURLWithPath:[parent stringByAppendingPathComponent:leaf] isDirectory:NO];
        switch (action) {
            case 2: [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]]; return 1;
            case 3: {
                NSPasteboard *board = NSPasteboard.generalPasteboard;
                [board prepareForNewContentsWithOptions:NSPasteboardContentsCurrentHostOnly];
                return [board writeObjects:@[url]];
            }
            default: return 0;
        }
    }
}
