#define DRAG_SPACE_UNIT_TEST 1
#import "../drag-space.m"

static int g_failures = 0;

static void expect_true(bool cond, const char *label)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", label);
        g_failures++;
    }
}

static void test_parse_args(void)
{
    DragConfig cfg;
    char err[256];

    char *argv_right[] = {"drag-space", "right"};
    expect_true(parse_args(2, argv_right, &cfg, err, sizeof(err)), "parse right");
    expect_true(cfg.direction == DragDirectionRight && !cfg.dryRun && !cfg.showHelp, "right defaults");

    char *argv_left_opts[] = {"drag-space", "left", "--countdown", "1.5", "--titlebar-height", "48", "--dry-run"};
    expect_true(parse_args(7, argv_left_opts, &cfg, err, sizeof(err)), "parse left with options");
    expect_true(cfg.direction == DragDirectionLeft && fabs(cfg.countdownSeconds - 1.5) < 1e-6 &&
                fabs(cfg.titlebarHeight - 48.0) < 1e-6 && cfg.dryRun, "left option values");

    char *argv_help[] = {"drag-space", "--help"};
    expect_true(parse_args(2, argv_help, &cfg, err, sizeof(err)) && cfg.showHelp, "parse --help");

    char *argv_missing[] = {"drag-space"};
    expect_true(!parse_args(1, argv_missing, &cfg, err, sizeof(err)), "reject missing direction");

    char *argv_bad_dir[] = {"drag-space", "up"};
    expect_true(!parse_args(2, argv_bad_dir, &cfg, err, sizeof(err)), "reject invalid direction");

    char *argv_dup_dir[] = {"drag-space", "left", "right"};
    expect_true(!parse_args(3, argv_dup_dir, &cfg, err, sizeof(err)), "reject duplicate direction");

    char *argv_bad_countdown[] = {"drag-space", "right", "--countdown", "45"};
    expect_true(!parse_args(4, argv_bad_countdown, &cfg, err, sizeof(err)), "reject out-of-range countdown");

    char *argv_bad_tb[] = {"drag-space", "right", "--titlebar-height", "5"};
    expect_true(!parse_args(4, argv_bad_tb, &cfg, err, sizeof(err)), "reject out-of-range titlebar height");
}

static void test_modifier_guard(void)
{
    expect_true(active_modifier_mask(0) == 0, "no modifiers");
    expect_true(active_modifier_mask(kCGEventFlagMaskAlphaShift | kCGEventFlagMaskNumericPad) == 0,
                "ignore capslock and numpad");
    CGEventFlags held = active_modifier_mask(kCGEventFlagMaskControl | kCGEventFlagMaskCommand);
    expect_true(held == (kCGEventFlagMaskControl | kCGEventFlagMaskCommand), "detect control+command");
    char names[64];
    format_modifier_mask(held, names, sizeof(names));
    expect_true(strcmp(names, "Control+Command") == 0, "format Control+Command");
}

static void test_titlebar_validation(void)
{
    char err[256];
    WindowCandidate valid = {
        .windowID = 42,
        .layer = 0,
        .bounds = CGRectMake(1440, 100, 800, 600), // secondary monitor coordinates
        .ownerName = "TextEdit",
    };

    expect_true(validate_titlebar_candidate(&valid, CGPointMake(1700, 118), 56.0, err, sizeof(err)),
                "accept valid titlebar point on secondary monitor");
    expect_true(!validate_titlebar_candidate(&valid, CGPointMake(1700, 220), 56.0, err, sizeof(err)),
                "reject point in window body below titlebar");
    expect_true(!validate_titlebar_candidate(&valid, CGPointMake(1442, 118), 56.0, err, sizeof(err)),
                "reject point too close to left edge");

    WindowCandidate overlay = valid;
    overlay.layer = 25;
    expect_true(!validate_titlebar_candidate(&overlay, CGPointMake(1700, 118), 56.0, err, sizeof(err)),
                "reject non-zero window layer");

    WindowCandidate dock = valid;
    strlcpy(dock.ownerName, "Dock", sizeof(dock.ownerName));
    expect_true(!validate_titlebar_candidate(&dock, CGPointMake(1700, 118), 56.0, err, sizeof(err)),
                "reject Dock owner");

    WindowCandidate tiny = valid;
    tiny.bounds = CGRectMake(100, 100, 40, 40);
    expect_true(!validate_titlebar_candidate(&tiny, CGPointMake(120, 110), 56.0, err, sizeof(err)),
                "reject tiny window");
}

static void test_ax_and_space_verification(void)
{
    expect_true(is_disallowed_ax_role("AXButton"), "disallow AXButton");
    expect_true(is_disallowed_ax_role("AXMenuBarItem"), "disallow AXMenuBarItem");
    expect_true(!is_disallowed_ax_role("AXWindow"), "allow AXWindow");
    expect_true(!is_disallowed_ax_role("AXToolbar"), "allow AXToolbar");
    expect_true(!is_disallowed_ax_role(NULL), "allow NULL role");

    expect_true(verify_window_space_changed(10, 11), "space changed 10 -> 11");
    expect_true(!verify_window_space_changed(10, 10), "space unchanged");
    expect_true(!verify_window_space_changed(0, 11), "unknown before space");
    expect_true(!verify_window_space_changed(10, 0), "unknown after space");
}

int main(void)
{
    @autoreleasepool {
        test_parse_args();
        test_modifier_guard();
        test_titlebar_validation();
        test_ax_and_space_verification();
    }
    return g_failures == 0 ? 0 : 1;
}
