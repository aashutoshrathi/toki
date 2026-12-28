#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static int decimal(const char *value, long long *number) {
    if (!value || !*value || value[strspn(value, "0123456789")] != '\0') return 0;
    errno = 0;
    *number = strtoll(value, NULL, 10);
    return errno == 0;
}

static int update_wake(CFStringRef owner, CFDateRef target) {
    CFStringRef wake = CFSTR(kIOPMAutoWake);
    CFArrayRef events = IOPMCopyScheduledPowerEvents();
    CFIndex count = events ? CFArrayGetCount(events) : 0;
    int found_target = 0;
    int success = 1;
    if (target) {
        for (CFIndex index = 0; index < count; index++) {
            CFDictionaryRef event = CFArrayGetValueAtIndex(events, index);
            CFStringRef type = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventTypeKey));
            CFStringRef app = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventAppNameKey));
            CFDateRef date = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventTimeKey));
            if (type && app && date && CFEqual(type, wake) && CFEqual(app, owner) && CFEqual(target, date)) {
                found_target = 1;
                break;
            }
        }
        // Schedule the replacement first so a scheduling failure keeps any working wake intact.
        if (!found_target && IOPMSchedulePowerEvent(target, owner, wake) != kIOReturnSuccess) {
            if (events) CFRelease(events);
            return 0;
        }
    }
    int kept_target = 0;
    for (CFIndex index = 0; index < count; index++) {
        CFDictionaryRef event = CFArrayGetValueAtIndex(events, index);
        CFStringRef type = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventTypeKey));
        CFStringRef app = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventAppNameKey));
        CFDateRef date = CFDictionaryGetValue(event, CFSTR(kIOPMPowerEventTimeKey));
        if (!type || !app || !date || !CFEqual(type, wake) || !CFEqual(app, owner)) continue;
        if (target && CFEqual(target, date) && !kept_target) {
            kept_target = 1;
        } else {
            IOReturn cancelled = IOPMCancelScheduledPowerEvent(date, owner, wake);
            if (cancelled != kIOReturnSuccess && cancelled != kIOReturnNotFound) success = 0;
        }
    }
    if (events) CFRelease(events);
    return success;
}

int main(int argc, char **argv) {
    long long uid;
    if (argc != 2 || geteuid() != 0 || !decimal(getenv("SUDO_UID"), &uid) || uid <= 0 || uid >= UINT32_MAX) return 1;
    if (strcmp(argv[1], "check") == 0) return 0;
    long long seconds = 0;
    if (strcmp(argv[1], "cancel") != 0 &&
        (!decimal(argv[1], &seconds) || seconds <= time(NULL) || seconds > 253402300799LL)) return 1;

    char owner_name[64];
    char lock_path[128];
    snprintf(owner_name, sizeof(owner_name), "local.toki.reset-wake-%lld", uid);
    snprintf(lock_path, sizeof(lock_path), "/private/var/run/%s.lock", owner_name);
    // Keep the lock root-only and independent of helper reinstalls.
    alarm(8);
    int lock = open(lock_path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    struct stat status;
    if (lock == -1 || fstat(lock, &status) == -1 || !S_ISREG(status.st_mode) || status.st_uid != 0 ||
        (status.st_mode & 077) != 0 || flock(lock, LOCK_EX) == -1) return 1;

    CFStringRef owner = CFStringCreateWithCString(NULL, owner_name, kCFStringEncodingASCII);
    CFDateRef target = seconds ? CFDateCreate(NULL, (double)seconds - kCFAbsoluteTimeIntervalSince1970) : NULL;
    int success = owner && (!seconds || target) && update_wake(owner, target);
    if (target) CFRelease(target);
    if (owner) CFRelease(owner);
    close(lock);
    return success ? 0 : 1;
}
