// vdisplay — 创建一块"物理屏幕不显示"且"鼠标不会误滑进去"的虚拟显示器。
//
// 核心特性：
//   1. 对角防误入坐标：默认放在所有物理屏幕右下角斜对角偏移 (maxRightX + 120, maxBottomY + 120)，
//      与物理屏幕不共享任何水平或垂直边，物理鼠标绝不会滑入。
//   2. 与虚拟屏同生共死的全局程序坞（Dock）点击召回守护：
//      只要本虚拟屏存在，无论某个应用（如 UTM / Chrome / 学习通）是否由 watchdisp 盯防、
//      也不管它已在虚拟屏中静置多久、甚至 quiet-cursor 未运行，只要用户点击底部程序坞（Dock）
//      或通过 Cmd+Tab 激活该应用，都会立即把滞留在虚拟屏中的窗口安全缩放居中拉回物理主屏，
//      彻底杜绝“点开却没有任何可见窗口”！
//
// 用法：vdisplay [--width W] [--height H] [--hz R] [--x X] [--y Y] [--name NAME]
//   打印 origin / displayID / bounds 后常驻；SIGTERM/SIGINT 时自动销毁虚拟屏。

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <unistd.h>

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

// ------------------------------ Global Dock / Activation Auto-Recall Guard --

static NSString *pauseMarkerPathForPid(pid_t pid) {
    return [NSString stringWithFormat:@"/tmp/quiet-win-pause-%u-%d", (unsigned)getuid(), (int)pid];
}

static NSString *parkedMarkerPathForPid(pid_t pid) {
    return [NSString stringWithFormat:@"/tmp/quiet-win-parked-%u-%d", (unsigned)getuid(), (int)pid];
}

static void markPauseForPid(pid_t pid, NSString *reason) {
    NSString *path = pauseMarkerPathForPid(pid);
    NSDictionary *payload = @{
        @"pid": @(pid),
        @"reason": reason ?: @"vdisplay recall",
        @"ts": @((long)[[NSDate date] timeIntervalSince1970]),
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (data) {
        [data writeToFile:path atomically:YES];
        chmod([path UTF8String], 0600);
    }
}

static BOOL isPausedForPid(pid_t pid) {
    return [[NSFileManager defaultManager] fileExistsAtPath:pauseMarkerPathForPid(pid)];
}

static BOOL isParkedForPid(pid_t pid) {
    return [[NSFileManager defaultManager] fileExistsAtPath:parkedMarkerPathForPid(pid)];
}

static void clearParkedForPid(pid_t pid) {
    unlink([parkedMarkerPathForPid(pid) UTF8String]);
}

static NSString *guardDirPath(void) {
    return [NSString stringWithFormat:@"/tmp/quiet-win-guard-%u", (unsigned)getuid()];
}

static NSString *vdisplayLeaseDirPath(void) {
    return [guardDirPath() stringByAppendingPathComponent:@"vdisplay-leases"];
}

static NSString *launchLeasePathForBundle(NSString *bundleId) {
    if (!bundleId.length) return nil;
    NSString *safe = [bundleId stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [NSString stringWithFormat:@"%@/%@.json", guardDirPath(), safe];
}

static NSString *actionShieldPath(void) {
    return [NSString stringWithFormat:@"%@/cdp-action-shield.json", guardDirPath()];
}

static NSString *quietStatePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".pi/agent/quietchrome/state.json"];
}

static NSString *confinedAppsPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".pi/agent/quietchrome/confined-apps.json"];
}

static int64_t currentEpochMs(void) {
    return (int64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
}

static BOOL pidIsAlive(pid_t pid) {
    if (pid <= 0) return NO;
    return kill(pid, 0) == 0 || errno == EPERM;
}

static BOOL hasLiveVdisplayLeaseFile(int64_t nowMs) {
    NSString *dir = vdisplayLeaseDirPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];
    if (!names.count) return NO;
    BOOL foundLive = NO;
    for (NSString *name in names) {
        if (![name hasSuffix:@".json"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) {
            unlink([full UTF8String]);
            continue;
        }
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            unlink([full UTF8String]);
            continue;
        }
        int64_t expiresAtMs = [obj[@"expiresAtMs"] longLongValue];
        pid_t ownerPid = (pid_t)[obj[@"pid"] intValue];
        if (expiresAtMs <= nowMs || (ownerPid > 0 && !pidIsAlive(ownerPid))) {
            unlink([full UTF8String]);
            continue;
        }
        foundLive = YES;
    }
    return foundLive;
}

