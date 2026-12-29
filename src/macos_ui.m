// LumaBar native macOS AppKit + AVFoundation + ColorSync + CoreBrightness +
// CGVirtualDisplay + ScreenCaptureKit + ServiceManagement layer.

#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ColorSync/ColorSync.h>
#import <ServiceManagement/ServiceManagement.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <objc/message.h>
#import <dlfcn.h>

#import "macos_ui.h"

#ifndef LUMABAR_VERSION
#define LUMABAR_VERSION "0.4.0"
#endif

#ifndef LUMABAR_BUILD
#define LUMABAR_BUILD "5"
#endif

enum {
    LB_NX_SUBTYPE_AUX_CONTROL_BUTTONS = 8,
    LB_KEYTYPE_SOUND_UP               = 0,
    LB_KEYTYPE_SOUND_DOWN             = 1,
    LB_KEYTYPE_BRIGHTNESS_UP          = 2,
    LB_KEYTYPE_BRIGHTNESS_DOWN        = 3,
};

static BOOL LBIsRussian(void) {
    NSString *first = [NSLocale preferredLanguages].firstObject;
    return first && [[first lowercaseString] hasPrefix:@"ru"];
}

static NSString *LBStr(NSString *ru, NSString *en) {
    return LBIsRussian() ? ru : en;
}

static NSImage *LBCreateMenuBarIcon(void) {
    NSSize sz = NSMakeSize(18.0, 18.0);
    NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect rect) {
        CGFloat cx = NSMidX(rect);
        CGFloat cy = NSMidY(rect);
        CGFloat r  = 8.2;
        CGFloat ringR = r * 0.78;
        CGFloat lw = 1.55;

        [[NSColor blackColor] setStroke];
        [[NSColor blackColor] setFill];

        // Open dynamic loop halo (two curved arcs, distinct from any monitor/TV icon)
        NSBezierPath *arc1 = [NSBezierPath bezierPath];
        [arc1 appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:ringR startAngle:22.0 endAngle:158.0 clockwise:NO];
        arc1.lineWidth = lw;
        arc1.lineCapStyle = NSLineCapStyleRound;
        [arc1 stroke];

        NSBezierPath *arc2 = [NSBezierPath bezierPath];
        [arc2 appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:ringR startAngle:202.0 endAngle:338.0 clockwise:NO];
        arc2.lineWidth = lw;
        arc2.lineCapStyle = NSLineCapStyleRound;
        [arc2 stroke];

        // Crisp 4-point luminous prism/star in center (Luma)
        CGFloat sr = r * 0.48;
        CGFloat cp = sr * 0.24;
        NSBezierPath *star = [NSBezierPath bezierPath];
        [star moveToPoint:NSMakePoint(cx, cy + sr)];
        [star curveToPoint:NSMakePoint(cx + sr, cy)
             controlPoint1:NSMakePoint(cx + cp * 0.4, cy + cp)
             controlPoint2:NSMakePoint(cx + cp, cy + cp * 0.4)];
        [star curveToPoint:NSMakePoint(cx, cy - sr)
             controlPoint1:NSMakePoint(cx + cp, cy - cp * 0.4)
             controlPoint2:NSMakePoint(cx + cp * 0.4, cy - cp)];
        [star curveToPoint:NSMakePoint(cx - sr, cy)
             controlPoint1:NSMakePoint(cx - cp * 0.4, cy - cp)
             controlPoint2:NSMakePoint(cx - cp, cy - cp * 0.4)];
        [star curveToPoint:NSMakePoint(cx, cy + sr)
             controlPoint1:NSMakePoint(cx - cp, cy + cp * 0.4)
             controlPoint2:NSMakePoint(cx - cp * 0.4, cy + cp)];
        [star closePath];
        [star fill];
        return YES;
    }];
    [img setTemplate:YES];
    return img;
}

static NSString *LBCString(const char *s) {
    return s ? [NSString stringWithUTF8String:s] : @"";
}

static CGDirectDisplayID LBScreenDisplayID(NSScreen *screen) {
    NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
    return num ? (CGDirectDisplayID)num.unsignedIntValue : kCGNullDirectDisplay;
}

static NSScreen *LBScreenForDisplayID(CGDirectDisplayID displayId) {
    for (NSScreen *s in [NSScreen screens]) {
        if (LBScreenDisplayID(s) == displayId) {
            return s;
        }
    }
    return [NSScreen mainScreen];
}

static NSScreen *LBScreenUnderMouse(void) {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) {
            return s;
        }
    }
    return [NSScreen mainScreen];
}

// ============================================================================
// Night Shift Bridge (CoreBrightness / CBBlueLightClient)
// ============================================================================

typedef struct {
    BOOL active;
    BOOL enabled;
    BOOL sunSchedulePermitted;
    int mode;
    int pad[16];
} LBBlueLightStatus;

@interface LBNightShiftBridge : NSObject
@property (nonatomic, strong) id client;
- (BOOL)available;
- (BOOL)isEnabled;
- (void)setEnabled:(BOOL)enabled;
- (float)strength;
- (void)setStrength:(float)strength;
@end

@implementation LBNightShiftBridge
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
    Class cls = NSClassFromString(@"CBBlueLightClient");
    if (cls) {
        _client = [[cls alloc] init];
    }
    return self;
}
- (BOOL)available { return self.client != nil; }
- (BOOL)isEnabled {
    if (!self.client) return NO;
    LBBlueLightStatus st;
    memset(&st, 0, sizeof(st));
    SEL sel = NSSelectorFromString(@"getBlueLightStatus:");
    if ([self.client respondsToSelector:sel]) {
        ((BOOL (*)(id, SEL, LBBlueLightStatus *))objc_msgSend)(self.client, sel, &st);
        return st.enabled;
    }
    return NO;
}
- (void)setEnabled:(BOOL)enabled {
    if (!self.client) return;
    SEL sel = NSSelectorFromString(@"setEnabled:");
    if ([self.client respondsToSelector:sel]) {
        ((BOOL (*)(id, SEL, BOOL))objc_msgSend)(self.client, sel, enabled);
    }
}
- (float)strength {
    if (!self.client) return 0.5f;
    float s = 0.5f;
    SEL sel = NSSelectorFromString(@"getStrength:");
    if ([self.client respondsToSelector:sel]) {
        ((BOOL (*)(id, SEL, float *))objc_msgSend)(self.client, sel, &s);
    }
    return fmaxf(0.0f, fminf(1.0f, s));
}
- (void)setStrength:(float)strength {
    if (!self.client) return;
    float clamped = fmaxf(0.0f, fminf(1.0f, strength));
    SEL sel = NSSelectorFromString(@"setStrength:commit:");
    if ([self.client respondsToSelector:sel]) {
        ((BOOL (*)(id, SEL, float, BOOL))objc_msgSend)(self.client, sel, clamped, YES);
    }
}
@end

// ============================================================================
// ColorSync ICC Profile Helpers
// ============================================================================

@interface LBColorProfileItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSURL *url;
@end
@implementation LBColorProfileItem @end

static bool LBColorSyncIterateCallback(CFDictionaryRef info, void *userInfo) {
    if (!info || !userInfo) return true;
    NSMutableArray<LBColorProfileItem *> *list = (__bridge NSMutableArray<LBColorProfileItem *> *)userInfo;
    NSDictionary *dict = (__bridge NSDictionary *)info;
    NSString *cls = dict[(__bridge NSString *)kColorSyncProfileClass];
    if (![cls isEqualToString:@"mntr"]) return true;
    NSString *desc = dict[(__bridge NSString *)kColorSyncProfileDescription];
    NSURL *url = dict[(__bridge NSString *)kColorSyncProfileURL];
    if (desc.length > 0 && url) {
        LBColorProfileItem *item = [LBColorProfileItem new];
        item.name = desc;
        item.url = url;
        [list addObject:item];
    }
    return true;
}

static NSArray<LBColorProfileItem *> *LBInstalledDisplayICCProfiles(void) {
    NSMutableArray<LBColorProfileItem *> *list = [NSMutableArray array];
    uint32_t seed = 0;
    ColorSyncIterateInstalledProfiles(LBColorSyncIterateCallback, &seed, (__bridge void *)list, NULL);
    // Deduplicate by URL and sort alphabetically
    NSMutableDictionary<NSString *, LBColorProfileItem *> *byPath = [NSMutableDictionary dictionary];
    for (LBColorProfileItem *it in list) {
        if (it.url.path) byPath[it.url.path] = it;
    }
    return [byPath.allValues sortedArrayUsingComparator:^NSComparisonResult(LBColorProfileItem *a, LBColorProfileItem *b) {
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
}

static NSString *LBDefaultProfileIDFromInfo(NSDictionary *dict) {
    NSDictionary *factory = dict[(__bridge NSString *)kColorSyncFactoryProfiles];
    id pid = factory[(__bridge NSString *)kColorSyncDeviceDefaultProfileID];
    if ([pid isKindOfClass:[NSString class]] && ((NSString *)pid).length > 0) {
        return (NSString *)pid;
    }
    return @"1";
}

static NSURL *LBCoerceProfileURL(id raw) {
    if ([raw isKindOfClass:[NSURL class]]) return (NSURL *)raw;
    if ([raw isKindOfClass:[NSString class]]) return [NSURL URLWithString:(NSString *)raw];
    if ([raw isKindOfClass:[NSDictionary class]]) {
        return LBCoerceProfileURL(((NSDictionary *)raw)[(__bridge NSString *)kColorSyncDeviceProfileURL]);
    }
    return nil;
}

static NSURL *LBCurrentDisplayICCProfileURL(NSString *uuidStr, BOOL *outIsCustom) {
    if (outIsCustom) *outIsCustom = NO;
    if (uuidStr.length == 0) return nil;
    CFUUIDRef uuid = CFUUIDCreateFromString(kCFAllocatorDefault, (__bridge CFStringRef)uuidStr);
    if (!uuid) return nil;
    CFDictionaryRef info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass, uuid);
    CFRelease(uuid);
    if (!info) return nil;
    NSDictionary *dict = (__bridge_transfer NSDictionary *)info;
    NSString *profID = LBDefaultProfileIDFromInfo(dict);

    NSDictionary *custom = dict[(__bridge NSString *)kColorSyncCustomProfiles];
    NSURL *customURL = LBCoerceProfileURL(custom[profID] ?: custom[(__bridge NSString *)kColorSyncDeviceDefaultProfileID]);
    if (customURL) {
        if (outIsCustom) *outIsCustom = YES;
        return customURL;
    }

    NSDictionary *factory = dict[(__bridge NSString *)kColorSyncFactoryProfiles];
    return LBCoerceProfileURL(factory[profID]);
}

static NSString *LBCurrentDisplayICCProfileName(CGDirectDisplayID displayId) {
    ColorSyncProfileRef prof = ColorSyncProfileCreateWithDisplayID(displayId);
    if (!prof) return nil;
    CFStringRef desc = ColorSyncProfileCopyDescriptionString(prof);
    CFRelease(prof);
    if (!desc) return nil;
    return (__bridge_transfer NSString *)desc;
}

static BOOL LBSetDisplayICCProfile(NSString *uuidStr, NSURL * _Nullable profileURL) {
    if (uuidStr.length == 0) return NO;
    CFUUIDRef uuid = CFUUIDCreateFromString(kCFAllocatorDefault, (__bridge CFStringRef)uuidStr);
    if (!uuid) return NO;

    NSString *profID = @"1";
    CFDictionaryRef info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass, uuid);
    if (info) {
        NSDictionary *dict = (__bridge_transfer NSDictionary *)info;
        profID = LBDefaultProfileIDFromInfo(dict);
    }

    id val = profileURL ? (id)profileURL : (__bridge id)kCFNull;
    NSDictionary *profDict = @{ profID : val };
    bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, (__bridge CFDictionaryRef)profDict);
    CFRelease(uuid);
    return ok ? YES : NO;
}

// ============================================================================
// Virtual Display Manager (CGVirtualDisplay runtime API)
// ============================================================================

@interface LBVirtualDisplayManager : NSObject
@property (nonatomic, strong) NSMutableArray *activeDisplays;
- (BOOL)isSupported;
- (NSUInteger)count;
- (BOOL)createPreset:(NSInteger)presetIndex;
- (void)destroyAll;
@end

@implementation LBVirtualDisplayManager

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _activeDisplays = [NSMutableArray array];
    return self;
}

- (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil
        && NSClassFromString(@"CGVirtualDisplayDescriptor") != nil
        && NSClassFromString(@"CGVirtualDisplaySettings") != nil
        && NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (NSUInteger)count { return self.activeDisplays.count; }

- (BOOL)createPreset:(NSInteger)presetIndex {
    if (![self isSupported]) return NO;

    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class setCls  = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
    Class dispCls = NSClassFromString(@"CGVirtualDisplay");

    uint32_t maxW = 5120, maxH = 2880;
    NSArray<NSArray<NSNumber *> *> *modeSpecs = @[
        @[@2560, @1440], @[@1920, @1080], @[@1600, @900], @[@1280, @720]
    ];
    NSString *title = [NSString stringWithFormat:@"LumaBar Virtual %lu", (unsigned long)(self.activeDisplays.count + 1)];

    if (presetIndex == 1) {
        maxW = 7680; maxH = 4320;
        modeSpecs = @[@[@3840, @2160], @[@2560, @1440], @[@1920, @1080]];
    } else if (presetIndex == 2) {
        maxW = 5120; maxH = 3200;
        modeSpecs = @[@[@2560, @1600], @[@1920, @1200], @[@1680, @1050], @[@1440, @900]];
    }

    id desc = [[descCls alloc] init];
    [desc setValue:title forKey:@"name"];
    [desc setValue:@(maxW) forKey:@"maxPixelsWide"];
    [desc setValue:@(maxH) forKey:@"maxPixelsHigh"];
    [desc setValue:[NSValue valueWithSize:NSMakeSize(600.0, 340.0)] forKey:@"sizeInMillimeters"];
    [desc setValue:@(0x1337u) forKey:@"vendorID"];
    [desc setValue:@((uint32_t)(0x4200 + self.activeDisplays.count)) forKey:@"productID"];
    [desc setValue:@((uint32_t)(100 + self.activeDisplays.count)) forKey:@"serialNum"];
    [desc setValue:dispatch_get_main_queue() forKey:@"queue"];

    NSMutableArray *modes = [NSMutableArray array];
    SEL initModeSel = NSSelectorFromString(@"initWithWidth:height:refreshRate:");
    for (NSArray<NSNumber *> *sp in modeSpecs) {
        id m = [modeCls alloc];
        m = ((id (*)(id, SEL, NSUInteger, NSUInteger, double))objc_msgSend)(
            m, initModeSel, sp[0].unsignedIntegerValue, sp[1].unsignedIntegerValue, 60.0
        );
        if (m) [modes addObject:m];
    }

    id settings = [[setCls alloc] init];
    [settings setValue:@1 forKey:@"hiDPI"];
    [settings setValue:modes forKey:@"modes"];

    SEL initDispSel = NSSelectorFromString(@"initWithDescriptor:");
    SEL applySel = NSSelectorFromString(@"applySettings:");
    id vdisp = ((id (*)(id, SEL, id))objc_msgSend)([dispCls alloc], initDispSel, desc);
    if (!vdisp) return NO;

    BOOL applied = ((BOOL (*)(id, SEL, id))objc_msgSend)(vdisp, applySel, settings);
    if (!applied) return NO;

    [self.activeDisplays addObject:vdisp];
    return YES;
}

- (void)destroyAll {
    [self.activeDisplays removeAllObjects];
}

@end

// ============================================================================
// Picture-in-Picture Floating Window (ScreenCaptureKit)
// ============================================================================

@interface LBPiPController : NSObject <SCStreamOutput, NSWindowDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) CALayer *videoLayer;
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic, strong) dispatch_queue_t captureQueue;
@property (nonatomic, assign) CGDirectDisplayID targetDisplayId;
- (BOOL)isActive;
- (void)startForDisplay:(CGDirectDisplayID)displayId
                  title:(NSString *)title
             completion:(void (^)(BOOL ok, NSString * _Nullable err))completion;
