// Receives mouse and keyboard input from the Windows program over an encrypted connection and plays it on this Mac.
// The record format is described in windows-nvidia/SecureLink.cs. Needs the Accessibility permission.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CommonCrypto/CommonCrypto.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDParameter.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/stat.h>

enum { CAPS_LOCK = 1 }; // the selector of IOHIDGetModifierLockState, called kIOHIDCapsLockState by IOKit

// ---- Encryption

typedef struct { uint8_t encrypt[32], authenticate[32]; uint64_t number; } Direction;
typedef struct { int socket; Direction send, receive; long long deadline; BOOL trusted; } Link;

static long long milliseconds(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000; }

static void put64(uint8_t *at, uint64_t v) { for (int i = 7; i >= 0; i--) { at[i] = v; v >>= 8; } }

static void derive(const uint8_t *key, const char *label, const uint8_t *nonces, uint8_t *out) {
    uint8_t all[96];
    size_t n = strlen(label);
    memcpy(all, label, n);
    memcpy(all + n, nonces, 32);
    CCHmac(kCCHmacAlgSHA256, key, 32, all, n + 32, out);
}

static BOOL applyKeystream(Direction *d, uint8_t *data, int length) {
    int blocks = (length + 15) / 16;
    uint8_t counters[4096 + 16], pad[4096 + 16];
    for (int i = 0; i < blocks; i++) { put64(counters + 16 * i, d->number); put64(counters + 16 * i + 8, i); }
    size_t moved = 0;
    if (CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, d->encrypt, 32, NULL, counters, 16 * blocks, pad, sizeof pad, &moved)) return NO;
    for (int i = 0; i < length; i++) data[i] ^= pad[i];
    return YES;
}

static void tag(Direction *d, const uint8_t *data, int length, uint8_t *out) {
    uint8_t head[10];
    put64(head, d->number);
    head[8] = length >> 8;
    head[9] = length;
    CCHmacContext c;
    CCHmacInit(&c, kCCHmacAlgSHA256, d->authenticate, 32);
    CCHmacUpdate(&c, head, sizeof head);
    CCHmacUpdate(&c, data, length);
    CCHmacFinal(&c, out);
}

// The deadline is for all of it, so that nobody can keep the connection busy with single bytes.
static BOOL readExactly(int s, uint8_t *to, int count, long long deadline) {
    for (int have = 0; have < count;) {
        long long left = deadline - milliseconds();
        struct pollfd p = {s, POLLIN};
        if (left <= 0 || poll(&p, 1, (int)left) <= 0) return NO;
        ssize_t n = recv(s, to + have, count - have, 0);
        if (n <= 0) return NO;
        have += n;
    }
    return YES;
}

static BOOL writeAll(int s, const uint8_t *from, int count) {
    for (int done = 0; done < count;) {
        ssize_t n = send(s, from + done, count - done, 0);
        if (n <= 0) return NO;
        done += n;
    }
    return YES;
}

static BOOL linkOpen(Link *l, int s, const uint8_t *key, BOOL client) {
    uint8_t mine[16], other[16], nonces[32];
    long long deadline = milliseconds() + 3000; // for the nonces and the first record
    arc4random_buf(mine, 16);
    if (!writeAll(s, mine, 16) || !readExactly(s, other, 16, deadline)) return NO;
    memcpy(nonces, client ? mine : other, 16);
    memcpy(nonces + 16, client ? other : mine, 16);
    Direction toServer = {{0}}, toClient = {{0}};
    derive(key, "client to server encrypt", nonces, toServer.encrypt);
    derive(key, "client to server authenticate", nonces, toServer.authenticate);
    derive(key, "server to client encrypt", nonces, toClient.encrypt);
    derive(key, "server to client authenticate", nonces, toClient.authenticate);
    *l = (Link){s, client ? toServer : toClient, client ? toClient : toServer, deadline, NO};
    return YES;
}