static BOOL hasAnyActiveLaunchLease(int64_t nowMs) {
    NSString *dir = guardDirPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in names) {
        if (![name hasSuffix:@".json"]) continue;
        if ([name isEqualToString:@"cdp-action-shield.json"] || [name hasPrefix:@"host-guard-"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        int64_t untilMs = [obj[@"suppressRecallUntilMs"] longLongValue];
        if (untilMs > nowMs) return YES;
        unlink([full UTF8String]);
    }
    return NO;
}

static BOOL hasAnyActiveActionShield(int64_t nowMs) {
    NSData *data = [NSData dataWithContentsOfFile:actionShieldPath()];
    if (!data) return NO;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    return [obj[@"untilMs"] longLongValue] > nowMs;
}

static BOOL isSwitcherBundleId(NSString *bundle) {
    if (!bundle.length) return NO;
    return [bundle isEqualToString:@"com.apple.dock"] ||
           [bundle isEqualToString:@"com.apple.Spotlight"] ||
           [bundle isEqualToString:@"com.apple.systemuiserver"] ||
           [bundle isEqualToString:@"com.apple.controlcenter"] ||
           [bundle isEqualToString:@"com.raycast.macos"] ||
           [bundle isEqualToString:@"com.runningwithcrayons.Alfred"] ||
           [bundle isEqualToString:@"com.runningwithcrayons.Alfred-3"];
}

static BOOL isLaunchEngineActivelyManagingBundle(NSString *bundleId) {
    NSString *path = launchLeasePathForBundle(bundleId);
    if (!path.length) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return NO;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    int64_t untilMs = [obj[@"suppressRecallUntilMs"] longLongValue];
    if (currentEpochMs() > untilMs) return NO;
    NSString *reason = [obj[@"reason"] isKindOfClass:[NSString class]] ? obj[@"reason"] : @"";
    int64_t beforeFrontPid = [obj[@"beforeFrontPid"] longLongValue];
    return (beforeFrontPid > 0) &&
           ([reason isEqualToString:@"quiet_launch_app"] || [reason isEqualToString:@"quiet_restart_app"]);
}

static BOOL hasActiveLaunchLeaseForBundle(NSString *bundleId) {
    NSString *path = launchLeasePathForBundle(bundleId);
    if (!path.length) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return NO;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    int64_t untilMs = [obj[@"suppressRecallUntilMs"] longLongValue];
    if (currentEpochMs() > untilMs) {
        unlink([path UTF8String]);
        return NO;
    }
    return YES;
}

static BOOL hasActiveActionShield(pid_t pid, NSString *bundleId) {
    NSData *data = [NSData dataWithContentsOfFile:actionShieldPath()];
    if (!data) return NO;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    int64_t untilMs = [obj[@"untilMs"] longLongValue];
    if (currentEpochMs() > untilMs) return NO;
    int shieldPid = [obj[@"pid"] intValue];
    NSString *shieldBundle = [obj[@"bundleId"] isKindOfClass:[NSString class]] ? obj[@"bundleId"] : @"";
    if (shieldPid > 0 && pid > 0 && shieldPid != (int)pid) {
        if (!bundleId.length || !shieldBundle.length || ![shieldBundle isEqualToString:bundleId]) {
            return NO;
        }
    } else if (shieldPid <= 0 && shieldBundle.length && bundleId.length && ![shieldBundle isEqualToString:bundleId]) {
        return NO;
    }
    return YES;
}

static void clearLaunchLeaseForBundle(NSString *bundleId) {
    NSString *path = launchLeasePathForBundle(bundleId);
    if (path.length) unlink([path UTF8String]);
}

static BOOL isCocoaPointInDockZone(NSPoint cocoaPt, CGDirectDisplayID vDid);

static BOOL isQuartzPointInSystemSwitcher(CGPoint qPt) {
    CFArrayRef rawList = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!rawList) return NO;
    NSArray *list = CFBridgingRelease(rawList);
    for (NSDictionary *w in list) {
        NSString *owner = w[(NSString *)kCGWindowOwnerName];
        if (![owner isEqualToString:@"Dock"] &&
            ![owner isEqualToString:@"Spotlight"] &&
            ![owner isEqualToString:@"SystemUIServer"] &&
            ![owner isEqualToString:@"Control Center"] &&
            ![owner isEqualToString:@"quiet-cursor"]) {
            continue;
        }
        NSNumber *layer = w[(NSString *)kCGWindowLayer];
        if ([owner isEqualToString:@"Dock"] && (!layer || layer.intValue < 10)) continue;
        NSDictionary *bd = w[(NSString *)kCGWindowBounds];
        if (!bd) continue;
        CGRect r = CGRectMake([bd[@"X"] doubleValue], [bd[@"Y"] doubleValue], [bd[@"Width"] doubleValue], [bd[@"Height"] doubleValue]);
        if (r.size.width >= 30 && r.size.height >= 24 && CGRectContainsPoint(CGRectInset(r, -10, -10), qPt)) {
            return YES;
        }
    }
    return NO;
}

