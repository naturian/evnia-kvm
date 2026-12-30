// Shares mouse and keyboard with the Windows program over an encrypted connection while the screen is split.
// If they are connected to Windows, their input is played here. If they are on this Mac, the pointer can be pushed over
// the left edge, and their input is sent to Windows.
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
    uint8_t record[2 + 512 + 32];
    if (length < 1 || length > 512) return NO;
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

enum { MARK = 0x45564E49 }; // marks our own events, so that they are not sent back

static void postMouse(Player *p, CGEventType type, CGPoint at, int button, int dx, int dy, int clicks) {
    CGEventRef e = CGEventCreateMouseEvent(p->source, type, at, (CGMouseButton)button);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, MARK);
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
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, MARK);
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

// ---- Sending: mouse and keyboard are on this Mac and control Windows

static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;      // the variables of this section
static pthread_mutex_t sending = PTHREAD_MUTEX_INITIALIZER;   // the connection
static Link *live;
static dispatch_queue_t outbox;
static NSMutableData *waiting;
static BOOL remote, windowsReady, visited, scheduled, capsChanged, localKeys[128], remoteKeys[128];
static int localButtons, remoteButtons, edgePush;
static double moveX, moveY;
static long long lastHeard;
static CGPoint parked;
static CFMachPortRef mouseTap;

static BOOL sendNow(const uint8_t *data, int length) {
    pthread_mutex_lock(&sending);
    BOOL ok = live && linkSend(live, data, length);
    if (!ok && live) shutdown(live->socket, SHUT_RDWR);
    pthread_mutex_unlock(&sending);
    return ok;
}

static void put16(uint8_t *at, int v) { v = MAX(-32767, MIN(32767, v)); at[0] = v >> 8; at[1] = v; }

static void flushMove(void) {
    int x = moveX, y = moveY;
    if (!x && !y) return;
    moveX -= x;
    moveY -= y;
    uint8_t m[5] = {'M'};
    put16(m + 1, x);
    put16(m + 3, y);
    [waiting appendBytes:m length:5];
}

static int messageSize(uint8_t type) {
    return type == 'M' || type == 'W' ? 5 : type == 'K' ? 4 : type == 'B' || type == 'E' || type == 'R' ? 3 : 1;
}

// Sends what has gathered in the last few milliseconds. Call with the lock held.
static void schedule(void) {
    if (scheduled) return;
    scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_MSEC), outbox, ^{
        while (YES) {
            uint8_t record[512];
            int used = 0;
            pthread_mutex_lock(&gate);
            flushMove();
            const uint8_t *w = waiting.bytes;
            while (used < (int)waiting.length && used + messageSize(w[used]) <= 480) used += messageSize(w[used]);
            memcpy(record, w, used);
            [waiting replaceBytesInRange:NSMakeRange(0, used) withBytes:NULL length:0];
            if (!used) scheduled = NO;
            pthread_mutex_unlock(&gate);
            if (!used) return;
            // Filled up, so that the length does not show whether it was a key or a movement.
            while (used % 16) record[used++] = ' ';
            sendNow(record, used);
        }
    });
}

static void queueMessage(const uint8_t *message, int length) { flushMove(); [waiting appendBytes:message length:length]; schedule(); }

// Keeps only what is really still held. Call with the lock held.
static void forgetReleased(void) {
    for (int k = 0; k < 128; k++) if ((localKeys[k] || remoteKeys[k]) && !CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, k)) localKeys[k] = remoteKeys[k] = NO;
    for (int b = 0; b < 5; b++) if (!CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, b)) { localButtons &= ~(1 << b); remoteButtons &= ~(1 << b); }
}

// macOS lets only the program in front hold or hide the pointer. This property, which other programs of this kind use as
// well, lifts that for hiding. As the pointer still moves, onMouse also puts it back.
extern int _CGSDefaultConnection(void);
extern CGError CGSSetConnectionProperty(int connection, int target, CFStringRef key, CFTypeRef value);

static void holdPointer(BOOL hold) {
    if (hold) {
        CGSSetConnectionProperty(_CGSDefaultConnection(), _CGSDefaultConnection(), CFSTR("SetsCursorInBackground"), kCFBooleanTrue);
        CGDisplayHideCursor(kCGDirectMainDisplay);
    } else CGDisplayShowCursor(kCGDirectMainDisplay);
    CGAssociateMouseAndMouseCursorPosition(!hold);
}