static BOOL linkSend(Link *l, const uint8_t *plain, int length) {
    uint8_t record[2 + 64 + 32];
    if (length < 1 || length > 64) return NO;
    record[0] = length >> 8;
    record[1] = length;
    memcpy(record + 2, plain, length);
    if (!applyKeystream(&l->send, record + 2, length)) return NO;
    tag(&l->send, record + 2, length, record + 2 + length);
    l->send.number++;
    return writeAll(l->socket, record, 2 + length + 16);
}

// Returns the length, or -1 if the connection ended or the record was not genuine.
static int linkReceive(Link *l, uint8_t *data) {
    uint8_t head[2], got[16], expected[32], different = 0;
    if (l->trusted) l->deadline = milliseconds() + 3000;
    if (!readExactly(l->socket, head, 2, l->deadline)) return -1;
    int length = head[0] << 8 | head[1];
    if (length < 1 || length > (l->trusted ? 4096 : 16)) return -1;
    if (!readExactly(l->socket, data, length, l->deadline) || !readExactly(l->socket, got, 16, l->deadline)) return -1;
    tag(&l->receive, data, length, expected);
    for (int i = 0; i < 16; i++) different |= got[i] ^ expected[i];
    if (different || !applyKeystream(&l->receive, data, length)) return -1;
    l->receive.number++;
    l->trusted = YES;
    return length;
}

static BOOL loadKey(NSString *path, uint8_t *key) {
    struct stat info;
    if (stat(path.fileSystemRepresentation, &info)) return NO;
    if (info.st_uid != getuid() || (info.st_mode & 077)) { printf("mouse: others can read the key, use chmod 600 %s\n", path.fileSystemRepresentation); return NO; }
    NSString *text = [[NSString stringWithContentsOfFile:path encoding:NSASCIIStringEncoding error:NULL]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length != 64) return NO;
    for (int i = 0; i < 32; i++) {
        unsigned value;
        if (sscanf([text substringWithRange:NSMakeRange(2 * i, 2)].UTF8String, "%2x", &value) != 1) return NO;
        key[i] = value;
    }
    return YES;
}

// ---- Input

// Scan codes of a PC keyboard (set 1) to key codes of macOS, by position. 0xFF: no such key.
static const uint8_t plainKeys[0x59] = {
    0xFF, 53, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24, 51, 48,
    12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30, 36, 59, 0, 1,
    2, 3, 5, 4, 38, 40, 37, 41, 39, 50, 56, 42, 6, 7, 8, 9,
    11, 45, 46, 43, 47, 44, 60, 67, 58, 49, 57, 122, 120, 99, 118, 96,
    97, 98, 100, 101, 109, 113, 0xFF, 89, 91, 92, 78, 86, 87, 88, 69, 83,
    84, 85, 82, 65, 0xFF, 0xFF, 10, 103, 111};

static int macKey(int scan, BOOL iso) {
    if (scan & 0x100) switch (scan & 0xFF) {
        case 0x1C: return 76; case 0x1D: return 62; case 0x35: return 75; case 0x36: return 60; case 0x37: return 105; case 0x38: return 61;
        case 0x45: return 71; case 0x47: return 115; case 0x48: return 126; case 0x49: return 116; case 0x4B: return 123;
        case 0x4D: return 124; case 0x4F: return 119; case 0x50: return 125; case 0x51: return 121; case 0x52: return 114;
        case 0x53: return 117; case 0x5B: return 55; case 0x5C: return 54; case 0x5D: return 110; default: return -1;
    }
    if (scan < 0 || scan >= (int)sizeof plainKeys || plainKeys[scan] == 0xFF) return -1;
    // On ISO keyboards macOS exchanges the key left of 1 and the one next to the left Shift.
    if (iso && scan == 0x29) return 10;
    if (iso && scan == 0x56) return 50;
    return plainKeys[scan];
}

