#import "skylight.h"
#import "query.h"

int dinky_front_connection(void)
{
    ProcessSerialNumber psn = {0};
    int cid = 0;
    if (_SLPSGetFrontProcess(&psn) != noErr) return 0;
    if (SLSGetConnectionIDForPSN(dinky_connection(), &psn, &cid) != kCGErrorSuccess) return 0;
    return cid;
}
