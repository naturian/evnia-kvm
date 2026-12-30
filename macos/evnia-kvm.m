// Evnia 49M2C8900 on USB-C, Apple Silicon. Switches USB (KVM) first, then the picture.
// Build: clang -fobjc-arc -framework Foundation -framework IOKit -framework CoreDisplay \
//        -framework ApplicationServices evnia-kvm.m glide.m -framework Carbon -framework AppKit -o evnia-kvm
// Use:   ./evnia-kvm status | usbup [input] | usbc | usb [input] | split [input] | listen [input] | watch
//        input = dp, hdmi1 or hdmi2: the video input of the computer on "USB Up", default dp
//        --dry-run at the end only prints what would be sent
// "listen" needs Accessibility permission. After pressing Scroll Lock twice:
//   Enter     switch to the computer on "USB Up"; while the screen is split, only USB
//   U, Enter  switch only USB
//   K, Enter  switch only mouse and keyboard: over the network if that is set up and the screen is split, else like U
//   P, Enter  split the screen (PBP) or show one picture again
// "watch" exchanges a sign of life with the Windows program and fetches USB and picture if that computer crashes.
// Keys are only compared with these sequences, never stored or logged.
// "listen" itself never talks to the monitor. It starts "evnia-kvm-do", a copy of this program in the same folder.
// That copy can be updated without granting the Accessibility permission again.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/IOMessage.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/socket.h>

typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef, io_service_t);
extern IOReturn IOAVServiceCopyEDID(IOAVServiceRef, CFDataRef *);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *, uint32_t);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *, uint32_t);

static const uint8_t KVM[] = {0xE2, 0xA0, 0x15}, INPUT[] = {0x60};
// Order, values and pauses for PBP follow Philips' own program, as documented by the project "mando".
static const uint8_t MODE[] = {0xA5}, SIZE_PLACE[] = {0xEC}, APPLY[] = {0xA4};
enum { KVM_AUTO = 0, KVM_USB_C = 1, KVM_USB_UP = 2, INPUT_USB_C = 0x15, MODE_OFF = 0, MODE_PBP = 0x200 };
static BOOL dry;
static uint8_t usbUpInput = 0x0F; // DisplayPort; HDMI 1 = 11, HDMI 2 = 12

static BOOL sendFrame(IOAVServiceRef av, const uint8_t *payload, int n) {
    uint8_t f[16];
    uint8_t ck = 0x6E ^ 0x51;
    f[0] = 0x80 | n;
    memcpy(f + 1, payload, n);
    for (int i = 0; i <= n; i++) ck ^= f[i];
    f[n + 1] = ck;
    IOReturn rc = IOAVServiceWriteI2C(av, 0x37, 0x51, f, n + 2);
    usleep(150000);
    return rc == kIOReturnSuccess;
}

// Asks the monitor for its model. Only needed if it presents another EDID in PBP.
static BOOL isSupportedModel(IOAVServiceRef av) {
    char text[256] = {0};
    int have = 0;
    while (have < 200) {
        int got = 0;
        for (int attempt = 0; attempt < 4 && !got; attempt++) {
            uint8_t ask[] = {0xF3, 0, have}, r[38] = {0}, ck = 0x50;
            if (!sendFrame(av, ask, 3)) continue;
            if (IOAVServiceReadI2C(av, 0x37, 0, r, sizeof r) != kIOReturnSuccess) continue;
            int n = r[1] & 0x7F;
            if (r[0] != 0x6E || !(r[1] & 0x80) || n <= 3 || n + 3 > (int)sizeof r) continue;
            if (r[2] != 0xE3 || r[3] != 0 || r[4] != have) continue;
            for (int i = 0; i < n + 3; i++) ck ^= r[i];
            if (ck) continue;
            memcpy(text + have, r + 5, n - 3);
            got = n - 3;
        }
        if (!got) return NO;
        have += got;
        if (strstr(text, "model(49M2C8900)")) return YES;
    }
    return NO;
}