static void enterWindows(CGPoint from) {
    CGRect s = findScreen();
    forgetReleased(); // password fields may have hidden a release
    remote = YES;
    edgePush = remoteButtons = 0;
    moveX = moveY = 0;
    memset(remoteKeys, 0, sizeof remoteKeys);
    parked = (CGPoint){s.origin.x, MAX(s.origin.y, MIN(from.y, CGRectGetMaxY(s) - 1))};
    holdPointer(YES);
    CGWarpMouseCursorPosition(parked);
    uint8_t m[3] = {'E'};
    put16(m + 1, (parked.y - s.origin.y) * 32767 / s.size.height);
    queueMessage(m, 3);
}

// height: 0 to 32767, or -1 to stay where the pointer was parked
static void leaveWindows(int height) {
    if (!remote) return;
    remote = NO;
    moveX = moveY = 0;
    queueMessage((const uint8_t *)"L", 1); // releases everything that is still pressed on Windows
    CGRect s = findScreen();
    if (height >= 0) parked.y = s.origin.y + height * (s.size.height - 1) / 32767;
    CGWarpMouseCursorPosition((CGPoint){parked.x + 3, parked.y});
    holdPointer(NO);
    // Hiding Caps Lock does not keep this Mac from switching it, so switch it back.
    if (capsChanged) { capsChanged = NO; dispatch_async(outbox, ^{ capsLock(YES); }); }
}

BOOL glideRemote(void) { pthread_mutex_lock(&gate); BOOL r = remote; pthread_mutex_unlock(&gate); return r; }
void glideLeave(void) { pthread_mutex_lock(&gate); leaveWindows(-1); pthread_mutex_unlock(&gate); }

// Changes sides without the edge. Returns NO if that is not possible now.
BOOL glideToggle(void) {
    pthread_mutex_lock(&gate);
    // In password fields macOS hides the keyboard from other programs, so it could not be sent.
    BOOL ok = remote || (windowsReady && !visited && !localButtons && !IsSecureEventInputEnabled());
    if (remote) leaveWindows(-1);
    else if (ok) enterWindows(pointer());
    pthread_mutex_unlock(&gate);
    return ok;
}

// After macOS has switched an event tap off for a while, releases may have been missed.
void glideReset(void) {
    pthread_mutex_lock(&gate);
    leaveWindows(-1);
    forgetReleased();
    pthread_mutex_unlock(&gate);
}

static BOOL silent(void) { return milliseconds() - lastHeard > 1500; }

static int scanCode(int key, BOOL iso) {
    if (iso && key == 10) return 0x29;
    if (iso && key == 50) return 0x56;
    for (int s = 1; s < (int)sizeof plainKeys; s++) if (plainKeys[s] == key) return s;
    for (int s = 0x100; s < 0x160; s++) if (s != 0x136 && macKey(s, NO) == key) return s;
    return -1;
}

static void sendKey(int scan, int state) {
    uint8_t m[] = {'K', scan >> 8, scan, state};
    queueMessage(m, 4);
}