static BOOL isGenuineUserSwitchGestureHID(CGDirectDisplayID vDid, int64_t lastSwitcherAtMs) {
    CGEventSourceStateID src = kCGEventSourceStateHIDSystemState;
    CFTimeInterval clickAge = MIN(
        CGEventSourceSecondsSinceLastEventType(src, kCGEventLeftMouseDown),
        CGEventSourceSecondsSinceLastEventType(src, kCGEventLeftMouseUp)
    );
    CFTimeInterval flagsAge = CGEventSourceSecondsSinceLastEventType(src, kCGEventFlagsChanged);
    CFTimeInterval keyAge   = CGEventSourceSecondsSinceLastEventType(src, kCGEventKeyDown);
    if (clickAge < 0.65) {
        NSPoint pt = [NSEvent mouseLocation];
        CGRect mainB = CGDisplayBounds(CGMainDisplayID());
        CGFloat pH = mainB.size.height > 0 ? mainB.size.height : 956.0;
        CGPoint qPt = CGPointMake(pt.x, pH - pt.y);
        if (qPt.y <= 38.0 || isQuartzPointInSystemSwitcher(qPt) || isCocoaPointInDockZone(pt, vDid)) {
            return YES;
        }
    }
    if (flagsAge < 0.55 && keyAge < 1.20) {
        return YES;
    }
    if (lastSwitcherAtMs > 0 && (currentEpochMs() - lastSwitcherAtMs) < 900 &&
        MIN(clickAge, MIN(flagsAge, keyAge)) < 0.90) {
        return YES;
    }
    return NO;
}

static BOOL appHasWindowsStuckOnVirtual(pid_t pid, CGDirectDisplayID vDid);

static pid_t liveFocusedAppPid(void) {
    AXUIElementRef sysWide = AXUIElementCreateSystemWide();
    if (sysWide) {
        CFTypeRef appRef = NULL;
        if (AXUIElementCopyAttributeValue(sysWide, kAXFocusedApplicationAttribute, &appRef) == kAXErrorSuccess && appRef) {
            pid_t p = 0;
            if (AXUIElementGetPid((AXUIElementRef)appRef, &p) == kAXErrorSuccess && p > 0) {
                CFRelease(appRef);
                CFRelease(sysWide);
                return p;
            }
            CFRelease(appRef);
        }
        CFRelease(sysWide);
    }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return front ? front.processIdentifier : 0;
}

static void restorePreviousUserFocusPid(pid_t prevPid, CGDirectDisplayID vDid) {
    if (prevPid <= 0 || prevPid == getpid()) return;
    if (liveFocusedAppPid() == prevPid) return;
    if (appHasWindowsStuckOnVirtual(prevPid, vDid)) return;
    static int64_t sLastRestoreMs = 0;
    int64_t nowMs = currentEpochMs();
    if ((nowMs - sLastRestoreMs) < 60) return;
    sLastRestoreMs = nowMs;
    NSRunningApplication *prevApp = [NSRunningApplication runningApplicationWithProcessIdentifier:prevPid];
    if (!prevApp || prevApp.isTerminated) return;
    AXUIElementRef appEl = AXUIElementCreateApplication(prevPid);
    if (appEl) {
        AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute, kCFBooleanTrue);
        CFRelease(appEl);
    }
    if (@available(macOS 14.0, *)) {
        [prevApp activateWithOptions:0];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [prevApp activateWithOptions:NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
    }
}

static CGRect mainVisibleQuartzRect(void) {
    CGRect full = CGDisplayBounds(CGMainDisplayID());
    NSScreen *mainScr = nil;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSEqualPoints(s.frame.origin, NSZeroPoint)) { mainScr = s; break; }
    }
    if (!mainScr) mainScr = [NSScreen mainScreen];
    if (mainScr) {
        NSRect vf = mainScr.visibleFrame;
        CGFloat h = mainScr.frame.size.height;
        CGFloat qY = h - (vf.origin.y + vf.size.height);
        if (vf.size.width >= 300 && vf.size.height >= 200) {
            return CGRectMake(vf.origin.x, qY, vf.size.width, vf.size.height);
        }
    }
    return CGRectMake(full.origin.x, full.origin.y + 32, full.size.width, MAX(200, full.size.height - 96));
}

static BOOL isRectOnVirtualOrOffPhysical(CGRect r, CGDirectDisplayID vDid) {
    CGRect vBounds = CGDisplayBounds(vDid);
    if (!CGRectIsEmpty(vBounds)) {
        CGRect vInter = CGRectIntersection(vBounds, r);
        if (!CGRectIsNull(vInter) && vInter.size.width > 20 && vInter.size.height > 20) {
            return YES;
        }
    }
    uint32_t count = 0;
    CGDirectDisplayID ids[32];
    if (CGGetActiveDisplayList(32, ids, &count) == kCGErrorSuccess && count > 0) {
        for (uint32_t i = 0; i < count; i++) {
            if (ids[i] == vDid) continue;
            CGRect pb = CGDisplayBounds(ids[i]);
            CGRect inter = CGRectIntersection(pb, r);
            if (!CGRectIsNull(inter) &&
                inter.size.width >= MIN(120.0, r.size.width * 0.3) &&
                inter.size.height >= MIN(80.0, r.size.height * 0.3)) {
                return NO;
            }
        }
        return YES;
    }
    return NO;
}