- (void)stop;
@end

@implementation LBPiPController

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _captureQueue = dispatch_queue_create("local.lumabar.pip", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (BOOL)isActive { return self.stream != nil; }

- (void)stop {
    if (self.stream) {
        SCStream *s = self.stream;
        self.stream = nil;
        [s stopCaptureWithCompletionHandler:^(NSError * _Nullable error) {}];
    }
    if (self.panel) {
        [self.panel orderOut:nil];
        self.panel = nil;
        self.videoLayer = nil;
    }
    self.targetDisplayId = 0;
}

- (void)windowWillClose:(NSNotification *)notification {
    [self stop];
}

- (void)startForDisplay:(CGDirectDisplayID)displayId
                  title:(NSString *)title
             completion:(void (^)(BOOL ok, NSString * _Nullable err))completion {
    [self stop];
    self.targetDisplayId = displayId;

    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable error) {
        if (error || !content) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, LBStr(
                    @"Для PiP разрешите LumaBar «Запись экрана» в Системных настройках",
                    @"Grant Screen Recording permission to LumaBar for PiP"
                ));
            });
            return;
        }

        SCDisplay *target = nil;
        for (SCDisplay *d in content.displays) {
            if (d.displayID == displayId) {
                target = d;
                break;
            }
        }
        if (!target) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, LBStr(@"Дисплей не найден для PiP", @"Display not found for PiP"));
            });
            return;
        }

        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        CGFloat aspect = (target.height > 0) ? ((CGFloat)target.width / (CGFloat)target.height) : (16.0 / 9.0);
        cfg.width = 960;
        cfg.height = (size_t)llround(960.0 / aspect);
        cfg.minimumFrameInterval = CMTimeMake(1, 30);
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.showsCursor = YES;
        cfg.queueDepth = 3;

        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
        NSError *addErr = nil;
        [stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.captureQueue error:&addErr];
        if (addErr) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, addErr.localizedDescription);
            });
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            CGFloat winW = 480.0;
            CGFloat winH = round(winW / aspect);
            NSRect rect = NSMakeRect(120, 120, winW, winH);
            NSPanel *p = [[NSPanel alloc] initWithContentRect:rect
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
            p.title = [NSString stringWithFormat:@"PiP — %@", title ?: @"Display"];
            p.level = NSFloatingWindowLevel;
            p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
            p.contentAspectRatio = NSMakeSize(winW, winH);
            p.releasedWhenClosed = NO;
            p.delegate = self;

            NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, winW, winH)];
            v.wantsLayer = YES;
            v.layer.backgroundColor = [NSColor blackColor].CGColor;
            v.layer.contentsGravity = kCAGravityResizeAspect;
            p.contentView = v;

            self.panel = p;
            self.videoLayer = v.layer;
            self.stream = stream;

            [stream startCaptureWithCompletionHandler:^(NSError * _Nullable startErr) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (startErr) {
                        [self stop];
                        if (completion) completion(NO, startErr.localizedDescription);
                    } else {
                        [self.panel orderFrontRegardless];
                        if (completion) completion(YES, nil);
                    }
                });
            }];
        });
    }];
}

- (void)stream:(SCStream *)stream
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
        ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sampleBuffer)) return;
    CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imgBuf) return;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(imgBuf);
    if (!surface) return;
    CFRetain(surface);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakSelf.videoLayer) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            weakSelf.videoLayer.contents = (__bridge id)surface;
            [CATransaction commit];
        }
        CFRelease(surface);
    });
}

@end

// ============================================================================
// Native macOS Translucent OSD HUD
// ============================================================================

@interface LumaOSDHUD : NSObject
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *percentLabel;
@property (nonatomic, strong) NSMutableArray<NSView *> *segments;
@property (nonatomic, strong) NSTimer *hideTimer;
- (void)showOnDisplay:(CGDirectDisplayID)displayId
               symbol:(NSString *)symbolName
                title:(NSString *)title
                value:(float)value;
@end

@implementation LumaOSDHUD

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    NSRect frame = NSMakeRect(0, 0, 196, 174);
    _panel = [[NSPanel alloc] initWithContentRect:frame
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.level = CGWindowLevelForKey(kCGScreenSaverWindowLevelKey);
    _panel.opaque = NO;
    _panel.backgroundColor = [NSColor clearColor];
    _panel.hasShadow = YES;
    _panel.ignoresMouseEvents = YES;
    _panel.releasedWhenClosed = NO;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
                              | NSWindowCollectionBehaviorStationary
                              | NSWindowCollectionBehaviorIgnoresCycle;

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:frame];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 18.0;
    bg.layer.masksToBounds = YES;
    _panel.contentView = bg;

    _iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(62, 86, 72, 64)];
    _iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    _iconView.contentTintColor = [NSColor labelColor];
    [bg addSubview:_iconView];

    _titleLabel = [NSTextField labelWithString:@""];
    _titleLabel.frame = NSMakeRect(12, 56, 172, 20);
    _titleLabel.alignment = NSTextAlignmentCenter;
    _titleLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    _titleLabel.textColor = [NSColor labelColor];
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [bg addSubview:_titleLabel];

    _percentLabel = [NSTextField labelWithString:@""];
    _percentLabel.frame = NSMakeRect(12, 36, 172, 16);
    _percentLabel.alignment = NSTextAlignmentCenter;
    _percentLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    _percentLabel.textColor = [NSColor secondaryLabelColor];
    [bg addSubview:_percentLabel];

    _segments = [NSMutableArray arrayWithCapacity:16];
    CGFloat barX = 18.0;
    CGFloat segW = 8.0;
    CGFloat gap = 2.0;
    for (int i = 0; i < 16; i++) {
        NSView *seg = [[NSView alloc] initWithFrame:NSMakeRect(barX + i * (segW + gap), 16, segW, 8)];
        seg.wantsLayer = YES;
        seg.layer.cornerRadius = 2.0;
        seg.layer.backgroundColor = [NSColor tertiaryLabelColor].CGColor;
        [bg addSubview:seg];
        [_segments addObject:seg];
    }

    return self;
}

- (void)showOnDisplay:(CGDirectDisplayID)displayId
               symbol:(NSString *)symbolName
                title:(NSString *)title
                value:(float)value {
    float clamped = fmaxf(0.0f, fminf(1.0f, value));
    NSImage *img = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:title];
    if (img) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:42 weight:NSFontWeightRegular];
        img = [img imageWithSymbolConfiguration:cfg];
    }
    self.iconView.image = img;
    self.titleLabel.stringValue = title ?: @"";
    self.percentLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(clamped * 100.0f)];

    int filled = (int)lroundf(clamped * 16.0f);
    NSColor *activeCol = [NSColor labelColor];
    NSColor *dimCol = [[NSColor labelColor] colorWithAlphaComponent:0.18];
    for (int i = 0; i < 16; i++) {
        self.segments[i].layer.backgroundColor = (i < filled ? activeCol : dimCol).CGColor;
    }

    NSScreen *screen = LBScreenForDisplayID(displayId);
    if (screen) {
        NSRect sf = screen.frame;
        NSRect pf = self.panel.frame;
        CGFloat x = sf.origin.x + (sf.size.width - pf.size.width) * 0.5;
        CGFloat y = sf.origin.y + 110.0;
        [self.panel setFrameOrigin:NSMakePoint(round(x), round(y))];
    }

    [self.hideTimer invalidate];
    self.panel.alphaValue = 1.0;
    [self.panel orderFrontRegardless];

    __weak typeof(self) weakSelf = self;
    self.hideTimer = [NSTimer scheduledTimerWithTimeInterval:1.35 repeats:NO block:^(NSTimer * _Nonnull t) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext * _Nonnull ctx) {
            ctx.duration = 0.28;
            weakSelf.panel.animator.alphaValue = 0.0;
        } completionHandler:^{
            if (weakSelf.panel.alphaValue < 0.05) {
                [weakSelf.panel orderOut:nil];
            }
        }];
    }];
}

@end

// ============================================================================
// Hardware-Accelerated Desktop Live Wallpaper Engine (AVFoundation)
// ============================================================================

@interface LumaWallpaperSlot : NSObject
@property (nonatomic, assign) CGDirectDisplayID displayId;
@property (nonatomic, copy) NSString *videoPath;
@property (nonatomic, assign) uint8_t fillMode;
@property (nonatomic, assign) float rate;
@property (nonatomic, assign) float volume;
@property (nonatomic, assign) BOOL isPlaying;
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@end

@implementation LumaWallpaperSlot
- (void)teardown {
    [self.player pause];
    [self.looper disableLooping];
    self.looper = nil;
    self.player = nil;
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    [self.window orderOut:nil];
    self.window = nil;
    self.isPlaying = NO;
}
@end

@interface LumaWallpaperManager : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, LumaWallpaperSlot *> *slots;
@property (nonatomic, assign) BOOL systemSleeping;
@property (nonatomic, copy) NSString *statusSummary;
- (void)syncWithSnapshot:(CEngineSnapshot *)snap;
- (void)evaluatePlaybackWithSnapshot:(CEngineSnapshot *)snap;
- (void)teardownAll;
@end

@implementation LumaWallpaperManager

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _slots = [NSMutableDictionary dictionary];
    _statusSummary = LBStr(@"Обои не выбраны", @"No wallpaper");
    return self;
}

- (void)teardownAll {
    for (LumaWallpaperSlot *slot in self.slots.allValues) {
        [slot teardown];
    }
    [self.slots removeAllObjects];
}

- (BOOL)isDisplayOccluded:(CGDirectDisplayID)displayId {
    CGRect dRect = CGDisplayBounds(displayId);
    double dArea = dRect.size.width * dRect.size.height;
    if (dArea <= 1.0) return NO;

    CFArrayRef winList = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!winList) return NO;

    pid_t myPid = getpid();
    BOOL occluded = NO;
    CFIndex count = CFArrayGetCount(winList);
    for (CFIndex i = 0; i < count; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(winList, i);
        NSNumber *pidNum = info[(id)kCGWindowOwnerPID];
        if (pidNum && pidNum.intValue == myPid) continue;

        NSNumber *layerNum = info[(id)kCGWindowLayer];
        if (!layerNum || layerNum.intValue != 0) continue;

        NSNumber *alphaNum = info[(id)kCGWindowAlpha];
        if (alphaNum && alphaNum.doubleValue < 0.85) continue;

        NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
        if ([owner isEqualToString:@"Dock"] ||
            [owner isEqualToString:@"Window Server"] ||
            [owner isEqualToString:@"Wallpaper"] ||
            [owner isEqualToString:@"Control Center"] ||
            [owner isEqualToString:@"SystemUIServer"] ||
            [owner isEqualToString:@"loginwindow"]) {
            continue;
        }

        NSDictionary *boundsDict = info[(id)kCGWindowBounds];
        if (!boundsDict) continue;
        CGRect wRect = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &wRect)) {
            continue;
        }

        CGRect inter = CGRectIntersection(dRect, wRect);
        if (!CGRectIsNull(inter) && !CGRectIsEmpty(inter)) {
            double ratio = (inter.size.width * inter.size.height) / dArea;
            if (ratio >= 0.88) {
                occluded = YES;
                break;
            }
        }
    }
    CFRelease(winList);
    return occluded;
}

- (LumaWallpaperSlot *)createSlotForScreen:(NSScreen *)screen
                                 displayId:(CGDirectDisplayID)displayId
                                      path:(NSString *)path
                                  fillMode:(uint8_t)fillMode
                                      rate:(float)rate
                                    volume:(float)volume {
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return nil;
    }

    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVPlayerItem *templateItem = [AVPlayerItem playerItemWithAsset:asset];

    AVQueuePlayer *player = [AVQueuePlayer queuePlayerWithItems:@[]];
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.preventsDisplaySleepDuringVideoPlayback = NO;
    player.automaticallyWaitsToMinimizeStalling = NO;
    player.muted = (volume <= 0.005f);
    player.volume = volume;

    AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:templateItem];

    NSWindow *win = [[NSWindow alloc] initWithContentRect:screen.frame
                                                styleMask:NSWindowStyleMaskBorderless
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    [win setFrame:screen.frame display:YES];
    win.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) + 1;
    win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
                           | NSWindowCollectionBehaviorStationary
                           | NSWindowCollectionBehaviorIgnoresCycle;
    win.ignoresMouseEvents = YES;
    win.opaque = YES;
    win.hasShadow = NO;
    win.canHide = NO;
    win.releasedWhenClosed = NO;
    win.backgroundColor = [NSColor blackColor];

    NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, screen.frame.size.width, screen.frame.size.height)];
    content.wantsLayer = YES;
    content.layer.backgroundColor = [NSColor blackColor].CGColor;
    win.contentView = content;

    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.frame = content.bounds;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    layer.videoGravity = (fillMode == 1) ? AVLayerVideoGravityResizeAspect : AVLayerVideoGravityResizeAspectFill;
    [content.layer addSublayer:layer];

    [win orderBack:nil];

    LumaWallpaperSlot *slot = [LumaWallpaperSlot new];
    slot.displayId = displayId;
    slot.videoPath = path;
    slot.fillMode = fillMode;
    slot.rate = rate;
    slot.volume = volume;
    slot.window = win;
    slot.player = player;
    slot.looper = looper;
    slot.playerLayer = layer;
    slot.isPlaying = NO;
    return slot;
}

- (void)syncWithSnapshot:(CEngineSnapshot *)snap {
    if (!snap) return;

    NSMutableSet<NSNumber *> *activeIds = [NSMutableSet set];

    for (size_t i = 0; i < snap->display_count; i++) {
        CDisplayState *d = &snap->displays[i];
        NSNumber *key = @(d->display_id);
        NSString *path = d->wallpaper_path ? LBCString(d->wallpaper_path) : nil;
        BOOL wantWallpaper = d->wallpaper_enabled && path.length > 0;
        NSScreen *screen = LBScreenForDisplayID(d->display_id);

        if (!wantWallpaper || !screen) {
            LumaWallpaperSlot *old = self.slots[key];
            if (old) {
                [old teardown];
                [self.slots removeObjectForKey:key];
            }
            continue;
        }

        [activeIds addObject:key];
        LumaWallpaperSlot *slot = self.slots[key];
        if (!slot || ![slot.videoPath isEqualToString:path]) {
            if (slot) [slot teardown];
            slot = [self createSlotForScreen:screen
                                   displayId:d->display_id
                                        path:path
                                    fillMode:d->wallpaper_fill
                                        rate:d->wallpaper_rate
                                      volume:d->wallpaper_volume];
            if (slot) {
                self.slots[key] = slot;
            } else {
                [self.slots removeObjectForKey:key];
            }
        } else {
            if (!NSEqualRects(slot.window.frame, screen.frame)) {
                [slot.window setFrame:screen.frame display:YES];
                slot.playerLayer.frame = slot.window.contentView.bounds;
            }
            slot.fillMode = d->wallpaper_fill;
            slot.playerLayer.videoGravity = (d->wallpaper_fill == 1)
                ? AVLayerVideoGravityResizeAspect
                : AVLayerVideoGravityResizeAspectFill;
            slot.volume = d->wallpaper_volume;
            slot.player.muted = (d->wallpaper_volume <= 0.005f);
            slot.player.volume = d->wallpaper_volume;
            slot.rate = d->wallpaper_rate;
            if (slot.isPlaying && fabsf(slot.player.rate - d->wallpaper_rate) > 0.01f) {
                slot.player.rate = d->wallpaper_rate;
            }
        }
    }

    for (NSNumber *k in [self.slots.allKeys copy]) {
        if (![activeIds containsObject:k]) {
            [self.slots[k] teardown];
            [self.slots removeObjectForKey:k];
        }
    }

    [self evaluatePlaybackWithSnapshot:snap];
}