static IOAVServiceRef findEvnia(void) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it)) return NULL;
    IOAVServiceRef found = NULL;
    NSMutableArray *otherPhilips = [NSMutableArray array];
    io_service_t s;
    while (!found && (s = IOIteratorNext(it))) {
        IOAVServiceRef av = IOAVServiceCreateWithService(kCFAllocatorDefault, s);
        IOObjectRelease(s);
        if (!av) continue;
        CFDataRef edid = NULL;
        if (IOAVServiceCopyEDID(av, &edid) == kIOReturnSuccess && edid) {
            NSData *d = (__bridge_transfer NSData *)edid;
            NSData *name = [@"49M2C8900" dataUsingEncoding:NSASCIIStringEncoding];
            const uint8_t *b = d.bytes;
            if ([d rangeOfData:name options:0 range:NSMakeRange(0, d.length)].location != NSNotFound) found = av;
            else if (d.length >= 128 && b[8] == 0x41 && b[9] == 0x0C) [otherPhilips addObject:(__bridge id)av];
        }
        if (!found) CFRelease(av);
    }
    IOObjectRelease(it);
    for (id other in otherPhilips) {
        if (found) break;
        if (isSupportedModel((__bridge IOAVServiceRef)other)) found = CFRetain((__bridge IOAVServiceRef)other);
    }
    return found;
}

// The current value as 16 bits, or -1. "max" may be NULL.
static int get(IOAVServiceRef av, const uint8_t *code, int n, int *max) {
    uint8_t p[4] = {0x01};
    memcpy(p + 1, code, n);
    for (int attempt = 0; attempt < 3; attempt++) {
        uint8_t r[11] = {0}, ck = 0x50;
        if (!sendFrame(av, p, n + 1)) continue;
        if (IOAVServiceReadI2C(av, 0x37, 0, r, sizeof r) != kIOReturnSuccess) continue;
        for (int i = 0; i < 11; i++) ck ^= r[i];
        if (r[0] == 0x6E && r[1] == 0x88 && r[2] == 2 && r[3] == 0 && r[4] == code[0] && ck == 0) {
            if (max) *max = r[6] << 8 | r[7];
            return r[8] << 8 | r[9];
        }
    }
    return -1;
}

// All manufacturer codes answer as "E2", so another program on the same channel can mix its replies into ours.
// Accept only a plausible value that is read twice in a row. Returns -1 if that fails.
static int readKvm(IOAVServiceRef av) {
    int last = -1;
    for (int i = 0; i < 12; i++) {
        int max = 0, value = get(av, KVM, 3, &max);
        if (max != KVM_USB_UP || value > KVM_USB_UP) value = -1;
        if (value >= 0 && value == last) return value;
        last = value;
    }
    return -1;
}

static BOOL set(IOAVServiceRef av, const uint8_t *code, int n, int value) {
    if (dry) { printf("would send %02X = %04X\n", code[n - 1], value); return YES; }
    uint8_t p[6] = {0x03};
    memcpy(p + 1, code, n);
    p[n + 1] = value >> 8;
    p[n + 2] = value;
    return sendFrame(av, p, n + 3);
}

static BOOL setKvm(IOAVServiceRef av, int value) {
    for (int i = 0; i < 2; i++) {
        BOOL sent = set(av, KVM, 3, value);
        if (dry) return YES;
        usleep(600000); // the monitor ignores commands shortly after a KVM change
        if (sent && readKvm(av) == value) return YES;
    }
    fprintf(stderr, "KVM did not switch; picture left unchanged\n");
    return NO;
}

static BOOL writeLayout(IOAVServiceRef av, int mode, int input) {
    return set(av, MODE, 1, mode) && set(av, SIZE_PLACE, 1, 0x0101) && set(av, INPUT, 1, input) && set(av, APPLY, 1, 0xFFFF);
}

// The same input has another number when it is the second picture.
static int asSecond(int input) { return input == 0x11 || input == 0x12 ? input + 0x10 : input + 0x20; }

typedef enum { None, ToUsbUp, ToUsbC, UsbOnly, Split, Input } Action;