static BOOL appHasWindowsStuckOnVirtual(pid_t pid, CGDirectDisplayID vDid) {
    CFArrayRef rawList = CGWindowListCopyWindowInfo(kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!rawList) return NO;
    NSArray *list = CFBridgingRelease(rawList);
    BOOL hasVirtual = NO;
    BOOL hasPhysical = NO;
    for (NSDictionary *w in list) {
        NSNumber *owner = w[(NSString *)kCGWindowOwnerPID];
        if (!owner || owner.intValue != pid) continue;
        NSNumber *layer = w[(NSString *)kCGWindowLayer];
        if (!layer || layer.intValue != 0) continue;
        NSNumber *alpha = w[(NSString *)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.05) continue;
        NSDictionary *bd = w[(NSString *)kCGWindowBounds];
        if (!bd) continue;
        CGRect r = CGRectMake([bd[@"X"] doubleValue], [bd[@"Y"] doubleValue], [bd[@"Width"] doubleValue], [bd[@"Height"] doubleValue]);
        if (r.size.width < 150 || r.size.height < 100) continue;
        if (isRectOnVirtualOrOffPhysical(r, vDid)) {
            hasVirtual = YES;
        } else {
            hasPhysical = YES;
        }
    }
    return hasVirtual && !hasPhysical;
}

static BOOL isCocoaPointInDockZone(NSPoint cocoaPt, CGDirectDisplayID vDid) {
    CGRect mainB = CGDisplayBounds(CGMainDisplayID());
    CGFloat pH = mainB.size.height > 0 ? mainB.size.height : 956.0;
    CGPoint qPt = CGPointMake(cocoaPt.x, pH - cocoaPt.y);

    CFArrayRef rawList = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (rawList) {
        NSArray *list = CFBridgingRelease(rawList);
        for (NSDictionary *w in list) {
            NSString *owner = w[(NSString *)kCGWindowOwnerName];
            if (![owner isEqualToString:@"Dock"]) continue;
            NSNumber *layer = w[(NSString *)kCGWindowLayer];
            if (!layer || layer.intValue < 10) continue;
            NSDictionary *bd = w[(NSString *)kCGWindowBounds];
            if (!bd) continue;
            CGRect r = CGRectMake([bd[@"X"] doubleValue], [bd[@"Y"] doubleValue], [bd[@"Width"] doubleValue], [bd[@"Height"] doubleValue]);
            if (r.size.width >= 40 && r.size.height >= 28 && CGRectContainsPoint(CGRectInset(r, -8, -8), qPt)) {
                return YES;
            }
        }
    }

    for (NSScreen *scr in [NSScreen screens]) {
        NSNumber *num = scr.deviceDescription[@"NSScreenNumber"];
        if (num && num.unsignedIntValue == vDid) continue;
        NSRect f = scr.frame;
        if (!NSPointInRect(cocoaPt, f)) continue;
        if (cocoaPt.y <= f.origin.y + 14 || cocoaPt.x <= f.origin.x + 12 || cocoaPt.x >= NSMaxX(f) - 12) {
            return YES;
        }
    }
    return NO;
}

static BOOL appHasAnyWindowOnVirtual(pid_t pid, CGDirectDisplayID vDid) {
    CFArrayRef rawList = CGWindowListCopyWindowInfo(kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!rawList) return NO;
    NSArray *list = CFBridgingRelease(rawList);
    for (NSDictionary *w in list) {
        NSNumber *owner = w[(NSString *)kCGWindowOwnerPID];
        if (!owner || owner.intValue != pid) continue;
        NSNumber *layer = w[(NSString *)kCGWindowLayer];
        if (!layer || layer.intValue != 0) continue;
        NSNumber *alpha = w[(NSString *)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.05) continue;
        NSDictionary *bd = w[(NSString *)kCGWindowBounds];
        if (!bd) continue;
        CGRect r = CGRectMake([bd[@"X"] doubleValue], [bd[@"Y"] doubleValue], [bd[@"Width"] doubleValue], [bd[@"Height"] doubleValue]);
        if (r.size.width < 120 || r.size.height < 80) continue;
        CGRect vBounds = CGDisplayBounds(vDid);
        if (!CGRectIsEmpty(vBounds)) {
            CGRect inter = CGRectIntersection(vBounds, r);
            if (!CGRectIsNull(inter) && inter.size.width > 20 && inter.size.height > 20) {
                return YES;
            }
        }
    }
    return NO;
}

static BOOL isPidInConfinedOrSandboxOrHostGuard(pid_t pid, int64_t nowMs, int64_t idleMs) {
    if (pid <= 0) return NO;
    // 1. confined-apps.json
    NSData *appsData = [NSData dataWithContentsOfFile:confinedAppsPath()];
    if (appsData) {
        NSDictionary *apps = [NSJSONSerialization JSONObjectWithData:appsData options:0 error:nil];
        if ([apps isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in apps) {
                NSDictionary *info = apps[k];
                pid_t entryPid = (pid_t)[k intValue];
                if (entryPid <= 0 && [info isKindOfClass:[NSDictionary class]] && [info[@"ownerPids"] isKindOfClass:[NSArray class]]) {
                    NSArray *owners = info[@"ownerPids"];
                    if (owners.count > 0) entryPid = (pid_t)[owners[0] intValue];
                }
                if (entryPid == pid) return YES;
            }
        }
    }
    // 2. state.json sandbox chrome
    NSData *stData = [NSData dataWithContentsOfFile:quietStatePath()];
    if (stData) {
        NSDictionary *st = [NSJSONSerialization JSONObjectWithData:stData options:0 error:nil];
        if ([st isKindOfClass:[NSDictionary class]] && (pid_t)[st[@"chromePid"] intValue] == pid) {
            return YES;
        }
    }
    // 3. host-guard-*.json (only while active within idleMs and holding agentWids)
    NSString *dir = guardDirPath();
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in names) {
        if (![name hasPrefix:@"host-guard-"] || ![name hasSuffix:@".json"]) continue;
        NSData *hd = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]];
        if (!hd) continue;
        NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:hd options:0 error:nil];
        if (![cfg isKindOfClass:[NSDictionary class]]) continue;
        if ((pid_t)[cfg[@"pid"] intValue] != pid) continue;
        NSArray *wids = cfg[@"agentWids"];
        int64_t updatedAtMs = [cfg[@"updatedAtMs"] longLongValue];
        if ([wids isKindOfClass:[NSArray class]] && wids.count > 0 &&
            (idleMs <= 0 || (nowMs - updatedAtMs) <= idleMs)) {
            return YES;
        }
    }
    return NO;
}

