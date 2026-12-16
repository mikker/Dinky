#import "cursor.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// After CGWarpMouseCursorPosition macOS drops the user's mouse events for a quarter second unless
// the suppression interval is zero. yabai sets this at startup for the same reason.
static void disable_local_events_suppression(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGSetLocalEventsSuppressionInterval(0.0);
    });
}

void dinky_warp_cursor(CGPoint point)
{
    disable_local_events_suppression();
    CGWarpMouseCursorPosition(point);
    CGAssociateMouseAndMouseCursorPosition(true);
}

#pragma clang diagnostic pop
