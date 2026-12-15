#pragma once
#import <Foundation/Foundation.h>

// Read-only probe: whether SkyLight exposes the bridged move dispatcher and operation class.
// Does not test whether WindowManager accepts the operation at runtime.
bool dinky_can_move_windows(void);

// Bridged operation only. False if the dispatcher could not be resolved or the operation could not be created.
bool dinky_move_windows_to_space(const uint32_t *windowIDs, int count, uint64_t spaceID);

// A worker may have timed out during symbol resolution or operation creation.
// Check cancellation immediately before handing the operation to SkyLight.
bool dinky_move_windows_to_space_if(const uint32_t *windowIDs, int count, uint64_t spaceID,
                                    bool (^canDispatch)(void));