static BOOL isPidManagedByQuietSystem(pid_t pid, NSString *bundleId, int64_t nowMs, int64_t idleMs) {
    if (isParkedForPid(pid)) return YES;
    if (hasActiveLaunchLeaseForBundle(bundleId)) return YES;
    if (hasActiveActionShield(pid, bundleId)) return YES;
    return isPidInConfinedOrSandboxOrHostGuard(pid, nowMs, idleMs);
}

static BOOL hasActiveManagedWindowOnVirtual(CGDirectDisplayID vDid) {
    // 1. Live unpaused confined apps with a window still on vDid
    NSData *appsData = [NSData dataWithContentsOfFile:confinedAppsPath()];
    if (appsData) {
        NSDictionary *apps = [NSJSONSerialization JSONObjectWithData:appsData options:0 error:nil];
        if ([apps isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in apps) {
                NSDictionary *info = apps[k];
                pid_t entryPid = (pid_t)[k intValue];
                if (entryPid <= 0 && [info isKindOfClass:[NSDictionary class]] && [info[@"ownerPids"] isKindOfClass:[NSArray class]]) {
                    NSArray *owners = info[@"ownerPids"];
                    if (owners.count > 0) entryPid = (pid_t)[owners[0] intValue];
                }
                if (entryPid > 0 && pidIsAlive(entryPid) && !isPausedForPid(entryPid) && appHasAnyWindowOnVirtual(entryPid, vDid)) {
                    return YES;
                }
            }
        }
    }
    // 2. Live unpaused sandbox Chrome with a window still on vDid
    NSData *stData = [NSData dataWithContentsOfFile:quietStatePath()];
    if (stData) {
        NSDictionary *st = [NSJSONSerialization JSONObjectWithData:stData options:0 error:nil];
        if ([st isKindOfClass:[NSDictionary class]] && ![st[@"mode"] isEqualToString:@"offscreen-sandbox"]) {
            pid_t chromePid = (pid_t)[st[@"chromePid"] intValue];
            if (chromePid > 0 && pidIsAlive(chromePid) && !isPausedForPid(chromePid) && appHasAnyWindowOnVirtual(chromePid, vDid)) {
                return YES;
            }
        }
    }
    return NO;
}

