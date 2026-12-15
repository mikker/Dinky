// Standalone experimental CLI for issue #96.
// NOT integrated into Dinky. Compiles on demand via scripts/drag-space.sh.
//
// Sequence proved in VM:
//   1. User aims cursor at a known blank area of the target window's title bar during countdown.
//   2. Validate permissions (Accessibility + System Events Automation), buttons/modifiers, and target.
//   3. Post simulated leftMouseDown at cursor (no nudge, no cursor warp).
//   4. Trigger Space switch via System Events key code 124 (right) / 123 (left) using control down.
//   5. Wait boundedly for Space switch, always post leftMouseUp, then verify target window's live Space.

#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <errno.h>
#include <math.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// Minimal SkyLight declarations for read-only hit-testing and Space verification (matches Sources/DinkyPrivate/skylight.h).
extern int SLSMainConnectionID(void);
extern CFArrayRef SLSCopyManagedDisplaySpaces(int cid);
extern uint64_t SLSManagedDisplayGetCurrentSpace(int cid, CFStringRef uuid);
extern CFArrayRef SLSCopySpacesForWindows(int cid, int selector, CFArrayRef window_list);
extern CGError SLSFindWindowAndOwner(int cid, int zero, int one, int zero2,
                                     CGPoint *point, CGPoint *windowPoint, uint32_t *wid, int *ownerCid);

typedef enum {
    DragDirectionNone = 0,
    DragDirectionLeft = 1,
    DragDirectionRight = 2,
} DragDirection;

typedef struct {
    DragDirection direction;
    double countdownSeconds;
    double titlebarHeight;
    bool dryRun;
    bool showHelp;
} DragConfig;

typedef struct {
    uint32_t windowID;
    int layer;
    CGRect bounds;
    char ownerName[256];
} WindowCandidate;

static const double kDefaultCountdownSeconds = 3.0;
static const double kMaxCountdownSeconds = 30.0;
static const double kDefaultTitlebarHeight = 56.0;
static const double kMinTitlebarHeight = 20.0;
static const double kMaxTitlebarHeight = 120.0;

static bool parse_double_in_range(const char *raw, double minVal, double maxVal, double *outVal)
{
    if (!raw || raw[0] == '\0') return false;
    errno = 0;
    char *end = NULL;
    double value = strtod(raw, &end);
    if (errno != 0 || end == raw || *end != '\0' || !isfinite(value)) return false;
    if (value < minVal || value > maxVal) return false;
    *outVal = value;
    return true;
}

static bool parse_args(int argc, char *const argv[], DragConfig *cfg, char *errBuf, size_t errCap)
{
    cfg->direction = DragDirectionNone;
    cfg->countdownSeconds = kDefaultCountdownSeconds;
    cfg->titlebarHeight = kDefaultTitlebarHeight;
    cfg->dryRun = false;
    cfg->showHelp = false;

    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "-h") == 0 || strcmp(arg, "--help") == 0) {
            cfg->showHelp = true;
            return true;
        } else if (strcmp(arg, "--dry-run") == 0) {
            cfg->dryRun = true;
        } else if (strcmp(arg, "--countdown") == 0) {
            if (i + 1 >= argc) {
                snprintf(errBuf, errCap, "missing value for --countdown");
                return false;
            }
            if (!parse_double_in_range(argv[++i], 0.0, kMaxCountdownSeconds, &cfg->countdownSeconds)) {
                snprintf(errBuf, errCap, "invalid --countdown value (expected 0..%.0f): %s", kMaxCountdownSeconds, argv[i]);
                return false;
            }
        } else if (strcmp(arg, "--titlebar-height") == 0) {
            if (i + 1 >= argc) {
                snprintf(errBuf, errCap, "missing value for --titlebar-height");
                return false;
            }
            if (!parse_double_in_range(argv[++i], kMinTitlebarHeight, kMaxTitlebarHeight, &cfg->titlebarHeight)) {
                snprintf(errBuf, errCap, "invalid --titlebar-height value (expected %.0f..%.0f): %s",
                         kMinTitlebarHeight, kMaxTitlebarHeight, argv[i]);
                return false;
            }
        } else if (arg[0] == '-') {
            snprintf(errBuf, errCap, "unknown option: %s", arg);
            return false;
        } else if (strcmp(arg, "left") == 0 || strcmp(arg, "right") == 0) {
            if (cfg->direction != DragDirectionNone) {
                snprintf(errBuf, errCap, "direction specified more than once: %s", arg);
                return false;
            }
            cfg->direction = (strcmp(arg, "left") == 0) ? DragDirectionLeft : DragDirectionRight;
        } else {
            snprintf(errBuf, errCap, "invalid direction (expected 'left' or 'right'): %s", arg);
            return false;
        }
    }

    if (cfg->direction == DragDirectionNone) {
        snprintf(errBuf, errCap, "missing direction (expected 'left' or 'right')");
        return false;
    }
    return true;
}

