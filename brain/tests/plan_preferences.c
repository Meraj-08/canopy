// Compare the same macOS preference operations inside and outside the profile.
// Report only which check failed. Never print keys or values or modify shared memory.
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 3) return 1;
    int inside = strcmp(argv[1], "inside") == 0;
    CFStringRef user = kCFPreferencesCurrentUser, host = kCFPreferencesAnyHost;
    CFStringRef global = kCFPreferencesAnyApplication;
    CFArrayRef keys = CFPreferencesCopyKeyList(global, user, host);
    int visible = keys && CFArrayGetCount(keys) > 0;
    if (visible == inside) return 2;
    CFTypeRef language = CFPreferencesCopyValue(CFSTR("AppleLanguages"), global, user, host);
    if ((language != NULL) == inside) return 3;

    CFStringRef path = CFStringCreateWithCString(NULL, argv[2], kCFStringEncodingUTF8);
    if (!path) return 4;
    CFTypeRef marker = CFPreferencesCopyValue(CFSTR("CanopyMarker"), path, user, host);
    if (inside ? marker != NULL : !marker || !CFEqual(marker, CFSTR("fixture"))) return 5;

    char region[64];
    snprintf(region, sizeof region, "apple.cfprefs.%uv1", (unsigned)getuid());
    int fd = shm_open(region, O_RDONLY, 0);
    if (fd < 0) return 6;
    close(fd);
    fd = shm_open(region, O_RDWR, 0);
    if (fd < 0) return inside && (errno == EPERM || errno == EACCES) ? 0 : 7;
    close(fd);
    return inside ? 8 : 0;
}
