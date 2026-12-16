#pragma once
#import <CoreGraphics/CoreGraphics.h>

// Moves the cursor to a point in global CG coordinates (top-left origin) for `move-mouse`, without the quarter
// second in which macOS otherwise drops the user's own mouse movement after a warp.
void dinky_warp_cursor(CGPoint point);