static CGEventFlags active_modifier_mask(CGEventFlags flags)
{
    const CGEventFlags guarded =
        kCGEventFlagMaskShift |
        kCGEventFlagMaskControl |
        kCGEventFlagMaskAlternate |
        kCGEventFlagMaskCommand;
    return flags & guarded;
}

static void format_modifier_mask(CGEventFlags mask, char *buf, size_t cap)
{
    buf[0] = '\0';
    struct {
        CGEventFlags bit;
        const char *name;
    } items[] = {
        {kCGEventFlagMaskShift, "Shift"},
        {kCGEventFlagMaskControl, "Control"},
        {kCGEventFlagMaskAlternate, "Option"},
        {kCGEventFlagMaskCommand, "Command"},
    };
    bool first = true;
    for (size_t i = 0; i < sizeof(items) / sizeof(items[0]); i++) {
        if ((mask & items[i].bit) == 0) continue;
        size_t len = strlen(buf);
        snprintf(buf + len, cap - len, "%s%s", first ? "" : "+", items[i].name);
        first = false;
    }
}

static bool is_disallowed_owner(const char *ownerName)
{
    if (!ownerName || ownerName[0] == '\0') return true;
    static const char *const kBlocked[] = {
        "Dock",
        "Window Server",
        "WindowServer",
        "Control Center",
        "Notification Center",
    };
    for (size_t i = 0; i < sizeof(kBlocked) / sizeof(kBlocked[0]); i++) {
        if (strcmp(ownerName, kBlocked[i]) == 0) return true;
    }
    return false;
}

static bool validate_titlebar_candidate(const WindowCandidate *cand, CGPoint cursor, double maxTitlebarHeight,
                                        char *errBuf, size_t errCap)
{
    if (!cand || cand->windowID == 0) {
        snprintf(errBuf, errCap, "no visible window found under cursor");
        return false;
    }
    if (cand->layer != 0) {
        snprintf(errBuf, errCap,
                 "cursor is over a non-normal window (layer %d, owner '%s', wid=%u); aim at a normal window title bar",
                 cand->layer, cand->ownerName, cand->windowID);
        return false;
    }
    if (is_disallowed_owner(cand->ownerName)) {
        snprintf(errBuf, errCap, "cursor is over system UI ('%s', wid=%u); aim at an application window title bar",
                 cand->ownerName, cand->windowID);
        return false;
    }
    if (cand->bounds.size.width < 100.0 || cand->bounds.size.height < 60.0) {
        snprintf(errBuf, errCap,
                 "target window is too small (%.0fx%.0f, owner '%s', wid=%u)",
                 cand->bounds.size.width, cand->bounds.size.height, cand->ownerName, cand->windowID);
        return false;
    }

    double relX = cursor.x - cand->bounds.origin.x;
    double relY = cursor.y - cand->bounds.origin.y;
    if (relX < 6.0 || relX > cand->bounds.size.width - 6.0) {
        snprintf(errBuf, errCap,
                 "cursor is too close to the horizontal edge of '%s' (x offset %.1f in width %.0f)",
                 cand->ownerName, relX, cand->bounds.size.width);
        return false;
    }
    if (relY < 2.0 || relY > maxTitlebarHeight) {
        snprintf(errBuf, errCap,
                 "cursor is not near the title bar of '%s' (y offset %.1fpt from top; allowed 2..%.0fpt)",
                 cand->ownerName, relY, maxTitlebarHeight);
        return false;
    }
    return true;
}

static bool is_disallowed_ax_role(const char *role)
{
    if (!role) return false;
    return strcmp(role, "AXButton") == 0 || strcmp(role, "AXMenuBarItem") == 0;
}