static CGEventFlags modifier(int key) {
    switch (key) {
        case 56: return kCGEventFlagMaskShift | NX_DEVICELSHIFTKEYMASK;
        case 60: return kCGEventFlagMaskShift | NX_DEVICERSHIFTKEYMASK;
        case 59: return kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK;
        case 62: return kCGEventFlagMaskControl | NX_DEVICERCTLKEYMASK;
        case 58: return kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK;
        case 61: return kCGEventFlagMaskAlternate | NX_DEVICERALTKEYMASK;
        case 55: return kCGEventFlagMaskCommand | NX_DEVICELCMDKEYMASK;
        case 54: return kCGEventFlagMaskCommand | NX_DEVICERCMDKEYMASK;
        default: return 0;
    }
}

typedef struct {
    CGEventSourceRef source;
    CGRect screen;
    BOOL inside, iso, naturalScroll, capsLock, keys[128];
    int buttons, clicks[5], pushed;
    double lastClick[5], lastActivity, lastPost;
    CGPoint clickAt[5], at;
} Player;

static CGEventFlags heldModifiers(Player *p) {
    CGEventFlags f = p->capsLock ? kCGEventFlagMaskAlphaShift : 0;
    for (int k = 54; k <= 62; k++) if (p->keys[k]) f |= modifier(k);
    return f;
}

// Reads Caps Lock, or changes it first.
static BOOL capsLock(BOOL change) {
    bool on = false;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass));
    io_connect_t c = 0;
    if (s && IOServiceOpen(s, mach_task_self(), kIOHIDParamConnectType, &c) == KERN_SUCCESS) {
        IOHIDGetModifierLockState(c, CAPS_LOCK, &on);
        if (change && IOHIDSetModifierLockState(c, CAPS_LOCK, !on) == KERN_SUCCESS) on = !on;
        IOServiceClose(c);
    }
    if (s) IOObjectRelease(s);
    return on;
}

static CGPoint pointer(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint at = CGEventGetLocation(e);
    CFRelease(e);
    return at;
}

// Posting takes a moment to arrive, so right after it the own position is the newer one.
static CGPoint position(Player *p) { return CFAbsoluteTimeGetCurrent() - p->lastPost < 0.1 ? p->at : pointer(); }

static void postMouse(Player *p, CGEventType type, CGPoint at, int button, int dx, int dy, int clicks) {
    CGEventRef e = CGEventCreateMouseEvent(p->source, type, at, (CGMouseButton)button);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, dx);
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, dy);
    CGEventSetIntegerValueField(e, kCGMouseEventButtonNumber, button);
    if (clicks) CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
    CGEventSetFlags(e, heldModifiers(p));
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
    p->at = at;
    p->lastPost = CFAbsoluteTimeGetCurrent();
}

// The display of the Evnia, or the main display.
static CGRect findScreen(void) {
    CGDirectDisplayID ids[16];
    uint32_t n = 0;
    CGGetActiveDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) if (CGDisplayVendorNumber(ids[i]) == 0x410C) return CGDisplayBounds(ids[i]);
    return CGDisplayBounds(CGMainDisplayID());
}

static BOOL onAnyDisplay(CGPoint at) { uint32_t n = 0; CGGetDisplaysWithPoint(at, 0, NULL, &n); return n > 0; }

