// Standalone experimental CLI for issue #96 (not integrated into Dinky).
// VM-proved sequence: leftMouseDown on blank title bar (no warp/nudge), System Events
// Control+Left/Right (key code 123/124), release after Space switch, verify arrival.

#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <signal.h>
#include <time.h>

extern int SLSMainConnectionID(void);
extern CFArrayRef SLSCopyManagedDisplaySpaces(int cid);
extern uint64_t SLSManagedDisplayGetCurrentSpace(int cid, CFStringRef uuid);
extern CFArrayRef SLSCopySpacesForWindows(int cid, int selector, CFArrayRef window_list);
extern CGError SLSFindWindowAndOwner(int cid, int zero, int one, int zero2,
                                     CGPoint *point, CGPoint *windowPoint, uint32_t *wid, int *ownerCid);

typedef NS_ENUM(NSInteger, DragDirection) {
    DragDirectionNone = 0,
    DragDirectionLeft,
    DragDirectionRight,
};

typedef struct {
    DragDirection direction;
    BOOL dryRun;
    BOOL showHelp;
} DragConfig;

typedef struct {
    uint32_t wid;
    pid_t pid;
    int layer;
    CGRect bounds;
} TargetWindow;

static const double kMinWidth = 160.0;
static const double kMinHeight = 60.0;
static const double kLeftInset = 80.0;   // clear of traffic-light window controls
static const double kRightInset = 12.0;
static const double kTopInset = 4.0;
static const double kTitlebarMaxY = 36.0;

static NSString *parseArgs(NSArray<NSString *> *args, DragConfig *cfg)
{
    *cfg = (DragConfig){0};
    for (NSUInteger i = 1; i < args.count; i++) {
        NSString *arg = args[i];
        if ([arg isEqualToString:@"-h"] || [arg isEqualToString:@"--help"]) {
            cfg->showHelp = YES;
            return nil;
        } else if ([arg isEqualToString:@"--dry-run"]) {
            cfg->dryRun = YES;
        } else if ([arg isEqualToString:@"left"] || [arg isEqualToString:@"right"]) {
            if (cfg->direction != DragDirectionNone) {
                return [NSString stringWithFormat:@"direction specified more than once: %@", arg];
            }
            cfg->direction = [arg isEqualToString:@"left"] ? DragDirectionLeft : DragDirectionRight;
        } else if ([arg hasPrefix:@"-"]) {
            return [NSString stringWithFormat:@"unknown option: %@", arg];
        } else {
            return [NSString stringWithFormat:@"invalid direction (expected 'left' or 'right'): %@", arg];
        }
    }
    if (cfg->direction == DragDirectionNone) {
        return @"missing direction (expected 'left' or 'right')";
    }
    return nil;
}

static CGEventFlags heldModifiers(CGEventFlags flags)
{
    return flags & (kCGEventFlagMaskShift | kCGEventFlagMaskControl |
                    kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand);
}

static BOOL isAllowedTitlebarRole(NSString *role)
{
    if (!role) return NO;
    return [role isEqualToString:@"AXWindow"] ||
           [role isEqualToString:@"AXToolbar"] ||
           [role isEqualToString:@"AXGroup"] ||
           [role isEqualToString:@"AXStaticText"];
}

static NSString *validateTarget(TargetWindow target, NSString *owner, CGPoint cursor)
{
    if (target.wid == 0) return @"no window under cursor";
    if (target.layer != 0) {
        return [NSString stringWithFormat:@"non-normal window (layer %d, owner '%@')", target.layer, owner ?: @""];
    }
    NSSet<NSString *> *blocked = [NSSet setWithArray:@[
        @"", @"Dock", @"Window Server", @"WindowServer", @"Control Center", @"Notification Center"
    ]];
    if (!owner || [blocked containsObject:owner]) {
        return [NSString stringWithFormat:@"system UI window ('%@')", owner ?: @""];
    }
    if (target.bounds.size.width < kMinWidth || target.bounds.size.height < kMinHeight) {
        return [NSString stringWithFormat:@"window too small (%.0fx%.0f)",
                target.bounds.size.width, target.bounds.size.height];
    }
    double relX = cursor.x - target.bounds.origin.x;
    double relY = cursor.y - target.bounds.origin.y;
    if (relX < kLeftInset || relX > target.bounds.size.width - kRightInset) {
        return [NSString stringWithFormat:@"cursor outside safe blank titlebar x-band (%.1fpt)", relX];
    }
    if (relY < kTopInset || relY > kTitlebarMaxY) {
        return [NSString stringWithFormat:@"cursor outside titlebar y-band (%.1fpt; allowed %.0f..%.0fpt)",
                relY, kTopInset, kTitlebarMaxY];
    }
    return nil;
}

