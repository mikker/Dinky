#import "query.h"
#import "skylight.h"

@implementation DinkySpace
- (BOOL)isUser { return self.type == DinkySpaceTypeUser; }
- (BOOL)isFullscreen { return self.type == DinkySpaceTypeFullscreen; }
@end

@implementation DinkyDisplay
@end

int dinky_connection(void)
{
    static int cid = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cid = SLSMainConnectionID();
    });
    return cid;
}

static uint64_t number_u64(CFNumberRef n)
{
    uint64_t v = 0;
    if (n) CFNumberGetValue(n, kCFNumberSInt64Type, &v);
    return v;
}

// "Main" is what SLSCopyManagedDisplaySpaces reports when displays do not have separate Spaces.
static NSString *real_uuid(NSString *identifier, CGDirectDisplayID *outID)
{
    if ([identifier isEqualToString:@"Main"]) {
        *outID = CGMainDisplayID();
        CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(*outID);
        // NULL while the main display is going away; a 0 ID drops the entry, as yabai does.
        if (!uuid) {
            *outID = 0;
            return identifier;
        }
        NSString *s = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
        CFRelease(uuid);
        return s;
    }
    CFUUIDRef uuid = CFUUIDCreateFromString(NULL, (__bridge CFStringRef)identifier);
    *outID = uuid ? CGDisplayGetDisplayIDFromUUID(uuid) : 0;
    if (uuid) CFRelease(uuid);
    return identifier;
}

NSArray<DinkyDisplay *> *dinky_displays(void)
{
    int cid = dinky_connection();
    NSMutableArray *result = [NSMutableArray array];
    NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));

    for (NSDictionary *entry in managed) {
        NSString *identifier = entry[@"Display Identifier"];
        DinkyDisplay *display = [DinkyDisplay new];
        CGDirectDisplayID did = 0;
        display.uuid = real_uuid(identifier, &did);
        display.displayID = did;
        display.currentSpaceID = SLSManagedDisplayGetCurrentSpace(cid, (__bridge CFStringRef)identifier);

        NSArray *rawSpaces = entry[@"Spaces"];
        NSMutableArray *spaces = [NSMutableArray arrayWithCapacity:rawSpaces.count];
        for (NSDictionary *spaceDict in rawSpaces) {
            DinkySpace *space = [DinkySpace new];
            space.spaceID = number_u64((__bridge CFNumberRef)spaceDict[@"id64"]);
            NSNumber *type = spaceDict[@"type"];
            space.type = type ? (DinkySpaceType)type.intValue : SLSSpaceGetType(cid, space.spaceID);
            [spaces addObject:space];
        }
        display.spaces = spaces;
        [result addObject:display];
    }
    return result;
}

NSArray<NSNumber *> *dinky_current_space_ids(void)
{
    int cid = dinky_connection();
    NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:managed.count];
    for (NSDictionary *entry in managed) {
        CFStringRef identifier = (__bridge CFStringRef)entry[@"Display Identifier"];
        [result addObject:@(SLSManagedDisplayGetCurrentSpace(cid, identifier))];
    }
    return result;
}

uint64_t dinky_current_space_id(CFStringRef displayUUID)
{
    return SLSManagedDisplayGetCurrentSpace(dinky_connection(), displayUUID);
}

NSArray<NSNumber *> *dinky_display_space_ids(CFStringRef displayUUID)
{
    // Poll fresh topology without resolving every display ID, current Space and Space type.
    NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(dinky_connection()));
    for (NSDictionary *entry in managed) {
        NSString *identifier = entry[@"Display Identifier"];
        if ([identifier isEqualToString:@"Main"]) {
            CGDirectDisplayID did;
            identifier = real_uuid(identifier, &did);
        }
        if (![identifier isEqualToString:(__bridge NSString *)displayUUID]) continue;

        NSArray *spaces = entry[@"Spaces"];
        NSMutableArray *ids = [NSMutableArray arrayWithCapacity:spaces.count];
        for (NSDictionary *space in spaces) [ids addObject:space[@"id64"] ?: @0];

        return ids;
    }

    return @[];
}

NSArray<NSNumber *> *dinky_on_screen_window_ids(void)
{
    CFArrayRef windows = CGWindowListCreate(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!windows) return @[];

    // CGWindowListCreate stores raw CGWindowIDs in pointer slots, not CFNumbers.
    CFIndex count = CFArrayGetCount(windows);
    NSMutableArray *ids = [NSMutableArray arrayWithCapacity:count];
    for (CFIndex i = 0; i < count; i++) {
        CGWindowID wid = (CGWindowID)(uintptr_t)CFArrayGetValueAtIndex(windows, i);
        [ids addObject:@(wid)];
    }
    CFRelease(windows);

    return ids;
}