static void postKey(Player *p, int key, BOOL down, BOOL repeat) {
    if (key == 57) { if (down && !repeat) p->capsLock = capsLock(YES); return; }
    p->keys[key] = down;
    CGEventRef e = CGEventCreateKeyboardEvent(p->source, key, down);
    if (!e) return;
    CGEventFlags special = CGEventGetFlags(e) & (kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
    CGEventSetFlags(e, special | heldModifiers(p));
    if (repeat) CGEventSetIntegerValueField(e, kCGKeyboardEventAutorepeat, 1);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static const CGEventType downs[] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown};
static const CGEventType ups[] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
static const CGEventType drags[] = {kCGEventLeftMouseDragged, kCGEventRightMouseDragged, kCGEventOtherMouseDragged};

static void pressButton(Player *p, int b, BOOL down) {
    CGPoint at = position(p);
    int kind = MIN(b, 2);
    if (down) {
        double now = CFAbsoluteTimeGetCurrent();
        BOOL again = now - p->lastClick[b] <= NSEvent.doubleClickInterval && fabs(at.x - p->clickAt[b].x) < 5 && fabs(at.y - p->clickAt[b].y) < 5;
        p->clicks[b] = again ? p->clicks[b] + 1 : 1;
        p->lastClick[b] = now;
        p->clickAt[b] = at;
        p->buttons |= 1 << b;
    } else {
        if (!(p->buttons & 1 << b)) return;
        p->buttons &= ~(1 << b);
    }
    postMouse(p, down ? downs[kind] : ups[kind], at, b, 0, 0, p->clicks[b]);
}

static void releaseAll(Player *p) {
    for (int b = 0; b < 5; b++) if (p->buttons & 1 << b) pressButton(p, b, NO);
    for (int k = 0; k < 128; k++) if (p->keys[k]) postKey(p, k, NO, NO);
    p->inside = NO;
    p->pushed = 0;
}

// Returns the height (0 to 32767) if the pointer was pushed over the left edge, else -1.
static int movePointer(Player *p, int dx, int dy) {
    CGPoint from = position(p), to = {from.x + dx, from.y + dy};
    CGRect r = p->screen; // the display the pointer is on
    CGDirectDisplayID id;
    uint32_t n = 0;
    if (CGGetDisplaysWithPoint(from, 1, &id, &n) == kCGErrorSuccess && n) r = CGDisplayBounds(id);
    if (p->buttons) p->pushed = 0;
    else if (to.x < r.origin.x && !onAnyDisplay((CGPoint){r.origin.x - 1, from.y})) {
        p->pushed += r.origin.x - to.x;
        if (p->pushed >= 40) return MAX(0, MIN(32767, (from.y - r.origin.y) * 32767 / r.size.height));
    } else if (dx > 0 || to.x > r.origin.x) p->pushed = 0;
    if (!onAnyDisplay(to)) {
        to.x = MAX(r.origin.x, MIN(to.x, CGRectGetMaxX(r) - 1));
        to.y = MAX(r.origin.y, MIN(to.y, CGRectGetMaxY(r) - 1));
    }
    int held = -1;
    for (int b = 0; b < 5 && held < 0; b++) if (p->buttons & 1 << b) held = b;
    postMouse(p, held < 0 ? kCGEventMouseMoved : drags[MIN(held, 2)], to, MAX(held, 0), dx, dy, 0);
    return -1;
}

static int16_t number(const uint8_t *at) { return (int16_t)(at[0] << 8 | at[1]); }

// Plays the messages of one record. Returns NO if the record makes no sense.
static BOOL play(Player *p, Link *l, const uint8_t *d, int length) {
    for (int i = 0; i < length;) {
        int size = d[i] == 'M' || d[i] == 'W' ? 5 : d[i] == 'K' ? 4 : d[i] == 'B' || d[i] == 'E' ? 3 : 1;
        if (i + size > length) return NO;
        const uint8_t *v = d + i + 1;
        double now = CFAbsoluteTimeGetCurrent();
        if (d[i] != '.' && now - p->lastActivity > 20) {
            static IOPMAssertionID activity;
            IOPMAssertionDeclareUserActivity(CFSTR("evnia-kvm mouse"), kIOPMUserActiveLocal, &activity);
            p->lastActivity = now;
        }
        switch (d[i]) {
            case '.': break;
            case 'L': releaseAll(p); break;
            case 'E': {
                p->screen = findScreen();
                p->iso = KBGetLayoutType(LMGetKbdType()) == kKeyboardISO;
                id natural = [NSUserDefaults.standardUserDefaults objectForKey:@"com.apple.swipescrolldirection"];
                p->naturalScroll = natural ? [natural boolValue] : YES;
                p->capsLock = capsLock(NO);
                p->inside = YES;
                p->pushed = 0;
                CGPoint at = {p->screen.origin.x + 2, p->screen.origin.y + number(v) * (p->screen.size.height - 1) / 32767};
                postMouse(p, kCGEventMouseMoved, at, 0, 0, 0, 0);
                break;
            }
            case 'M': if (p->inside) {
                int y = movePointer(p, number(v), number(v + 2));
                if (y >= 0) {
                    releaseAll(p);
                    uint8_t back[] = {'R', y >> 8, y};
                    if (!linkSend(l, back, 3)) return NO;
                }
                break;
            } break;
            case 'B': if (p->inside && v[0] < 5) pressButton(p, v[0], v[1] != 0); break;
            case 'W': if (p->inside) {
                static int restV, restH;
                int sign = p->naturalScroll ? -1 : 1;
                restV += sign * number(v) * 3;
                restH -= sign * number(v + 2) * 3;
                CGEventRef e = CGEventCreateScrollWheelEvent(p->source, kCGScrollEventUnitLine, 2, restV / 120, restH / 120);
                restV %= 120;
                restH %= 120;
                if (e) { CGEventSetFlags(e, heldModifiers(p)); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
                break;
            } break;
            case 'K': if (p->inside) { int k = macKey(v[0] << 8 | v[1], p->iso); if (k >= 0) postKey(p, k, v[2] != 0, v[2] == 2); } break;
            default: return NO;
        }
        i += size;
    }
    return YES;
}

static void serve(int s, const uint8_t *key) {
    int on = 1;
    struct timeval wait = {3, 0};
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &wait, sizeof wait);
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    Link link;
    if (!linkOpen(&link, s, key, NO)) return;
    Player p = {.source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState), .iso = YES};
    CGEventSourceSetLocalEventsSuppressionInterval(p.source, 0);
    uint8_t data[4096];
    BOOL first = YES;
    static BOOL refused; // reported already
    double lastSent = 0;
    while (YES) @autoreleasepool {
        int n = linkReceive(&link, data);
        if (n < 0) { if (first && !refused) { printf("mouse: connection refused, wrong key?\n"); refused = YES; } break; }
        if (first) { printf("mouse: connected\n"); first = refused = NO; }
        if (!play(&p, &link, data, n)) break;
        double now = CFAbsoluteTimeGetCurrent();
        if (now - lastSent >= 0.4) { if (!linkSend(&link, (const uint8_t *)(AXIsProcessTrusted() ? "." : "N"), 1)) break; lastSent = now; }
    }
    releaseAll(&p);
    CFRelease(p.source);
}