- (void)evaluatePlaybackWithSnapshot:(CEngineSnapshot *)snap {
    if (!snap || self.slots.count == 0) {
        self.statusSummary = LBStr(@"Обои не выбраны", @"No wallpaper");
        return;
    }

    NSString *globalPauseReason = nil;
    if (self.systemSleeping) {
        globalPauseReason = LBStr(@"Сон", @"Sleep");
    } else if (snap->wallpapers_paused) {
        globalPauseReason = LBStr(@"Пауза (вручную)", @"Paused manually");
    } else if (snap->pause_on_lock && snap->screen_locked) {
        globalPauseReason = LBStr(@"Экран заблокирован", @"Screen locked");
    } else if (snap->pause_on_battery && snap->is_on_battery) {
        globalPauseReason = LBStr(@"Пауза (батарея)", @"Paused (battery)");
    }

    NSUInteger playingCount = 0;
    NSUInteger occludedCount = 0;

    for (NSNumber *key in self.slots) {
        LumaWallpaperSlot *slot = self.slots[key];
        BOOL shouldPlay = (globalPauseReason == nil);
        BOOL skipOcclusionForLock = (snap->screen_locked && !snap->pause_on_lock);
        if (shouldPlay && snap->pause_on_fullscreen && !skipOcclusionForLock) {
            if ([self isDisplayOccluded:slot.displayId]) {
                shouldPlay = NO;
                occludedCount++;
            }
        }

        if (shouldPlay) {
            if (!slot.isPlaying || slot.player.rate < 0.01f) {
                [slot.player play];
                slot.player.rate = slot.rate;
                slot.isPlaying = YES;
            }
            playingCount++;
        } else {
            if (slot.isPlaying || slot.player.rate > 0.01f) {
                [slot.player pause];
                slot.isPlaying = NO;
            }
        }
    }

    if (globalPauseReason) {
        self.statusSummary = [NSString stringWithFormat:@"⏸ %@", globalPauseReason];
    } else if (playingCount > 0) {
        self.statusSummary = [NSString stringWithFormat:@"▶ %@ (%lu)", LBStr(@"Активно", @"Playing"), (unsigned long)playingCount];
    } else if (occludedCount > 0) {
        self.statusSummary = LBStr(@"⏸ Fullscreen / окно", @"⏸ Fullscreen / window");
    } else {
        self.statusSummary = LBStr(@"⏸ На паузе", @"⏸ Paused");
    }
}

@end

// ============================================================================
// Flipped View (top-left origin)
// ============================================================================

@interface LumaFlippedView : NSView
@end
@implementation LumaFlippedView
- (BOOL)isFlipped { return YES; }
@end

// ============================================================================
// Main Application Delegate & 3-Tab Menu Bar Controller
// ============================================================================

@interface LumaAppController : NSObject <NSApplicationDelegate, NSPopoverDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) NSViewController *popoverVC;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) LumaFlippedView *docView;
@property (nonatomic, strong) LumaWallpaperManager *wallpaperMgr;
@property (nonatomic, strong) LumaOSDHUD *osdHUD;
@property (nonatomic, strong) LBNightShiftBridge *nightShift;
@property (nonatomic, strong) LBVirtualDisplayManager *virtualMgr;
@property (nonatomic, strong) LBPiPController *pipCtrl;
@property (nonatomic, strong) NSArray<LBColorProfileItem *> *cachedICCProfiles;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) uint32_t selectedDisplayId;
@property (nonatomic, copy) NSString *selectedDisplayUUID;
@property (nonatomic, assign) NSInteger activeTab; // 0 = Display, 1 = Color & Tools, 2 = Wallpapers
@property (nonatomic, assign) CFMachPortRef mediaEventTap;
@property (nonatomic, assign) CFRunLoopSourceRef mediaRunLoopSource;
@property (nonatomic, strong) id outsideClickMonitor;
@property (nonatomic, copy) NSString *toastMessage;
@property (nonatomic, strong) NSTimer *toastTimer;

// Live readout labels & sliders
@property (nonatomic, weak) NSTextField *brightnessValLabel;
@property (nonatomic, weak) NSTextField *ddcContrastValLabel;
@property (nonatomic, weak) NSTextField *ddcVolumeValLabel;
@property (nonatomic, weak) NSTextField *ddcGainRValLabel;
@property (nonatomic, weak) NSTextField *ddcGainGValLabel;
@property (nonatomic, weak) NSTextField *ddcGainBValLabel;
@property (nonatomic, weak) NSSlider *ddcGainRSlider;
@property (nonatomic, weak) NSSlider *ddcGainGSlider;
@property (nonatomic, weak) NSSlider *ddcGainBSlider;
@property (nonatomic, weak) NSTextField *lutContrastValLabel;
@property (nonatomic, weak) NSTextField *lutGainValLabel;
@property (nonatomic, weak) NSTextField *lutGammaValLabel;
@property (nonatomic, weak) NSTextField *lutTempValLabel;
@property (nonatomic, weak) NSSlider *lutContrastSlider;
@property (nonatomic, weak) NSSlider *lutGainSlider;
@property (nonatomic, weak) NSSlider *lutGammaSlider;
@property (nonatomic, weak) NSSlider *lutTempSlider;
@property (nonatomic, weak) NSTextField *nightShiftValLabel;
@property (nonatomic, weak) NSTextField *wpVolValLabel;
@property (nonatomic, weak) NSTextField *headerStatusLabel;
@property (nonatomic, weak) NSTextField *infoBannerLabel;
@property (nonatomic, weak) NSTextField *toastLabel;

- (void)rebuildUI;
- (BOOL)handleMediaKey:(int)keyCode;
@end

static CGEventRef LBMediaKeyTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    LumaAppController *ctrl = (__bridge LumaAppController *)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (ctrl.mediaEventTap) CGEventTapEnable(ctrl.mediaEventTap, true);
        return event;
    }
    if (type != (CGEventType)NSEventTypeSystemDefined) return event;

    NSEvent *nsEvent = [NSEvent eventWithCGEvent:event];
    if (!nsEvent || nsEvent.subtype != LB_NX_SUBTYPE_AUX_CONTROL_BUTTONS) return event;

    NSInteger data1 = nsEvent.data1;
    int keyCode = (int)((data1 & 0xFFFF0000) >> 16);
    int keyFlags = (int)(data1 & 0x0000FFFF);
    int keyState = ((keyFlags & 0xFF00) >> 8);
    BOOL isKeyDown = (keyState == 0x0A);

    if (isKeyDown && (keyCode == LB_KEYTYPE_BRIGHTNESS_UP ||
                      keyCode == LB_KEYTYPE_BRIGHTNESS_DOWN ||
                      keyCode == LB_KEYTYPE_SOUND_UP ||
                      keyCode == LB_KEYTYPE_SOUND_DOWN)) {
        if ([ctrl handleMediaKey:keyCode]) return NULL;
    }
    return event;
}

@implementation LumaAppController

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.wallpaperMgr = [LumaWallpaperManager new];
    self.osdHUD = [LumaOSDHUD new];
    self.nightShift = [LBNightShiftBridge new];
    self.virtualMgr = [LBVirtualDisplayManager new];
    self.pipCtrl = [LBPiPController new];
    self.activeTab = 0;

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *btn = self.statusItem.button;
    NSImage *icon = LBCreateMenuBarIcon();
    btn.image = icon;
    btn.toolTip = LBStr(
        @"LumaBar — Живые обои и управление дисплеями",
        @"LumaBar — Live Wallpapers & Display Controller"
    );
    btn.target = self;
    btn.action = @selector(togglePopover:);

    self.popover = [[NSPopover alloc] init];
    self.popover.contentSize = NSMakeSize(420, 560);
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.animates = YES;
    self.popover.delegate = self;

    self.popoverVC = [[NSViewController alloc] init];
    NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 420, 560)];
    root.material = NSVisualEffectMaterialPopover;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateFollowsWindowActiveState;

    self.scrollView = [[NSScrollView alloc] initWithFrame:root.bounds];
    self.scrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.scrollView.drawsBackground = NO;
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.autohidesScrollers = YES;

    self.docView = [[LumaFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 420, 560)];
    self.scrollView.documentView = self.docView;
    [root addSubview:self.scrollView];

    self.popoverVC.view = root;
    self.popover.contentViewController = self.popoverVC;

    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (snap && snap->display_count > 0) {
        self.selectedDisplayId = snap->displays[0].display_id;
    }
    [self.wallpaperMgr syncWithSnapshot:snap];
    if (snap) {
        if (snap->intercept_media_keys) [self setupMediaKeyTap];
        lumabar_free_snapshot(snap);
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        lumabar_probe_ddc();
        NSArray<LBColorProfileItem *> *profiles = LBInstalledDisplayICCProfiles();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.cachedICCProfiles = profiles;
            if (self.popover.isShown) [self rebuildUI];
        });
    });

    NSDistributedNotificationCenter *dnc = [NSDistributedNotificationCenter defaultCenter];
    [dnc addObserver:self selector:@selector(onScreenLocked:) name:@"com.apple.screenIsLocked" object:nil];
    [dnc addObserver:self selector:@selector(onScreenUnlocked:) name:@"com.apple.screenIsUnlocked" object:nil];

    NSNotificationCenter *wsnc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsnc addObserver:self selector:@selector(onSystemSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [wsnc addObserver:self selector:@selector(onScreensDidSleep:) name:NSWorkspaceScreensDidSleepNotification object:nil];
    [wsnc addObserver:self selector:@selector(onSystemWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [wsnc addObserver:self selector:@selector(onSystemWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [wsnc addObserver:self selector:@selector(onOtherAppActivated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    [wsnc addObserver:self selector:@selector(onActiveSpaceChanged:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onAppResignedActive:)
                                                 name:NSApplicationDidResignActiveNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onScreenParamsChanged:)
                                                 name:NSApplicationDidChangeScreenParametersNotification
                                               object:nil];

    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer * _Nonnull t) {
        [weakSelf periodicTick];
    }];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.pollTimer invalidate];
    [self removeOutsideClickMonitor];
    [self teardownMediaKeyTap];
    [self.pipCtrl stop];
    [self.virtualMgr destroyAll];
    [self.wallpaperMgr teardownAll];
}

- (void)closePopoverIfShown {
    if (self.popover.isShown) {
        [self.popover performClose:nil];
    }
}

- (void)onAppResignedActive:(NSNotification *)note {
    [self closePopoverIfShown];
}

- (void)onOtherAppActivated:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!app || app.processIdentifier != getpid()) {
        [self closePopoverIfShown];
    }
}

- (void)onActiveSpaceChanged:(NSNotification *)note {
    [self closePopoverIfShown];
}

- (void)installOutsideClickMonitor {
    if (self.outsideClickMonitor) return;
    __weak typeof(self) weakSelf = self;
    self.outsideClickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown)
                                                                      handler:^(NSEvent * _Nonnull event) {
        [weakSelf closePopoverIfShown];
    }];
}

- (void)removeOutsideClickMonitor {
    if (self.outsideClickMonitor) {
        [NSEvent removeMonitor:self.outsideClickMonitor];
        self.outsideClickMonitor = nil;
    }
}

- (void)popoverDidClose:(NSNotification *)notification {
    [self removeOutsideClickMonitor];
}

// ============================================================================
// System Event Handlers
// ============================================================================

- (void)periodicTick {
    if (self.wallpaperMgr.slots.count == 0 && !self.popover.isShown) return;
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap) return;
    [self.wallpaperMgr evaluatePlaybackWithSnapshot:snap];
    if (self.popover.isShown && self.headerStatusLabel) {
        self.headerStatusLabel.stringValue = self.wallpaperMgr.statusSummary ?: @"";
    }
    lumabar_free_snapshot(snap);
}

- (void)onScreenLocked:(NSNotification *)note {
    lumabar_on_screen_locked(true);
    CEngineSnapshot *snap = lumabar_get_snapshot();
    [self.wallpaperMgr evaluatePlaybackWithSnapshot:snap];
    lumabar_free_snapshot(snap);
}

- (void)onScreenUnlocked:(NSNotification *)note {
    lumabar_on_screen_locked(false);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CEngineSnapshot *snap = lumabar_get_snapshot();
        [self.wallpaperMgr syncWithSnapshot:snap];
        lumabar_free_snapshot(snap);
    });
}

- (void)onSystemSleep:(NSNotification *)note {
    self.wallpaperMgr.systemSleeping = YES;
    CEngineSnapshot *snap = lumabar_get_snapshot();
    [self.wallpaperMgr evaluatePlaybackWithSnapshot:snap];
    lumabar_free_snapshot(snap);
}

- (void)onScreensDidSleep:(NSNotification *)note {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (snap && snap->pause_on_lock) {
        self.wallpaperMgr.systemSleeping = YES;
    }
    [self.wallpaperMgr evaluatePlaybackWithSnapshot:snap];
    lumabar_free_snapshot(snap);
}

- (void)onSystemWake:(NSNotification *)note {
    self.wallpaperMgr.systemSleeping = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        lumabar_refresh_displays(true);
        CEngineSnapshot *snap = lumabar_get_snapshot();
        [self.wallpaperMgr syncWithSnapshot:snap];
        lumabar_free_snapshot(snap);
        if (self.popover.isShown) [self rebuildUI];
    });
}

- (void)onScreenParamsChanged:(NSNotification *)note {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(handleScreenChangeSettled) object:nil];
    [self performSelector:@selector(handleScreenChangeSettled) withObject:nil afterDelay:0.7];
}

- (void)handleScreenChangeSettled {
    lumabar_refresh_displays(true);
    CEngineSnapshot *snap = lumabar_get_snapshot();
    [self.wallpaperMgr syncWithSnapshot:snap];
    lumabar_free_snapshot(snap);
    if (self.popover.isShown) [self rebuildUI];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        lumabar_probe_ddc();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.popover.isShown) [self rebuildUI];
        });
    });
}

- (void)setupMediaKeyTap {
    if (self.mediaEventTap) return;
    CGEventMask mask = CGEventMaskBit((CGEventType)NSEventTypeSystemDefined);
    CFMachPortRef tap = CGEventTapCreate(
        kCGSessionEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        mask,
        LBMediaKeyTapCallback,
        (__bridge void *)self
    );
    if (!tap) return;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    self.mediaEventTap = tap;
    self.mediaRunLoopSource = src;
}

- (void)teardownMediaKeyTap {
    if (self.mediaEventTap) {
        CGEventTapEnable(self.mediaEventTap, false);
        if (self.mediaRunLoopSource) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), self.mediaRunLoopSource, kCFRunLoopCommonModes);
            CFRelease(self.mediaRunLoopSource);
            self.mediaRunLoopSource = NULL;
        }
        CFRelease(self.mediaEventTap);
        self.mediaEventTap = NULL;
    }
}

- (BOOL)handleMediaKey:(int)keyCode {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap || !snap->intercept_media_keys) {
        lumabar_free_snapshot(snap);
        return NO;
    }

    NSScreen *targetScreen = LBScreenUnderMouse();
    CGDirectDisplayID targetId = LBScreenDisplayID(targetScreen);

    BOOL isExternal = NO;
    BOOL ddcReady = NO;
    BOOL syncAll = snap->sync_brightness;
    for (size_t i = 0; i < snap->display_count; i++) {
        if (snap->displays[i].display_id == targetId) {
            isExternal = !snap->displays[i].is_builtin;
            ddcReady = snap->displays[i].ddc_available && snap->displays[i].ddc_enabled;
            break;
        }
    }
    lumabar_free_snapshot(snap);

    // Intercept brightness on external monitors OR on all monitors when Sync Brightness is active
    if ((keyCode == LB_KEYTYPE_BRIGHTNESS_UP || keyCode == LB_KEYTYPE_BRIGHTNESS_DOWN) && (isExternal || syncAll)) {
        float delta = (keyCode == LB_KEYTYPE_BRIGHTNESS_UP) ? (1.0f / 16.0f) : (-1.0f / 16.0f);
        CStepResult res = lumabar_step_brightness(targetId, delta);
        if (res.ok && res.show_osd) {
            NSString *dname = LBCString(res.display_name);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.osdHUD showOnDisplay:targetId symbol:@"sun.max.fill" title:dname value:res.value];
                if (self.popover.isShown) [self rebuildUI];
            });
        }
        lumabar_free_string(res.display_name);
        return res.ok;
    }

    if ((keyCode == LB_KEYTYPE_SOUND_UP || keyCode == LB_KEYTYPE_SOUND_DOWN) && isExternal && ddcReady) {
        float delta = (keyCode == LB_KEYTYPE_SOUND_UP) ? (1.0f / 16.0f) : (-1.0f / 16.0f);
        CStepResult res = lumabar_step_ddc_volume(targetId, delta);
        if (res.ok && res.show_osd) {
            NSString *dname = LBCString(res.display_name);
            NSString *sym = res.value <= 0.01f ? @"speaker.slash.fill" : @"speaker.wave.3.fill";
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.osdHUD showOnDisplay:targetId symbol:sym title:dname value:res.value];
                if (self.popover.isShown) [self rebuildUI];
            });
        }
        lumabar_free_string(res.display_name);
        return res.ok;
    }

    return NO;
}