static BOOL perform(IOAVServiceRef av, Action action, int *wantMode, int *wantInput, int *wantKvm) {
    int kvm = *wantKvm = readKvm(av), mode = get(av, MODE, 1, NULL);
    if (kvm < 0 || mode < 0) { fprintf(stderr, "Monitor state could not be read reliably, nothing sent\n"); return NO; }
    if (action == Split) {
        int upMain = usbUpInput | asSecond(INPUT_USB_C) << 8;
        // One picture again: keep the computer that has keyboard and mouse.
        int input = mode == MODE_OFF || kvm != KVM_USB_C ? upMain : INPUT_USB_C | asSecond(usbUpInput) << 8;
        *wantMode = mode == MODE_OFF ? MODE_PBP : MODE_OFF;
        *wantInput = input;
        return writeLayout(av, *wantMode, input);
    }
    BOOL usbUp = action == UsbOnly ? kvm == KVM_USB_C : action == ToUsbUp;
    if (!setKvm(av, usbUp ? KVM_USB_UP : KVM_USB_C)) return NO;
    if (action == UsbOnly || mode != MODE_OFF) return YES;
    return set(av, INPUT, 1, usbUp ? usbUpInput : INPUT_USB_C);
}

// A closed Mac turns its display off when the monitor drops it for a moment, and then sends no picture.
// Declaring user activity turns it on again. Repeated, because the connection takes a few seconds to come back.
static void wakeDisplay(void) {
    static IOPMAssertionID activity;
    IOPMAssertionDeclareUserActivity(CFSTR("evnia-kvm shows this Mac"), kIOPMUserActiveLocal, &activity);
}

// While it rearranges the screen, the monitor can miss the input that was sent with the mode.
// So look at the result and send what is missing, at most twice.
// If USB was switched meanwhile, the user has moved on: then leave everything as it is.
static BOOL ensureLayout(int mode, int input, int kvm) {
    for (int attempt = 0; attempt < 3; attempt++) {
        int nowMode = -1, nowInput = -1, nowKvm = -1;
        // The monitor may be unreachable for a moment, because it connects to the Mac again.
        for (int i = 0; i < 8 && (nowMode < 0 || nowInput < 0); i++) {
            usleep(i ? 1000000 : 1500000);
            IOAVServiceRef av = findEvnia();
            if (!av) continue;
            nowKvm = readKvm(av);
            nowMode = get(av, MODE, 1, NULL);
            nowInput = get(av, INPUT, 1, NULL);
            CFRelease(av);
        }
        printf("after change: mode=%03X input=%04X\n", nowMode, nowInput);
        if (nowMode < 0 || nowInput < 0) return NO;
        if (nowKvm >= 0 && nowKvm != kvm) return YES;
        // With one picture only the low byte is visible.
        BOOL inputOk = mode == MODE_OFF ? (nowInput & 0xFF) == (input & 0xFF) : nowInput == input;
        if (nowMode == mode && inputOk) return YES;
        if (attempt == 2) return NO;
        IOAVServiceRef av = findEvnia();
        if (!av) return NO;
        BOOL sent = nowMode != mode ? writeLayout(av, mode, input) : set(av, INPUT, 1, input) && set(av, APPLY, 1, 0xFFFF);
        CFRelease(av);
        if (!sent) return NO;
    }
    return NO;
}

// If the screen is split while USB-C fills it, the DisplayPort half can stay black.
// It works when the main picture is shown first and the screen is split after that.
static IOAVServiceRef showMainPictureFirst(IOAVServiceRef av) {
    int mode = get(av, MODE, 1, NULL), input = get(av, INPUT, 1, NULL);
    if (mode != MODE_OFF || input < 0 || (input & 0xFF) == usbUpInput) return av;
    set(av, INPUT, 1, usbUpInput | asSecond(INPUT_USB_C) << 8);
    set(av, APPLY, 1, 0xFFFF);
    if (dry) return av;
    CFRelease(av);
    // The Mac may lose the monitor for a moment.
    for (int i = 0; i < 8; i++) {
        usleep(i ? 1000000 : 2500000);
        av = findEvnia();
        if (!av) continue;
        if (get(av, INPUT, 1, NULL) >= 0) return av;
        CFRelease(av);
    }
    return NULL;
}

static BOOL run(Action action) {
    IOAVServiceRef av = findEvnia();
    if (av && action == Split) av = showMainPictureFirst(av);
    if (!av) { fprintf(stderr, "Evnia not found\n"); return NO; }
    int mode = -1, input = -1, kvm = -1;
    BOOL ok = perform(av, action, &mode, &input, &kvm);
    CFRelease(av);
    if (ok && action == Split && !dry) {
        ok = ensureLayout(mode, input, kvm);
        if (mode == MODE_PBP || (input & 0xFF) == INPUT_USB_C) for (int i = 0; i < 3; i++) { wakeDisplay(); usleep(1500000); }
    }
    return ok;
}

