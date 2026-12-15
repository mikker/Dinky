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

int main(void)
{
    @autoreleasepool {
        testParseArgs();
        testModifiersAndRoles();
        testTargetValidation();
        testSpaceVerification();
    }
    return g_failures == 0 ? 0 : 1;
}
