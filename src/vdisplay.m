// vdisplay — 创建一块"物理屏幕不显示"且"鼠标不会误滑进去"的虚拟显示器。
//
// 核心升级（相比原版 Pi vdisplay）：
//   原版把虚拟屏紧挨着放在主屏右侧 (maxX, 0)，用户鼠标滑到屏幕最右边缘时会直接掉进
//   看不见的虚拟屏里（丢失光标甚至误点后台窗口）。
//   升级版默认放在所有物理屏幕右下角斜对角偏移 (maxRightX + 120, maxBottomY + 120)，
//   与物理屏幕不共享任何水平或垂直边，物理鼠标绝不会滑入！
//
// 用法：vdisplay [--width W] [--height H] [--hz R] [--x X] [--y Y] [--name NAME]
//   打印 origin / displayID / bounds 后常驻；SIGTERM/SIGINT 时自动销毁虚拟屏。

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>

typedef void (^TerminationBlock)(id, id);

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) dispatch_queue_t queue;
@property (nonatomic, copy) TerminationBlock terminationHandler;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic, retain) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property (readonly) unsigned int displayID;
@end

static volatile sig_atomic_t gStop = 0;
static void onSignal(int s) { (void)s; gStop = 1; }

int main(int argc, const char **argv) {
    @autoreleasepool {
        unsigned int W = 1920, H = 1080;
        double HZ = 60.0;
        int originX = INT32_MIN, originY = INT32_MIN;
        NSString *customName = nil;

        for (int i = 1; i < argc; i++) {
            NSString *a = @(argv[i]);
            NSString *next = (i + 1 < argc) ? @(argv[i + 1]) : nil;
            if ([a isEqualToString:@"--width"] && next) { W = next.intValue; i++; }
            else if ([a isEqualToString:@"--height"] && next) { H = next.intValue; i++; }
            else if ([a isEqualToString:@"--hz"] && next) { HZ = next.doubleValue; i++; }
            else if ([a isEqualToString:@"--x"] && next) { originX = next.intValue; i++; }
            else if ([a isEqualToString:@"--y"] && next) { originY = next.intValue; i++; }
            else if ([a isEqualToString:@"--name"] && next) { customName = next; i++; }
        }

        Class descC = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class dispC = NSClassFromString(@"CGVirtualDisplay");
        Class setC  = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeC = NSClassFromString(@"CGVirtualDisplayMode");
        if (!descC || !dispC || !setC || !modeC) {
            fprintf(stderr, "vdisplay: CGVirtualDisplay unavailable on this system\n");
            return 78;
        }

        NSString *dispName = customName
            ?: [[NSProcessInfo processInfo] environment][@"VD_NAME"]
            ?: @"QuietVirtualDisplay";

        CGVirtualDisplayDescriptor *desc = [[descC alloc] init];
        [desc setValue:dispName forKey:@"name"];
        [desc setValue:@(W) forKey:@"maxPixelsWide"];
        [desc setValue:@(H) forKey:@"maxPixelsHigh"];
        [desc setValue:[NSValue valueWithSize:NSMakeSize(W / 96.0 * 25.4, H / 96.0 * 25.4)] forKey:@"sizeInMillimeters"];
        [desc setValue:@(0x1236) forKey:@"vendorID"];
        [desc setValue:@(0x5680) forKey:@"productID"];
        [desc setValue:@(3) forKey:@"serialNum"];
        dispatch_queue_t q = dispatch_queue_create("agy.quiet.vdisplay", NULL);
        [desc setValue:q forKey:@"queue"];

        CGVirtualDisplay *disp = [[dispC alloc] initWithDescriptor:desc];
        if (!disp) { fprintf(stderr, "vdisplay: init failed\n"); return 79; }

        id mode = [[modeC alloc] initWithWidth:W height:H refreshRate:HZ];
        CGVirtualDisplaySettings *settings = [[setC alloc] init];
        [settings setValue:@(0) forKey:@"hiDPI"];
        [settings setValue:@[mode] forKey:@"modes"];
        if (![disp applySettings:settings]) {
            fprintf(stderr, "vdisplay: applySettings failed\n");
            return 80;
        }

        unsigned int did = [[disp valueForKey:@"displayID"] unsignedIntValue];

        // 摆在所有物理屏的右下对角偏移处 (maxX + 120, maxY + 120)，杜绝鼠标越界滑入。
        CGDisplayConfigRef cfg = NULL;
        if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
            CGRect mainB = CGDisplayBounds(CGMainDisplayID());
            int32_t maxRightX = (int32_t)CGRectGetMaxX(mainB);
            int32_t maxBottomY = (int32_t)CGRectGetMaxY(mainB);

            uint32_t count = 0;
            CGDirectDisplayID ids[32];
            if (CGGetActiveDisplayList(32, ids, &count) == kCGErrorSuccess) {
                for (uint32_t i = 0; i < count; i++) {
                    if (ids[i] == did) continue;
                    CGRect b = CGDisplayBounds(ids[i]);
                    if (CGRectGetMaxX(b) > maxRightX) maxRightX = (int32_t)CGRectGetMaxX(b);
                    if (CGRectGetMaxY(b) > maxBottomY) maxBottomY = (int32_t)CGRectGetMaxY(b);
                }
            }

            int32_t targetX = (originX == INT32_MIN) ? (maxRightX + 120) : originX;
            int32_t targetY = (originY == INT32_MIN) ? (maxBottomY + 120) : originY;

            CGConfigureDisplayOrigin(cfg, did, targetX, targetY);
            CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
            printf("origin=%d,%d\n", targetX, targetY);
        }

        CGRect b = CGDisplayBounds(did);
        printf("displayID=%u\n", did);
        printf("bounds=%.0f,%.0f %.0fx%.0f\n", b.origin.x, b.origin.y, b.size.width, b.size.height);
        printf("name=%s\n", [dispName UTF8String]);
        fflush(stdout);

        signal(SIGTERM, onSignal);
        signal(SIGINT, onSignal);
        while (!gStop) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        }
        fprintf(stderr, "vdisplay: stopping (display %u destroyed)\n", did);
    }
    return 0;
}