static bool verify_window_space_changed(uint64_t beforeWindowSpace, uint64_t afterWindowSpace)
{
    return beforeWindowSpace != 0 && afterWindowSpace != 0 && afterWindowSpace != beforeWindowSpace;
}

#ifndef DRAG_SPACE_UNIT_TEST

static const int kPollStepMs = 20;
static const int kPreflightTimeoutMs = 5000;
static const int kMouseDownSettleMs = 100;
static const int kKeystrokeTimeoutMs = 2500;
static const int kSwitchHoldTimeoutMs = 1200;
static const int kPostSwitchHoldSettleMs = 150;
static const int kVerifyTimeoutMs = 1000;

static volatile sig_atomic_t g_interrupted_signal = 0;

static void handle_termination_signal(int sig)
{
    if (g_interrupted_signal == 0) {
        g_interrupted_signal = sig;
    }
}

static void install_signal_handlers(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_termination_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; // No SA_RESTART so blocking syscalls return promptly on signal.
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
}

static void print_usage(FILE *out)
{
    fputs(
        "Usage: drag-space <left|right> [options]\n"
        "\n"
        "Standalone experimental CLI for issue #96 (not integrated into Dinky).\n"
        "Aim your cursor at a blank area of the target window's title bar during the\n"
        "countdown. No cursor warping is performed.\n"
        "\n"
        "Options:\n"
        "  --countdown <seconds>    Aiming countdown before mouse down (default: 3.0, range: 0..30)\n"
        "  --titlebar-height <pt>   Max distance from window top for title bar (default: 56, range: 20..120)\n"
        "  --dry-run                Validate permissions and target without posting mouse/key events\n"
        "  -h, --help               Show this help and exit\n",
        out
    );
}

static void sleep_ms(int ms)
{
    if (ms <= 0) return;
    struct timespec req = {
        .tv_sec = ms / 1000,
        .tv_nsec = (long)(ms % 1000) * 1000000L,
    };
    nanosleep(&req, NULL);
}

static int64_t monotonic_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static bool sleep_interruptible_ms(int totalMs)
{
    int64_t deadline = monotonic_now_ms() + totalMs;
    while (monotonic_now_ms() < deadline) {
        if (g_interrupted_signal != 0) return false;
        int64_t remaining = deadline - monotonic_now_ms();
        int step = (remaining < kPollStepMs) ? (int)remaining : kPollStepMs;
        if (step <= 0) break;
        sleep_ms(step);
    }
    return g_interrupted_signal == 0;
}

// Runs `/usr/bin/osascript -e <script>` with a strict bounded timeout and signal cancellation.
// Kills the child process immediately on timeout or signal to avoid delayed keystrokes.
static bool run_osascript_bounded(const char *script, int timeoutMs, char *errBuf, size_t errCap)
{
    int pipefd[2] = {-1, -1};
    if (pipe(pipefd) != 0) {
        snprintf(errBuf, errCap, "pipe() failed: %s", strerror(errno));
        return false;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDERR_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&actions, pipefd[1]);

    char *const argv[] = {"/usr/bin/osascript", "-e", (char *)script, NULL};
    pid_t pid = 0;
    int spawnErr = posix_spawn(&pid, "/usr/bin/osascript", &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipefd[1]);

    if (spawnErr != 0) {
        close(pipefd[0]);
        snprintf(errBuf, errCap, "failed to spawn osascript: %s", strerror(spawnErr));
        return false;
    }

    int status = 0;
    bool finished = false;
    bool timedOut = false;
    bool interrupted = false;
    int64_t deadline = monotonic_now_ms() + timeoutMs;

    while (true) {
        pid_t waited = waitpid(pid, &status, WNOHANG);
        if (waited == pid) {
            finished = true;
            break;
        }
        if (waited < 0 && errno != EINTR) {
            break;
        }
        if (g_interrupted_signal != 0) {
            interrupted = true;
            break;
        }
        if (monotonic_now_ms() >= deadline) {
            timedOut = true;
            break;
        }
        sleep_ms(kPollStepMs);
    }

    if (!finished) {
        kill(pid, SIGTERM);
        int64_t killDeadline = monotonic_now_ms() + 200;
        while (monotonic_now_ms() < killDeadline) {
            if (waitpid(pid, &status, WNOHANG) == pid) {
                finished = true;
                break;
            }
            sleep_ms(10);
        }
        if (!finished) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
        }
    }

    char stderrText[512];
    ssize_t n = read(pipefd[0], stderrText, sizeof(stderrText) - 1);
    close(pipefd[0]);
    if (n > 0) {
        stderrText[n] = '\0';
        while (n > 0 && (stderrText[n - 1] == '\n' || stderrText[n - 1] == '\r')) {
            stderrText[--n] = '\0';
        }
    } else {
        stderrText[0] = '\0';
    }

    if (interrupted) {
        snprintf(errBuf, errCap, "interrupted while running osascript (signal %d)", (int)g_interrupted_signal);
        return false;
    }
    if (timedOut) {
        snprintf(errBuf, errCap, "osascript timed out after %dms%s%s",
                 timeoutMs, stderrText[0] ? ": " : "", stderrText);
        return false;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        snprintf(errBuf, errCap, "osascript failed (exit %d)%s%s",
                 code, stderrText[0] ? ": " : "", stderrText);
        return false;
    }
    return true;
}