// ============================================================================
// Popover Lifecycle & Toast Feedback
// ============================================================================

- (void)togglePopover:(id)sender {
    if (self.popover.isShown) {
        [self.popover performClose:sender];
    } else {
        if (!self.cachedICCProfiles) {
            self.cachedICCProfiles = LBInstalledDisplayICCProfiles();
        }
        [self rebuildUI];
        [self.popover showRelativeToRect:self.statusItem.button.bounds
                                  ofView:self.statusItem.button
                           preferredEdge:NSRectEdgeMinY];
        [NSApp activateIgnoringOtherApps:YES];
        [self installOutsideClickMonitor];
    }
}

- (void)showToast:(NSString *)msg {
    self.toastMessage = msg;
    BOOL hasToast = (msg.length > 0);
    if (self.toastLabel) {
        self.toastLabel.stringValue = msg ?: @"";
        self.toastLabel.hidden = !hasToast;
    }
    if (self.infoBannerLabel) {
        self.infoBannerLabel.hidden = hasToast;
    }
    [self.toastTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.toastTimer = [NSTimer scheduledTimerWithTimeInterval:2.8 repeats:NO block:^(NSTimer * _Nonnull t) {
        weakSelf.toastMessage = nil;
        if (weakSelf.toastLabel) {
            weakSelf.toastLabel.stringValue = @"";
            weakSelf.toastLabel.hidden = YES;
        }
        if (weakSelf.infoBannerLabel) {
            weakSelf.infoBannerLabel.hidden = NO;
        }
    }];
}

// ============================================================================
// UI Builder Helpers
// ============================================================================

- (NSView *)makeCardAtY:(CGFloat)y width:(CGFloat)w height:(CGFloat)h {
    LumaFlippedView *card = [[LumaFlippedView alloc] initWithFrame:NSMakeRect(12, y, w - 24, h)];
    card.wantsLayer = YES;
    card.layer.cornerRadius = 10.0;
    card.layer.backgroundColor = [[NSColor labelColor] colorWithAlphaComponent:0.055].CGColor;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [[NSColor labelColor] colorWithAlphaComponent:0.09].CGColor;
    return card;
}

- (NSTextField *)makeSectionTitle:(NSString *)title atX:(CGFloat)x y:(CGFloat)y width:(CGFloat)w {
    NSTextField *lbl = [NSTextField labelWithString:title];
    lbl.frame = NSMakeRect(x, y, w, 16);
    lbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    lbl.textColor = [NSColor secondaryLabelColor];
    return lbl;
}

- (NSTextField *)makeLabel:(NSString *)text font:(NSFont *)font color:(NSColor *)color frame:(NSRect)frame {
    NSTextField *lbl = [NSTextField labelWithString:text];
    lbl.frame = frame;
    lbl.font = font;
    lbl.textColor = color;
    lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    return lbl;
}

- (NSButton *)makeCheckbox:(NSString *)title checked:(BOOL)checked frame:(NSRect)frame action:(SEL)action tip:(NSString *)tip {
    NSButton *cb = [NSButton checkboxWithTitle:title target:self action:action];
    cb.frame = frame;
    cb.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    cb.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    cb.toolTip = tip;
    return cb;
}

static NSString *LBBrightnessString(float b) {
    int pct = (int)lroundf(b * 100.0f);
    if (pct < 0) return [NSString stringWithFormat:@"%d%%", pct];
    return [NSString stringWithFormat:@"%d%%", pct];
}

// ============================================================================
// 3-Tab Popover Layout
// ============================================================================

- (void)rebuildUI {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap) return;

    [self.wallpaperMgr evaluatePlaybackWithSnapshot:snap];

    for (NSView *v in [self.docView.subviews copy]) {
        [v removeFromSuperview];
    }

    const CGFloat W = 420.0;
    CGFloat y = 12.0;

    // ---- Header ----
    [self.docView addSubview:[self makeLabel:@"LumaBar"
                                        font:[NSFont systemFontOfSize:15 weight:NSFontWeightBold]
                                       color:[NSColor labelColor]
                                       frame:NSMakeRect(14, y, 88, 20)]];

    NSTextField *statusLbl = [self makeLabel:(self.wallpaperMgr.statusSummary ?: @"")
                                        font:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium]
                                       color:[NSColor secondaryLabelColor]
                                       frame:NSMakeRect(98, y + 3, 234, 16)];
    statusLbl.toolTip = LBStr(
        @"Текущее состояние воспроизведения живых обоев.",
        @"Current live wallpaper playback status."
    );
    [self.docView addSubview:statusLbl];
    self.headerStatusLabel = statusLbl;

    NSButton *pauseBtn = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:(snap->wallpapers_paused ? @"play.fill" : @"pause.fill")
                                                             accessibilityDescription:@"Pause"]
                                            target:self
                                            action:@selector(onToggleGlobalPause:)];
    pauseBtn.bezelStyle = NSBezelStyleRecessed;
    pauseBtn.bordered = YES;
    pauseBtn.frame = NSMakeRect(W - 74, y - 1, 28, 22);
    pauseBtn.toolTip = snap->wallpapers_paused
        ? LBStr(@"Возобновить живые обои на всех экранах.", @"Resume live wallpapers on all displays.")
        : LBStr(@"Поставить живые обои на паузу на всех экранах.", @"Pause live wallpapers on all displays.");
    [self.docView addSubview:pauseBtn];

    NSButton *refBtn = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"arrow.clockwise"
                                                           accessibilityDescription:@"Refresh"]
                                          target:self
                                          action:@selector(onRefreshDisplays:)];
    refBtn.bezelStyle = NSBezelStyleRecessed;
    refBtn.bordered = YES;
    refBtn.frame = NSMakeRect(W - 42, y - 1, 28, 22);
    refBtn.toolTip = LBStr(
        @"Обновить список мониторов, переприменить LUT/защиту режимов и опросить DDC/CI.",
        @"Refresh displays, re-apply LUT/protected modes, and poll DDC/CI."
    );
    [self.docView addSubview:refBtn];

    y += 28.0;

    if (snap->display_count == 0) {
        [self.docView addSubview:[self makeLabel:LBStr(@"Активные дисплеи не обнаружены", @"No active displays detected")
                                            font:[NSFont systemFontOfSize:12]
                                           color:[NSColor secondaryLabelColor]
                                           frame:NSMakeRect(14, y, W - 28, 20)]];
        lumabar_free_snapshot(snap);
        return;
    }

    size_t selIdx = 0;
    for (size_t i = 0; i < snap->display_count; i++) {
        if (snap->displays[i].display_id == self.selectedDisplayId) {
            selIdx = i;
            break;
        }
    }
    CDisplayState *cur = &snap->displays[selIdx];
    self.selectedDisplayId = cur->display_id;
    self.selectedDisplayUUID = LBCString(cur->uuid);

    // ---- Display Selector (if multiple monitors) ----
    if (snap->display_count > 1) {
        NSMutableArray<NSString *> *labels = [NSMutableArray array];
        for (size_t i = 0; i < snap->display_count; i++) {
            NSString *nm = LBCString(snap->displays[i].name);
            if (snap->displays[i].is_main) nm = [nm stringByAppendingString:@" ★"];
            [labels addObject:nm];
        }
        NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithLabels:labels
                                                                    trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                          target:self
                                                                          action:@selector(onSelectDisplay:)];
        seg.frame = NSMakeRect(12, y, W - 24, 24);
        seg.selectedSegment = (NSInteger)selIdx;
        seg.toolTip = LBStr(
            @"Выберите монитор для управления (★ — основной экран).",
            @"Select a display to control (★ indicates main display)."
        );
        [self.docView addSubview:seg];
        y += 30.0;
    }

    // ---- Display Info / Toast Slot (never overlaps!) ----
    NSString *badgeKind = cur->is_builtin
        ? LBStr(@"Встроенный · Apple", @"Built-in · Apple")
        : (cur->ddc_available
            ? (cur->ddc_enabled ? LBStr(@"Внешний · DDC/CI", @"External · DDC/CI")
                                : LBStr(@"Внешний · DDC выкл", @"External · DDC off"))
            : LBStr(@"Внешний · Software LUT", @"External · Software LUT"));
    NSString *infoText = [NSString stringWithFormat:@"%@  •  %@  •  %@",
                          LBCString(cur->name),
                          LBCString(cur->current_mode_label),
                          badgeKind];

    BOOL hasToast = (self.toastMessage.length > 0);
    NSTextField *infoLbl = [self makeLabel:infoText
                                      font:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium]
                                     color:[NSColor secondaryLabelColor]
                                     frame:NSMakeRect(14, y, W - 28, 16)];
    infoLbl.hidden = hasToast;
    [self.docView addSubview:infoLbl];
    self.infoBannerLabel = infoLbl;

    NSTextField *toast = [self makeLabel:(self.toastMessage ?: @"")
                                    font:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium]
                                   color:[NSColor systemBlueColor]
                                   frame:NSMakeRect(14, y, W - 28, 16)];
    toast.hidden = !hasToast;
    [self.docView addSubview:toast];
    self.toastLabel = toast;

    y += 22.0;

    // ---- 3-Tab Navigation ----
    NSSegmentedControl *tabs = [NSSegmentedControl segmentedControlWithLabels:@[
                                    LBStr(@"Дисплей", @"Display"),
                                    LBStr(@"Цвет и Инструменты", @"Color & Tools"),
                                    LBStr(@"Живые обои", @"Wallpapers")
                                ]
                                                                 trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                       target:self
                                                                       action:@selector(onSelectTab:)];
    tabs.frame = NSMakeRect(12, y, W - 24, 24);
    tabs.selectedSegment = self.activeTab;
    [self.docView addSubview:tabs];
    y += 32.0;

    // ========================================================================
    // TAB 0: DISPLAY (Brightness, Sub-zero, Sync, HDR, DDC, Presets, Modes, HiDPI, Rotation)
    // ========================================================================
    if (self.activeTab == 0) {
        BOOL showExt = !cur->is_builtin;
        CGFloat ddcCardH = showExt ? 240.0 : 124.0;
        NSView *ddcCard = [self makeCardAtY:y width:W height:ddcCardH];
        [self.docView addSubview:ddcCard];
        CGFloat cw = ddcCard.frame.size.width;

        [ddcCard addSubview:[self makeSectionTitle:(cur->is_builtin
                                                    ? LBStr(@"ЯРКОСТЬ И ПРЕСЕТЫ", @"BRIGHTNESS & PRESETS")
                                                    : LBStr(@"УПРАВЛЕНИЕ МОНИТОРОМ (DDC/CI)", @"MONITOR CONTROL (DDC/CI)"))
                                               atX:12 y:8 width:230]];

        // HDR toggle in header (when display supports HDR, e.g. Mi Monitor)
        CGFloat rightX = cw - 10;
        if (showExt) {
            rightX -= 54;
            NSButton *ddcCb = [self makeCheckbox:@"DDC"
                                         checked:cur->ddc_enabled
                                           frame:NSMakeRect(rightX, 7, 54, 18)
                                          action:@selector(onDisplayFlagsChanged:)
                                             tip:LBStr(
                                                 @"Аппаратное управление монитором по DDC/CI (яркость, контраст, громкость, входы, RGB Gain, питание).",
                                                 @"Hardware monitor control over DDC/CI (brightness, contrast, volume, input, RGB gain, power)."
                                             )];
            ddcCb.tag = 301;
            [ddcCard addSubview:ddcCb];
        }
        if (cur->supports_hdr) {
            rightX -= 58;
            NSButton *hdrCb = [self makeCheckbox:@"HDR"
                                         checked:cur->hdr_enabled
                                           frame:NSMakeRect(rightX, 7, 54, 18)
                                          action:@selector(onToggleHDR:)
                                             tip:LBStr(
                                                 @"Быстро включить или выключить режим расширенного динамического диапазона (HDR) на этом мониторе.",
                                                 @"Quickly toggle High Dynamic Range (HDR) mode on this display."
                                             )];
            [ddcCard addSubview:hdrCb];
        }

        // Brightness slider (-50% sub-zero night dimming .. 100%)
        [ddcCard addSubview:[self makeLabel:LBStr(@"Яркость", @"Brightness")
                                       font:[NSFont systemFontOfSize:11.5]
                                      color:[NSColor labelColor]
                                      frame:NSMakeRect(12, 32, 70, 16)]];
        NSSlider *bSlider = [NSSlider sliderWithValue:cur->brightness
                                             minValue:-0.5
                                             maxValue:1.0
                                               target:self
                                               action:@selector(onBrightnessChanged:)];
        bSlider.frame = NSMakeRect(86, 30, cw - 140, 20);
        bSlider.continuous = YES;
        bSlider.toolTip = LBStr(
            @"0..100% — аппаратная яркость (Apple / DDC). Ниже 0% (до -50%) — ночное затемнение ниже аппаратного минимума через Color LUT.",
            @"0..100% controls hardware brightness (Apple / DDC). Below 0% (down to -50%) applies sub-zero software night dimming via Color LUT."
        );
        [ddcCard addSubview:bSlider];

        NSTextField *bVal = [self makeLabel:LBBrightnessString(cur->brightness)
                                       font:[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium]
                                      color:(cur->brightness < 0.0f ? [NSColor systemOrangeColor] : [NSColor labelColor])
                                      frame:NSMakeRect(cw - 50, 32, 38, 16)];
        bVal.alignment = NSTextAlignmentRight;
        [ddcCard addSubview:bVal];
        self.brightnessValLabel = bVal;

        // Brightness Sync + Quick Presets row
        NSButton *syncCb = [self makeCheckbox:LBStr(@"Синхр. все экраны", @"Sync all displays")
                                      checked:snap->sync_brightness
                                        frame:NSMakeRect(12, 60, 146, 18)
                                       action:@selector(onGlobalOptionsChanged:)
                                          tip:LBStr(
                                              @"Связать яркость всех подключённых мониторов: изменение ползунка или клавиш регулирует все экраны синхронно.",
                                              @"Sync brightness across all connected displays when moving the slider or using brightness keys."
                                          )];
        syncCb.tag = 206;
        [ddcCard addSubview:syncCb];

        // Quick Presets (Day / Evening / Gaming)
        CGFloat py = 88.0;
        [ddcCard addSubview:[self makeLabel:LBStr(@"Пресеты:", @"Presets:")
                                       font:[NSFont systemFontOfSize:11]
                                      color:[NSColor secondaryLabelColor]
                                      frame:NSMakeRect(12, py + 3, 62, 16)]];
        NSArray *presetSpecs = @[
            @[LBStr(@"☀ День", @"☀ Day"), @0, LBStr(@"Яркость 85%, нейтральный LUT, Night Shift выкл.", @"85% brightness, neutral LUT, Night Shift off.")],
            @[LBStr(@"☾ Вечер", @"☾ Evening"), @1, LBStr(@"Яркость 40%, тёплый LUT (+24%), Night Shift вкл.", @"40% brightness, warm LUT (+24%), Night Shift on.")],
            @[LBStr(@"⚡ Игры", @"⚡ Gaming"), @2, LBStr(@"Яркость 100%, чёткий LUT (+9.4%/+10%), макс. герцовка (180Hz).", @"100% brightness, crisp LUT (+9.4%/+10%), max refresh rate (180Hz).")]
        ];
        CGFloat px = 78.0;
        CGFloat pbw = (cw - px - 12 - 12) / 3.0;
        for (NSArray *ps in presetSpecs) {
            NSButton *pb = [NSButton buttonWithTitle:ps[0] target:self action:@selector(onApplyPreset:)];
            pb.bezelStyle = NSBezelStyleRounded;
            pb.controlSize = NSControlSizeSmall;
            pb.tag = [ps[1] integerValue];
            pb.toolTip = ps[2];
            pb.frame = NSMakeRect(px, py, pbw, 22);
            [ddcCard addSubview:pb];
            px += pbw + 6.0;
        }

        if (showExt) {
            // DDC Hardware Contrast
            float dcVal = cur->contrast_ddc >= 0.0f ? cur->contrast_ddc : 0.75f;
            [ddcCard addSubview:[self makeLabel:LBStr(@"Контраст", @"Contrast")
                                           font:[NSFont systemFontOfSize:11.5]
                                          color:[NSColor labelColor]
                                          frame:NSMakeRect(12, 122, 70, 16)]];
            NSSlider *cSlider = [NSSlider sliderWithValue:dcVal minValue:0.0 maxValue:1.0 target:self action:@selector(onDdcContrastChanged:)];
            cSlider.frame = NSMakeRect(86, 120, cw - 140, 20);
            cSlider.continuous = YES;
            cSlider.enabled = cur->ddc_available && cur->ddc_enabled;
            cSlider.toolTip = LBStr(@"Аппаратный контраст самого монитора по DDC/CI (VCP 0x12).", @"Hardware monitor contrast via DDC/CI (VCP 0x12).");
            [ddcCard addSubview:cSlider];

            NSTextField *cVal = [self makeLabel:[NSString stringWithFormat:@"%d%%", (int)lroundf(dcVal * 100.0f)]
                                           font:[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular]
                                          color:[NSColor secondaryLabelColor]
                                          frame:NSMakeRect(cw - 50, 122, 38, 16)];
            cVal.alignment = NSTextAlignmentRight;
            [ddcCard addSubview:cVal];
            self.ddcContrastValLabel = cVal;

            // DDC Hardware Volume
            float dvVal = cur->volume_ddc >= 0.0f ? cur->volume_ddc : 0.5f;
            [ddcCard addSubview:[self makeLabel:LBStr(@"Громкость", @"Volume")
                                           font:[NSFont systemFontOfSize:11.5]
                                          color:[NSColor labelColor]
                                          frame:NSMakeRect(12, 150, 70, 16)]];
            NSSlider *vSlider = [NSSlider sliderWithValue:dvVal minValue:0.0 maxValue:1.0 target:self action:@selector(onDdcVolumeChanged:)];
            vSlider.frame = NSMakeRect(86, 148, cw - 140, 20);
            vSlider.continuous = YES;
            vSlider.enabled = cur->ddc_available && cur->ddc_enabled;
            vSlider.toolTip = LBStr(@"Аппаратная громкость динамиков/аудиовыхода монитора по DDC/CI (VCP 0x62).", @"Hardware speaker/headphone volume via DDC/CI (VCP 0x62).");
            [ddcCard addSubview:vSlider];

            NSTextField *vVal = [self makeLabel:[NSString stringWithFormat:@"%d%%", (int)lroundf(dvVal * 100.0f)]
                                           font:[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular]
                                          color:[NSColor secondaryLabelColor]
                                          frame:NSMakeRect(cw - 50, 150, 38, 16)];
            vVal.alignment = NSTextAlignmentRight;
            [ddcCard addSubview:vVal];
            self.ddcVolumeValLabel = vVal;

            // DDC Input Source + Standby Power button
            [ddcCard addSubview:[self makeLabel:LBStr(@"Вход (DDC):", @"Input (DDC):")
                                           font:[NSFont systemFontOfSize:11]
                                          color:[NSColor secondaryLabelColor]
                                          frame:NSMakeRect(12, 180, 74, 16)]];
            NSPopUpButton *inPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(88, 176, cw - 180, 22) pullsDown:NO];
            inPop.controlSize = NSControlSizeSmall;
            inPop.enabled = cur->ddc_available && cur->ddc_enabled;
            inPop.toolTip = LBStr(@"Переключить видеовход внешнего монитора по DDC/CI (VCP 0x60).", @"Switch external monitor input source via DDC/CI (VCP 0x60).");
            NSArray *inputs = @[
                @[LBStr(@"Выбрать вход…", @"Switch input…"), @0],
                @[@"DisplayPort 1", @15], @[@"DisplayPort 2", @16],
                @[@"HDMI 1", @17], @[@"HDMI 2", @18], @[@"HDMI 3", @19],
                @[@"USB-C / TB 1", @25], @[@"USB-C / TB 2", @26],
            ];
            for (NSArray *pair in inputs) {
                NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:pair[0] action:nil keyEquivalent:@""];
                mi.tag = [pair[1] integerValue];
                [inPop.menu addItem:mi];
            }
            inPop.target = self;
            inPop.action = @selector(onSelectDdcInput:);
            [ddcCard addSubview:inPop];

            NSButton *pwrBtn = [NSButton buttonWithTitle:LBStr(@"⏻ Сон", @"⏻ Sleep") target:self action:@selector(onDdcPowerStandby:)];
            pwrBtn.bezelStyle = NSBezelStyleRounded;
            pwrBtn.controlSize = NSControlSizeSmall;
            pwrBtn.enabled = cur->ddc_available && cur->ddc_enabled;
            pwrBtn.frame = NSMakeRect(cw - 86, 176, 74, 22);
            pwrBtn.toolTip = LBStr(@"Перевести внешний монитор в режим ожидания (Standby) по команде DDC/CI (VCP 0xD6).", @"Put external monitor into hardware standby via DDC/CI (VCP 0xD6).");
            [ddcCard addSubview:pwrBtn];

            NSButton *dimCb = [self makeCheckbox:LBStr(@"Затемнять монитор при блокировке экрана", @"Dim monitor on lock screen")
                                         checked:cur->dim_on_lock
                                           frame:NSMakeRect(12, 210, cw - 24, 18)
                                          action:@selector(onDisplayFlagsChanged:)
                                             tip:LBStr(
                                                 @"При блокировке macOS сбрасывает яркость внешнего монитора в 0 (DDC + LUT) и возвращает после разблокировки.",
                                                 @"Dims this external monitor to 0% (DDC + LUT) on lock screen and restores brightness on unlock."
                                             )];
            dimCb.tag = 302;
            [ddcCard addSubview:dimCb];
        }

        y += ddcCardH + 10.0;

        // ---- CARD: RESOLUTION, HiDPI, ROTATION, MAIN DISPLAY ----
        BOOL hasFavs = cur->favorite_count > 0;
        CGFloat modeCardH = hasFavs ? 148.0 : 120.0;
        NSView *modeCard = [self makeCardAtY:y width:W height:modeCardH];
        [self.docView addSubview:modeCard];

        [modeCard addSubview:[self makeSectionTitle:LBStr(@"РАЗРЕШЕНИЕ, HIDPI И ОРИЕНТАЦИЯ", @"RESOLUTION, HIDPI & ORIENTATION")
                                                atX:12 y:8 width:270]];

        NSButton *hidpiCb = [self makeCheckbox:@"HiDPI"
                                       checked:cur->current_is_hidpi
                                         frame:NSMakeRect(cw - 70, 7, 60, 18)
                                        action:@selector(onToggleHiDPI:)
                                           tip:LBStr(
                                               @"Включить или выключить Retina-масштабирование (HiDPI). Запоминает последний режим каждого типа.",
                                               @"Toggle Retina HiDPI scaling on or off while remembering your previous mode of each kind."
                                           )];
        hidpiCb.enabled = (cur->has_hidpi_modes && cur->has_lodpi_modes);
        [modeCard addSubview:hidpiCb];

        CGFloat my = 30.0;
        if (hasFavs) {
            CGFloat fx = 12.0;
            for (size_t fi = 0; fi < cur->favorite_count && fi < 3; fi++) {
                CFavoriteMode *fm = &cur->favorites[fi];
                NSButton *fb = [NSButton buttonWithTitle:LBCString(fm->label) target:self action:@selector(onSelectFavoriteMode:)];
                fb.bezelStyle = NSBezelStyleRounded;
                fb.controlSize = NSControlSizeSmall;
                fb.tag = (NSInteger)fi;
                fb.toolTip = LBStr(@"Быстрое переключение на избранный режим.", @"One-click switch to this favorite mode.");
                [fb sizeToFit];
                CGFloat bw = fmin(fb.frame.size.width + 6, (cw - 24 - 6) / 2.0);
                if (fx + bw > cw - 10) break;
                fb.frame = NSMakeRect(fx, my, bw, 22);
                [modeCard addSubview:fb];
                fx += bw + 6.0;
            }
            my += 28.0;
        }

        NSPopUpButton *modePop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12, my, cw - 58, 22) pullsDown:NO];
        modePop.controlSize = NSControlSizeSmall;
        modePop.toolTip = LBStr(@"Доступные режимы разрешения, частоты обновления (Hz) и HiDPI.", @"Available resolutions, refresh rates (Hz), and HiDPI modes.");
        NSInteger curModeIdx = 0;
        for (size_t mi = 0; mi < cur->mode_count; mi++) {
            CDisplayMode *m = &cur->modes[mi];
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:LBCString(m->label) action:nil keyEquivalent:@""];
            item.tag = (NSInteger)m->mode_id;
            [modePop.menu addItem:item];
            if (m->is_current || m->mode_id == cur->current_mode_id) curModeIdx = (NSInteger)mi;
        }
        if (cur->mode_count > 0) [modePop selectItemAtIndex:curModeIdx];
        modePop.target = self;
        modePop.action = @selector(onSelectDisplayMode:);
        [modeCard addSubview:modePop];

        NSButton *starBtn = [NSButton buttonWithTitle:(cur->current_mode_is_favorite ? @"★" : @"☆")
                                               target:self
                                               action:@selector(onToggleFavoriteMode:)];
        starBtn.bezelStyle = NSBezelStyleRounded;
        starBtn.controlSize = NSControlSizeSmall;
        starBtn.frame = NSMakeRect(cw - 42, my, 30, 22);
        starBtn.toolTip = LBStr(@"Добавить/удалить текущий режим из избранного.", @"Add or remove current mode from favorites.");
        [modeCard addSubview:starBtn];
        my += 28.0;

        // Rotation + Make Main row
        [modeCard addSubview:[self makeLabel:LBStr(@"Поворот:", @"Rotate:")
                                        font:[NSFont systemFontOfSize:11]
                                       color:[NSColor secondaryLabelColor]
                                       frame:NSMakeRect(12, my + 2, 54, 16)]];
        NSSegmentedControl *rotSeg = [NSSegmentedControl segmentedControlWithLabels:@[@"0°", @"90°", @"180°", @"270°"]
                                                                       trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                             target:self
                                                                             action:@selector(onSelectRotation:)];
        rotSeg.controlSize = NSControlSizeSmall;
        rotSeg.frame = NSMakeRect(68, my, 168, 20);
        rotSeg.selectedSegment = (cur->rotation == 90) ? 1 : (cur->rotation == 180 ? 2 : (cur->rotation == 270 ? 3 : 0));
        rotSeg.toolTip = LBStr(@"Повернуть ориентацию экрана (удобно для вертикальных мониторов).", @"Rotate display orientation (0°, 90°, 180°, 270°).");
        [modeCard addSubview:rotSeg];

        NSButton *mainBtn = [NSButton buttonWithTitle:(cur->is_main
                                                       ? LBStr(@"★ Основной", @"★ Main")
                                                       : LBStr(@"Сделать осн.", @"Make Main"))
                                               target:self
                                               action:@selector(onMakeMainDisplay:)];
        mainBtn.bezelStyle = NSBezelStyleRounded;
        mainBtn.controlSize = NSControlSizeSmall;
        mainBtn.enabled = !cur->is_main;
        mainBtn.frame = NSMakeRect(cw - 134, my - 1, 122, 22);
        mainBtn.toolTip = LBStr(
            @"Назначить этот монитор основным экраном macOS (переносит Dock и главную панель меню).",
            @"Make this monitor the primary macOS display (moves menu bar origin to this display)."
        );
        [modeCard addSubview:mainBtn];
        my += 28.0;

        NSButton *protCb = [self makeCheckbox:LBStr(
                                          @"Защита режима (после сна и переподключения)",
                                          @"Protect mode (restore after sleep & reconnect)"
                                      )
                                      checked:cur->protect_mode
                                        frame:NSMakeRect(12, my, cw - 24, 18)
                                       action:@selector(onDisplayFlagsChanged:)
                                          tip:LBStr(
                                              @"Автоматически восстанавливает выбранное разрешение, HiDPI и герцовку (Hz) после сна или переподключения монитора.",
                                              @"Automatically restores your resolution, HiDPI scaling, and refresh rate (Hz) after sleep or display reconnect."
                                          )];
        protCb.tag = 303;
        [modeCard addSubview:protCb];

        y += modeCardH + 10.0;
    }

    // ========================================================================
    // TAB 1: COLOR & TOOLS (Color LUT + Temp, DDC RGB Gain, Night Shift, ICC, Virtual Display, PiP)
    // ========================================================================
    else if (self.activeTab == 1) {
        // ---- CARD: SOFTWARE COLOR LUT + TEMPERATURE ----
        CGFloat lutCardH = 140.0;
        NSView *lutCard = [self makeCardAtY:y width:W height:lutCardH];
        [self.docView addSubview:lutCard];
        CGFloat cw = lutCard.frame.size.width;

        [lutCard addSubview:[self makeSectionTitle:LBStr(@"ЦВЕТОКОРРЕКЦИЯ И ТЕМПЕРАТУРА (LUT)", @"COLOR LUT & TEMPERATURE")
                                               atX:12 y:8 width:270]];

        NSButton *resetLutBtn = [NSButton buttonWithTitle:LBStr(@"Сброс", @"Reset") target:self action:@selector(onResetColorLut:)];
        resetLutBtn.bezelStyle = NSBezelStyleRecessed;
        resetLutBtn.controlSize = NSControlSizeMini;
        resetLutBtn.frame = NSMakeRect(cw - 60, 7, 48, 18);
        resetLutBtn.toolTip = LBStr(@"Сбросить Contrast, Gain, Gamma и температуру к 0%.", @"Reset Contrast, Gain, Gamma, and Temperature to 0%.");
        [lutCard addSubview:resetLutBtn];

        // Contrast
        [lutCard addSubview:[self makeLabel:LBStr(@"Контраст", @"Contrast") font:[NSFont systemFontOfSize:11] color:[NSColor labelColor] frame:NSMakeRect(12, 32, 74, 16)]];
        NSSlider *lcSlider = [NSSlider sliderWithValue:cur->lut_contrast minValue:-0.5 maxValue:0.5 target:self action:@selector(onColorLutChanged:)];
        lcSlider.frame = NSMakeRect(90, 30, cw - 148, 20);
        lcSlider.continuous = YES;
        lcSlider.toolTip = LBStr(@"Программная контрастность через GPU Color LUT.", @"Software contrast curve via GPU Color LUT.");
        [lutCard addSubview:lcSlider];
        self.lutContrastSlider = lcSlider;
        NSTextField *lcVal = [self makeLabel:[NSString stringWithFormat:@"%+.1f%%", cur->lut_contrast * 100.0f] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 54, 32, 42, 16)];
        lcVal.alignment = NSTextAlignmentRight;
        [lutCard addSubview:lcVal];
        self.lutContrastValLabel = lcVal;

        // Gain
        [lutCard addSubview:[self makeLabel:@"Gain" font:[NSFont systemFontOfSize:11] color:[NSColor labelColor] frame:NSMakeRect(12, 58, 74, 16)]];
        NSSlider *lgSlider = [NSSlider sliderWithValue:cur->lut_gain minValue:-0.5 maxValue:0.5 target:self action:@selector(onColorLutChanged:)];
        lgSlider.frame = NSMakeRect(90, 56, cw - 148, 20);
        lgSlider.continuous = YES;
        lgSlider.toolTip = LBStr(@"Усиление светлых тонов (как Gain в BetterDisplay).", @"Luminance highlight gain multiplier (matches BetterDisplay Gain).");
        [lutCard addSubview:lgSlider];
        self.lutGainSlider = lgSlider;
        NSTextField *lgVal = [self makeLabel:[NSString stringWithFormat:@"%+.1f%%", cur->lut_gain * 100.0f] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 54, 58, 42, 16)];
        lgVal.alignment = NSTextAlignmentRight;
        [lutCard addSubview:lgVal];
        self.lutGainValLabel = lgVal;

        // Gamma
        [lutCard addSubview:[self makeLabel:LBStr(@"Гамма", @"Gamma") font:[NSFont systemFontOfSize:11] color:[NSColor labelColor] frame:NSMakeRect(12, 84, 74, 16)]];
        NSSlider *lmSlider = [NSSlider sliderWithValue:cur->lut_gamma minValue:-0.5 maxValue:0.5 target:self action:@selector(onColorLutChanged:)];
        lmSlider.frame = NSMakeRect(90, 82, cw - 148, 20);
        lmSlider.continuous = YES;
        lmSlider.toolTip = LBStr(@"Сдвиг гамма-кривой средних тонов.", @"Midtone gamma curve adjustment.");
        [lutCard addSubview:lmSlider];
        self.lutGammaSlider = lmSlider;
        NSTextField *lmVal = [self makeLabel:[NSString stringWithFormat:@"%+.1f%%", cur->lut_gamma * 100.0f] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 54, 84, 42, 16)];
        lmVal.alignment = NSTextAlignmentRight;
        [lutCard addSubview:lmVal];
        self.lutGammaValLabel = lmVal;

        // Color Temperature (Warmth)
        [lutCard addSubview:[self makeLabel:LBStr(@"Теплота", @"Warmth") font:[NSFont systemFontOfSize:11] color:[NSColor labelColor] frame:NSMakeRect(12, 110, 74, 16)]];
        NSSlider *ltSlider = [NSSlider sliderWithValue:cur->lut_temperature minValue:-0.5 maxValue:0.5 target:self action:@selector(onColorLutChanged:)];
        ltSlider.frame = NSMakeRect(90, 108, cw - 148, 20);
        ltSlider.continuous = YES;
        ltSlider.toolTip = LBStr(@"Цветовая температура экрана: влево холоднее (синее), вправо теплее (уютнее вечером).", @"Software color temperature: left for cooler tint, right for warmer evening tint.");
        [lutCard addSubview:ltSlider];
        self.lutTempSlider = ltSlider;
        NSTextField *ltVal = [self makeLabel:[NSString stringWithFormat:@"%+.1f%%", cur->lut_temperature * 100.0f] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 54, 110, 42, 16)];
        ltVal.alignment = NSTextAlignmentRight;
        [lutCard addSubview:ltVal];
        self.lutTempValLabel = ltVal;

        y += lutCardH + 10.0;

        // ---- CARD: HARDWARE DDC RGB GAIN (for external DDC displays) ----
        if (!cur->is_builtin && cur->ddc_available && cur->ddc_enabled) {
            CGFloat rgbH = 114.0;
            NSView *rgbCard = [self makeCardAtY:y width:W height:rgbH];
            [self.docView addSubview:rgbCard];

            [rgbCard addSubview:[self makeSectionTitle:LBStr(@"АППАРАТНЫЙ БАЛАНС RGB (DDC/CI)", @"HARDWARE RGB GAIN (DDC/CI)")
                                                   atX:12 y:8 width:260]];
            NSButton *rstRgb = [NSButton buttonWithTitle:@"50%" target:self action:@selector(onResetDdcRgb:)];
            rstRgb.bezelStyle = NSBezelStyleRecessed;
            rstRgb.controlSize = NSControlSizeMini;
            rstRgb.frame = NSMakeRect(cw - 54, 7, 42, 18);
            rstRgb.toolTip = LBStr(@"Сбросить аппаратные R/G/B каналы монитора к нейтральным 50%.", @"Reset hardware monitor R/G/B channels to neutral 50%.");
            [rgbCard addSubview:rstRgb];

            float rV = cur->ddc_gain_r >= 0.0f ? cur->ddc_gain_r : 0.5f;
            float gV = cur->ddc_gain_g >= 0.0f ? cur->ddc_gain_g : 0.5f;
            float bV = cur->ddc_gain_b >= 0.0f ? cur->ddc_gain_b : 0.5f;

            [rgbCard addSubview:[self makeLabel:@"Red" font:[NSFont systemFontOfSize:11] color:[NSColor systemRedColor] frame:NSMakeRect(12, 32, 46, 16)]];
            NSSlider *rs = [NSSlider sliderWithValue:rV minValue:0.0 maxValue:1.0 target:self action:@selector(onDdcRgbChanged:)];
            rs.frame = NSMakeRect(62, 30, cw - 118, 20); rs.continuous = YES;
            rs.toolTip = LBStr(@"Аппаратный красный канал матрицы монитора (VCP 0x16).", @"Monitor hardware Red gain (DDC VCP 0x16).");
            [rgbCard addSubview:rs]; self.ddcGainRSlider = rs;
            NSTextField *rl = [self makeLabel:[NSString stringWithFormat:@"%d%%", (int)lroundf(rV * 100)] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 50, 32, 38, 16)];
            rl.alignment = NSTextAlignmentRight; [rgbCard addSubview:rl]; self.ddcGainRValLabel = rl;

            [rgbCard addSubview:[self makeLabel:@"Green" font:[NSFont systemFontOfSize:11] color:[NSColor systemGreenColor] frame:NSMakeRect(12, 58, 46, 16)]];
            NSSlider *gs = [NSSlider sliderWithValue:gV minValue:0.0 maxValue:1.0 target:self action:@selector(onDdcRgbChanged:)];
            gs.frame = NSMakeRect(62, 56, cw - 118, 20); gs.continuous = YES;
            gs.toolTip = LBStr(@"Аппаратный зелёный канал матрицы монитора (VCP 0x18).", @"Monitor hardware Green gain (DDC VCP 0x18).");
            [rgbCard addSubview:gs]; self.ddcGainGSlider = gs;
            NSTextField *gl = [self makeLabel:[NSString stringWithFormat:@"%d%%", (int)lroundf(gV * 100)] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 50, 58, 38, 16)];
            gl.alignment = NSTextAlignmentRight; [rgbCard addSubview:gl]; self.ddcGainGValLabel = gl;

            [rgbCard addSubview:[self makeLabel:@"Blue" font:[NSFont systemFontOfSize:11] color:[NSColor systemBlueColor] frame:NSMakeRect(12, 84, 46, 16)]];
            NSSlider *bs = [NSSlider sliderWithValue:bV minValue:0.0 maxValue:1.0 target:self action:@selector(onDdcRgbChanged:)];
            bs.frame = NSMakeRect(62, 82, cw - 118, 20); bs.continuous = YES;
            bs.toolTip = LBStr(@"Аппаратный синий канал матрицы монитора (VCP 0x1A).", @"Monitor hardware Blue gain (DDC VCP 0x1A).");
            [rgbCard addSubview:bs]; self.ddcGainBSlider = bs;
            NSTextField *bl = [self makeLabel:[NSString stringWithFormat:@"%d%%", (int)lroundf(bV * 100)] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 50, 84, 38, 16)];
            bl.alignment = NSTextAlignmentRight; [rgbCard addSubview:bl]; self.ddcGainBValLabel = bl;

            y += rgbH + 10.0;
        }

        // ---- CARD: NIGHT SHIFT & ICC COLOR PROFILE ----
        CGFloat nsCardH = 92.0;
        NSView *nsCard = [self makeCardAtY:y width:W height:nsCardH];
        [self.docView addSubview:nsCard];

        [nsCard addSubview:[self makeSectionTitle:LBStr(@"NIGHT SHIFT И ЦВЕТОВОЙ ПРОФИЛЬ (ICC)", @"NIGHT SHIFT & ICC COLOR PROFILE")
                                              atX:12 y:8 width:280]];

        BOOL nsOn = [self.nightShift isEnabled];
        float nsStr = [self.nightShift strength];
        NSButton *nsCb = [self makeCheckbox:LBStr(@"Вкл", @"On")
                                    checked:nsOn
                                      frame:NSMakeRect(cw - 58, 7, 48, 18)
                                     action:@selector(onToggleNightShift:)
                                        tip:LBStr(@"Включить или выключить системный macOS Night Shift (уменьшение синего света).", @"Toggle native macOS Night Shift blue-light reduction.")];
        nsCb.enabled = [self.nightShift available];
        [nsCard addSubview:nsCb];

        [nsCard addSubview:[self makeLabel:@"Night Shift" font:[NSFont systemFontOfSize:11] color:[NSColor labelColor] frame:NSMakeRect(12, 32, 74, 16)]];
        NSSlider *nsSlider = [NSSlider sliderWithValue:nsStr minValue:0.0 maxValue:1.0 target:self action:@selector(onNightShiftStrengthChanged:)];
        nsSlider.frame = NSMakeRect(90, 30, cw - 148, 20);
        nsSlider.continuous = YES;
        nsSlider.enabled = [self.nightShift available];
        nsSlider.toolTip = LBStr(@"Интенсивность системного Night Shift (0% — нейтрально, 100% — максимально тёплый экран).", @"System Night Shift strength (0% neutral to 100% warmest).");
        [nsCard addSubview:nsSlider];
        NSTextField *nsVal = [self makeLabel:[NSString stringWithFormat:@"%d%%", (int)lroundf(nsStr * 100.0f)] font:[NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular] color:[NSColor secondaryLabelColor] frame:NSMakeRect(cw - 54, 32, 42, 16)];
        nsVal.alignment = NSTextAlignmentRight;
        [nsCard addSubview:nsVal];
        self.nightShiftValLabel = nsVal;

        // ICC Color Profile Picker
        [nsCard addSubview:[self makeLabel:LBStr(@"Профиль ICC:", @"ICC Profile:") font:[NSFont systemFontOfSize:11] color:[NSColor secondaryLabelColor] frame:NSMakeRect(12, 62, 76, 16)]];
        NSPopUpButton *iccPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(90, 58, cw - 102, 22) pullsDown:NO];
        iccPop.controlSize = NSControlSizeSmall;
        iccPop.toolTip = LBStr(@"Переключить цветовой профиль ColorSync (ICC) для выбранного дисплея.", @"Switch the active ColorSync ICC color profile for this display.");

        NSMenuItem *facItem = [[NSMenuItem alloc] initWithTitle:LBStr(@"Заводской профиль по умолчанию", @"Factory Default Profile") action:nil keyEquivalent:@""];
        facItem.tag = -1;
        [iccPop.menu addItem:facItem];

        BOOL isCustomICC = NO;
        NSURL *curICC = LBCurrentDisplayICCProfileURL(self.selectedDisplayUUID, &isCustomICC);
        NSString *curICCPath = curICC.URLByStandardizingPath.path;
        NSString *curICCName = LBCurrentDisplayICCProfileName(cur->display_id);
        NSInteger selICC = 0;
        NSArray<LBColorProfileItem *> *profiles = self.cachedICCProfiles ?: @[];
        for (NSUInteger pi = 0; pi < profiles.count; pi++) {
            LBColorProfileItem *item = profiles[pi];
            NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:item.name action:nil keyEquivalent:@""];
            mi.tag = (NSInteger)pi;
            [iccPop.menu addItem:mi];
            if (isCustomICC) {
                NSString *itemPath = item.url.URLByStandardizingPath.path;
                if ((curICCPath && [curICCPath isEqualToString:itemPath]) ||
                    (selICC == 0 && curICCName && [curICCName isEqualToString:item.name])) {
                    selICC = (NSInteger)pi + 1;
                }
            }
        }
        [iccPop selectItemAtIndex:selICC];
        iccPop.target = self;
        iccPop.action = @selector(onSelectICCProfile:);
        [nsCard addSubview:iccPop];

        y += nsCardH + 10.0;

        // ---- CARD: VIRTUAL DISPLAY (DUMMY) & PiP STREAM ----
        CGFloat toolCardH = 92.0;
        NSView *toolCard = [self makeCardAtY:y width:W height:toolCardH];
        [self.docView addSubview:toolCard];

        [toolCard addSubview:[self makeSectionTitle:LBStr(@"ВИРТУАЛЬНЫЙ ЭКРАН И ОКНО PIP", @"VIRTUAL DISPLAY & PIP STREAM")
                                                atX:12 y:8 width:290]];

        // Virtual Display controls
        NSPopUpButton *vdPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12, 30, 166, 22) pullsDown:NO];
        vdPop.controlSize = NSControlSizeSmall;
        vdPop.tag = 401;
        [vdPop addItemsWithTitles:@[@"16:9 QHD HiDPI", @"16:9 4K HiDPI", @"16:10 HiDPI"]];
        vdPop.toolTip = LBStr(@"Пропорции и максимальное HiDPI-разрешение создаваемого виртуального монитора.", @"Aspect ratio and HiDPI resolution preset for the virtual display.");
        [toolCard addSubview:vdPop];

        NSButton *vdAdd = [NSButton buttonWithTitle:LBStr(@"+ Создать", @"+ Create") target:self action:@selector(onCreateVirtualDisplay:)];
        vdAdd.bezelStyle = NSBezelStyleRounded;
        vdAdd.controlSize = NSControlSizeSmall;
        vdAdd.enabled = [self.virtualMgr isSupported];
        vdAdd.frame = NSMakeRect(184, 30, 88, 22);
        vdAdd.toolTip = LBStr(@"Создать виртуальный HiDPI-монитор (аналог Dummy в BetterDisplay) без драйверов.", @"Create a native HiDPI virtual display (BetterDisplay Dummy equivalent).");
        [toolCard addSubview:vdAdd];

        NSString *delTitle = self.virtualMgr.count > 0
            ? [NSString stringWithFormat:@"%@ (%lu)", LBStr(@"Убрать", @"Remove"), (unsigned long)self.virtualMgr.count]
            : LBStr(@"Убрать", @"Remove");
        NSButton *vdDel = [NSButton buttonWithTitle:delTitle target:self action:@selector(onDestroyVirtualDisplays:)];
        vdDel.bezelStyle = NSBezelStyleRounded;
        vdDel.controlSize = NSControlSizeSmall;
        vdDel.enabled = (self.virtualMgr.count > 0);
        vdDel.frame = NSMakeRect(278, 30, cw - 290, 22);
        vdDel.toolTip = LBStr(@"Отключить все виртуальные мониторы, созданные LumaBar.", @"Disconnect all virtual displays created by LumaBar.");
        [toolCard addSubview:vdDel];

        // PiP Stream button
        BOOL pipOn = [self.pipCtrl isActive];
        NSButton *pipBtn = [NSButton buttonWithTitle:(pipOn
                                                      ? LBStr(@"✕ Закрыть окно PiP", @"✕ Close PiP Window")
                                                      : LBStr(@"⧉ Открыть PiP-зеркало этого экрана", @"⧉ Open PiP Mirror of This Display"))
                                              target:self
                                              action:@selector(onTogglePiP:)];
        pipBtn.bezelStyle = NSBezelStyleRounded;
        pipBtn.controlSize = NSControlSizeSmall;
        pipBtn.frame = NSMakeRect(12, 60, cw - 24, 22);
        pipBtn.toolTip = LBStr(
            @"Открыть плавающее поверх всех окон зеркало выбранного монитора (или виртуального экрана) через ScreenCaptureKit.",
            @"Open an always-on-top Picture-in-Picture live mirror of the selected (or virtual) display via ScreenCaptureKit."
        );
        [toolCard addSubview:pipBtn];

        y += toolCardH + 10.0;
    }

    // ========================================================================
    // TAB 2: LIVE WALLPAPERS
    // ========================================================================
    else {
        CGFloat wpCardH = 176.0;
        NSView *wpCard = [self makeCardAtY:y width:W height:wpCardH];
        [self.docView addSubview:wpCard];
        CGFloat cw = wpCard.frame.size.width;

        [wpCard addSubview:[self makeSectionTitle:LBStr(@"ЖИВЫЕ ОБОИ (AVFOUNDATION)", @"LIVE WALLPAPER (AVFOUNDATION)")
                                              atX:12 y:8 width:240]];

        NSButton *wpEnable = [self makeCheckbox:LBStr(@"Вкл", @"On")
                                        checked:cur->wallpaper_enabled
                                          frame:NSMakeRect(cw - 60, 7, 50, 18)
                                         action:@selector(onWallpaperOptionsChanged:)
                                            tip:LBStr(@"Включить или отключить живые обои только на выбранном экране.", @"Enable or disable the live wallpaper on this display.")];
        wpEnable.tag = 101;
        [wpCard addSubview:wpEnable];

        NSString *wpName = cur->wallpaper_path
            ? [LBCString(cur->wallpaper_path) lastPathComponent]
            : LBStr(@"Видеофайл не выбран (.mp4 / .mov / .m4v)", @"No video selected (.mp4 / .mov / .m4v)");
        NSTextField *wpFileLbl = [self makeLabel:wpName
                                            font:[NSFont systemFontOfSize:12 weight:(cur->wallpaper_path ? NSFontWeightMedium : NSFontWeightRegular)]
                                           color:(cur->wallpaper_path ? [NSColor labelColor] : [NSColor secondaryLabelColor])
                                           frame:NSMakeRect(12, 32, cw - 138, 18)];
        wpFileLbl.toolTip = cur->wallpaper_path ? LBCString(cur->wallpaper_path) : wpName;
        [wpCard addSubview:wpFileLbl];

        NSButton *pickBtn = [NSButton buttonWithTitle:LBStr(@"Выбрать…", @"Choose…") target:self action:@selector(onChooseWallpaper:)];
        pickBtn.bezelStyle = NSBezelStyleRounded;
        pickBtn.controlSize = NSControlSizeSmall;
        pickBtn.frame = NSMakeRect(cw - 122, 29, 78, 22);
        pickBtn.toolTip = LBStr(@"Выбрать видеофайл (.mp4, .mov, .m4v) для бесшовного цикла на этом экране.", @"Choose a video file (.mp4, .mov, .m4v) to loop seamlessly on this display.");
        [wpCard addSubview:pickBtn];

        NSButton *clearBtn = [NSButton buttonWithTitle:@"✕" target:self action:@selector(onClearWallpaper:)];
        clearBtn.bezelStyle = NSBezelStyleRounded;
        clearBtn.controlSize = NSControlSizeSmall;
        clearBtn.frame = NSMakeRect(cw - 40, 29, 28, 22);
        clearBtn.enabled = (cur->wallpaper_path != NULL);
        clearBtn.toolTip = LBStr(@"Убрать живые обои на этом экране.", @"Remove live wallpaper from this display.");
        [wpCard addSubview:clearBtn];

        [wpCard addSubview:[self makeLabel:LBStr(@"Масштаб:", @"Scale:") font:[NSFont systemFontOfSize:11] color:[NSColor secondaryLabelColor] frame:NSMakeRect(12, 60, 58, 16)]];
        NSSegmentedControl *fillSeg = [NSSegmentedControl segmentedControlWithLabels:@[LBStr(@"Заполнить", @"Fill"), LBStr(@"Вместить", @"Fit")]
                                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                              target:self
                                                                              action:@selector(onWallpaperOptionsChanged:)];
        fillSeg.controlSize = NSControlSizeSmall;
        fillSeg.frame = NSMakeRect(72, 57, 134, 20);
        fillSeg.selectedSegment = cur->wallpaper_fill == 1 ? 1 : 0;
        fillSeg.tag = 102;
        fillSeg.toolTip = LBStr(@"«Заполнить» — без чёрных полос; «Вместить» — показать весь кадр целиком.", @"Fill: cover screen without bars; Fit: show full frame.");
        [wpCard addSubview:fillSeg];

        [wpCard addSubview:[self makeLabel:LBStr(@"Скор.:", @"Speed:") font:[NSFont systemFontOfSize:11] color:[NSColor secondaryLabelColor] frame:NSMakeRect(216, 60, 44, 16)]];
        NSPopUpButton *ratePop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(262, 56, cw - 274, 22) pullsDown:NO];
        ratePop.controlSize = NSControlSizeSmall;
        NSArray<NSNumber *> *rates = @[@0.5, @0.75, @1.0, @1.25, @1.5];
        NSInteger bestRateIdx = 2;
        float bestDiff = 99.0f;
        for (NSUInteger ri = 0; ri < rates.count; ri++) {
            float rv = rates[ri].floatValue;
            [ratePop addItemWithTitle:[NSString stringWithFormat:@"%.3g×", rv]];
            if (fabsf(rv - cur->wallpaper_rate) < bestDiff) {
                bestDiff = fabsf(rv - cur->wallpaper_rate);
                bestRateIdx = (NSInteger)ri;
            }
        }
        [ratePop selectItemAtIndex:bestRateIdx];
        ratePop.target = self;
        ratePop.action = @selector(onWallpaperOptionsChanged:);
        ratePop.tag = 103;
        ratePop.toolTip = LBStr(@"Скорость воспроизведения видеообоев.", @"Live wallpaper playback speed.");
        [wpCard addSubview:ratePop];

        [wpCard addSubview:[self makeLabel:LBStr(@"Звук видео:", @"Video audio:") font:[NSFont systemFontOfSize:11] color:[NSColor secondaryLabelColor] frame:NSMakeRect(12, 88, 74, 16)]];
        NSSlider *wpVolSlider = [NSSlider sliderWithValue:cur->wallpaper_volume minValue:0.0 maxValue:1.0 target:self action:@selector(onWallpaperVolumeChanged:)];
        wpVolSlider.frame = NSMakeRect(88, 86, cw - 144, 20);
        wpVolSlider.continuous = YES;
        wpVolSlider.tag = 104;
        wpVolSlider.toolTip = LBStr(@"Громкость звуковой дорожки видеообоев (по умолчанию выключена).", @"Audio volume of the wallpaper video (muted by default).");
        [wpCard addSubview:wpVolSlider];

        NSTextField *wpVolLbl = [self makeLabel:(cur->wallpaper_volume <= 0.005f ? LBStr(@"Выкл", @"Off") : [NSString stringWithFormat:@"%d%%", (int)lroundf(cur->wallpaper_volume * 100)])
                                           font:[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular]
                                          color:[NSColor secondaryLabelColor]
                                          frame:NSMakeRect(cw - 52, 88, 40, 16)];
        wpVolLbl.alignment = NSTextAlignmentRight;
        [wpCard addSubview:wpVolLbl];
        self.wpVolValLabel = wpVolLbl;

        [wpCard addSubview:[self makeLabel:LBStr(@"Автопауза:", @"Auto-pause:") font:[NSFont systemFontOfSize:11] color:[NSColor secondaryLabelColor] frame:NSMakeRect(12, 118, 72, 16)]];
        NSButton *cbFs = [self makeCheckbox:@"Fullscreen"
                                    checked:snap->pause_on_fullscreen
                                      frame:NSMakeRect(88, 116, 100, 18)
                                     action:@selector(onGlobalOptionsChanged:)
                                        tip:LBStr(@"Ставить обои на паузу, когда экран перекрыт полноэкранным или развёрнутым окном.", @"Pause live wallpaper when covered by a fullscreen or maximized window.")];
        cbFs.tag = 201;
        [wpCard addSubview:cbFs];

        NSButton *cbBat = [self makeCheckbox:LBStr(@"От батареи", @"On battery")
                                     checked:snap->pause_on_battery
                                       frame:NSMakeRect(198, 116, 116, 18)
                                      action:@selector(onGlobalOptionsChanged:)
                                         tip:LBStr(@"Ставить живые обои на паузу при работе от аккумулятора.", @"Pause live wallpapers while running on battery power.")];
        cbBat.tag = 202;
        [wpCard addSubview:cbBat];

        NSButton *cbKeepLock = [self makeCheckbox:LBStr(@"Не ставить на паузу при экране блокировки", @"Keep playing on lock screen")
                                          checked:(!snap->pause_on_lock)
                                            frame:NSMakeRect(12, 146, cw - 24, 18)
                                           action:@selector(onGlobalOptionsChanged:)
                                              tip:LBStr(@"Если включено, видеообои продолжают работать при блокировке экрана без паузы.", @"Keep live wallpapers running during lock screen instead of pausing.")];
        cbKeepLock.tag = 203;
        [wpCard addSubview:cbKeepLock];

        y += wpCardH + 10.0;
    }

    // ========================================================================
    // PERSISTENT FOOTER (OSD, Media Keys, Launch at Login, Import, Version, Quit)
    // ========================================================================
    NSButton *osdCb = [self makeCheckbox:@"OSD"
                                 checked:snap->show_osd
                                   frame:NSMakeRect(14, y, 52, 18)
                                  action:@selector(onGlobalOptionsChanged:)
                                     tip:LBStr(@"Показывать полупрозрачный HUD при регулировке яркости/громкости клавишами.", @"Show translucent OSD HUD when using brightness/volume keys.")];
    osdCb.tag = 205;
    [self.docView addSubview:osdCb];

    NSButton *keysCb = [self makeCheckbox:LBStr(@"Клавиши", @"Media keys")
                                  checked:snap->intercept_media_keys
                                    frame:NSMakeRect(68, y, 96, 18)
                                   action:@selector(onGlobalOptionsChanged:)
                                      tip:LBStr(@"Перехват клавиш яркости/звука для внешних DDC мониторов (требует Универсальный доступ).", @"Intercept brightness/volume keys for external DDC displays (requires Accessibility).")];
    keysCb.tag = 204;
    [self.docView addSubview:keysCb];

    BOOL loginOn = ([SMAppService mainAppService].status == SMAppServiceStatusEnabled);
    NSButton *loginCb = [self makeCheckbox:LBStr(@"Автозапуск", @"At login")
                                   checked:loginOn
                                     frame:NSMakeRect(166, y, 98, 18)
                                    action:@selector(onToggleLaunchAtLogin:)
                                       tip:LBStr(@"Автоматически запускать LumaBar при входе в macOS (SMAppService).", @"Launch LumaBar automatically when signing in to macOS (SMAppService).")];
    [self.docView addSubview:loginCb];

    NSButton *impBtn = [NSButton buttonWithTitle:LBStr(@"Импорт BD", @"Import BD")
                                          target:self
                                          action:@selector(onImportBetterDisplay:)];
    impBtn.bezelStyle = NSBezelStyleRounded;
    impBtn.controlSize = NSControlSizeSmall;
    impBtn.frame = NSMakeRect(W - 102, y - 2, 90, 22);
    impBtn.toolTip = LBStr(@"Импортировать профили, Color LUT, избранные режимы и DDC из BetterDisplay.", @"Import monitor profiles, Color LUTs, favorites, and DDC settings from BetterDisplay.");
    [self.docView addSubview:impBtn];

    y += 28.0;

    [self.docView addSubview:[self makeLabel:[NSString stringWithFormat:@"LumaBar v%s (build %s)", LUMABAR_VERSION, LUMABAR_BUILD]
                                        font:[NSFont systemFontOfSize:10.5]
                                       color:[NSColor tertiaryLabelColor]
                                       frame:NSMakeRect(14, y + 2, 220, 16)]];

    NSButton *quitBtn = [NSButton buttonWithTitle:LBStr(@"Выход", @"Quit") target:self action:@selector(onQuit:)];
    quitBtn.bezelStyle = NSBezelStyleRounded;
    quitBtn.controlSize = NSControlSizeSmall;
    quitBtn.frame = NSMakeRect(W - 76, y - 1, 64, 22);
    quitBtn.toolTip = LBStr(@"Завершить LumaBar и остановить живые обои.", @"Quit LumaBar and stop live wallpapers.");
    [self.docView addSubview:quitBtn];

    y += 30.0;

    self.docView.frame = NSMakeRect(0, 0, W, y);
    CGFloat popH = fmin(700.0, fmax(340.0, y));
    self.popover.contentSize = NSMakeSize(W, popH);
    [self.scrollView.contentView scrollToPoint:NSZeroPoint];
    [self.scrollView reflectScrolledClipView:self.scrollView.contentView];

    lumabar_free_snapshot(snap);
}