static uint64_t soleSpaceID(NSArray<NSNumber *> *spaces)
{
    if (spaces.count != 1) return 0;
    return spaces[0].unsignedLongLongValue;
}

static BOOL verifiedArrival(uint64_t beforeDisplaySpace, uint64_t afterDisplaySpace,
                            NSArray<NSNumber *> *afterWindowSpaces)
{
    uint64_t afterWin = soleSpaceID(afterWindowSpaces);
    return beforeDisplaySpace != 0 &&
           afterDisplaySpace != 0 &&
           afterDisplaySpace != beforeDisplaySpace &&
           afterWin == afterDisplaySpace;
}

// Keep SkyLight's identifier for current-Space queries, including the shared "Main" alias.
static NSDictionary *targetDisplay(NSArray *managed, NSString *uuid, BOOL isMain)
{
    for (NSDictionary *entry in managed) {
        NSString *ident = entry[@"Display Identifier"];
        if (!ident) continue;
        if ((uuid && [ident caseInsensitiveCompare:uuid] == NSOrderedSame) ||
            (isMain && [ident isEqualToString:@"Main"])) return entry;
    }
    return nil;
}

static NSString *neighbor(NSArray *spaces, NSNumber *current, DragDirection direction)
{
    for (NSUInteger i = 0; i < spaces.count; i++) {
        if (![spaces[i][@"id64"] isEqual:current]) continue;
        NSInteger next = (NSInteger)i + (direction == DragDirectionLeft ? -1 : 1);
        if (next < 0 || next >= (NSInteger)spaces.count) return @"edge";
        NSDictionary *space = spaces[next];
        return [NSString stringWithFormat:@"%@ (type=%@)", space[@"id64"] ?: @"?", space[@"type"] ?: @"?"];
    }
    return @"?";
}

static NSString *spaceLabel(id value)
{
    if ([value isKindOfClass:NSArray.class]) {
        return [NSString stringWithFormat:@"[%@]", [value componentsJoinedByString:@","]];
    }
    return [value description];
}

// One row per window/display. Compress repeat polls, but preserve phase boundaries.
static NSString *traceRow(NSString *key, NSString *target, NSDictionary *before, NSArray *held, NSArray *after)
{
    id start = before[key];
    id previous = start;
    BOOL changed = NO;
    NSString *label = [key isEqual:@"win"] ? @"window" :
        [NSString stringWithFormat:@"%@ %@", [key isEqual:target] ? @"target" : @"other", key];
    NSMutableString *row = [NSMutableString stringWithFormat:@"  %@: %@", label, spaceLabel(start)];
    for (NSArray *phase in @[held, after]) {
        if (!phase.count) [row appendString:@" | -"];
        BOOL first = YES;
        for (NSDictionary *sample in phase) {
            id value = sample[key] ?: @"?";
            if (!first && [value isEqual:previous]) continue;
            [row appendFormat:@"%@%@", first ? @" | " : @"->", spaceLabel(value)];
            first = NO;
            previous = value;
            if (![value isEqual:start] && ![value isEqual:@"?"] && ![value isEqual:@0]) changed = YES;
        }
    }
    if (changed) [row appendString:[previous isEqual:start] ? @" (returned)" : @" (changed)"];
    return row;
}

#ifndef DRAG_SPACE_UNIT_TEST

