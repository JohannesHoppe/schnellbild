// A virtual HiDPI display for the CI runners, whose own display has 1x modes
// only: 1024 × 768 points at two pixels a point, made the main display with
// the runner's own one mirroring it. The display lives as long as this
// process; it prints "ready" once the mode is set and then waits.
// CGVirtualDisplay is CoreGraphics' private API (as DeskPad and BetterDisplay
// use it), declared here by hand; it is used on CI only, never in the app.
//   clang -fobjc-arc -framework Foundation -framework CoreGraphics Scripts/retina_display.m -o build/retina_display
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly, nonatomic) unsigned int displayID;
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        unsigned int w = argc > 2 ? atoi(argv[1]) : 1024, h = argc > 2 ? atoi(argv[2]) : 768;
        CGDirectDisplayID physical = CGMainDisplayID();
        CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
        d.queue = dispatch_get_main_queue();
        d.name = @"Retina";
        d.maxPixelsWide = 2 * w; d.maxPixelsHigh = 2 * h;
        d.sizeInMillimeters = CGSizeMake(25.4 * w / 110, 25.4 * h / 110);
        d.serialNum = 1; d.productID = 0x5342; d.vendorID = 0x5342;
        CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:d];
        if (!display) { fprintf(stderr, "no virtual display\n"); return 1; }
        CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new];
        s.hiDPI = 1;
        s.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:2 * w height:2 * h refreshRate:60],
                    [[CGVirtualDisplayMode alloc] initWithWidth:w height:h refreshRate:60]];
        if (![display applySettings:s]) { fprintf(stderr, "settings refused\n"); return 1; }
        CGDirectDisplayID vid = display.displayID;
        // Its modes come a moment after the settings
        CGDisplayModeRef chosen = NULL;
        for (int i = 0; i < 50 && !chosen; i++) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            NSDictionary *o = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
            NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(vid, (__bridge CFDictionaryRef)o));
            for (id m in modes) {
                CGDisplayModeRef mode = (__bridge CGDisplayModeRef)m;
                fprintf(stderr, "  mode %zux%zu pixels %zux%zu\n", CGDisplayModeGetWidth(mode), CGDisplayModeGetHeight(mode),
                        CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode));
                if (CGDisplayModeGetWidth(mode) == w && CGDisplayModeGetPixelWidth(mode) == 2 * w) chosen = CGDisplayModeRetain(mode);
            }
        }
        if (!chosen) { fprintf(stderr, "no %ux%u mode at 2x\n", w, h); return 1; }
        CGDisplayConfigRef config;
        CGBeginDisplayConfiguration(&config);
        CGConfigureDisplayWithDisplayMode(config, vid, chosen, NULL);
        CGConfigureDisplayOrigin(config, vid, 0, 0);
        CGConfigureDisplayMirrorOfDisplay(config, physical, vid);
        CGError err = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
        if (err) { fprintf(stderr, "configuration failed: %d\n", err); return 1; }
        printf("ready %u\n", vid); fflush(stdout);
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
