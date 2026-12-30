// Evnia 49M2C8900 on USB-C, Apple Silicon. Switches USB (KVM) first, then the picture.
// Build: clang -fobjc-arc -framework Foundation -framework IOKit -framework CoreDisplay \
//        -framework ApplicationServices evnia-kvm.m -o evnia-kvm
// Use:   ./evnia-kvm status | usbup [input] | usbc | usb [input] | split [input] | listen [input]
//        input = dp, hdmi1 or hdmi2: the video input of the computer on "USB Up", default dp
//        --dry-run at the end only prints what would be sent
// "listen" needs Accessibility permission. After pressing Scroll Lock twice:
//   Enter     switch to the computer on "USB Up"; while the screen is split, only USB
//   K, Enter  switch only USB
//   P, Enter  split the screen (PBP) or show one picture again
// Keys are only compared with these sequences, never stored or logged.
// "listen" itself never talks to the monitor. It starts "evnia-kvm-do", a copy of this program in the same folder.
// That copy can be updated without granting the Accessibility permission again.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <ApplicationServices/ApplicationServices.h>

typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef, io_service_t);
extern IOReturn IOAVServiceCopyEDID(IOAVServiceRef, CFDataRef *);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *, uint32_t);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *, uint32_t);

static const uint8_t KVM[] = {0xE2, 0xA0, 0x15}, INPUT[] = {0x60};
// Order, values and pauses for PBP follow Philips' own program, as documented by the project "mando".
static const uint8_t MODE[] = {0xA5}, SIZE_PLACE[] = {0xEC}, APPLY[] = {0xA4};
enum { KVM_USB_C = 1, KVM_USB_UP = 2, INPUT_USB_C = 0x15, MODE_OFF = 0, MODE_PBP = 0x200 };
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

typedef enum { None, ToUsbUp, ToUsbC, UsbOnly, Split } Action;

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

static BOOL run(Action action) {
    IOAVServiceRef av = findEvnia();
    if (!av) { fprintf(stderr, "Evnia not found\n"); return NO; }
    int mode = -1, input = -1, kvm = -1;
    BOOL ok = perform(av, action, &mode, &input, &kvm);
    CFRelease(av);
    if (ok && action == Split && !dry) ok = ensureLayout(mode, input, kvm);
    return ok;
}

static CFMachPortRef tap;
static dispatch_queue_t worker;
static NSString *inputName;

enum { KEY_SCROLL = 107, KEY_RETURN = 36, KEY_ENTER = 76, KEY_K = 40, KEY_P = 35 };
static int taps, letter, hideLetterUp;
static double lastKey;
static BOOL hideEnterUp;

// Returns YES if the key must be hidden from other programs. A PC keyboard's Scroll Lock arrives as F14 (107).
static BOOL handleKey(int key, BOOL down, BOOL repeat, double now, Action *fired) {
    *fired = None;
    BOOL enter = key == KEY_RETURN || key == KEY_ENTER;
    BOOL letterKey = key == KEY_K || key == KEY_P;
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
        *fired = letter == KEY_K ? UsbOnly : letter == KEY_P ? Split : ToUsbUp;
        hideEnterUp = YES;
    }
    taps = 0;
    letter = 0;
    return hit;
}

static CGEventRef onKey(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *ctx) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(tap, true);
        return e;
    }
    Action action;
    BOOL hide = handleKey((int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode), type == kCGEventKeyDown,
                          CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat) != 0, CFAbsoluteTimeGetCurrent(), &action);
    if (action != None) dispatch_async(worker, ^{
        @autoreleasepool {
            NSString *command = action == Split ? @"split" : action == UsbOnly ? @"usb" : @"usbup";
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
    });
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
                           CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp), onKey, NULL);
    if (!tap) { fprintf(stderr, "Could not create the keyboard event tap\n"); return 1; }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    printf("Waiting for Scroll Lock, Scroll Lock, then Enter, K Enter or P Enter\n");
    CFRunLoopRun();
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *cmd = argc > 1 ? @(argv[1]) : @"";
        if (argc > 2 && !strcmp(argv[argc - 1], "--dry-run")) { dry = YES; argc--; }
        NSString *input = argc > 2 ? @(argv[2]) : @"dp";
        NSNumber *code = @{@"dp": @0x0F, @"hdmi1": @0x11, @"hdmi2": @0x12}[input];
        if (!code) { fprintf(stderr, "unknown input, use dp, hdmi1 or hdmi2\n"); return 64; }
        usbUpInput = code.unsignedCharValue;
        inputName = input;
        if ([cmd isEqual:@"listen"]) return listenForKeys();
        NSNumber *action = @{@"usbup": @(ToUsbUp), @"usbc": @(ToUsbC), @"usb": @(UsbOnly), @"split": @(Split)}[cmd];
        if (action) return run(action.intValue) ? 0 : 1;
        if (![cmd isEqual:@"status"]) {
            fprintf(stderr, "usage: evnia-kvm status | usbup [input] | usbc | usb [input] | split [input] | listen [input]  [--dry-run]\n");
            return 64;
        }
        IOAVServiceRef av = findEvnia();
        if (!av) { fprintf(stderr, "Evnia not found\n"); return 1; }
        printf("KVM=%d input=%04X mode=%03X model=%s\n", readKvm(av), get(av, INPUT, 1, NULL), get(av, MODE, 1, NULL), isSupportedModel(av) ? "ok" : "?");
        CFRelease(av);
        return 0;
    }
}