static const int kCountdownMs = 3000;
static const int kPollMs = 20;
static const int kPreflightTimeoutMs = 5000;
static const int kDownSettleMs = 100;
static const int kKeyTimeoutMs = 2500;
static const int kHoldTimeoutMs = 1200;
static const int kPostSwitchSettleMs = 150;
static const int kVerifyTimeoutMs = 1000;

static volatile sig_atomic_t g_signal = 0;

static void onSignal(int sig)
{
    if (g_signal == 0) g_signal = sig;
}

static void installSignals(void)
{
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa = {0};
    sa.sa_handler = onSignal;
    sigemptyset(&sa.sa_mask);
    int sigs[] = {SIGINT, SIGTERM, SIGHUP, SIGTSTP};
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
}

static int64_t nowMs(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void sleepMs(int ms)
{
    if (ms <= 0) return;
    struct timespec req = {.tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000L};
    nanosleep(&req, NULL);
}

static BOOL sleepInterruptible(int totalMs)
{
    int64_t deadline = nowMs() + totalMs;
    while (nowMs() < deadline) {
        if (g_signal != 0) return NO;
        int64_t rem = deadline - nowMs();
        sleepMs((int)(rem < kPollMs ? rem : kPollMs));
    }
    return g_signal == 0;
}

static BOOL runOsascript(NSString *script, int timeoutMs, void (^poll)(void), NSString **outErr)
{
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[@"-e", script];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];

    if (poll) task.standardError = task.standardOutput; // No child output while held.

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        if (outErr) *outErr = launchErr.localizedDescription ?: @"failed to launch osascript";
        return NO;
    }

    int64_t deadline = nowMs() + timeoutMs;
    BOOL timedOut = NO;
    while (task.isRunning) {
        if (g_signal != 0) break;
        if (nowMs() >= deadline) { timedOut = YES; break; }
        if (poll) poll();
        sleepMs(kPollMs);
    }

    if (task.isRunning) {
        [task terminate];
        int64_t killBy = nowMs() + 200;
        while (task.isRunning && nowMs() < killBy) sleepMs(10);
        if (task.isRunning) kill(task.processIdentifier, SIGKILL);
        [task waitUntilExit];
        if (outErr) {
            *outErr = timedOut ? [NSString stringWithFormat:@"osascript timed out after %dms", timeoutMs]
                               : [NSString stringWithFormat:@"interrupted (signal %d)", (int)g_signal];
        }
        return NO;
    }

    if (task.terminationReason != NSTaskTerminationReasonExit || task.terminationStatus != 0) {
        if (outErr) *outErr = [NSString stringWithFormat:@"osascript exited %d", task.terminationStatus];
        return NO;
    }
    return YES;
}

static BOOL currentCursor(CGPoint *outPt)
{
    CGEventRef e = CGEventCreate(NULL);
    if (!e) return NO;
    *outPt = CGEventGetLocation(e);
    CFRelease(e);
    return YES;
}

static NSString *checkInputsIdle(void)
{
    if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
        CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight) ||
        CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonCenter)) {
        return @"mouse button currently pressed";
    }
    if (heldModifiers(CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState)) != 0) {
        return @"modifier key currently held";
    }
    return nil;
}

static uint32_t hitWindowID(CGPoint pt)
{
    CGPoint hit = pt, winPt = CGPointZero;
    uint32_t wid = 0;
    int ownerCid = 0;
    if (SLSFindWindowAndOwner(SLSMainConnectionID(), 0, 1, 0, &hit, &winPt, &wid, &ownerCid) != kCGErrorSuccess) {
        return 0;
    }
    return wid;
}

static BOOL lookupWindow(CGPoint pt, TargetWindow *outTarget, NSString **outOwner)
{
    *outTarget = (TargetWindow){0};
    uint32_t wid = hitWindowID(pt);
    if (wid == 0) return NO;

    NSArray *arr = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
    NSDictionary *info = arr.firstObject;
    if (!info) return NO;
    double alpha = info[(id)kCGWindowAlpha] ? [info[(id)kCGWindowAlpha] doubleValue] : 1.0;
    if (alpha <= 0.01) return NO;

    CGRect bounds = CGRectZero;
    NSDictionary *bdict = info[(id)kCGWindowBounds];
    if (!bdict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &bounds)) return NO;
    if (!CGRectContainsPoint(bounds, pt)) return NO;

    *outTarget = (TargetWindow){
        .wid = wid,
        .pid = [info[(id)kCGWindowOwnerPID] intValue],
        .layer = [info[(id)kCGWindowLayer] intValue],
        .bounds = bounds,
    };
    if (outOwner) *outOwner = info[(id)kCGWindowOwnerName] ?: @"";
    return YES;
}