// ============================================================================
// UI Actions
// ============================================================================

- (void)onSelectTab:(NSSegmentedControl *)sender {
    self.activeTab = sender.selectedSegment;
    [self rebuildUI];
}

- (void)onSelectDisplay:(NSSegmentedControl *)sender {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (snap && (size_t)sender.selectedSegment < snap->display_count) {
        self.selectedDisplayId = snap->displays[sender.selectedSegment].display_id;
    }
    lumabar_free_snapshot(snap);
    [self rebuildUI];
}

- (void)onToggleGlobalPause:(id)sender {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap) return;
    lumabar_set_global_options(
        snap->pause_on_fullscreen,
        snap->pause_on_battery,
        snap->pause_on_lock,
        snap->intercept_media_keys,
        snap->show_osd,
        snap->sync_brightness,
        !snap->wallpapers_paused
    );
    lumabar_free_snapshot(snap);

    CEngineSnapshot *updated = lumabar_get_snapshot();
    [self.wallpaperMgr evaluatePlaybackWithSnapshot:updated];
    lumabar_free_snapshot(updated);
    [self rebuildUI];
}

- (void)onRefreshDisplays:(id)sender {
    lumabar_refresh_displays(true);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        lumabar_probe_ddc();
        NSArray<LBColorProfileItem *> *profiles = LBInstalledDisplayICCProfiles();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.cachedICCProfiles = profiles;
            CEngineSnapshot *snap = lumabar_get_snapshot();
            [self.wallpaperMgr syncWithSnapshot:snap];
            lumabar_free_snapshot(snap);
            [self showToast:LBStr(@"Дисплеи и DDC обновлены", @"Displays and DDC refreshed")];
            [self rebuildUI];
        });
    });
}