static bool preflight_permissions(char *errBuf, size_t errCap)
{
    if (!AXIsProcessTrusted()) {
        snprintf(errBuf, errCap,
                 "Accessibility permission is missing. Grant Accessibility to your terminal in "
                 "System Settings -> Privacy & Security -> Accessibility.");
        return false;
    }
    if (!CGPreflightPostEventAccess()) {
        snprintf(errBuf, errCap,
                 "Event posting permission is missing. Grant Accessibility to your terminal in "
                 "System Settings -> Privacy & Security -> Accessibility.");
        return false;
    }
    // Preflight Automation permission for System Events BEFORE posting any mouse-down event.
    char osaErr[512] = {0};
    if (!run_osascript_bounded("tell application \"System Events\" to count of processes",
                               kPreflightTimeoutMs, osaErr, sizeof(osaErr))) {
        snprintf(errBuf, errCap,
                 "System Events Automation preflight failed (%s). Grant Automation for System Events in "
                 "System Settings -> Privacy & Security -> Automation.",
                 osaErr);
        return false;
    }
    return true;
}

static bool guard_inputs_idle(char *errBuf, size_t errCap)
{
    if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
        CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight) ||
        CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonCenter)) {
        snprintf(errBuf, errCap, "a mouse button is currently pressed; release all mouse buttons and retry");
        return false;
    }

    CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    CGEventFlags held = active_modifier_mask(flags);
    if (held != 0) {
        char names[128];
        format_modifier_mask(held, names, sizeof(names));
        snprintf(errBuf, errCap, "modifier key(s) currently held (%s); release modifiers and retry", names);
        return false;
    }
    return true;
}

static bool current_cursor_location(CGPoint *outPoint)
{
    CGEventRef probe = CGEventCreate(NULL);
    if (!probe) return false;
    *outPoint = CGEventGetLocation(probe);
    CFRelease(probe);
    return true;
}

static bool populate_candidate_from_info(NSDictionary *info, WindowCandidate *outCand)
{
    if (!info) return false;
    NSNumber *alphaNum = info[(id)kCGWindowAlpha];
    double alpha = alphaNum ? alphaNum.doubleValue : 1.0;
    if (alpha <= 0.01) return false;

    CGRect bounds = CGRectZero;
    NSDictionary *boundsDict = info[(id)kCGWindowBounds];
    if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &bounds)) {
        return false;
    }
    if (bounds.size.width < 1.0 || bounds.size.height < 1.0) return false;

    outCand->windowID = [info[(id)kCGWindowNumber] unsignedIntValue];
    outCand->layer = [info[(id)kCGWindowLayer] intValue];
    outCand->bounds = bounds;
    NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
    strlcpy(outCand->ownerName, owner.UTF8String, sizeof(outCand->ownerName));
    return outCand->windowID != 0;
}

