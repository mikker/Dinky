#define DRAG_SPACE_UNIT_TEST 1
#import "../drag-space.m"

static int g_failures = 0;

static void expect(BOOL cond, const char *label)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", label);
        g_failures++;
    }
}

static void testParseArgs(void)
{
    DragConfig cfg;
    expect(parseArgs(@[@"drag-space", @"right"], &cfg) == nil && cfg.direction == DragDirectionRight && !cfg.dryRun,
           "parse right");
    expect(parseArgs(@[@"drag-space", @"left", @"--dry-run"], &cfg) == nil &&
           cfg.direction == DragDirectionLeft && cfg.dryRun, "parse left --dry-run");
    expect(parseArgs(@[@"drag-space", @"--help"], &cfg) == nil && cfg.showHelp, "parse --help");
    expect(parseArgs(@[@"drag-space"], &cfg) != nil, "reject missing direction");
    expect(parseArgs(@[@"drag-space", @"up"], &cfg) != nil, "reject bad direction");
    expect(parseArgs(@[@"drag-space", @"left", @"right"], &cfg) != nil, "reject duplicate direction");
    expect(parseArgs(@[@"drag-space", @"right", @"--countdown", @"3"], &cfg) != nil, "reject removed --countdown");
}

static void testModifiersAndRoles(void)
{
    expect(heldModifiers(0) == 0, "no modifiers");
    expect(heldModifiers(kCGEventFlagMaskAlphaShift | kCGEventFlagMaskNumericPad) == 0, "ignore capslock/numpad");
    expect(heldModifiers(kCGEventFlagMaskControl | kCGEventFlagMaskCommand) != 0, "detect control+command");

    expect(isAllowedTitlebarRole(@"AXWindow"), "allow AXWindow");
    expect(isAllowedTitlebarRole(@"AXToolbar"), "allow AXToolbar");
    expect(isAllowedTitlebarRole(@"AXGroup"), "allow AXGroup");
    expect(isAllowedTitlebarRole(@"AXStaticText"), "allow AXStaticText");
    expect(!isAllowedTitlebarRole(@"AXButton"), "reject AXButton");
    expect(!isAllowedTitlebarRole(@"AXTabGroup"), "reject AXTabGroup");
    expect(!isAllowedTitlebarRole(@"AXTextField"), "reject AXTextField");
    expect(!isAllowedTitlebarRole(nil), "reject nil role");
}

static void testTargetValidation(void)
{
    TargetWindow win = {.wid = 42, .pid = 100, .layer = 0, .bounds = CGRectMake(1440, 100, 800, 600)};

    expect(validateTarget(win, @"TextEdit", CGPointMake(1700, 118)) == nil, "accept safe blank titlebar point");
    expect(validateTarget(win, @"TextEdit", CGPointMake(1480, 118)) != nil, "reject traffic-light x region");
    expect(validateTarget(win, @"TextEdit", CGPointMake(2235, 118)) != nil, "reject right-edge x region");
    expect(validateTarget(win, @"TextEdit", CGPointMake(1700, 145)) != nil, "reject below narrow y band");
    expect(validateTarget(win, @"TextEdit", CGPointMake(1700, 101)) != nil, "reject top border y");

    TargetWindow overlay = win;
    overlay.layer = 25;
    expect(validateTarget(overlay, @"TextEdit", CGPointMake(1700, 118)) != nil, "reject non-zero layer");
    expect(validateTarget(win, @"Dock", CGPointMake(1700, 118)) != nil, "reject Dock");

    TargetWindow small = win;
    small.bounds = CGRectMake(100, 100, 120, 40);
    expect(validateTarget(small, @"TextEdit", CGPointMake(190, 115)) != nil, "reject small window");
}

static void testSpaceVerification(void)
{
    expect(soleSpaceID(@[]) == 0, "reject unknown space");
    expect(soleSpaceID(@[@10, @11]) == 0, "reject multi-space window");
    expect(soleSpaceID(@[@10]) == 10, "accept single space");

    expect(verifiedArrival(10, 11, @[@11]), "verified arrival on new active display space");
    expect(!verifiedArrival(10, 10, @[@10]), "reject unchanged display space");
    expect(!verifiedArrival(10, 11, @[@10]), "reject window left on old space");
    expect(!verifiedArrival(10, 11, @[@11, @12]), "reject multi-space arrival");
    expect(!verifiedArrival(10, 11, @[]), "reject unknown arrival space");
    expect(!verifiedArrival(0, 11, @[@11]), "reject unknown before display space");
}

static void testSpaceTrace(void)
{
    NSDictionary *main = @{@"Display Identifier": @"Main"};
    NSDictionary *external = @{@"Display Identifier": @"ABC"};
    NSArray *managed = @[main, external];
    expect(targetDisplay(managed, @"abc", NO) == external, "match UUID ignoring case");
    expect(targetDisplay(managed, @"xyz", YES) == main, "Main alias on primary");
    expect(!targetDisplay(managed, @"xyz", NO), "never attribute Main to secondary");

    NSArray *spaces = @[@{@"id64": @3}, @{@"id64": @91, @"type": @4}];
    expect([neighbor(spaces, @3, DragDirectionRight) isEqual:@"91 (type=4)"], "ordered neighbor, not ID + 1");
    expect([neighbor(spaces, @3, DragDirectionLeft) isEqual:@"edge"], "no wrap");
    expect([neighbor(spaces, @7, DragDirectionLeft) isEqual:@"?"], "unknown current");

    NSDictionary *before = @{@"ABC": @3, @"DEF": @8, @"win": @[@3]};
    NSDictionary *during = @{@"ABC": @3, @"DEF": @9, @"win": @[@3, @91]};
    NSArray *held = @[before, during, during];
    expect([traceRow(@"DEF", @"ABC", before, held, @[before]) isEqual:@"  other DEF: 8 | 8->9 | 8 (returned)"],
           "other display switched transiently");
    expect([traceRow(@"ABC", @"ABC", before, held, @[before]) isEqual:@"  target ABC: 3 | 3 | 3"],
           "unchanged target, repeated polls compressed");
    expect([traceRow(@"win", @"ABC", before, held, @[during, before]) isEqual:
            @"  window: [3] | [3]->[3,91] | [3,91]->[3] (returned)"], "actual membership through release");
}

int main(void)
{
    @autoreleasepool {
        CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, CGPointZero, kCGMouseButtonLeft);
        if (!up) return 1;
        prepareDragEvent(up);
        expect(CGEventGetIntegerValueField(up, kCGEventSourceUserData) == 0x44494E4B44524147,
               "tag release for click tracking");
        CFRelease(up);
        testParseArgs();
        testModifiersAndRoles();
        testTargetValidation();
        testSpaceVerification();
        testSpaceTrace();
    }
    return g_failures == 0 ? 0 : 1;
}