- (void)onChooseWallpaper:(id)sender {
    uint32_t targetId = self.selectedDisplayId;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = LBStr(@"Выберите видео для живых обоев", @"Choose a live wallpaper video");
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.allowedContentTypes = @[UTTypeMPEG4Movie, UTTypeQuickTimeMovie, UTTypeMovie, UTTypeVideo];

    [self.popover performClose:nil];
    [NSApp activateIgnoringOtherApps:YES];

    [panel beginWithCompletionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK && panel.URL) {
            NSString *path = panel.URL.path;
            CActionResult r = lumabar_set_wallpaper(targetId, path.UTF8String);
            lumabar_free_string(r.message);

            CEngineSnapshot *snap = lumabar_get_snapshot();
            [self.wallpaperMgr syncWithSnapshot:snap];
            lumabar_free_snapshot(snap);

            [self showToast:[NSString stringWithFormat:@"%@: %@", LBStr(@"Обои", @"Wallpaper"), path.lastPathComponent]];
            [self rebuildUI];
            [self.popover showRelativeToRect:self.statusItem.button.bounds
                                      ofView:self.statusItem.button
                               preferredEdge:NSRectEdgeMinY];
            [self installOutsideClickMonitor];
        }
    }];
}

- (void)onClearWallpaper:(id)sender {
    CActionResult r = lumabar_set_wallpaper(self.selectedDisplayId, "");
    lumabar_free_string(r.message);
    CEngineSnapshot *snap = lumabar_get_snapshot();
    [self.wallpaperMgr syncWithSnapshot:snap];
    lumabar_free_snapshot(snap);
    [self showToast:LBStr(@"Живые обои отключены на этом экране", @"Live wallpaper cleared on this display")];
    [self rebuildUI];
}