static bool find_topmost_window_at(CGPoint point, WindowCandidate *outCand)
{
    memset(outCand, 0, sizeof(*outCand));

    // Prefer WindowServer's real click hit-test so click-through overlays (e.g. Dinky borders) are skipped.
    int cid = SLSMainConnectionID();
    CGPoint hitPoint = point;
    CGPoint windowPoint = CGPointZero;
    uint32_t hitWid = 0;
    int ownerCid = 0;
    if (SLSFindWindowAndOwner(cid, 0, 1, 0, &hitPoint, &windowPoint, &hitWid, &ownerCid) == kCGErrorSuccess &&
        hitWid != 0) {
        CFArrayRef one = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, hitWid);
        if (one) {
            bool ok = false;
            if (CFArrayGetCount(one) > 0) {
                NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(one, 0);
                ok = populate_candidate_from_info(info, outCand) && CGRectContainsPoint(outCand->bounds, point);
            }
            CFRelease(one);
            if (ok) return true;
        }
    }

    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return false;

    bool found = false;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        WindowCandidate cand = {0};
        if (!populate_candidate_from_info(info, &cand)) continue;
        if (!CGRectContainsPoint(cand.bounds, point)) continue;
        *outCand = cand;
        found = true;
        break;
    }

    CFRelease(list);
    return found;
}

static bool check_ax_element_not_button(CGPoint point, char *errBuf, size_t errCap)
{
    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    if (!systemWide) return true;

    AXUIElementRef element = NULL;
    AXError err = AXUIElementCopyElementAtPosition(systemWide, (float)point.x, (float)point.y, &element);
    CFRelease(systemWide);
    if (err != kAXErrorSuccess || !element) return true;

    bool ok = true;
    CFTypeRef roleVal = NULL;
    if (AXUIElementCopyAttributeValue(element, kAXRoleAttribute, &roleVal) == kAXErrorSuccess && roleVal) {
        if (CFGetTypeID(roleVal) == CFStringGetTypeID()) {
            NSString *role = (__bridge NSString *)roleVal;
            if (is_disallowed_ax_role(role.UTF8String)) {
                snprintf(errBuf, errCap,
                         "cursor is over an interactive UI element (%s); aim at a blank area of the title bar",
                         role.UTF8String);
                ok = false;
            }
        }
        CFRelease(roleVal);
    }
    CFRelease(element);
    return ok;
}

static NSString *display_uuid_for_point(CGPoint point, CGDirectDisplayID *outDisplayID)
{
    CGDirectDisplayID did = 0;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(point, 1, &did, &count) != kCGErrorSuccess || count == 0) {
        did = CGMainDisplayID();
    }
    if (outDisplayID) *outDisplayID = did;
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(did);
    if (!uuid) return nil;
    NSString *str = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    return str;
}

static uint64_t live_window_space_id(uint32_t wid)
{
    int cid = SLSMainConnectionID();
    NSArray *windows = @[@(wid)];
    NSArray *spaces = CFBridgingRelease(SLSCopySpacesForWindows(cid, 0x7, (__bridge CFArrayRef)windows));
    if (!spaces.count) return 0;
    return [spaces[0] unsignedLongLongValue];
}

static uint64_t current_display_space_id(NSString *displayUUID, CGDirectDisplayID displayID)
{
    int cid = SLSMainConnectionID();
    NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
    for (NSDictionary *entry in managed) {
        NSString *identifier = entry[@"Display Identifier"];
        if (!identifier) continue;
        bool matches = (displayUUID && [identifier caseInsensitiveCompare:displayUUID] == NSOrderedSame) ||
                       ([identifier isEqualToString:@"Main"] && displayID == CGMainDisplayID());
        if (matches) {
            return SLSManagedDisplayGetCurrentSpace(cid, (__bridge CFStringRef)identifier);
        }
    }
    return 0;
}

static bool post_left_mouse_event(CGEventType type, CGPoint point, CGEventSourceRef source)
{
    CGEventRef event = CGEventCreateMouseEvent(source, type, point, kCGMouseButtonLeft);
    if (!event) return false;
    CGEventSetIntegerValueField(event, kCGMouseEventClickState, 1);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
    return true;
}

static void release_mouse_if_needed(bool *mouseDownPosted, CGPoint point, CGEventSourceRef source)
{
    if (!*mouseDownPosted) return;
    post_left_mouse_event(kCGEventLeftMouseUp, point, source);
    *mouseDownPosted = false;
    fprintf(stderr, "Released left mouse button at (%.1f, %.1f).\n", point.x, point.y);
}

static bool run_countdown(double seconds)
{
    if (seconds <= 0.0) return true;
    int totalMs = (int)llround(seconds * 1000.0);
    fprintf(stderr, "Aim cursor at a blank area of the target window's title bar (%.1fs)...\n", seconds);
    int lastWhole = -1;
    int64_t deadline = monotonic_now_ms() + totalMs;
    while (true) {
        if (g_interrupted_signal != 0) return false;
        int64_t remaining = deadline - monotonic_now_ms();
        if (remaining <= 0) break;
        int whole = (int)((remaining + 999) / 1000);
        if (whole != lastWhole) {
            fprintf(stderr, "  %d...\n", whole);
            lastWhole = whole;
        }
        int step = (remaining < kPollStepMs) ? (int)remaining : kPollStepMs;
        sleep_ms(step);
    }
    return g_interrupted_signal == 0;
}