static atomic_int active = -1;
static atomic_bool stopping;

static void *run(void *path) {
    uint8_t key[32];
    if (!loadKey((__bridge_transfer NSString *)path, key)) { printf("mouse: no key, not listening\n"); return NULL; }
    int server = socket(AF_INET6, SOCK_STREAM, 0), on = 1, off = 0;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    setsockopt(server, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof off);
    int port = getenv("EVNIA_MOUSE_PORT") ? atoi(getenv("EVNIA_MOUSE_PORT")) : 52849;
    struct sockaddr_in6 a = {.sin6_len = sizeof a, .sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_addr = in6addr_any};
    if (server < 0 || bind(server, (struct sockaddr *)&a, sizeof a) || listen(server, 2)) { perror("mouse"); return NULL; }
    while (YES) {
        int s = accept(server, NULL, NULL);
        if (s < 0) { sleep(1); continue; }
        active = s;
        if (!stopping) serve(s, key);
        active = -1;
        close(s);
        if (stopping) exit(0);
    }
}

void glideStart(NSString *keyPath) {
    signal(SIGPIPE, SIG_IGN);
    // Release what is held before the program ends.
    static dispatch_source_t ends[2];
    const int signals[] = {SIGTERM, SIGINT};
    for (int i = 0; i < 2; i++) {
        signal(signals[i], SIG_IGN);
        ends[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, signals[i], 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
        dispatch_source_set_event_handler(ends[i], ^{
            stopping = true;
            int s = active;
            if (s >= 0) { shutdown(s, SHUT_RDWR); usleep(800000); }
            exit(0);
        });
        dispatch_resume(ends[i]);
    }
    pthread_t t;
    pthread_create(&t, NULL, run, (void *)CFBridgingRetain(keyPath));
    pthread_detach(t);
}