// Returns YES if this Mac must not see the key event.
BOOL glideKey(CGEventType type, CGEventRef e) {
    int key = (int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
    if (key < 0 || key > 127) return NO;
    BOOL iso = KBGetLayoutType(CGEventGetIntegerValueField(e, kCGKeyboardEventKeyboardType)) == kKeyboardISO;
    BOOL hide = NO;
    pthread_mutex_lock(&gate);
    BOOL down = type == kCGEventKeyDown;
    if (type == kCGEventFlagsChanged) down = (CGEventGetFlags(e) & modifier(key) & 0xFFFF) != 0;
    if (remote && silent()) leaveWindows(-1);
    int scan = scanCode(key, iso);
    if (key == 57) { // Caps Lock only reports changes
        if (remote) { sendKey(0x3A, 1); sendKey(0x3A, 0); capsChanged = !capsChanged; hide = YES; }
    } else if (!remote) {
        // Every press that this Mac sees, even a repetition, needs its release here too.
        if (down) { remoteKeys[key] = NO; localKeys[key] = YES; }
        else if (remoteKeys[key]) { remoteKeys[key] = NO; hide = YES; }
        else localKeys[key] = NO;
    } else if (localKeys[key]) {
        if (!down) localKeys[key] = NO;
    } else {
        BOOL again = down && remoteKeys[key];
        remoteKeys[key] = down;
        if (scan >= 0) sendKey(scan, down ? again ? 2 : 1 : 0);
        hide = YES;
    }
    pthread_mutex_unlock(&gate);
    return hide;
}

static void sendWheel(CGEventRef e) {
    id natural = [NSUserDefaults.standardUserDefaults objectForKey:@"com.apple.swipescrolldirection"];
    int sign = !natural || [natural boolValue] ? -1 : 1;
    double amount[2];
    if (CGEventGetIntegerValueField(e, kCGScrollWheelEventIsContinuous)) { // trackpad, in points
        amount[0] = 3 * CGEventGetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis1);
        amount[1] = 3 * CGEventGetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis2);
    } else { // one step of a wheel is 120, and macOS adds acceleration
        double steps[] = {CGEventGetDoubleValueField(e, kCGScrollWheelEventFixedPtDeltaAxis1), CGEventGetDoubleValueField(e, kCGScrollWheelEventFixedPtDeltaAxis2)};
        for (int i = 0; i < 2; i++) amount[i] = steps[i] == 0 ? 0 : copysign(120 * MAX(1, MIN(3, round(fabs(steps[i]) / 3))), steps[i]);
    }
    if (amount[0] == 0 && amount[1] == 0) return;
    uint8_t m[5] = {'W'};
    put16(m + 1, sign * amount[0]);
    put16(m + 3, -sign * amount[1]);
    queueMessage(m, 5);
}

static CGEventRef onMouse(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *context) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) { glideReset(); CGEventTapEnable(mouseTap, true); return e; }
    if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == MARK) return e;
    BOOL hide = NO;
    pthread_mutex_lock(&gate);
    if (remote && silent()) leaveWindows(-1);
    BOOL press = type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown;
    BOOL release = type == kCGEventLeftMouseUp || type == kCGEventRightMouseUp || type == kCGEventOtherMouseUp;
    if (press || release) {
        int b = (int)CGEventGetIntegerValueField(e, kCGMouseEventButtonNumber), bit = b < 5 ? 1 << b : 0;
        if (!remote) {
            if (press) { localButtons |= bit; remoteButtons &= ~bit; }
            else if (remoteButtons & bit) { remoteButtons &= ~bit; hide = YES; }
            else localButtons &= ~bit;
        } else if (release && (localButtons & bit)) localButtons &= ~bit;
        else {
            if (press) remoteButtons |= bit; else remoteButtons &= ~bit;
            uint8_t m[] = {'B', b, press};
            if (bit) queueMessage(m, 3);
            hide = YES;
        }
    } else if (type == kCGEventScrollWheel) {
        if (remote) { sendWheel(e); hide = YES; }
    } else { // moved or dragged
        double dx = CGEventGetDoubleValueField(e, kCGMouseEventDeltaX), dy = CGEventGetDoubleValueField(e, kCGMouseEventDeltaY);
        if (remote) {
            moveX += dx;
            moveY += dy;
            CGPoint at = CGEventGetLocation(e);
            if (fabs(at.x - parked.x) + fabs(at.y - parked.y) > 20) CGWarpMouseCursorPosition(parked);
            schedule();
            hide = YES;
        } else if (windowsReady && !visited && !localButtons && dx < 0) {
            CGPoint at = CGEventGetLocation(e);
            CGRect s = findScreen();
            if (at.x <= s.origin.x + 1 && CGRectContainsPoint(s, (CGPoint){s.origin.x + 1, at.y}) && !onAnyDisplay((CGPoint){s.origin.x - 1, at.y})) {
                edgePush -= dx;
                if (edgePush >= 40 && !IsSecureEventInputEnabled()) { enterWindows(at); hide = YES; }
            } else edgePush = 0;
        } else if (dx > 0 || !windowsReady || visited || localButtons) edgePush = 0;
    }
    pthread_mutex_unlock(&gate);
    return hide ? NULL : e;
}

static void disconnected(void) {
    pthread_mutex_lock(&gate);
    leaveWindows(-1);
    windowsReady = visited = NO;
    [waiting setLength:0];
    pthread_mutex_unlock(&gate);
}

static int16_t number(const uint8_t *at) { return (int16_t)(at[0] << 8 | at[1]); }