int main(int argc, char *const argv[])
{
    @autoreleasepool {
        DragConfig cfg;
        char errBuf[512] = {0};
        if (!parse_args(argc, argv, &cfg, errBuf, sizeof(errBuf))) {
            fprintf(stderr, "Error: %s\n\n", errBuf);
            print_usage(stderr);
            return 2;
        }
        if (cfg.showHelp) {
            print_usage(stdout);
            return 0;
        }

        install_signal_handlers();

        if (!preflight_permissions(errBuf, sizeof(errBuf))) {
            fprintf(stderr, "Error: %s\n", errBuf);
            return 1;
        }

        if (!run_countdown(cfg.countdownSeconds)) {
            fprintf(stderr, "Interrupted during countdown (signal %d); no events posted.\n", (int)g_interrupted_signal);
            return 128 + (int)g_interrupted_signal;
        }

        if (!guard_inputs_idle(errBuf, sizeof(errBuf))) {
            fprintf(stderr, "Error: %s\n", errBuf);
            return 1;
        }

        CGPoint cursor = CGPointZero;
        if (!current_cursor_location(&cursor)) {
            fprintf(stderr, "Error: could not read current cursor location.\n");
            return 1;
        }

        WindowCandidate target;
        if (!find_topmost_window_at(cursor, &target)) {
            fprintf(stderr, "Error: no visible window found under cursor (%.1f, %.1f).\n", cursor.x, cursor.y);
            return 1;
        }
        if (!validate_titlebar_candidate(&target, cursor, cfg.titlebarHeight, errBuf, sizeof(errBuf))) {
            fprintf(stderr, "Error: %s\n", errBuf);
            return 1;
        }
        if (!check_ax_element_not_button(cursor, errBuf, sizeof(errBuf))) {
            fprintf(stderr, "Error: %s\n", errBuf);
            return 1;
        }

        CGDirectDisplayID displayID = 0;
        NSString *displayUUID = display_uuid_for_point(cursor, &displayID);
        uint64_t beforeWindowSpace = live_window_space_id(target.windowID);
        uint64_t beforeDisplaySpace = current_display_space_id(displayUUID, displayID);

        const char *dirName = (cfg.direction == DragDirectionLeft) ? "left" : "right";
        fprintf(stderr,
                "Target: wid=%u owner='%s' bounds=(%.0f,%.0f %.0fx%.0f) cursor=(%.1f,%.1f) display=%u(%s) "
                "win-space=%llu display-space=%llu dir=%s\n",
                target.windowID, target.ownerName,
                target.bounds.origin.x, target.bounds.origin.y,
                target.bounds.size.width, target.bounds.size.height,
                cursor.x, cursor.y,
                displayID, displayUUID ? displayUUID.UTF8String : "unknown",
                (unsigned long long)beforeWindowSpace,
                (unsigned long long)beforeDisplaySpace,
                dirName);

        if (cfg.dryRun) {
            fprintf(stderr, "Dry run complete; no mouse or keyboard events posted.\n");
            return 0;
        }

        if (g_interrupted_signal != 0) {
            fprintf(stderr, "Interrupted before mouse down (signal %d).\n", (int)g_interrupted_signal);
            return 128 + (int)g_interrupted_signal;
        }

        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        bool mouseDownPosted = false;
        int exitCode = 1;

        if (!post_left_mouse_event(kCGEventLeftMouseDown, cursor, source)) {
            fprintf(stderr, "Error: failed to create leftMouseDown event.\n");
            goto cleanup;
        }
        mouseDownPosted = true;
        fprintf(stderr, "Posted leftMouseDown at (%.1f, %.1f).\n", cursor.x, cursor.y);

        if (!sleep_interruptible_ms(kMouseDownSettleMs)) {
            fprintf(stderr, "Interrupted after mouse down (signal %d).\n", (int)g_interrupted_signal);
            exitCode = 128 + (int)g_interrupted_signal;
            goto cleanup;
        }

        const char *keyScript = (cfg.direction == DragDirectionLeft)
            ? "tell application \"System Events\" to key code 123 using control down"
            : "tell application \"System Events\" to key code 124 using control down";

        if (!run_osascript_bounded(keyScript, kKeystrokeTimeoutMs, errBuf, sizeof(errBuf))) {
            fprintf(stderr, "Error: Space switch keystroke failed: %s\n", errBuf);
            exitCode = (g_interrupted_signal != 0) ? (128 + (int)g_interrupted_signal) : 1;
            goto cleanup;
        }

        // Hold mouse down boundedly until display or window Space changes, then settle briefly before release.
        int64_t holdDeadline = monotonic_now_ms() + kSwitchHoldTimeoutMs;
        bool sawSwitchDuringHold = false;
        while (monotonic_now_ms() < holdDeadline) {
            if (g_interrupted_signal != 0) {
                fprintf(stderr, "Interrupted during Space switch (signal %d).\n", (int)g_interrupted_signal);
                exitCode = 128 + (int)g_interrupted_signal;
                goto cleanup;
            }
            uint64_t curDisplaySpace = current_display_space_id(displayUUID, displayID);
            uint64_t curWindowSpace = live_window_space_id(target.windowID);
            if ((beforeDisplaySpace != 0 && curDisplaySpace != 0 && curDisplaySpace != beforeDisplaySpace) ||
                verify_window_space_changed(beforeWindowSpace, curWindowSpace)) {
                sawSwitchDuringHold = true;
                break;
            }
            if (!sleep_interruptible_ms(25)) {
                exitCode = 128 + (int)g_interrupted_signal;
                goto cleanup;
            }
        }

        if (sawSwitchDuringHold) {
            if (!sleep_interruptible_ms(kPostSwitchHoldSettleMs)) {
                exitCode = 128 + (int)g_interrupted_signal;
                goto cleanup;
            }
        }

        release_mouse_if_needed(&mouseDownPosted, cursor, source);

        // Verify target window's live Space changed (bounded poll after release).
        uint64_t afterWindowSpace = live_window_space_id(target.windowID);
        uint64_t afterDisplaySpace = current_display_space_id(displayUUID, displayID);
        int64_t verifyDeadline = monotonic_now_ms() + kVerifyTimeoutMs;
        while (!verify_window_space_changed(beforeWindowSpace, afterWindowSpace) &&
               monotonic_now_ms() < verifyDeadline) {
            if (!sleep_interruptible_ms(40)) {
                exitCode = 128 + (int)g_interrupted_signal;
                goto cleanup;
            }
            afterWindowSpace = live_window_space_id(target.windowID);
            afterDisplaySpace = current_display_space_id(displayUUID, displayID);
        }

        fprintf(stderr,
                "Result: wid=%u win-space %llu -> %llu | display-space %llu -> %llu\n",
                target.windowID,
                (unsigned long long)beforeWindowSpace,
                (unsigned long long)afterWindowSpace,
                (unsigned long long)beforeDisplaySpace,
                (unsigned long long)afterDisplaySpace);

        if (verify_window_space_changed(beforeWindowSpace, afterWindowSpace)) {
            fprintf(stdout, "Moved wid=%u (%s) from Space %llu to Space %llu.\n",
                    target.windowID, target.ownerName,
                    (unsigned long long)beforeWindowSpace,
                    (unsigned long long)afterWindowSpace);
            exitCode = 0;
        } else if (beforeWindowSpace == 0 || afterWindowSpace == 0) {
            fprintf(stderr, "Error: could not read live Space ID for wid=%u (before=%llu, after=%llu).\n",
                    target.windowID,
                    (unsigned long long)beforeWindowSpace,
                    (unsigned long long)afterWindowSpace);
            exitCode = 1;
        } else {
            fprintf(stderr,
                    "Error: target window wid=%u stayed on Space %llu (no Space change detected; "
                    "check Mission Control Control+Left/Right shortcuts, adjacent Space availability, "
                    "and that cursor was on a draggable title bar area).\n",
                    target.windowID, (unsigned long long)afterWindowSpace);
            exitCode = 1;
        }

    cleanup:
        release_mouse_if_needed(&mouseDownPosted, cursor, source);
        if (source) CFRelease(source);
        return exitCode;
    }
}

#endif // DRAG_SPACE_UNIT_TEST