- (void)onWallpaperOptionsChanged:(id)sender {
    NSButton *enableCb = [self.docView viewWithTag:101];
    NSSegmentedControl *fillSeg = [self.docView viewWithTag:102];
    NSPopUpButton *ratePop = [self.docView viewWithTag:103];
    NSSlider *volSlider = [self.docView viewWithTag:104];

    NSArray<NSNumber *> *rates = @[@0.5, @0.75, @1.0, @1.25, @1.5];
    NSInteger rIdx = ratePop ? ratePop.indexOfSelectedItem : 2;
    if (rIdx < 0 || rIdx >= (NSInteger)rates.count) rIdx = 2;

    BOOL enabled = enableCb ? (enableCb.state == NSControlStateValueOn) : YES;
    uint8_t fill = (fillSeg && fillSeg.selectedSegment == 1) ? 1 : 0;
    float rate = rates[rIdx].floatValue;
    float vol = volSlider ? volSlider.floatValue : 0.0f;

    CActionResult r = lumabar_set_wallpaper_options(self.selectedDisplayId, enabled, fill, rate, vol);
    lumabar_free_string(r.message);

    CEngineSnapshot *snap = lumabar_get_snapshot();
    [self.wallpaperMgr syncWithSnapshot:snap];
    lumabar_free_snapshot(snap);
    if (self.headerStatusLabel) self.headerStatusLabel.stringValue = self.wallpaperMgr.statusSummary ?: @"";
}