// Plays the messages of one record. Returns NO if the record makes no sense.
static BOOL play(Player *p, const uint8_t *d, int length) {
    for (int i = 0; i < length;) {
        int size = messageSize(d[i]);
        if (i + size > length) return NO;
        const uint8_t *v = d + i + 1;
        double now = CFAbsoluteTimeGetCurrent();
        if (p->inside && now - p->lastActivity > 20) {
            static IOPMAssertionID activity;
            IOPMAssertionDeclareUserActivity(CFSTR("evnia-kvm mouse"), kIOPMUserActiveLocal, &activity);
            p->lastActivity = now;
        }
        switch (d[i]) {
            case ' ': break;
            case 'S': pthread_mutex_lock(&gate); windowsReady = YES; pthread_mutex_unlock(&gate); break;
            case 'N': pthread_mutex_lock(&gate); windowsReady = NO; leaveWindows(-1); pthread_mutex_unlock(&gate); break;
            case 'R': pthread_mutex_lock(&gate); leaveWindows((uint16_t)number(v)); pthread_mutex_unlock(&gate); break;
            case 'L': releaseAll(p); visited = NO; break;
            case 'E': {
                pthread_mutex_lock(&gate);
                leaveWindows(-1); // both sides crossed at the same moment: this one gives way
                visited = YES;
                pthread_mutex_unlock(&gate);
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
                    visited = NO;
                    uint8_t back[16] = {'R', y >> 8, y};
                    memset(back + 3, ' ', 13);
                    if (!sendNow(back, 16)) return NO;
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
                if (e) { CGEventSetIntegerValueField(e, kCGEventSourceUserData, MARK); CGEventSetFlags(e, heldModifiers(p)); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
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
    pthread_mutex_lock(&sending);
    live = &link;
    pthread_mutex_unlock(&sending);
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
        pthread_mutex_lock(&gate);
        lastHeard = milliseconds();
        pthread_mutex_unlock(&gate);
        if (!play(&p, data, n)) break;
        double now = CFAbsoluteTimeGetCurrent();
        if (now - lastSent >= 0.4) {
            BOOL allowed = AXIsProcessTrusted();
            if (!allowed) { pthread_mutex_lock(&gate); windowsReady = NO; leaveWindows(-1); pthread_mutex_unlock(&gate); }
            if (!sendNow((const uint8_t *)(allowed ? ".               " : "N               "), 16)) break;
            lastSent = now;
        }
    }
    disconnected();
    pthread_mutex_lock(&sending);
    live = NULL;
    pthread_mutex_unlock(&sending);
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
            glideLeave();
            if (outbox) dispatch_sync(outbox, ^{}); // it may still have to switch Caps Lock back
            int s = active;
            if (s >= 0) { shutdown(s, SHUT_RDWR); usleep(800000); }
            exit(0);
        });
        dispatch_resume(ends[i]);
    }
    outbox = dispatch_queue_create("evnia-mouse", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    waiting = [NSMutableData data];
    // Without this, macOS ignores the mouse for a quarter of a second after the pointer was moved by a program.
    CGEventSourceRef quiet = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    if (quiet) { CGEventSourceSetLocalEventsSuppressionInterval(quiet, 0); CFRelease(quiet); }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGSetLocalEventsSuppressionInterval(0);
#pragma clang diagnostic pop
    CGEventMask mask = 0;
    const CGEventType types[] = {kCGEventMouseMoved, kCGEventLeftMouseDragged, kCGEventRightMouseDragged, kCGEventOtherMouseDragged,
        kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown, kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp, kCGEventScrollWheel};
    for (int i = 0; i < 11; i++) mask |= CGEventMaskBit(types[i]);
    mouseTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, onMouse, NULL);
    if (mouseTap) {
        CFRunLoopSourceRef s = CFMachPortCreateRunLoopSource(NULL, mouseTap, 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), s, kCFRunLoopCommonModes);
        CFRelease(s);
    } else printf("mouse: could not watch the mouse of this Mac\n");
    // If Windows falls silent, the pointer comes back even without another movement.
    static dispatch_source_t check;
    check = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_timer(check, DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(check, ^{
        pthread_mutex_lock(&gate);
        if (remote && silent()) leaveWindows(-1);
        if (remote && IsSecureEventInputEnabled()) { leaveWindows(-1); forgetReleased(); }
        pthread_mutex_unlock(&gate);
    });
    dispatch_resume(check);
    pthread_t t;
    pthread_create(&t, NULL, run, (void *)CFBridgingRetain(keyPath));
    pthread_detach(t);
}