static NSString *checkAXTitlebar(CGPoint pt, pid_t expectedPID)
{
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    if (!sys) return @"AX system-wide element unavailable";
    AXUIElementRef el = NULL;
    AXError err = AXUIElementCopyElementAtPosition(sys, (float)pt.x, (float)pt.y, &el);
    CFRelease(sys);
    if (err != kAXErrorSuccess || !el) {
        return [NSString stringWithFormat:@"AX hit-test failed (%d)", (int)err];
    }

    pid_t axPid = 0;
    if (AXUIElementGetPid(el, &axPid) != kAXErrorSuccess || axPid != expectedPID) {
        CFRelease(el);
        return @"AX element owner does not match target window";
    }

    CFTypeRef roleVal = NULL;
    err = AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &roleVal);
    CFRelease(el);
    if (err != kAXErrorSuccess || !roleVal || CFGetTypeID(roleVal) != CFStringGetTypeID()) {
        if (roleVal) CFRelease(roleVal);
        return @"AX role lookup failed";
    }

    NSString *role = CFBridgingRelease(roleVal);
    if (!isAllowedTitlebarRole(role)) {
        return [NSString stringWithFormat:@"cursor over unsafe AX element '%@'", role];
    }
    return nil;
}

static NSString *displayUUIDAt(CGPoint pt, CGDirectDisplayID *outID)
{
    CGDirectDisplayID did = 0;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(pt, 1, &did, &count) != kCGErrorSuccess || count == 0) return nil;
    if (outID) *outID = did;
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(did);
    if (!uuid) return nil;
    NSString *s = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    return s;
}

static NSArray<NSNumber *> *windowSpaces(uint32_t wid)
{
    return CFBridgingRelease(SLSCopySpacesForWindows(SLSMainConnectionID(), 0x7, (__bridge CFArrayRef)@[@(wid)])) ?: @[];
}

static NSDictionary *sampleSpaces(NSArray *managed, uint32_t wid)
{
    NSMutableDictionary *sample = [NSMutableDictionary dictionary];
    sample[@"win"] = windowSpaces(wid);
    for (NSDictionary *entry in managed) {
        NSString *ident = entry[@"Display Identifier"];
        if (ident) sample[ident] = @(SLSManagedDisplayGetCurrentSpace(SLSMainConnectionID(), (__bridge CFStringRef)ident));
    }
    return sample;
}

