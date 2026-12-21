// Custom DualSense motion and controller-local rumble bridge.
// Standard buttons/sticks remain owned by NCLR's existing GameController input path.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

extern void horizon_ios_add_motion(double dx, double dy);

static GCController *dsPad;
static GCMotion *dsMotion;
static NSUInteger dsMotionGeneration;
static double dsLastSample, dsSensitivity = 1.0, dsStrength = 1.0;
static BOOL dsActive, dsAim, dsInGame;
static CHHapticEngine *dsEngine;
static id<CHHapticPatternPlayer> dsPlayer;
static BOOL dsStarting, dsReady;
static float dsIntensity;
static double dsPendingSeconds;

static void dsMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}
static void dsStopPulse(void) {
    dsPendingSeconds = 0;
    [dsPlayer stopAtTime:CHHapticTimeImmediate error:nil];
    dsPlayer = nil;
}
static void dsReleaseEngine(void) {
    dsStopPulse();
    CHHapticEngine *old = dsEngine;
    dsEngine = nil;
    [old stopWithCompletionHandler:nil];
    dsStarting = dsReady = NO;
}
static void dsConfigureMotion(void) {
    GCMotion *next = dsActive && dsInGame && dsAim ? dsPad.motion : nil;
    if (!next || !next.hasRotationRate) next = nil;
    if (next == dsMotion) return;
    dsMotion.valueChangedHandler = nil;
    if (dsMotion.sensorsRequireManualActivation) dsMotion.sensorsActive = NO;
    dsMotion = next;
    dsLastSample = 0;
    NSUInteger generation = ++dsMotionGeneration;
    if (!next) return;
    next.valueChangedHandler = ^(GCMotion *motion) {
        GCRotationRate r = motion.rotationRate;
        double t = CACurrentMediaTime();
        dsMain(^{
            if (generation != dsMotionGeneration || motion != dsMotion) return;
            double dt = t - dsLastSample;
            if (t <= dsLastSample) return;
            dsLastSample = t;
            if (dt <= 0 || dt > 0.1 || CACurrentMediaTime() - t > 0.1 ||
                !isfinite(r.x) || !isfinite(r.y)) return;
            double scale = dt * dsSensitivity * (180.0 / (M_PI * 0.15));
            double dx = fabs(r.y) < 0.006 ? 0 : -r.y * scale;
            double dy = fabs(r.x) < 0.006 ? 0 : -r.x * scale;
            if (dx || dy) horizon_ios_add_motion(fmax(-24, fmin(24, dx)),
                                                  fmax(-24, fmin(24, dy)));
        });
    };
    if (next.sensorsRequireManualActivation) next.sensorsActive = YES;
}
static void dsSelect(GCController *next) {
    if (dsPad == next) return;
    dsPad = nil;
    dsConfigureMotion();
    dsReleaseEngine();
    dsPad = next;
    dsConfigureMotion();
}
static void dsScan(void) {
    NSArray<GCController *> *all = GCController.controllers;
    if (dsPad && [all containsObject:dsPad]) return;
    GCController *selected = nil;
    for (GCController *candidate in all) {
        if ([candidate.extendedGamepad isKindOfClass:GCDualSenseGamepad.class]) {
            selected = candidate;
            break;
        }
    }
    dsSelect(selected);
}
static void dsReadSettings(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    dsAim = [d boolForKey:@"NCLRDualSenseGyroAim"];
    double s = [d doubleForKey:@"NCLRDualSenseGyroSensitivity"];
    double h = [d doubleForKey:@"NCLRDualSenseRumbleStrength"];
    dsSensitivity = isfinite(s) ? fmax(0.1, fmin(3.0, s)) : 1.0;
    dsStrength = isfinite(h) ? fmax(0, fmin(1, h)) : 1.0;
    if (dsStrength == 0) dsStopPulse();
    dsConfigureMotion();
}
void nclr_dualsense_start(void) {
    dsMain(^{
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            [NSUserDefaults.standardUserDefaults registerDefaults:@{
                @"NCLRDualSenseGyroAim": @NO,
                @"NCLRDualSenseGyroSensitivity": @1.0,
                @"NCLRDualSenseRumbleStrength": @1.0
            }];
            NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
            for (NSString *name in @[GCControllerDidConnectNotification,
                GCControllerDidDisconnectNotification, UIApplicationWillResignActiveNotification,
                UIApplicationDidEnterBackgroundNotification, UIApplicationDidBecomeActiveNotification,
                NSUserDefaultsDidChangeNotification]) {
                [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
                    if ([n.name isEqual:NSUserDefaultsDidChangeNotification]) {
                        dsReadSettings(); return;
                    }
                    if ([n.name isEqual:UIApplicationDidBecomeActiveNotification]) dsActive = YES;
                    if ([n.name isEqual:UIApplicationWillResignActiveNotification] ||
                        [n.name isEqual:UIApplicationDidEnterBackgroundNotification]) {
                        dsActive = NO; dsConfigureMotion(); dsReleaseEngine();
                    }
                    if ([n.name isEqual:GCControllerDidDisconnectNotification] && n.object == dsPad)
                        dsSelect(nil);
                    dsScan();
                }];
            }
            dsActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
            dsReadSettings();
            dsScan();
        });
    });
}
void nclr_dualsense_game_active(BOOL active) {
    NSCAssert(NSThread.isMainThread, @"Game state changes on the main thread");
    dsInGame = active;
    dsConfigureMotion();
}
static void dsPlay(float amplitude, double seconds) {
    CHHapticEventParameter *p = [[CHHapticEventParameter alloc]
        initWithParameterID:CHHapticEventParameterIDHapticIntensity value:amplitude];
    CHHapticEvent *event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
        parameters:@[p] relativeTime:0 duration:seconds];
    CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:nil];
    dsPlayer = pattern ? [dsEngine createPlayerWithPattern:pattern error:nil] : nil;
    if (![dsPlayer startAtTime:CHHapticTimeImmediate error:nil]) dsReleaseEngine();
}
static void dsPlayPending(void) {
    double duration = dsPendingSeconds;
    dsPendingSeconds = 0;
    if (duration > 0) dsPlay(dsIntensity, duration);
}
void nclr_dualsense_rumble(float intensity, float seconds) {
    dsMain(^{
        dsStopPulse();
        if (!dsActive || !dsPad.haptics || !isfinite(intensity) || !isfinite(seconds) ||
            intensity <= 0 || seconds <= 0 || dsStrength <= 0) return;
        if (!dsEngine) {
            dsEngine = [dsPad.haptics createEngineWithLocality:GCHapticsLocalityDefault];
            if (!dsEngine) return;
            __weak CHHapticEngine *owner = dsEngine;
            dispatch_block_t invalidated = ^{
                dsMain(^{ if (dsEngine && dsEngine == owner) dsReleaseEngine(); });
            };
            dsEngine.resetHandler = invalidated;
            dsEngine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
                (void)reason; invalidated();
            };
        }
        dsIntensity = (float)(fmin(1, intensity) * dsStrength);
        dsPendingSeconds = fmin(30, seconds);
        if (dsReady) { dsPlayPending(); return; }
        if (dsStarting) return;
        dsStarting = YES;
        __weak CHHapticEngine *owner = dsEngine;
        [dsEngine startWithCompletionHandler:^(NSError *error) {
            dsMain(^{
                if (!dsEngine || dsEngine != owner) return;
                dsStarting = NO;
                if (error) { dsReleaseEngine(); return; }
                dsReady = YES;
                dsPlayPending();
            });
        }];
    });
}
NSString *nclr_dualsense_status(void) {
    NSCAssert(NSThread.isMainThread, @"Query DualSense status on main thread");
    if (!dsPad) return @"未检测到活动的 DualSense 手柄。";
    return [NSString stringWithFormat:@"DualSense 已连接\n手柄陀螺仪：%@\n手柄震动：%@",
        dsPad.motion.hasRotationRate ? (dsAim ? @"已开启" : @"可用，未开启") : @"系统未提供",
        dsPad.haptics ? @"系统已提供" : @"系统未提供"];
}