- (void)onWallpaperVolumeChanged:(NSSlider *)sender {
    float vol = sender.floatValue;
    if (self.wpVolValLabel) {
        self.wpVolValLabel.stringValue = (vol <= 0.005f)
            ? LBStr(@"Выкл", @"Off")
            : [NSString stringWithFormat:@"%d%%", (int)lroundf(vol * 100.0f)];
    }
    [self onWallpaperOptionsChanged:sender];
}

- (void)onGlobalOptionsChanged:(id)sender {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap) return;

    NSButton *cbFs = [self.docView viewWithTag:201];
    NSButton *cbBat = [self.docView viewWithTag:202];
    NSButton *cbKeepLock = [self.docView viewWithTag:203];
    NSButton *cbKeys = [self.docView viewWithTag:204];
    NSButton *cbOsd = [self.docView viewWithTag:205];
    NSButton *cbSync = [self.docView viewWithTag:206];

    BOOL pFs = cbFs ? (cbFs.state == NSControlStateValueOn) : snap->pause_on_fullscreen;
    BOOL pBat = cbBat ? (cbBat.state == NSControlStateValueOn) : snap->pause_on_battery;
    BOOL pLock = cbKeepLock ? (cbKeepLock.state != NSControlStateValueOn) : snap->pause_on_lock;
    BOOL keys = cbKeys ? (cbKeys.state == NSControlStateValueOn) : snap->intercept_media_keys;
    BOOL osd = cbOsd ? (cbOsd.state == NSControlStateValueOn) : snap->show_osd;
    BOOL syncB = cbSync ? (cbSync.state == NSControlStateValueOn) : snap->sync_brightness;
    BOOL manualPaused = snap->wallpapers_paused;
    lumabar_free_snapshot(snap);

    lumabar_set_global_options(pFs, pBat, pLock, keys, osd, syncB, manualPaused);

    if (keys) {
        [self setupMediaKeyTap];
        if (sender == cbKeys && !self.mediaEventTap && !AXIsProcessTrusted()) {
            [self showToast:LBStr(
                @"Для клавиш разрешите LumaBar в «Универсальный доступ»",
                @"Grant Accessibility permission to LumaBar for media keys"
            )];
        }
    } else {
        [self teardownMediaKeyTap];
    }

    CEngineSnapshot *updated = lumabar_get_snapshot();
    [self.wallpaperMgr evaluatePlaybackWithSnapshot:updated];
    lumabar_free_snapshot(updated);
    if (self.headerStatusLabel) self.headerStatusLabel.stringValue = self.wallpaperMgr.statusSummary ?: @"";
}

- (void)onBrightnessChanged:(NSSlider *)sender {
    float val = sender.floatValue;
    if (self.brightnessValLabel) {
        self.brightnessValLabel.stringValue = LBBrightnessString(val);
        self.brightnessValLabel.textColor = (val < 0.0f) ? [NSColor systemOrangeColor] : [NSColor labelColor];
    }
    CActionResult r = lumabar_set_brightness(self.selectedDisplayId, val);
    lumabar_free_string(r.message);
}

- (void)onApplyPreset:(NSButton *)sender {
    uint32_t presetId = (uint32_t)sender.tag;
    CActionResult r = lumabar_apply_preset(self.selectedDisplayId, presetId);
    if (presetId == 1 && [self.nightShift available]) {
        [self.nightShift setEnabled:YES];
        [self.nightShift setStrength:0.40f];
    } else if ((presetId == 0 || presetId == 2) && [self.nightShift available]) {
        [self.nightShift setEnabled:NO];
    }
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onToggleHDR:(NSButton *)sender {
    BOOL en = (sender.state == NSControlStateValueOn);
    CActionResult r = lumabar_set_hdr(self.selectedDisplayId, en);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onDdcContrastChanged:(NSSlider *)sender {
    float val = sender.floatValue;
    if (self.ddcContrastValLabel) self.ddcContrastValLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(val * 100.0f)];
    CActionResult r = lumabar_set_ddc_contrast(self.selectedDisplayId, val);
    lumabar_free_string(r.message);
}

- (void)onDdcVolumeChanged:(NSSlider *)sender {
    float val = sender.floatValue;
    if (self.ddcVolumeValLabel) self.ddcVolumeValLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(val * 100.0f)];
    CActionResult r = lumabar_set_ddc_volume(self.selectedDisplayId, val);
    lumabar_free_string(r.message);
}

- (void)onDdcRgbChanged:(NSSlider *)sender {
    float rv = self.ddcGainRSlider ? self.ddcGainRSlider.floatValue : 0.5f;
    float gv = self.ddcGainGSlider ? self.ddcGainGSlider.floatValue : 0.5f;
    float bv = self.ddcGainBSlider ? self.ddcGainBSlider.floatValue : 0.5f;
    if (self.ddcGainRValLabel) self.ddcGainRValLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(rv * 100.0f)];
    if (self.ddcGainGValLabel) self.ddcGainGValLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(gv * 100.0f)];
    if (self.ddcGainBValLabel) self.ddcGainBValLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(bv * 100.0f)];
    CActionResult r = lumabar_set_ddc_rgb_gain(self.selectedDisplayId, rv, gv, bv);
    lumabar_free_string(r.message);
}

- (void)onResetDdcRgb:(id)sender {
    CActionResult r = lumabar_set_ddc_rgb_gain(self.selectedDisplayId, 0.5f, 0.5f, 0.5f);
    lumabar_free_string(r.message);
    [self showToast:LBStr(@"RGB Gain сброшен на 50%", @"RGB Gain reset to 50%")];
    [self rebuildUI];
}

- (void)onSelectDdcInput:(NSPopUpButton *)sender {
    NSInteger code = sender.selectedItem.tag;
    if (code <= 0) return;
    CActionResult r = lumabar_set_ddc_input(self.selectedDisplayId, (uint16_t)code);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [sender selectItemAtIndex:0];
}

- (void)onDdcPowerStandby:(id)sender {
    CActionResult r = lumabar_set_ddc_power_standby(self.selectedDisplayId);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
}

- (void)onColorLutChanged:(NSSlider *)sender {
    float c = self.lutContrastSlider ? self.lutContrastSlider.floatValue : 0.0f;
    float g = self.lutGainSlider ? self.lutGainSlider.floatValue : 0.0f;
    float gm = self.lutGammaSlider ? self.lutGammaSlider.floatValue : 0.0f;
    float tm = self.lutTempSlider ? self.lutTempSlider.floatValue : 0.0f;

    if (self.lutContrastValLabel) self.lutContrastValLabel.stringValue = [NSString stringWithFormat:@"%+.1f%%", c * 100.0f];
    if (self.lutGainValLabel) self.lutGainValLabel.stringValue = [NSString stringWithFormat:@"%+.1f%%", g * 100.0f];
    if (self.lutGammaValLabel) self.lutGammaValLabel.stringValue = [NSString stringWithFormat:@"%+.1f%%", gm * 100.0f];
    if (self.lutTempValLabel) self.lutTempValLabel.stringValue = [NSString stringWithFormat:@"%+.1f%%", tm * 100.0f];

    CActionResult r = lumabar_set_color_lut(self.selectedDisplayId, c, g, gm, tm);
    lumabar_free_string(r.message);
}

- (void)onResetColorLut:(id)sender {
    CActionResult r = lumabar_set_color_lut(self.selectedDisplayId, 0.0f, 0.0f, 0.0f, 0.0f);
    lumabar_free_string(r.message);
    [self showToast:LBStr(@"Цветокоррекция сброшена", @"Color LUT reset")];
    [self rebuildUI];
}

- (void)onToggleNightShift:(NSButton *)sender {
    BOOL en = (sender.state == NSControlStateValueOn);
    [self.nightShift setEnabled:en];
    [self showToast:en ? LBStr(@"Night Shift включён", @"Night Shift enabled") : LBStr(@"Night Shift выключен", @"Night Shift disabled")];
}

- (void)onNightShiftStrengthChanged:(NSSlider *)sender {
    float v = sender.floatValue;
    if (self.nightShiftValLabel) self.nightShiftValLabel.stringValue = [NSString stringWithFormat:@"%d%%", (int)lroundf(v * 100.0f)];
    [self.nightShift setStrength:v];
}

- (void)onSelectICCProfile:(NSPopUpButton *)sender {
    NSInteger tag = sender.selectedItem.tag;
    NSURL *url = nil;
    if (tag >= 0 && (NSUInteger)tag < self.cachedICCProfiles.count) {
        url = self.cachedICCProfiles[(NSUInteger)tag].url;
    }
    BOOL ok = LBSetDisplayICCProfile(self.selectedDisplayUUID, url);
    [self showToast:ok
        ? LBStr(@"Профиль ICC применён", @"ICC profile applied")
        : LBStr(@"Не удалось применить профиль ICC", @"Failed to apply ICC profile")];
}

- (void)onCreateVirtualDisplay:(id)sender {
    NSPopUpButton *vdPop = [self.docView viewWithTag:401];
    NSInteger preset = vdPop ? vdPop.indexOfSelectedItem : 0;
    BOOL ok = [self.virtualMgr createPreset:preset];
    [self showToast:ok
        ? LBStr(@"Виртуальный HiDPI-дисплей создан", @"Virtual HiDPI display created")
        : LBStr(@"Не удалось создать виртуальный дисплей", @"Failed to create virtual display")];
    if (ok) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            lumabar_refresh_displays(false);
            [self rebuildUI];
        });
    }
}

- (void)onDestroyVirtualDisplays:(id)sender {
    [self.virtualMgr destroyAll];
    [self showToast:LBStr(@"Виртуальные дисплеи отключены", @"Virtual displays disconnected")];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        lumabar_refresh_displays(false);
        [self rebuildUI];
    });
}

- (void)onTogglePiP:(id)sender {
    if ([self.pipCtrl isActive]) {
        [self.pipCtrl stop];
        [self showToast:LBStr(@"Окно PiP закрыто", @"PiP window closed")];
        [self rebuildUI];
        return;
    }

    CEngineSnapshot *snap = lumabar_get_snapshot();
    NSString *title = @"Display";
    if (snap) {
        for (size_t i = 0; i < snap->display_count; i++) {
            if (snap->displays[i].display_id == self.selectedDisplayId) {
                title = LBCString(snap->displays[i].name);
                break;
            }
        }
        lumabar_free_snapshot(snap);
    }

    [self.pipCtrl startForDisplay:self.selectedDisplayId title:title completion:^(BOOL ok, NSString * _Nullable err) {
        if (ok) {
            [self showToast:LBStr(@"Окно PiP запущено", @"PiP window opened")];
        } else {
            [self showToast:err ?: LBStr(@"Ошибка запуска PiP", @"PiP start failed")];
        }
        [self rebuildUI];
    }];
}

- (void)onSelectDisplayMode:(NSPopUpButton *)sender {
    int32_t modeId = (int32_t)sender.selectedItem.tag;
    CActionResult r = lumabar_set_mode_by_id(self.selectedDisplayId, modeId);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onSelectFavoriteMode:(NSButton *)sender {
    NSInteger idx = sender.tag;
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap) return;

    uint32_t w = 0, h = 0, hz = 0;
    BOOL hidpi = NO;
    BOOL found = NO;
    for (size_t i = 0; i < snap->display_count; i++) {
        if (snap->displays[i].display_id == self.selectedDisplayId) {
            if (idx >= 0 && (size_t)idx < snap->displays[i].favorite_count) {
                CFavoriteMode *fm = &snap->displays[i].favorites[idx];
                w = fm->width; h = fm->height; hz = fm->refresh_rate; hidpi = fm->hidpi;
                found = YES;
            }
            break;
        }
    }
    lumabar_free_snapshot(snap);

    if (found) {
        CActionResult r = lumabar_set_mode_spec(self.selectedDisplayId, w, h, hz, hidpi);
        [self showToast:LBCString(r.message)];
        lumabar_free_string(r.message);
        [self rebuildUI];
    }
}

- (void)onToggleHiDPI:(NSButton *)sender {
    BOOL enable = (sender.state == NSControlStateValueOn);
    CActionResult r = lumabar_set_hidpi(self.selectedDisplayId, enable);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onToggleFavoriteMode:(id)sender {
    CActionResult r = lumabar_toggle_favorite_current_mode(self.selectedDisplayId);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onSelectRotation:(NSSegmentedControl *)sender {
    int32_t deg = (sender.selectedSegment == 1) ? 90 : (sender.selectedSegment == 2 ? 180 : (sender.selectedSegment == 3 ? 270 : 0));
    CActionResult r = lumabar_set_rotation(self.selectedDisplayId, deg);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onMakeMainDisplay:(id)sender {
    CActionResult r = lumabar_make_main_display(self.selectedDisplayId);
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onDisplayFlagsChanged:(id)sender {
    CEngineSnapshot *snap = lumabar_get_snapshot();
    if (!snap) return;

    BOOL defDdc = YES, defDim = NO, defProt = NO;
    for (size_t i = 0; i < snap->display_count; i++) {
        if (snap->displays[i].display_id == self.selectedDisplayId) {
            defDdc = snap->displays[i].ddc_enabled;
            defDim = snap->displays[i].dim_on_lock;
            defProt = snap->displays[i].protect_mode;
            break;
        }
    }
    lumabar_free_snapshot(snap);

    NSButton *ddcCb = [self.docView viewWithTag:301];
    NSButton *dimCb = [self.docView viewWithTag:302];
    NSButton *protCb = [self.docView viewWithTag:303];

    BOOL ddc = ddcCb ? (ddcCb.state == NSControlStateValueOn) : defDdc;
    BOOL dim = dimCb ? (dimCb.state == NSControlStateValueOn) : defDim;
    BOOL prot = protCb ? (protCb.state == NSControlStateValueOn) : defProt;

    CActionResult r = lumabar_set_display_flags(self.selectedDisplayId, dim, prot, ddc);
    lumabar_free_string(r.message);
    [self rebuildUI];
}

- (void)onToggleLaunchAtLogin:(NSButton *)sender {
    SMAppService *svc = [SMAppService mainAppService];
    NSError *err = nil;
    if (sender.state == NSControlStateValueOn) {
        if ([svc registerAndReturnError:&err]) {
            [self showToast:LBStr(@"Автозапуск включён", @"Launch at login enabled")];
        } else {
            sender.state = NSControlStateValueOff;
            [self showToast:err.localizedDescription ?: LBStr(@"Ошибка автозапуска", @"Launch at login error")];
        }
    } else {
        if ([svc unregisterAndReturnError:&err]) {
            [self showToast:LBStr(@"Автозапуск выключен", @"Launch at login disabled")];
        } else {
            sender.state = NSControlStateValueOn;
            [self showToast:err.localizedDescription ?: LBStr(@"Ошибка автозапуска", @"Launch at login error")];
        }
    }
}

- (void)onImportBetterDisplay:(id)sender {
    CActionResult r = lumabar_import_betterdisplay();
    [self showToast:LBCString(r.message)];
    lumabar_free_string(r.message);

    CEngineSnapshot *snap = lumabar_get_snapshot();
    [self.wallpaperMgr syncWithSnapshot:snap];
    lumabar_free_snapshot(snap);
    [self rebuildUI];
}

- (void)onQuit:(id)sender {
    [NSApp terminate:nil];
}

@end

// ============================================================================
// C Entry Point called from Rust `main.rs`
// ============================================================================

void lumabar_run_app(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        LumaAppController *delegate = [LumaAppController new];
        app.delegate = delegate;
        [app run];
    }
}