// Decides when to fetch USB and picture back. Same rules as Watchdog.cs: a crash is silence, a computer that
// shuts down or restarts closes the connection first.
enum { LIMIT_MS = 30000, SLEPT_MS = 15000 };
// "polite": the other computer signed off, or was not heard since this program started or this Mac slept.
// Only a new contact arms the watchdog again.
typedef struct { long long lastTick, quietSince, awaySince; BOOL started, polite, done, pardon; } Watchdog;

static void watchdogRestart(Watchdog *w, long long now) { w->quietSince = now; if (w->awaySince >= 0) w->awaySince = now; }

// Worth checking the own network now: the other computer has been quiet for a while and would soon count as crashed.
static BOOL watchdogCounting(Watchdog *w, long long now) {
    return w->started && w->awaySince >= 0 && !w->polite && !w->done && now - w->quietSince > 5000;
}

static BOOL watchdogTick(Watchdog *w, long long now, BOOL contact, BOOL closed, BOOL usbHere) {
    if (!w->started) { w->started = w->polite = YES; w->awaySince = -1; w->lastTick = w->quietSince = now; }
    if (now - w->lastTick > SLEPT_MS) { watchdogRestart(w, now); w->polite = YES; }
    w->lastTick = now;
    if (contact) { w->quietSince = now; w->polite = w->pardon = w->done = NO; }
    if (closed) w->polite = YES;
    if (usbHere) { w->awaySince = -1; w->done = NO; return NO; }
    if (w->awaySince < 0) { w->awaySince = now; w->done = w->pardon; }
    if (w->polite || w->done || now - MAX(w->quietSince, w->awaySince) < LIMIT_MS) return NO;
    // Only once: whoever switches to a silent computer again (for example to log in) may stay there.
    w->done = w->pardon = YES;
    return YES;
}

static void watchdogUndo(Watchdog *w, long long now) { w->done = w->pardon = NO; watchdogRestart(w, now); }

// The Ambiglow controller sits behind the monitor's hub, so it is present exactly where USB is.
static BOOL usbHere(void) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    CFDictionarySetValue(match, CFSTR("idVendor"), (__bridge CFNumberRef)@0x0CF2);
    CFDictionarySetValue(match, CFSTR("idProduct"), (__bridge CFNumberRef)@0xB201);
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!s) return NO;
    IOObjectRelease(s);
    return YES;
}

// Without its own network this Mac cannot tell whether the other computer has crashed.
static BOOL ownNetworkWorks(void) {
    return system("for g in $(/usr/sbin/netstat -rn -f inet | /usr/bin/awk '$1==\"default\" && $2 ~ /^[0-9]+[.]/ {print $2}'); do "
                  "/sbin/ping -c1 -t1 $g >/dev/null 2>&1 && exit 0; done; exit 1") == 0;
}

// The list of devices can be outdated right after a switch. That is good enough while the other computer answers.
// Once it is silent, ask the monitor instead.
static BOOL usbReallyHere(Watchdog *w, long long now) {
    static long long lastLook;
    static BOOL here = YES;
    long long silence = !w->started || w->polite ? 0 : now - w->quietSince;
    if (silence <= 5000) { lastLook = 0; return here = usbHere(); }
    if (lastLook && now - lastLook < (silence < 120000 ? 5000 : 30000)) return here;
    lastLook = now;
    IOAVServiceRef av = findEvnia();
    int kvm = av ? readKvm(av) : -1;
    if (av) CFRelease(av);
    if (kvm >= 0) here = kvm != KVM_USB_UP;
    return here;
}

static void say(const char *text) {
    NSString *when = [NSDate.date descriptionWithLocale:NSLocale.currentLocale];
    printf("%s watch: %s\n", when.UTF8String, text);
}

static BOOL fetchBack(void) {
    IOAVServiceRef av = findEvnia();
    if (!av) { say("other computer is silent, but the Evnia is not connected"); return NO; }
    int before = readKvm(av), mode = -1, input = -1, kvm = -1;
    BOOL ok = before == KVM_AUTO || before == KVM_USB_C; // not assigned to the other computer
    if (before == KVM_USB_UP) {
        say("other computer has been silent for 30 s, fetching USB and picture");
        ok = perform(av, ToUsbC, &mode, &input, &kvm);
        // USB may have moved although the picture did not: then only the input is missing.
        if (!ok && readKvm(av) == KVM_USB_C) ok = set(av, INPUT, 1, INPUT_USB_C);
    }
    if (!ok) say("fetching back failed");
    CFRelease(av);
    return ok;
}

