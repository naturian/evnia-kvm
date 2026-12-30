// Evnia 49M2C8900 on USB-C, Apple Silicon. Switches USB (KVM) first, then the picture.
// Build: clang -fobjc-arc -framework Foundation -framework IOKit -framework CoreDisplay \
//        -framework ApplicationServices evnia-kvm.m -o evnia-kvm
// Use:   ./evnia-kvm status | usbup [dp|hdmi1|hdmi2] | usbc | listen [dp|hdmi1|hdmi2]
// "listen" waits for Scroll Lock, Scroll Lock, Enter and switches to the computer on "USB Up"
// (needs Accessibility permission). dp, hdmi1 or hdmi2 is that computer's video input, default dp.
// Keys are only compared with the sequence, never stored or logged.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <ApplicationServices/ApplicationServices.h>

typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef, io_service_t);
extern IOReturn IOAVServiceCopyEDID(IOAVServiceRef, CFDataRef *);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *, uint32_t);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *, uint32_t);

static const uint8_t KVM[] = {0xE2, 0xA0, 0x15}, INPUT[] = {0x60};
static uint8_t usbUpInput = 0x0F; // DisplayPort; HDMI 1 = 11, HDMI 2 = 12

static IOAVServiceRef findEvnia(void) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it)) return NULL;
    IOAVServiceRef found = NULL;
    io_service_t s;
    while (!found && (s = IOIteratorNext(it))) {
        IOAVServiceRef av = IOAVServiceCreateWithService(kCFAllocatorDefault, s);
        IOObjectRelease(s);
        if (!av) continue;
        CFDataRef edid = NULL;
        if (IOAVServiceCopyEDID(av, &edid) == kIOReturnSuccess && edid) {
            NSData *d = (__bridge_transfer NSData *)edid;
            NSData *name = [@"49M2C8900" dataUsingEncoding:NSASCIIStringEncoding];
            if ([d rangeOfData:name options:0 range:NSMakeRange(0, d.length)].location != NSNotFound) found = av;
        }
        if (!found) CFRelease(av);
    }
    IOObjectRelease(it);
    return found;
}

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

static int get(IOAVServiceRef av, const uint8_t *code, int n) {
    uint8_t p[4] = {0x01};
    memcpy(p + 1, code, n);
    for (int attempt = 0; attempt < 3; attempt++) {
        uint8_t r[11] = {0}, ck = 0x50;
        if (!sendFrame(av, p, n + 1)) continue;
        if (IOAVServiceReadI2C(av, 0x37, 0, r, sizeof r) != kIOReturnSuccess) continue;
        for (int i = 0; i < 11; i++) ck ^= r[i];
        if (r[0] == 0x6E && r[1] == 0x88 && r[2] == 2 && r[3] == 0 && r[4] == code[0] && ck == 0) return r[9];
    }
    return -1;
}

static BOOL set(IOAVServiceRef av, const uint8_t *code, int n, uint8_t value) {
    uint8_t p[6] = {0x03};
    memcpy(p + 1, code, n);
    p[n + 1] = 0;
    p[n + 2] = value;
    return sendFrame(av, p, n + 3);
}

static int switchTo(BOOL usbUp) {
    IOAVServiceRef av = findEvnia();
    if (!av) { fprintf(stderr, "Evnia not found\n"); return 1; }
    uint8_t kvm = usbUp ? 2 : 1;
    BOOL ok = NO;
    for (int i = 0; i < 3 && !ok; i++) ok = set(av, KVM, 3, kvm) && get(av, KVM, 3) == kvm;
    if (!ok) fprintf(stderr, "KVM did not switch; picture left unchanged\n");
    else ok = set(av, INPUT, 1, usbUp ? usbUpInput : 0x15);
    CFRelease(av);
    return ok ? 0 : 1;
}

static CFMachPortRef tap;
static int taps;
static double lastTap;
static BOOL swallowUp;

// A PC keyboard's Scroll Lock arrives on macOS as F14 (key code 107).
static CGEventRef onKey(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *ctx) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(tap, true);
        return e;
    }
    int64_t key = CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
    BOOL enter = key == 36 || key == 76;
    if (type == kCGEventKeyUp) {
        if (enter && swallowUp) { swallowUp = NO; return NULL; }
        return e;
    }
    if (enter && swallowUp) return NULL;
    if (CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat)) return e;
    double now = CFAbsoluteTimeGetCurrent();
    if (key == 107) {
        taps = taps == 1 && now - lastTap <= 0.6 ? 2 : 1;
        lastTap = now;
        return e;
    }
    BOOL hit = enter && taps == 2 && now - lastTap <= 2.0;
    taps = 0;
    if (!hit) return e;
    swallowUp = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *when = [NSDate.date descriptionWithLocale:NSLocale.currentLocale];
        printf("%s switch to USB Up: %s\n", when.UTF8String, switchTo(YES) == 0 ? "sent" : "failed");
    });
    return NULL;
}

static int listenForKeys(void) {
    NSDictionary *ask = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)ask)) {
        printf("Waiting for Accessibility permission\n");
        while (!AXIsProcessTrusted()) sleep(3);
    }
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                           CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp), onKey, NULL);
    if (!tap) { fprintf(stderr, "Could not create the keyboard event tap\n"); return 1; }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    printf("Waiting for Scroll Lock, Scroll Lock, Enter\n");
    CFRunLoopRun();
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *cmd = argc > 1 ? @(argv[1]) : @"";
        NSString *input = argc > 2 ? @(argv[2]) : @"dp";
        NSNumber *code = @{@"dp": @0x0F, @"hdmi1": @0x11, @"hdmi2": @0x12}[input];
        if (!code) { fprintf(stderr, "unknown input, use dp, hdmi1 or hdmi2\n"); return 64; }
        usbUpInput = code.unsignedCharValue;
        if ([cmd isEqual:@"listen"]) return listenForKeys();
        if ([cmd isEqual:@"usbup"]) return switchTo(YES);
        if ([cmd isEqual:@"usbc"]) return switchTo(NO);
        if (![cmd isEqual:@"status"]) { fprintf(stderr, "usage: evnia-kvm status | usbup [dp|hdmi1|hdmi2] | usbc | listen [dp|hdmi1|hdmi2]\n"); return 64; }
        IOAVServiceRef av = findEvnia();
        if (!av) { fprintf(stderr, "Evnia not found\n"); return 1; }
        printf("KVM=%d input=%02X\n", get(av, KVM, 3), get(av, INPUT, 1));
        CFRelease(av);
        return 0;
    }
}
