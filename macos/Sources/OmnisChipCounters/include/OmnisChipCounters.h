#include <CoreFoundation/CoreFoundation.h>

// The Mac's chip keeps running totals of the energy each of its parts has used.
// macOS reads them through this library, which ships with the system but has no
// public header, so the few calls OMNIS needs are declared here. Reading them
// needs no special permission. Apple could change these calls in a later macOS:
// everything built on them treats "not available" as an ordinary answer.

CF_IMPLICIT_BRIDGING_ENABLED

typedef struct CF_BRIDGED_TYPE(id) __IOReportSubscription *IOReportSubscriptionRef;

CFDictionaryRef _Nullable IOReportCopyChannelsInGroup(CFStringRef _Nullable group, CFStringRef _Nullable subgroup,
                                                      uint64_t a, uint64_t b, uint64_t c);
IOReportSubscriptionRef _Nullable IOReportCreateSubscription(void * _Nullable a, CFMutableDictionaryRef _Nonnull wanted,
                                                             CFMutableDictionaryRef _Nullable * _Nullable subscribed,
                                                             uint64_t channel, CFTypeRef _Nullable b);
CFDictionaryRef _Nullable IOReportCreateSamples(IOReportSubscriptionRef _Nonnull subscription,
                                                CFMutableDictionaryRef _Nullable subscribed, CFTypeRef _Nullable a);
CFDictionaryRef _Nullable IOReportCreateSamplesDelta(CFDictionaryRef _Nonnull earlier, CFDictionaryRef _Nonnull later,
                                                     CFTypeRef _Nullable a);
CFStringRef _Nullable IOReportChannelGetChannelName(CFDictionaryRef _Nonnull channel);
CFStringRef _Nullable IOReportChannelGetUnitLabel(CFDictionaryRef _Nonnull channel);
int64_t IOReportSimpleGetIntegerValue(CFDictionaryRef _Nonnull channel, int32_t index);

CF_IMPLICIT_BRIDGING_DISABLED