// Before this Mac sleeps it says goodbye ("X") and closes the connection, so that the other computer does not mistake that for a crash.
static atomic_int livePeer = -1;
static atomic_bool asleep;
static io_connect_t powerPort;

// With "caffeinate -s" a closed Mac only dims to a dark wake: macOS announces sleep, but everything keeps running.
static BOOL sleepIsPrevented(void) {
    CFDictionaryRef levels = NULL;
    if (IOPMCopyAssertionsStatus(&levels) != kIOReturnSuccess || !levels) return NO;
    NSDictionary *d = (__bridge_transfer NSDictionary *)levels;
    return [d[@"PreventSystemSleep"] intValue] > 0;
}

static void onPower(void *context, io_service_t service, natural_t message, void *argument) {
    if (message == kIOMessageSystemWillSleep && !sleepIsPrevented()) {
        asleep = true;
        int s = livePeer;
        if (s >= 0) { send(s, "X", 1, 0); shutdown(s, SHUT_WR); }
    }
    if (message == kIOMessageSystemHasPoweredOn) asleep = false;
    if (message == kIOMessageSystemWillSleep || message == kIOMessageCanSystemSleep) IOAllowPowerChange(powerPort, (long)argument);
}

static void onTerminate(int signal) {
    int s = livePeer;
    if (s >= 0) send(s, "X", 1, 0);
    _exit(0);
}

// These errors mean that nobody answered. All others come from a running computer and count as a goodbye.
static BOOL isSilence(int error) {
    return error == ETIMEDOUT || error == EHOSTUNREACH || error == EHOSTDOWN || error == ENETUNREACH || error == ENETDOWN || error == EADDRNOTAVAIL;
}

// Only the Windows program connects. Both sides send one byte every few seconds, "X" as a goodbye,
// and Windows sends "W" to turn this display on.
static int watch(int port) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, onTerminate);
    signal(SIGINT, onTerminate);
    static const char greeting[] = "EVNIA-KVM 1\n";
    const int size = sizeof greeting - 1;
    int server = socket(AF_INET6, SOCK_STREAM, 0), on = 1, off = 0;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    setsockopt(server, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof off);
    struct sockaddr_in6 address = {.sin6_len = sizeof address, .sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_addr = in6addr_any};
    if (server < 0 || bind(server, (struct sockaddr *)&address, sizeof address) || listen(server, 4)) { perror("watch"); return 1; }
    IONotificationPortRef powerNotifications = NULL;
    io_object_t notifier;
    powerPort = IORegisterForSystemPower(NULL, &powerNotifications, onPower, &notifier);
    if (powerPort) IONotificationPortSetDispatchQueue(powerNotifications, dispatch_queue_create("power", DISPATCH_QUEUE_SERIAL));
    say("waiting for the other computer");

    Watchdog dog = {0};
    int peer = -1, guest = -1, greeted = 0; // a guest becomes the peer once it has sent the greeting
    long long lastSent = 0, guestSince = 0, lastTick = 0, lastCheck = 0;
    int failures = 0, sendError = 0, wakes = 0;
    long long lastWake = 0;
    char hello[sizeof greeting];
    BOOL contact = NO, closed = NO;
    while (YES) @autoreleasepool {
        struct pollfd fds[] = {{server, POLLIN}, {peer, POLLIN}, {guest, POLLIN}};
        poll(fds, 3, 500);
        long long now = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
        if (guest >= 0 && now - guestSince > 5000) { close(guest); guest = -1; fds[2].revents = 0; }
        if (fds[0].revents & POLLIN) {
            int s = accept(server, NULL, NULL);
            if (s >= 0 && (guest >= 0 || asleep)) close(s);
            else if (s >= 0) {
                fcntl(s, F_SETFL, O_NONBLOCK);
                setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
                guest = s; greeted = 0; guestSince = now;
            }
        }
        if (peer >= 0 && (fds[1].revents || sendError)) {
            char buffer[64];
            ssize_t n = recv(peer, buffer, sizeof buffer, 0);
            int error = n < 0 ? errno : 0;
            // The last event counts: something received clears an earlier goodbye.
            BOOL goodbye = n > 0 && memchr(buffer, 'X', n);
            if (n > 0 && memchr(buffer, 'W', n)) { say("turning the display on"); wakes = 3; lastWake = 0; }
            if (n > 0 && !goodbye) { contact = YES; closed = NO; }
            else if (goodbye || n == 0 || (error != EAGAIN && error != EINTR) || sendError) {
                if (sendError) error = sendError;
                if (isSilence(error)) say("other computer is silent");
                else { say("other computer signed off"); closed = YES; }
                livePeer = -1;
                close(peer);
                peer = -1;
            }
            sendError = 0;
        }
        if (guest >= 0 && fds[2].revents) {
            ssize_t n = recv(guest, hello + greeted, size - greeted, 0);
            if (n > 0) greeted += n;
            if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) || memcmp(hello, greeting, greeted)) { close(guest); guest = -1; }
            else if (greeted == size) {
                if (peer >= 0) close(peer);
                livePeer = peer = guest; guest = -1; contact = YES; closed = NO; lastSent = now; sendError = 0;
                send(peer, greeting, size, 0);
                say("connected");
            }
        }
        if (peer >= 0 && now - lastSent >= 3000) {
            if (send(peer, ".", 1, 0) < 0 && errno != EAGAIN && errno != EINTR) sendError = errno;
            lastSent = now;
        }
        if (wakes && now - lastWake >= 1500) { wakeDisplay(); wakes--; lastWake = now; }
        if (now - lastTick < 1000) continue;
        lastTick = now;
        if (asleep && sleepIsPrevented()) asleep = false; // still running, so this is no real sleep
        if (contact) failures = 0;
        if (watchdogCounting(&dog, now) && now - lastCheck > 5000) {
            lastCheck = now;
            if (!ownNetworkWorks()) watchdogRestart(&dog, now);
        }
        BOOL act = watchdogTick(&dog, now, contact, closed, usbReallyHere(&dog, now));
        contact = closed = NO;
        if (!act) continue;
        if (!ownNetworkWorks()) watchdogUndo(&dog, now);
        else if (!fetchBack() && ++failures < 5) watchdogUndo(&dog, now);
    }
}