static void recallAppWindowsFromVirtualWithOptions(NSRunningApplication *app, CGDirectDisplayID vDid, NSString *reason, BOOL raiseToTop, BOOL writePause) {
    if (!app) return;
    pid_t pid = app.processIdentifier;
    if (pid <= 0 || pid == getpid()) return;
    NSString *bundle = app.bundleIdentifier ?: @"";
    if ([bundle isEqualToString:@"com.apple.dock"] ||
        [bundle isEqualToString:@"com.apple.notificationcenterui"] ||
        [bundle isEqualToString:@"com.apple.UserNotificationCenter"]) {
        return;
    }
    if (raiseToTop && isParkedForPid(pid)) return;
    if (raiseToTop && !appHasWindowsStuckOnVirtual(pid, vDid)) return;
    if (!AXIsProcessTrusted()) return;

    if (writePause) {
        markPauseForPid(pid, reason);
    }

    CGRect vis = mainVisibleQuartzRect();
    CGFloat margin = 28.0;
    CGFloat maxW = MAX(320.0, vis.size.width - margin * 2.0);
    CGFloat maxH = MAX(240.0, vis.size.height - margin * 2.0);

    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return;
    if (raiseToTop) {
        AXUIElementSetAttributeValue(appEl, CFSTR("AXHidden"), kCFBooleanFalse);
        if (app.isHidden) [app unhide];
    }

    CFTypeRef winsRef = NULL;
    int moved = 0;
    if (AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &winsRef) == kAXErrorSuccess && winsRef) {
        NSArray *wins = CFBridgingRelease(winsRef);
        AXUIElementRef firstRaised = NULL;
        int cascade = 0;
        for (id wObj in wins) {
            AXUIElementRef w = (__bridge AXUIElementRef)wObj;
            CFTypeRef ptRef = NULL, szRef = NULL;
            CGPoint pt = CGPointZero;
            CGSize sz = CGSizeZero;
            if (AXUIElementCopyAttributeValue(w, kAXPositionAttribute, &ptRef) != kAXErrorSuccess || !ptRef) continue;
            if (AXUIElementCopyAttributeValue(w, kAXSizeAttribute, &szRef) != kAXErrorSuccess || !szRef) {
                CFRelease(ptRef);
                continue;
            }
            BOOL okPt = AXValueGetValue((AXValueRef)ptRef, kAXValueCGPointType, &pt);
            BOOL okSz = AXValueGetValue((AXValueRef)szRef, kAXValueCGSizeType, &sz);
            CFRelease(ptRef);
            CFRelease(szRef);
            if (!okPt || !okSz || sz.width < 120 || sz.height < 80) continue;

            CGRect r = CGRectMake(pt.x, pt.y, sz.width, sz.height);
            if (!isRectOnVirtualOrOffPhysical(r, vDid)) continue;

            if (raiseToTop) {
                CFTypeRef minRef = NULL;
                if (AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute, &minRef) == kAXErrorSuccess && minRef) {
                    if (CFBooleanGetValue((CFBooleanRef)minRef)) {
                        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute, kCFBooleanFalse);
                    }
                    CFRelease(minRef);
                }
            }

            CGSize targetSz = sz;
            if (targetSz.width > maxW || targetSz.height > maxH) {
                targetSz = CGSizeMake(MIN(targetSz.width, maxW), MIN(targetSz.height, maxH));
                AXValueRef newSz = AXValueCreate(kAXValueCGSizeType, &targetSz);
                if (newSz) {
                    AXUIElementSetAttributeValue(w, kAXSizeAttribute, newSz);
                    CFRelease(newSz);
                }
            }

            CGFloat offset = (CGFloat)(cascade % 5) * 26.0;
            CGFloat cx = vis.origin.x + MAX(margin, (vis.size.width - targetSz.width) * 0.5) + offset;
            CGFloat cy = vis.origin.y + MAX(margin * 0.6, (vis.size.height - targetSz.height) * 0.45) + offset;
            CGPoint targetPt = CGPointMake(
                MIN(CGRectGetMaxX(vis) - targetSz.width - 12.0, MAX(vis.origin.x + 12.0, cx)),
                MIN(CGRectGetMaxY(vis) - targetSz.height - 12.0, MAX(vis.origin.y + 12.0, cy))
            );
            AXValueRef newPt = AXValueCreate(kAXValueCGPointType, &targetPt);
            if (newPt) {
                if (AXUIElementSetAttributeValue(w, kAXPositionAttribute, newPt) == kAXErrorSuccess) {
                    moved++;
                    cascade++;
                    if (!firstRaised) firstRaised = w;
                }
                CFRelease(newPt);
            }
        }
        if (raiseToTop && firstRaised) {
            AXUIElementSetAttributeValue(firstRaised, kAXMainAttribute, kCFBooleanTrue);
            AXUIElementPerformAction(firstRaised, kAXRaiseAction);
        }
    }
    CFRelease(appEl);

    if (moved > 0) {
        fprintf(stderr, "vdisplay: %s %d window(s) of %s (pid=%d) to main screen (%s)\n",
                raiseToTop ? "recalled" : "evacuated",
                moved, [(app.localizedName ?: @"?") UTF8String], (int)pid, [reason UTF8String]);
        fflush(stderr);
    }
}

static void recallAppWindowsFromVirtual(NSRunningApplication *app, CGDirectDisplayID vDid, NSString *reason) {
    recallAppWindowsFromVirtualWithOptions(app, vDid, reason, YES, YES);
}

static void evacuateAllWindowsFromVirtual(CGDirectDisplayID vDid) {
    if (!AXIsProcessTrusted()) return;
    CFArrayRef rawList = CGWindowListCopyWindowInfo(kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!rawList) return;
    NSArray *list = CFBridgingRelease(rawList);
    NSMutableSet<NSNumber *> *pids = [NSMutableSet set];
    for (NSDictionary *w in list) {
        NSNumber *owner = w[(NSString *)kCGWindowOwnerPID];
        if (!owner) continue;
        pid_t pid = (pid_t)owner.intValue;
        if (pid <= 0 || pid == getpid()) continue;
        NSNumber *layer = w[(NSString *)kCGWindowLayer];
        if (!layer || layer.intValue != 0) continue;
        NSNumber *alpha = w[(NSString *)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.05) continue;
        NSDictionary *bd = w[(NSString *)kCGWindowBounds];
        if (!bd) continue;
        CGRect r = CGRectMake([bd[@"X"] doubleValue], [bd[@"Y"] doubleValue], [bd[@"Width"] doubleValue], [bd[@"Height"] doubleValue]);
        if (r.size.width < 120 || r.size.height < 80) continue;
        if (isRectOnVirtualOrOffPhysical(r, vDid)) {
            [pids addObject:@(pid)];
        }
    }
    for (NSNumber *pidNum in pids) {
        pid_t pid = (pid_t)pidNum.intValue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app || app.isTerminated) continue;
        recallAppWindowsFromVirtualWithOptions(app, vDid, @"vdisplay teardown silent evacuation", NO, NO);
    }
}