CFArrayRef dinky_copy_window_info(CGWindowListOption options, NSSet<NSNumber *> *candidates)
{
    if (!candidates) return CGWindowListCopyWindowInfo(options, kCGNullWindowID);
    if (!candidates.count) return NULL;

    // Keep the requested list even for one ID. kCGWindowListOptionIncludingWindow drops ordered-out windows.
    CFArrayRef windows = CGWindowListCreate(options, kCGNullWindowID);
    if (!windows) return NULL;

    // Both CG APIs use raw IDs. NULL callbacks keep Core Foundation from retaining them as objects.
    CFMutableArrayRef selected = CFArrayCreateMutable(NULL, 0, NULL);
    if (!selected) {
        CFRelease(windows);
        return NULL;
    }

    CFIndex count = CFArrayGetCount(windows);
    for (CFIndex i = 0; i < count; i++) {
        const void *value = CFArrayGetValueAtIndex(windows, i);
        CGWindowID wid = (CGWindowID)(uintptr_t)value;
        if ([candidates containsObject:@(wid)]) CFArrayAppendValue(selected, value);
    }
    CFRelease(windows);

    CFArrayRef info = CFArrayGetCount(selected) ? CGWindowListCreateDescriptionFromArray(selected) : NULL;
    CFRelease(selected);

    return info;
}

uint64_t dinky_window_space_id(uint32_t windowID)
{
    NSArray *windows = @[@(windowID)];
    NSArray *spaces = CFBridgingRelease(SLSCopySpacesForWindows(dinky_connection(), 0x7, (__bridge CFArrayRef)windows));
    return spaces.count ? number_u64((__bridge CFNumberRef)spaces[0]) : 0;
}

// yabai space_window_list_for_connection with owner 0. yabai also keeps any window its
// window manager already tracks; we have no such table, so only the tag filter applies.
NSArray<NSNumber *> *dinky_spaces_window_ids(NSArray<NSNumber *> *spaceIDs, bool includeMinimized)
{
    if (!spaceIDs.count) return @[];
    int cid = dinky_connection();
    uint64_t set_tags = 0;
    uint64_t clear_tags = 0;
    uint32_t options = includeMinimized ? 0x7 : 0x2;

    CFArrayRef windows = SLSCopyWindowsWithOptionsAndTags(cid, 0, (__bridge CFArrayRef)spaceIDs, options, &set_tags, &clear_tags);
    if (!windows) return @[];

    NSMutableOrderedSet *result = [NSMutableOrderedSet orderedSet];
    int count = (int)CFArrayGetCount(windows);
    if (count) {
        CFTypeRef query = SLSWindowQueryWindows(cid, windows, count);
        CFTypeRef iterator = query ? SLSWindowQueryResultCopyWindows(query) : NULL;

        while (iterator && SLSWindowIteratorAdvance(iterator)) {
            uint64_t tags = SLSWindowIteratorGetTags(iterator);
            uint64_t attributes = SLSWindowIteratorGetAttributes(iterator);
            uint32_t parent = SLSWindowIteratorGetParentID(iterator);
            uint32_t wid = SLSWindowIteratorGetWindowID(iterator);
            int level = SLSWindowIteratorGetLevel(iterator);

            if (parent != 0) continue;
            if (!(level == 0 || level == 3 || level == 8)) continue;

            bool shown = dinky_is_visible(attributes, tags) || (includeMinimized && dinky_is_minimized(attributes, tags));
            if (shown && dinky_has_document_tags(tags)) [result addObject:@(wid)];
        }

        if (iterator) CFRelease(iterator);
        if (query) CFRelease(query);
    }
    CFRelease(windows);
    return result.array;
}

NSArray<NSNumber *> *dinky_space_window_ids(uint64_t spaceID, bool includeMinimized)
{
    return dinky_spaces_window_ids(@[@(spaceID)], includeMinimized);
}

bool dinky_point_hits_dock(CGPoint point, pid_t dockPID)
{
    if (dockPID <= 0) return false;
    int cid = dinky_connection();
    CGPoint windowPoint = CGPointZero;
    uint32_t wid = 0;
    int ownerCid = 0;
    if (SLSFindWindowAndOwner(cid, 0, 1, 0, &point, &windowPoint, &wid, &ownerCid) != kCGErrorSuccess || !ownerCid || !wid) {
        return false;
    }
    pid_t pid = 0;
    if (SLSConnectionGetPID(ownerCid, &pid) != kCGErrorSuccess || pid != dockPID) return false;
    int32_t level = 0;
    if (SLSGetWindowLevel(cid, wid, &level) != kCGErrorSuccess) return false;
    return level == 20;
}