void glideStart(NSString *keyPath);
BOOL glideKey(CGEventType type, CGEventRef e), glideToggle(void), glideRemote(void);
void glideLeave(void), glideReset(void);

static CFMachPortRef tap;
static dispatch_queue_t worker;
static NSString *inputName;

enum { KEY_SCROLL = 107, KEY_RETURN = 36, KEY_ENTER = 76, KEY_K = 40, KEY_P = 35, KEY_U = 32 };
static int taps, letter, hideLetterUp;
static double lastKey;
static BOOL hideEnterUp;

// Returns YES if the key must be hidden from other programs. A PC keyboard's Scroll Lock arrives as F14 (107).
static BOOL handleKey(int key, BOOL down, BOOL repeat, double now, Action *fired) {
    *fired = None;
    BOOL enter = key == KEY_RETURN || key == KEY_ENTER;
    BOOL letterKey = key == KEY_K || key == KEY_P || key == KEY_U;
    if (!down) {
        if (enter && hideEnterUp) { hideEnterUp = NO; return YES; }
        if (letterKey && hideLetterUp == key) { hideLetterUp = 0; return YES; }
        return NO;
    }
    if (enter && hideEnterUp) return YES;
    if (letterKey && hideLetterUp == key) return YES;
    if (repeat) return NO;
    if (key == KEY_SCROLL) {
        taps = taps == 1 && now - lastKey <= 0.6 ? 2 : 1;
        letter = 0;
        lastKey = now;
        return NO;
    }
    BOOL inTime = taps == 2 && now - lastKey <= 2.0;
    if (inTime && !letter && letterKey) {
        letter = hideLetterUp = key;
        lastKey = now;
        return YES;
    }
    BOOL hit = inTime && enter;
    if (hit) {
        *fired = letter == KEY_K ? Input : letter == KEY_U ? UsbOnly : letter == KEY_P ? Split : ToUsbUp;
        hideEnterUp = YES;
    }
    taps = 0;
    letter = 0;
    return hit;
}