static void postAppKitWakeEvent(NSApplication *nsApp) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [nsApp stop:nil];
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:0
                                              data1:0
                                              data2:0];
        [nsApp postEvent:wake atStart:YES];
    });
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        unsigned int W = 1920, H = 1080;
        double HZ = 60.0;
        int originX = INT32_MIN, originY = INT32_MIN;
        unsigned int serialNum = 3;
        int idleSec = 210;
        int graceSec = 10;
        NSDictionary *env = [[NSProcessInfo processInfo] environment];
        if (env[@"QUIET_VDISPLAY_IDLE_SEC"]) {
            int parsed = [env[@"QUIET_VDISPLAY_IDLE_SEC"] intValue];
            if (parsed >= 0) idleSec = parsed;
        }
        if (env[@"QUIET_VDISPLAY_GRACE_SEC"]) {
            int parsed = [env[@"QUIET_VDISPLAY_GRACE_SEC"] intValue];
            if (parsed >= 1) graceSec = parsed;
        }
        NSString *customName = nil;

        for (int i = 1; i < argc; i++) {
            NSString *a = @(argv[i]);
            NSString *next = (i + 1 < argc) ? @(argv[i + 1]) : nil;
            if ([a isEqualToString:@"--width"] && next) { W = next.intValue; i++; }
            else if ([a isEqualToString:@"--height"] && next) { H = next.intValue; i++; }
            else if ([a isEqualToString:@"--hz"] && next) { HZ = next.doubleValue; i++; }
            else if ([a isEqualToString:@"--x"] && next) { originX = next.intValue; i++; }
            else if ([a isEqualToString:@"--y"] && next) { originY = next.intValue; i++; }
            else if ([a isEqualToString:@"--serial"] && next) { serialNum = (unsigned int)next.intValue; i++; }
            else if ([a isEqualToString:@"--name"] && next) { customName = next; i++; }
            else if ([a isEqualToString:@"--idle-sec"] && next) { idleSec = MAX(0, next.intValue); i++; }
            else if ([a isEqualToString:@"--grace-sec"] && next) { graceSec = MAX(1, next.intValue); i++; }
        }
        int64_t idleMs = (int64_t)idleSec * 1000;
        int64_t graceMs = (int64_t)graceSec * 1000;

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
        [desc setValue:@(serialNum) forKey:@"serialNum"];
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
        printf("idleSec=%d\n", idleSec);
        printf("graceSec=%d\n", graceSec);
        fflush(stdout);

        // Initialize prohibited AppKit AFTER virtual display is live (invisible in Dock/Cmd+Tab, 0% idle CPU)
        NSApplication *nsApp = [NSApplication sharedApplication];
        [nsApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        // Authoritative full-lifecycle recall monitor: tracks user's foreground app and
        // blocks launch/restart, CDP/desktop action shield, and background app self-activation
        // (e.g. Qt6 WeChat / Chromium _blank) unless a genuine physical user switch gesture occurred.
        __block pid_t lastUserFrontPid = 0;
        __block int64_t lastSwitcherAtMs = 0;
        NSRunningApplication *initFront = [[NSWorkspace sharedWorkspace] frontmostApplication];
        if (initFront && initFront.processIdentifier != getpid() &&
            !isSwitcherBundleId(initFront.bundleIdentifier ?: @"") &&
            !appHasWindowsStuckOnVirtual(initFront.processIdentifier, (CGDirectDisplayID)did)) {
            lastUserFrontPid = initFront.processIdentifier;
        }

        id activateObs = [[[NSWorkspace sharedWorkspace] notificationCenter]
            addObserverForName:NSWorkspaceDidActivateApplicationNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
                        if (!app) return;
                        pid_t pid = app.processIdentifier;
                        if (pid <= 0 || pid == getpid()) return;
                        NSString *bundle = app.bundleIdentifier ?: @"";

                        if (isSwitcherBundleId(bundle)) {
                            lastSwitcherAtMs = currentEpochMs();
                            return;
                        }
                        if ([bundle isEqualToString:@"com.apple.notificationcenterui"] ||
                            [bundle isEqualToString:@"com.apple.UserNotificationCenter"]) {
                            return;
                        }

                        // Normal user app on physical screen -> remember as restore target and do nothing
                        if (!appHasWindowsStuckOnVirtual(pid, (CGDirectDisplayID)did)) {
                            if (!hasActiveActionShield(pid, bundle) && !hasActiveLaunchLeaseForBundle(bundle)) {
                                lastUserFrontPid = pid;
                            }
                            return;
                        }

                        // 用户已主动通过画中画/胶囊/Dock/手动拖拽将该应用召回主屏时，绝不再抢走焦点！
                        if (isPausedForPid(pid)) {
                            return;
                        }

                        BOOL userSwitched = isGenuineUserSwitchGestureHID((CGDirectDisplayID)did, lastSwitcherAtMs);
                        BOOL managed = isPidManagedByQuietSystem(pid, bundle, currentEpochMs(), idleMs);
                        if (hasActiveLaunchLeaseForBundle(bundle)) {
                            if (userSwitched) {
                                clearLaunchLeaseForBundle(bundle);
                            } else {
                                // 若 QuietLaunchEngine 正在主动运行（quiet_launch_app / quiet_restart_app），由其单控制面统一恢复焦点，避免并发激活抖动
                                if (!isLaunchEngineActivelyManagingBundle(bundle)) {
                                    restorePreviousUserFocusPid(lastUserFrontPid, (CGDirectDisplayID)did);
                                }
                                return;
                            }
                        } else if (hasActiveActionShield(pid, bundle)) {
                            if (!userSwitched) {
                                restorePreviousUserFocusPid(lastUserFrontPid, (CGDirectDisplayID)did);
                                return;
                            }
                        } else if (managed && app.launchDate && [[NSDate date] timeIntervalSinceDate:app.launchDate] < 4.5 && !userSwitched) {
                            restorePreviousUserFocusPid(lastUserFrontPid, (CGDirectDisplayID)did);
                            return;
                        } else if (managed && !userSwitched) {
                            // Full-lifecycle gate: suppress background Qt/Electron/Chromium self-activation ONLY for managed apps
                            restorePreviousUserFocusPid(lastUserFrontPid, (CGDirectDisplayID)did);
                            fprintf(stderr, "vdisplay: suppressed self-activation of %s (pid=%d); restored focus to pid=%d\n",
                                    [(app.localizedName ?: @"?") UTF8String], (int)pid, (int)lastUserFrontPid);
                            return;
                        } else if (!managed) {
                            // Unmanaged user app (e.g. WPS Office) accidentally restored/opened on virtual display: rescue immediately!
                            recallAppWindowsFromVirtual(app, (CGDirectDisplayID)did, @"vdisplay unmanaged app rescue");
                            return;
                        }

                        clearParkedForPid(pid);
                        recallAppWindowsFromVirtual(app, (CGDirectDisplayID)did, @"vdisplay genuine user switch recall");
                    }];

        id dockMon = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseUp
                                                            handler:^(__unused NSEvent *ev) {
            NSPoint pt = [NSEvent mouseLocation];
            if (!isCocoaPointInDockZone(pt, (CGDirectDisplayID)did)) return;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(140 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
                if (!front) return;
                clearLaunchLeaseForBundle(front.bundleIdentifier ?: @"");
                clearParkedForPid(front.processIdentifier);
                recallAppWindowsFromVirtual(front, (CGDirectDisplayID)did, @"vdisplay Dock click recall");
            });
        }];

        // Clean SIGTERM/SIGINT shutdown + idle watchdog auto-close (0% idle CPU + silent window evacuation)
        __block int64_t lastActiveAtMs = currentEpochMs();
        __block BOOL stopping = NO;
        dispatch_source_t idleTimer = NULL;
        if (idleSec > 0) {
            double intervalSec = MIN(3.0, MAX(0.5, (double)graceSec / 4.0));
            uint64_t intervalNs = (uint64_t)(intervalSec * (double)NSEC_PER_SEC);
            idleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(idleTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)intervalNs), intervalNs, (uint64_t)(250 * NSEC_PER_MSEC));
            dispatch_source_set_event_handler(idleTimer, ^{
                if (stopping) return;
                int64_t nowMs = currentEpochMs();
                BOOL busy = hasLiveVdisplayLeaseFile(nowMs) ||
                            hasAnyActiveActionShield(nowMs) ||
                            hasAnyActiveLaunchLease(nowMs) ||
                            hasActiveManagedWindowOnVirtual((CGDirectDisplayID)did);
                if (busy) {
                    lastActiveAtMs = nowMs;
                    return;
                }
                if ((nowMs - lastActiveAtMs) >= graceMs) {
                    stopping = YES;
                    fprintf(stderr, "vdisplay: auto-closing after %llds idle (no active leases or confined windows)\n",
                            (long long)((nowMs - lastActiveAtMs) / 1000));
                    fflush(stderr);
                    postAppKitWakeEvent(nsApp);
                }
            });
            dispatch_resume(idleTimer);
        }

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigTerm, ^{
            stopping = YES;
            postAppKitWakeEvent(nsApp);
        });
        dispatch_resume(sigTerm);

        dispatch_source_t sigInt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigInt, ^{
            stopping = YES;
            postAppKitWakeEvent(nsApp);
        });
        dispatch_resume(sigInt);

        [nsApp run];

        if (idleTimer) dispatch_source_cancel(idleTimer);
        dispatch_source_cancel(sigTerm);
        dispatch_source_cancel(sigInt);
        if (dockMon) [NSEvent removeMonitor:dockMon];
        if (activateObs) [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:activateObs];
        // Unconditionally rescue any windows still stranded on the virtual display silently (zero focus theft!)
        evacuateAllWindowsFromVirtual((CGDirectDisplayID)did);
        fprintf(stderr, "vdisplay: stopping (display %u destroyed)\n", did);
        fflush(stderr);
        // Keep strong ref to disp until right before exit
        (void)disp;
    }
    return 0;
}