static void printUsage(FILE *out)
{
    fputs("Usage: drag-space <left|right> [--dry-run] [-h|--help]\n"
          "Standalone #96 probe: aim at a blank titlebar area during the 3s countdown (no cursor warp).\n", out);
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSMutableArray<NSString *> *args = [NSMutableArray arrayWithCapacity:(NSUInteger)argc];
        for (int i = 0; i < argc; i++) [args addObject:@(argv[i])];

        DragConfig cfg;
        NSString *argErr = parseArgs(args, &cfg);
        if (argErr) {
            fprintf(stderr, "Error: %s\n", argErr.UTF8String);
            printUsage(stderr);
            return 2;
        }
        if (cfg.showHelp) { printUsage(stdout); return 0; }

        installSignals();

        if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
            fprintf(stderr, "Error: Accessibility permission required.\n");
            return 1;
        }
        NSString *preErr = nil;
        if (!runOsascript(@"tell application \"System Events\" to count of processes", kPreflightTimeoutMs, nil, &preErr)) {
            fprintf(stderr, "Error: System Events Automation preflight failed (%s).\n", preErr.UTF8String);
            return 1;
        }

        fprintf(stderr, "Aim at a blank title bar area (3s)...\n");
        for (int sec = kCountdownMs / 1000; sec >= 1; sec--) {
            fprintf(stderr, "  %d...\n", sec);
            if (!sleepInterruptible(1000)) return 128 + (int)g_signal;
        }

        CGPoint cursor = CGPointZero;
        if (!currentCursor(&cursor)) { fprintf(stderr, "Error: cursor location unavailable.\n"); return 1; }
        NSString *idleErr = checkInputsIdle();
        if (idleErr) { fprintf(stderr, "Error: %s.\n", idleErr.UTF8String); return 1; }

        TargetWindow target;
        NSString *owner = nil;
        if (!lookupWindow(cursor, &target, &owner)) {
            fprintf(stderr, "Error: no window found at (%.1f, %.1f).\n", cursor.x, cursor.y);
            return 1;
        }
        NSString *valErr = validateTarget(target, owner, cursor);
        if (valErr) { fprintf(stderr, "Error: %s.\n", valErr.UTF8String); return 1; }
        NSString *axErr = checkAXTitlebar(cursor, target.pid);
        if (axErr) { fprintf(stderr, "Error: %s.\n", axErr.UTF8String); return 1; }

        CGDirectDisplayID did = 0;
        NSString *uuid = displayUUIDAt(cursor, &did);
        // Resolve topology once; poll only current IDs during the gesture.
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(SLSMainConnectionID()));
        NSDictionary *display = targetDisplay(managed, uuid, did == CGMainDisplayID());
        NSString *ident = display[@"Display Identifier"] ?: @"?";
        NSDictionary *before = sampleSpaces(managed, target.wid);
        uint64_t beforeDisplaySpace = [before[ident] unsignedLongLongValue];
        NSArray *beforeSpaces = before[@"win"];
        NSMutableArray *held = [NSMutableArray array], *after = [NSMutableArray array];
        void (^report)(void) = ^{
            fprintf(stderr, "Spaces: cursor=%s managed=%s %s=%s (before | held | after)\n",
                    uuid.UTF8String ?: "?", ident.UTF8String, cfg.direction == DragDirectionLeft ? "left" : "right",
                    neighbor(display[@"Spaces"], before[ident], cfg.direction).UTF8String);
            for (NSString *key in [before.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                fprintf(stderr, "%s\n", traceRow(key, ident, before, held, after).UTF8String);
            }
        };
        uint64_t beforeWinSpace = soleSpaceID(beforeSpaces);
        if (beforeWinSpace == 0 || beforeDisplaySpace == 0 || beforeWinSpace != beforeDisplaySpace) {
            fprintf(stderr, "Error: target wid=%u must belong solely to active display Space (winSpaces=%s, display=%llu).\n",
                    target.wid, spaceLabel(beforeSpaces).UTF8String, (unsigned long long)beforeDisplaySpace);
            report();
            return 1;
        }

        // Recheck cursor, idle inputs, and same WID right before mouse down (after potentially slow AX).
        CGPoint recheckCursor = CGPointZero;
        if (!currentCursor(&recheckCursor) || hypot(recheckCursor.x - cursor.x, recheckCursor.y - cursor.y) > 2.0 ||
            validateTarget(target, owner, recheckCursor) != nil) {
            fprintf(stderr, "Error: cursor moved out of valid titlebar area during validation.\n");
            return 1;
        }
        if ((idleErr = checkInputsIdle())) { fprintf(stderr, "Error: %s.\n", idleErr.UTF8String); return 1; }
        if (hitWindowID(recheckCursor) != target.wid) {
            fprintf(stderr, "Error: target window changed before mouse down.\n");
            return 1;
        }
        if (cfg.dryRun) {
            fprintf(stdout, "Dry run OK: wid=%u owner='%s' space=%llu display=%s\n",
                    target.wid, owner.UTF8String, (unsigned long long)beforeWinSpace, uuid.UTF8String ?: "?");
            return 0;
        }
        if (g_signal != 0) return 128 + (int)g_signal;

        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        CGEventRef downEvent = CGEventCreateMouseEvent(src, kCGEventLeftMouseDown, recheckCursor, kCGMouseButtonLeft);
        CGEventRef upEvent = CGEventCreateMouseEvent(src, kCGEventLeftMouseUp, recheckCursor, kCGMouseButtonLeft);
        if (!downEvent || !upEvent) {
            if (downEvent) CFRelease(downEvent);
            if (upEvent) CFRelease(upEvent);
            if (src) CFRelease(src);
            fprintf(stderr, "Error: failed to create mouse events.\n");
            return 1;
        }
        // "DINKDRAG": let HotkeyEngine pass native Space shortcuts during this hold.
        CGEventSetIntegerValueField(downEvent, kCGEventSourceUserData, 0x44494E4B44524147);
        CGEventSetIntegerValueField(downEvent, kCGMouseEventClickState, 1);
        CGEventSetIntegerValueField(upEvent, kCGMouseEventClickState, 1);

        // Hold phase: no printing while mouse is down; single guaranteed release path below.
        void (^sampleHeld)(void) = ^{
            [held addObject:sampleSpaces(managed, target.wid)];
        };
        BOOL keyOK = NO;
        CGEventPost(kCGHIDEventTap, downEvent);

        if (sleepInterruptible(kDownSettleMs)) {
            NSString *script = (cfg.direction == DragDirectionLeft)
                ? @"tell application \"System Events\" to key code 123 using control down"
                : @"tell application \"System Events\" to key code 124 using control down";
            keyOK = runOsascript(script, kKeyTimeoutMs, sampleHeld, nil);
            if (keyOK) {
                int64_t holdEnd = nowMs() + kHoldTimeoutMs;
                while (nowMs() < holdEnd && g_signal == 0) {
                    sampleHeld();
                    uint64_t curDisp = [held.lastObject[ident] unsignedLongLongValue];
                    if (curDisp != 0 && curDisp != beforeDisplaySpace) {
                        if (sleepInterruptible(kPostSwitchSettleMs)) sampleHeld();
                        break;
                    }
                    if (!sleepInterruptible(25)) break;
                }
            }
        }

        CGEventPost(kCGHIDEventTap, upEvent);
        CFRelease(downEvent);
        CFRelease(upEvent);
        if (src) CFRelease(src);

        if (g_signal != 0) {
            fprintf(stderr, "Interrupted (signal %d); released mouse.\n", (int)g_signal);
            return 128 + (int)g_signal;
        }
        [after addObject:sampleSpaces(managed, target.wid)];
        if (!keyOK) {
            fprintf(stderr, "Error: System Events Space-switch keystroke failed; released mouse.\n");
            report();
            return 1;
        }

        NSArray *afterSpaces = after.lastObject[@"win"];
        uint64_t afterDisplaySpace = [after.lastObject[ident] unsignedLongLongValue];
        int64_t verifyEnd = nowMs() + kVerifyTimeoutMs;
        while (!verifiedArrival(beforeDisplaySpace, afterDisplaySpace, afterSpaces) && nowMs() < verifyEnd) {
            if (!sleepInterruptible(40)) return 128 + (int)g_signal;
            [after addObject:sampleSpaces(managed, target.wid)];
            afterSpaces = after.lastObject[@"win"];
            afterDisplaySpace = [after.lastObject[ident] unsignedLongLongValue];
        }

        if (verifiedArrival(beforeDisplaySpace, afterDisplaySpace, afterSpaces)) {
            fprintf(stdout, "Moved wid=%u (%s) Space %llu -> %llu.\n",
                    target.wid, owner.UTF8String,
                    (unsigned long long)beforeWinSpace, (unsigned long long)afterDisplaySpace);
            return 0;
        }
        fprintf(stderr, "Error: wid=%u did not arrive on a new active display Space (display %llu -> %llu, winSpaces=%s).\n",
                target.wid, (unsigned long long)beforeDisplaySpace, (unsigned long long)afterDisplaySpace,
                spaceLabel(afterSpaces).UTF8String);
        report();
        return 1;
    }
}

#endif // DRAG_SPACE_UNIT_TEST