static void perform_command(NSString *command) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSBundle.mainBundle.executableURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"evnia-kvm-do"];
    task.arguments = @[command, inputName];
    NSError *error = nil;
    BOOL started = [task launchAndReturnError:&error];
    if (started) [task waitUntilExit];
    NSString *when = [NSDate.date descriptionWithLocale:NSLocale.currentLocale];
    NSString *result = !started ? error.localizedDescription : task.terminationStatus == 0 ? @"done" : @"failed";
    printf("%s %s: %s\n", when.UTF8String, command.UTF8String, result.UTF8String);
}

static CGEventRef onKey(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *ctx) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        glideReset();
        CGEventTapEnable(tap, true);
        return e;
    }
    if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == 0x45564E49) return e; // played by glide.m
    Action action = None;
    BOOL hide = type != kCGEventFlagsChanged && handleKey((int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode), type == kCGEventKeyDown,
                          CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat) != 0, CFAbsoluteTimeGetCurrent(), &action);
    // Mouse and keyboard may only be visiting Windows over the network. If one picture is wanted then, Windows keeps it, and
    // the devices follow for real, because the network works only in split screen.
    BOOL visiting = action != None && glideRemote();
    if (action == Input) action = glideToggle() ? None : UsbOnly;
    if (action != None) glideLeave();
    if (action != None && action == Split && visiting) dispatch_async(worker, ^{ @autoreleasepool { perform_command(@"usbup"); } });
    if (action != None) dispatch_async(worker, ^{
        @autoreleasepool {
            NSString *command = action == Split ? @"split" : action == UsbOnly ? @"usb" : @"usbup";
            perform_command(command);
        }
    });
    int code = (int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
    if (!hide && code != KEY_SCROLL) hide = glideKey(type, e);
    return hide ? NULL : e;
}

static int listenForKeys(void) {
    NSDictionary *ask = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    setvbuf(stdout, NULL, _IOLBF, 0);
    worker = dispatch_queue_create("evnia-kvm", DISPATCH_QUEUE_SERIAL);
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)ask)) {
        printf("Waiting for Accessibility permission\n");
        while (!AXIsProcessTrusted()) sleep(3);
    }
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                           CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) | CGEventMaskBit(kCGEventFlagsChanged), onKey, NULL);
    if (!tap) { fprintf(stderr, "Could not create the keyboard event tap\n"); return 1; }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    printf("Waiting for Scroll Lock, Scroll Lock, then Enter, K Enter, U Enter or P Enter\n");
    glideStart([NSBundle.mainBundle.executableURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"evnia-mouse.key"].path);
    CFRunLoopRun();
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *cmd = argc > 1 ? @(argv[1]) : @"";
        if (argc > 2 && !strcmp(argv[argc - 1], "--dry-run")) { dry = YES; argc--; }
        NSString *input = argc > 2 ? @(argv[2]) : @"dp";
        NSNumber *code = @{@"dp": @0x0F, @"hdmi1": @0x11, @"hdmi2": @0x12}[input];
        if (!code && ![cmd isEqual:@"watch"]) { fprintf(stderr, "unknown input, use dp, hdmi1 or hdmi2\n"); return 64; }
        usbUpInput = code.unsignedCharValue;
        inputName = input;
        if ([cmd isEqual:@"listen"]) return listenForKeys();
        if ([cmd isEqual:@"watch"]) return watch(getenv("EVNIA_PORT") ? atoi(getenv("EVNIA_PORT")) : 52848);
        NSNumber *action = @{@"usbup": @(ToUsbUp), @"usbc": @(ToUsbC), @"usb": @(UsbOnly), @"split": @(Split)}[cmd];
        if (action) return run(action.intValue) ? 0 : 1;
        if (![cmd isEqual:@"status"]) {
            fprintf(stderr, "usage: evnia-kvm status | usbup [input] | usbc | usb [input] | split [input] | listen [input] | watch  [--dry-run]\n");
            return 64;
        }
        IOAVServiceRef av = findEvnia();
        if (!av) { fprintf(stderr, "Evnia not found\n"); return 1; }
        printf("KVM=%d input=%04X mode=%03X model=%s\n", readKvm(av), get(av, INPUT, 1, NULL), get(av, MODE, 1, NULL), isSupportedModel(av) ? "ok" : "?");
        CFRelease(av);
        return 0;
    }
}
