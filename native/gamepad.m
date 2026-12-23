// Native controller support for the Mac client of Path of Exile 2.
// The library takes the place of libsteam_api.dylib (everything else is re-exported from the real one,
// steam_api_orig/libsteam_api.dylib) and, at load, replaces slots of the game's vtables and sets one hardware breakpoint
// (the input mode read). The game code is not modified.
//
// The game has the controller code but cannot use it on the Mac:
//  * the controller manager is a stub that reports no devices; slots 3..12 of its vtable are replaced here:
//      [7]  update           called every frame, sometimes on worker threads
//      [9]  device list      std::vector<uint32_t> via x8; memory from the game's allocator
//      [10] is connected     bool (self, const uint64_t *handle)
//      [11] controller type  {int32 type; bool valid} in x0; 1 is Xbox
//      [12] state            29 bytes via x8: 28 bytes + [28] "valid"
//  * the input mode is 1 mouse, 2 controller, 4 WASD; the "is supported" check knows only 1 and 4, so the game never
//    switches to the controller itself. The switch is made from its input handler: [0] reaction to a setting
//    change, [10] "switch to controller", [11] "switch to mouse".
//  * the setting read does not recognise "gamepad" and returns mouse; a hardware breakpoint corrects it (mrb_install).
//  * the server learns the input mode from packet 539, sent by the session's listener on a mode change; the player
//    object has its own input mode byte, which selects the format of skill packets.
//
// The game sees the controller only in controller mode: with a controller present it builds extra UI elements on
// worker threads at world entry, a race risk that mouse mode does not need. Exposing the controller, assigning it
// to the player and changing the input mode take one step per frame on the main thread (h_to_pad).
// Field offsets of game objects are OFF_* from sigs_gen.h (read from game code by the generator, see spec.py OFFSETS).
//
// Controller state format:
//   [0] bits ↑ ↓ ← → Start Back L3 R3; [1] bits LB RB A B X Y LT RT (trigger pressed from 30/255);
//   [4] float2 left stick (y up), [12] float2 right stick, [20] float LT, [24] float RT; dead zone 6554/32767.
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/hid/IOHIDLib.h>
#import <GameController/GameController.h>
#include <errno.h>
#include <execinfo.h>
#include <sys/stat.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <mach/mach.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/event.h>
#include <dlfcn.h>
#include <unistd.h>
#include <wchar.h>

// ---------- Addresses: found at load by signature (resolver.h, sigs_gen.h), unslid ----------
#define MGR_SINGLETON RES[SY_MGR_SINGLETON]  // input system singleton; holds the controller manager
#define ALLOC RES[SY_ALLOC]                  // game allocator (tag, size, alignment, 0, 1)
#define GET_MODE RES[SY_GET_MODE]
#define SET_MODE RES[SY_SET_MODE]
#define SETTINGS RES[SY_SETTINGS]            // settings singleton
#define SAVE_PREV RES[SY_SAVE_PREV]          // (settings, previous mode) → last_selected_KBM_input_mode
#define SET_PREF RES[SY_SET_PREF]            // (settings, mode) → user_input_mode
#define HANDLER_VT VTB[VT_HANDLER_VT]        // input handler vtable
#define SETTING_FN RES[SY_SETTING_FN]        // [0] reaction to a setting change
#define TO_PAD_FN RES[SY_TO_PAD_FN]          // [10] switch to controller
#define TO_KB_FN RES[SY_TO_KB_FN]            // [11] switch to mouse
#define PADS RES[SY_PADS]                    // singleton of controller-to-player assignments
#define PAD_OF RES[SY_PAD_OF]                // (singleton, player) → id | 1<<32 if assigned
#define PAD_ASSIGN RES[SY_PAD_ASSIGN]        // (singleton, player, id | 1<<32; 0 unassigns)
#define SESS_LISTENER_VT VTB[VT_SESS_LISTENER_VT]  // session's input mode listener: [0], [1] destructors, [4] notify
#define PLAYER_SET_MODE RES[SY_PLAYER_SET_MODE]    // (player, mode)
#define INGAME_VT VTB[VT_INGAME_VT]          // in-game state vtable; [2] is the update
#define INGAME_UPDATE RES[SY_INGAME_UPDATE]  // update: checks the UI scheme against the setting, then continues
#define SET_UI_SCHEME RES[SY_SET_UI_SCHEME]  // (state, scheme): 0 mouse/keyboard, 1 controller; rebuilds the world UI
#define PLANNER_GET RES[SY_PLANNER_GET]
#define PLANNER_TICK RES[SY_PLANNER_TICK]
#define INGAME_UPDATE_REST RES[SY_INGAME_UPDATE_REST]

static const float DEAD = 6554.0f / 32767.0f;
static const double SETTLE_S = 1.0;  // seconds in the world before the controller is turned on

static intptr_t slide;
#define G(a) ((a) + (uint64_t)slide)

static const char *log_path(void) {
    static char p[1024];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *h = getenv("HOME");
        snprintf(p, sizeof p, "%s/Library/Logs/PoE2Pad", h ? h : "/tmp");
        mkdir(p, 0755);
        strlcat(p, "/gamepad.log", sizeof p);
    });
    return p;
}
static _Atomic bool log_on;  // the "logging" preference, off by default
// The log is one file holding the launches of the last LOG_DAYS days (by date). The first record of a launch follows a
// line with the launch date and time; at load log_trim cuts off everything before the first such line that recent.
enum { LOG_DAYS = 7 };
static char log_head[48];
static _Atomic bool log_headed;
static void log_header(FILE *f) {
    if (!atomic_exchange(&log_headed, true)) fputs(log_head, f);
}
static void log_trim(void) {  // at load, before anything is logged
    time_t now = time(NULL), old = now - LOG_DAYS * 86400;
    struct tm t;
    strftime(log_head, sizeof log_head, "=== %Y-%m-%d %H:%M:%S ===\n", localtime_r(&now, &t));
    char cut[16];
    strftime(cut, sizeof cut, "=== %Y-%m-%d", localtime_r(&old, &t));
    FILE *f = fopen(log_path(), "r");
    if (!f) return;
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    long skipped = 0;
    while ((n = getline(&line, &cap, f)) > 0) {
        if (!strncmp(line, "=== ", 4) && strncmp(line, cut, strlen(cut)) >= 0) break;  // a launch recent enough
        skipped += n;
    }
    if (n <= 0) unlink(log_path());  // nothing recent
    else if (skipped) {
        char tmp[1040], b[16384];
        snprintf(tmp, sizeof tmp, "%s.new", log_path());
        FILE *o = fopen(tmp, "w");
        if (o) {
            fputs(line, o);
            for (size_t k; (k = fread(b, 1, sizeof b, f)) > 0;) fwrite(b, 1, k, o);
            if (!fclose(o)) rename(tmp, log_path());
            else unlink(tmp);
        }
    }
    fclose(f);
    free(line);
}
// Log messages are English and double as translation keys. A word that other languages translate differently by context
// gets an identifier key (core_found) with its English value in lang/en.lproj. Translations come from
// lang/<code>.lproj/Localizable.strings, which build.sh embeds as sections __TEXT,__l10n_<code>; tr_pick() selects one.
typedef struct { int n; struct { const char *key, *val; } p[]; } tr_table;
static tr_table *_Atomic tr_cur, *_Atomic tr_en;  // replaced tables are never freed: another thread may still read one
static const char *tr_find(tr_table *t, const char *key) {
    for (int i = 0; t && i < t->n; i++)
        if (!strcmp(t->p[i].key, key)) return t->p[i].val;
    return NULL;
}
static const char *tr(const char *key) {
    const char *v = tr_find(atomic_load(&tr_cur), key);
    if (!v) v = tr_find(atomic_load(&tr_en), key);
    return v ? v : key;
}
static void say(const char *fmt, ...) {
    if (!atomic_load(&log_on)) return;
    FILE *f = fopen(log_path(), "a");
    if (!f) return;
    log_header(f);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

#include "resolver.h"

// ---------- Crash handling ----------
// The game crashes without a macOS report. Log the signal, fault address, pc, lr and backtrace (game addresses
// unslid, others as module+offset), then pass the signal to the previous handler. Installed on the first frame
// (login screen), after the game has installed its own handlers, so crashes while loading the world are recorded too.
static struct sigaction crash_prev[NSIG];
static void crash_addr(FILE *f, const char *what, uint64_t a) {
    Dl_info di;
    if (exe_mh && dladdr((void *)a, &di) && di.dli_fbase == (void *)exe_mh) fprintf(f, "  %s %llx %s\n", what, a - (uint64_t)slide, tr("(game)"));
    else if (dladdr((void *)a, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/');
        fprintf(f, "  %s %s+0x%llx\n", what, b ? b + 1 : di.dli_fname, a - (uint64_t)di.dli_fbase);
    } else fprintf(f, "  %s %llx\n", what, a);
}
static void crash_handler(int sig, siginfo_t *si, void *ctx) {
    FILE *f = fopen(log_path(), "a");
    if (f) {
        log_header(f);
        fprintf(f, tr("CRASH: signal %d, fault address %p, thread %s"), sig, si ? si->si_addr : NULL, pthread_main_np() ? tr("main") : tr("worker"));
        fputc('\n', f);
        ucontext_t *uc = ctx;
        if (uc && uc->uc_mcontext) {
            crash_addr(f, "pc", arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
            crash_addr(f, "lr", arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
        }
        void *bt[48];
        int n = backtrace(bt, 48);
        for (int i = 0; i < n; i++) crash_addr(f, "#", (uint64_t)bt[i]);
        fclose(f);
    }
    struct sigaction *p = &crash_prev[sig];
    if ((p->sa_flags & SA_SIGINFO) && p->sa_sigaction) { p->sa_sigaction(sig, si, ctx); return; }
    if (!(p->sa_flags & SA_SIGINFO) && p->sa_handler != SIG_DFL && p->sa_handler != SIG_IGN) { p->sa_handler(sig); return; }
    sigaction(sig, p, NULL);  // default action: the faulting instruction reruns without this handler
}
static void crash_hook_once(void) {
    static bool done;
    if (done) return;
    done = true;
    const int sigs[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP, SIGABRT};
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = crash_handler;
        sa.sa_flags = SA_SIGINFO;
        sigemptyset(&sa.sa_mask);
        sigaction(sigs[i], &sa, &crash_prev[sigs[i]]);
    }
}

// ---------- Controllers (GameController, main queue) ----------
// Every connected controller is a device of the manager with its own id (slot + 1), state and button icon type. The
// game assigns devices to its two players (PADS): player 0 is assigned by the library when the controller mode turns
// on; player 1 by the game itself when a button is pressed on another controller in character selection (local co-op).
#define PAD_MAX 4
typedef struct {
    void *gc;          // GCController (unretained, compared only); NULL for the HID fallback
    uint8_t snap[28];  // last state in the engine format
    int type;          // button icons: 1 Xbox, 2 PlayStation
    double last;       // time of the last input, to pick player 0's controller
    bool live;
    bool steam;        // the HID fallback reading Steam's virtual gamepad
    // Disconnected, but still player 0's while another controller is there to move player 0 to: shown to the game with no
    // input until the step has moved player 0. In the world the game logs out as soon as a player's controller is missing
    // (auto_logout_on_controller_disconnect), before the library's step in the same frame could react. With no other
    // controller it is not held: the game logs out with that setting on; with it off, it switches to the mouse, or in
    // local co-op shows its waiting prompt.
    bool held;
    char name[64];
} pad_t;
static pad_t pad[PAD_MAX];  // guarded by lock; changed on the main queue only
static _Atomic uint32_t p0_dev, p1_dev;  // players' controllers as of the last step (main thread)
// One player moves to another controller (switch_controller): player 0 gets it in the step (set on the main thread).
static _Atomic uint32_t switch_to;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool present;      // at least one controller is connected
static _Atomic bool exposed;      // the game sees the controllers (set on the main thread)
static _Atomic bool gc_pro;          // GameController reports a Pro Controller
static _Atomic bool hid_present;     // the Pro Controller's HID device is present (fallback)
static _Atomic bool steam_present;   // Steam's virtual gamepad is present (fallback)

static float axis(float v) { return (v > DEAD || v < -DEAD) ? (v > 1 ? 1 : v < -1 ? -1 : v) : 0; }

static void convert(GCExtendedGamepad *g, uint8_t out[28]) {
    memset(out, 0, 28);
    bool nintendo = [g.controller.productCategory containsString:@"Switch"];  // Nintendo labels have A/B and X/Y swapped; map by position
    GCControllerButtonInput *a = nintendo ? g.buttonB : g.buttonA, *b = nintendo ? g.buttonA : g.buttonB;
    GCControllerButtonInput *x = nintendo ? g.buttonY : g.buttonX, *y = nintendo ? g.buttonX : g.buttonY;
    uint8_t b0 = 0, b1 = 0;
    if (g.dpad.up.pressed) b0 |= 1;
    if (g.dpad.down.pressed) b0 |= 2;
    if (g.dpad.left.pressed) b0 |= 4;
    if (g.dpad.right.pressed) b0 |= 8;
    if (g.buttonMenu.pressed) b0 |= 0x10;
    // The touchpad press of a DualSense or DualShock 4 is Back too, as Create is: on PlayStation the game has View there.
    GCControllerButtonInput *touch = [g isKindOfClass:GCDualSenseGamepad.class] ? ((GCDualSenseGamepad *)g).touchpadButton
                                   : [g isKindOfClass:GCDualShockGamepad.class] ? ((GCDualShockGamepad *)g).touchpadButton : nil;
    if (g.buttonOptions.pressed || touch.pressed) b0 |= 0x20;
    if (g.leftThumbstickButton.pressed) b0 |= 0x40;
    if (g.rightThumbstickButton.pressed) b0 |= 0x80;
    if (g.leftShoulder.pressed) b1 |= 1;
    if (g.rightShoulder.pressed) b1 |= 2;
    if (a.pressed) b1 |= 4;
    if (b.pressed) b1 |= 8;
    if (x.pressed) b1 |= 0x10;
    if (y.pressed) b1 |= 0x20;
    float lt = g.leftTrigger.value, rt = g.rightTrigger.value;
    if (lt >= 30.0f / 255) b1 |= 0x40;
    if (rt >= 30.0f / 255) b1 |= 0x80;
    out[0] = b0;
    out[1] = b1;
    float f[6] = {axis(g.leftThumbstick.xAxis.value), axis(g.leftThumbstick.yAxis.value),
                  axis(g.rightThumbstick.xAxis.value), axis(g.rightThumbstick.yAxis.value), lt, rt};
    memcpy(out + 4, f, sizeof f);
}

static bool any_input(const uint8_t s[28]) {
    float f[4];
    memcpy(f, s + 4, sizeof f);
    return s[0] || s[1] || fabsf(f[0]) > 0.5f || fabsf(f[1]) > 0.5f || fabsf(f[2]) > 0.5f || fabsf(f[3]) > 0.5f;
}
static void store(void *gc, const uint8_t s[28]) {  // the state of the controller gc (NULL: the HID fallback)
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++) {
        if (!pad[i].live || pad[i].held || pad[i].steam || pad[i].gc != gc) continue;
        memcpy(pad[i].snap, s, 28);
        if (any_input(s)) pad[i].last = CFAbsoluteTimeGetCurrent();
    }
    os_unfair_lock_unlock(&lock);
}
static void refresh(GCExtendedGamepad *g) {
    uint8_t s[28];
    convert(g, s);
    store((__bridge void *)g.controller, s);
}

// Brings the slots in line with the connected controllers: a controller keeps its slot (and id) while connected,
// a new one takes the lowest free slot. The HID fallback is used while GameController does not report a Pro Controller
// (after a Bluetooth reconnect it sometimes never does, also with another controller connected).
static double pro_gone_at;  // when GameController last reported a Pro Controller gone
// The model of the controller that last had each slot. A reconnected controller gets its slot (id) back, so the players
// keep their controllers when several are switched off and on in another order. shortcut: two controllers of the same
// model are told apart by nothing here, so theirs may swap; a serial number from IOKit would tell them apart.
static char slot_model[PAD_MAX][48];
static int free_slot(const char *model) {  // under lock: the controller's previous slot if free, else a never used one
    for (int i = 0; i < PAD_MAX; i++) if (!pad[i].live && !strcmp(slot_model[i], model)) return i;
    for (int i = 0; i < PAD_MAX; i++) if (!pad[i].live && !slot_model[i][0]) { strlcpy(slot_model[i], model, sizeof slot_model[i]); return i; }
    for (int i = 0; i < PAD_MAX; i++) if (!pad[i].live) { strlcpy(slot_model[i], model, sizeof slot_model[i]); return i; }
    return -1;
}
static void rescan(void) {
    NSMutableArray<GCController *> *now = [NSMutableArray array];
    bool pro = false;
    for (GCController *c in GCController.controllers) {
        if (!c.extendedGamepad || now.count == PAD_MAX) continue;
        [now addObject:c];
        pro |= [c.productCategory containsString:@"Pro Controller"];
    }
    bool hid = !pro && now.count < PAD_MAX && atomic_load(&hid_present);
    // Steam's virtual gamepad mirrors a physical controller, so it is used only when nothing else reports one.
    bool steam = !hid && !now.count && atomic_load(&steam_present);
    atomic_store(&gc_pro, pro);
    pad_t gone[PAD_MAX];
    int ngone = 0;
    NSMutableArray<GCController *> *added = [NSMutableArray array];
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++) {
        if (!pad[i].live || pad[i].held) continue;
        bool keep = !pad[i].gc && (pad[i].steam ? steam : hid);
        for (GCController *c in now) keep |= pad[i].gc == (__bridge void *)c;  // raw pointers: the old object may be freed
        if (keep) continue;
        gone[ngone++] = pad[i];
        if (pad[i].gc && strstr(pad[i].name, "Pro Controller")) pro_gone_at = CFAbsoluteTimeGetCurrent();
        if ((uint32_t)i + 1 == atomic_load(&p0_dev)) { pad[i].held = true; pad[i].gc = NULL; memset(pad[i].snap, 0, sizeof pad[i].snap); }
        else memset(&pad[i], 0, sizeof pad[i]);
    }
    for (GCController *c in now) {
        bool known = false;
        for (int i = 0; i < PAD_MAX; i++) known |= pad[i].live && pad[i].gc == (__bridge void *)c;
        if (known) continue;
        NSString *pc = c.productCategory ?: @"";
        int i = free_slot(pc.UTF8String);
        if (i < 0) continue;
        pad[i] = (pad_t){.gc = (__bridge void *)c, .live = true,
                         .type = ([pc containsString:@"DualSense"] || [pc containsString:@"DualShock"]) ? 2 : 1};
        snprintf(pad[i].name, sizeof pad[i].name, "%s (%s)", c.vendorName.UTF8String ?: "?", pc.UTF8String);
        [added addObject:c];
    }
    // Switching a Pro Controller off, GameController reports it gone before its HID device is: no fallback for 2 s, then
    // check again, otherwise the fallback picks up the controller being switched off.
    bool recheck = hid && CFAbsoluteTimeGetCurrent() - pro_gone_at < 2;
    if (recheck) hid = false;
    bool hid_new = false;
    if (hid) {
        bool known = false;
        for (int i = 0; i < PAD_MAX; i++) known |= pad[i].live && !pad[i].held && !pad[i].gc;
        int i = known ? -1 : free_slot("Switch Pro Controller");  // the model name GameController gives it
        if (i >= 0) {
            pad[i] = (pad_t){.live = true, .type = 1};
            snprintf(pad[i].name, sizeof pad[i].name, "Pro Controller (HID)");
            hid_new = true;
        }
    }
    bool steam_new = false;
    if (steam) {
        bool known = false;
        for (int i = 0; i < PAD_MAX; i++) known |= pad[i].live && !pad[i].held && pad[i].steam;
        int i = known ? -1 : free_slot("Steam Virtual Gamepad");
        if (i >= 0) {
            pad[i] = (pad_t){.live = true, .type = 1, .steam = true};
            snprintf(pad[i].name, sizeof pad[i].name, "Steam Virtual Gamepad (HID)");
            steam_new = true;
        }
    }
    for (int i = 0; i < PAD_MAX; i++) {  // a held controller needs another one for player 0 (not player 1's)
        if (!pad[i].held) continue;
        bool other = false;
        for (int j = 0; j < PAD_MAX; j++) other |= pad[j].live && !pad[j].held && (uint32_t)j + 1 != atomic_load(&p1_dev);
        if (!other) memset(&pad[i], 0, sizeof pad[i]);
    }
    bool any = false;
    for (int i = 0; i < PAD_MAX; i++) any |= pad[i].live && !pad[i].held;
    os_unfair_lock_unlock(&lock);
    atomic_store(&present, any);
    if (recheck) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ rescan(); });
    for (int k = 0; k < ngone; k++) say(tr("controller disconnected: %s"), gone[k].name);
    for (GCController *c in added) {
        say(tr("controller: %s (%s)"), c.vendorName.UTF8String ?: "?", c.productCategory.UTF8String ?: "?");
        c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *gp, GCControllerElement *e) { refresh(gp); };
        refresh(c.extendedGamepad);
    }
    if (hid_new) say(tr("controller found via HID (GameController does not report it)"));
    if (steam_new) say(tr("using Steam's virtual gamepad (no controller reported by GameController)"));
    if (!any) say(tr("no controller found"));
}

// ---------- Controller: HID fallback ----------
// After sleep the controller reconnects over Bluetooth and GameController sometimes never reports it. While it does
// not, the Pro Controller's full 0x30 reports are parsed here. Main thread only.
static uint8_t hid_buf[128];
static void hid_report(void *ctx, IOReturn res, void *sender, IOHIDReportType type, uint32_t id, uint8_t *rep, CFIndex len) {
    if (atomic_load(&gc_pro) || id != 0x30 || len < 12) return;
    uint8_t rb = rep[3], sb = rep[4], lb = rep[5], b0 = 0, b1 = 0;  // right buttons, shared, left
    if (lb & 0x02) b0 |= 1;     // up
    if (lb & 0x01) b0 |= 2;     // down
    if (lb & 0x08) b0 |= 4;     // left
    if (lb & 0x04) b0 |= 8;     // right
    if (sb & 0x02) b0 |= 0x10;  // Plus
    if (sb & 0x01) b0 |= 0x20;  // Minus
    if (sb & 0x08) b0 |= 0x40;  // L3
    if (sb & 0x04) b0 |= 0x80;  // R3
    if (lb & 0x40) b1 |= 1;     // L
    if (rb & 0x40) b1 |= 2;     // R
    // By position, as on Xbox: bottom is A, right is B, left is X, top is Y (Nintendo labels differ).
    if (rb & 0x04) b1 |= 4;     // bottom (Nintendo B) → A
    if (rb & 0x08) b1 |= 8;     // right (Nintendo A) → B
    if (rb & 0x01) b1 |= 0x10;  // left (Nintendo Y) → X
    if (rb & 0x02) b1 |= 0x20;  // top (Nintendo X) → Y
    float lt = (lb & 0x80) ? 1.0f : 0.0f, rt = (rb & 0x80) ? 1.0f : 0.0f;  // ZL and ZR are digital
    if (lt > 0) b1 |= 0x40;
    if (rt > 0) b1 |= 0x80;
    int lx = rep[6] | ((rep[7] & 0x0F) << 8), ly = (rep[7] >> 4) | (rep[8] << 4);
    int rx = rep[9] | ((rep[10] & 0x0F) << 8), ry = (rep[10] >> 4) | (rep[11] << 4);
    uint8_t out[28];
    memset(out, 0, sizeof out);
    out[0] = b0;
    out[1] = b1;
    float f[6] = {axis((lx - 2048) / 1500.0f), axis((ly - 2048) / 1500.0f), axis((rx - 2048) / 1500.0f), axis((ry - 2048) / 1500.0f), lt, rt};
    memcpy(out + 4, f, sizeof f);
    store(NULL, out);
}
static void hid_attached(void *ctx, IOReturn res, void *sender, IOHIDDeviceRef dev) {
    IOReturn o = IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone);
    IOHIDDeviceRegisterInputReportCallback(dev, hid_buf, sizeof hid_buf, hid_report, NULL);
    atomic_store(&hid_present, true);
    say(tr("HID: controller connected (open 0x%x)"), o);
    rescan();
}
static void hid_removed(void *ctx, IOReturn res, void *sender, IOHIDDeviceRef dev) {
    atomic_store(&hid_present, false);
    say(tr("HID: controller disconnected"));
    rescan();
}
static void hid_start(void) {
    IOHIDManagerRef m = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    IOHIDManagerSetDeviceMatching(m, (__bridge CFDictionaryRef)@{@(kIOHIDVendorIDKey): @0x057E, @(kIOHIDProductIDKey): @0x2009});
    IOHIDManagerRegisterDeviceMatchingCallback(m, hid_attached, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(m, hid_removed, NULL);
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    IOReturn r = IOHIDManagerOpen(m, kIOHIDOptionsTypeNone);
    if (r != kIOReturnSuccess) say(tr("HID: manager did not open (0x%x), fallback unavailable"), r);
}

static bool read_snap(uint32_t id, uint8_t out[28]) {  // false if there is no such controller
    os_unfair_lock_lock(&lock);
    bool ok = id >= 1 && id <= PAD_MAX && pad[id - 1].live;
    if (ok) memcpy(out, pad[id - 1].snap, 28);
    os_unfair_lock_unlock(&lock);
    return ok;
}
static uint8_t snap_b0_any(void) {  // byte 0 of the state (D-pad, Start, Back, L3, R3) of all controllers combined
    uint8_t b = 0;
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++) if (pad[i].live) b |= pad[i].snap[0];
    os_unfair_lock_unlock(&lock);
    return b;
}

// ---------- Controller: Steam virtual gamepad fallback ----------
// Some controllers (for example a GameSir T4n Lite on its 2.4 GHz receiver, which appears as a wired Xbox 360 pad)
// are not reported by GameController. With Steam Input enabled, Steam reads them and publishes a virtual Xbox 360
// gamepad; its XInput-style reports are parsed here. Only the virtual device is matched, never a physical one.
static uint8_t steam_buf[64];
static void steam_report(void *ctx, IOReturn res, void *sender, IOHIDReportType type, uint32_t id, uint8_t *rep, CFIndex len) {
    if (len < 14 || rep[0] != 0x00 || rep[1] != 0x14) return;
    uint8_t out[28], b1 = rep[3] & 0x03;  // LB, RB
    memset(out, 0, sizeof out);
    out[0] = rep[2];                      // D-pad, Start, Back, L3, R3: same bits as the engine
    b1 |= (rep[3] & 0xF0) >> 2;           // A, B, X, Y
    float lt = rep[4] / 255.0f, rt = rep[5] / 255.0f;
    if (rep[4] >= 30) b1 |= 0x40;
    if (rep[5] >= 30) b1 |= 0x80;
    out[1] = b1;
    float f[6] = {0, 0, 0, 0, lt, rt};
    for (int k = 0; k < 4; k++) f[k] = axis((int16_t)(rep[6 + 2 * k] | rep[7 + 2 * k] << 8) / 32767.0f);
    f[1] = -f[1];  // the virtual device reports down as positive, the game expects up
    f[3] = -f[3];
    memcpy(out + 4, f, sizeof f);
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++) {
        if (!pad[i].live || pad[i].held || !pad[i].steam) continue;
        memcpy(pad[i].snap, out, 28);
        if (any_input(out)) pad[i].last = CFAbsoluteTimeGetCurrent();
    }
    os_unfair_lock_unlock(&lock);
}
static void steam_attached(void *ctx, IOReturn res, void *sender, IOHIDDeviceRef dev) {
    IOReturn o = IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone);
    IOHIDDeviceRegisterInputReportCallback(dev, steam_buf, sizeof steam_buf, steam_report, NULL);
    atomic_store(&steam_present, true);
    say(tr("Steam virtual gamepad connected (open 0x%x)"), o);
    rescan();
}
static void steam_removed(void *ctx, IOReturn res, void *sender, IOHIDDeviceRef dev) {
    atomic_store(&steam_present, false);
    say(tr("Steam virtual gamepad disconnected"));
    rescan();
}
static void steam_start(void) {
    IOHIDManagerRef m = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    IOHIDManagerSetDeviceMatching(m, (__bridge CFDictionaryRef)@{@(kIOHIDVendorIDKey): @0x045E,
        @(kIOHIDProductIDKey): @0x028E, @(kIOHIDTransportKey): @"Virtual"});
    IOHIDManagerRegisterDeviceMatchingCallback(m, steam_attached, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(m, steam_removed, NULL);
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    IOReturn r = IOHIDManagerOpen(m, kIOHIDOptionsTypeNone);
    if (r != kIOReturnSuccess) say(tr("HID: manager did not open (0x%x), fallback unavailable"), r);
}

// ---------- Controller mode ----------
// PoE2Pad sets the mode at game start (startGamepad in the local.poe2pad domain). After that only the game options
// change it (h_setting). The selected mode is written to gamepadMode for the app to show.
static _Atomic bool pad_mode = true;

static void write_pref(bool on) {
    CFPreferencesSetAppValue(CFSTR("gamepadMode"), on ? kCFBooleanTrue : kCFBooleanFalse, CFSTR("local.poe2pad"));
    CFPreferencesAppSynchronize(CFSTR("local.poe2pad"));
}

static char *cf_utf8(CFStringRef s) {
    CFIndex n = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    char *b = malloc((size_t)n);
    if (b && !CFStringGetCString(s, b, n, kCFStringEncodingUTF8)) { free(b); b = NULL; }
    return b;
}
static const uint8_t *tr_section(const char *code, unsigned long *size) {
    char sect[17];
    Dl_info di;
    if (snprintf(sect, sizeof sect, "__l10n_%s", code) >= (int)sizeof sect || !dladdr((void *)tr, &di)) return NULL;
    return getsectiondata((const struct mach_header_64 *)di.dli_fbase, "__TEXT", sect, size);
}
static tr_table *tr_load(const char *code) {
    tr_table *t = NULL;
    unsigned long size = 0;
    const uint8_t *d = tr_section(code, &size);
    CFDataRef data = d ? CFDataCreateWithBytesNoCopy(NULL, d, (CFIndex)size, kCFAllocatorNull) : NULL;
    CFPropertyListRef pl = data ? CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
    if (pl && CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
        CFIndex n = CFDictionaryGetCount(pl);
        const void **k = calloc((size_t)n, sizeof *k), **v = calloc((size_t)n, sizeof *v);
        t = calloc(1, sizeof *t + (size_t)n * sizeof t->p[0]);
        CFDictionaryGetKeysAndValues(pl, k, v);
        for (CFIndex i = 0; i < n; i++) {
            if (CFGetTypeID(k[i]) != CFStringGetTypeID() || CFGetTypeID(v[i]) != CFStringGetTypeID()) continue;
            char *ks = cf_utf8(k[i]), *vs = cf_utf8(v[i]);
            if (ks && vs) { t->p[t->n].key = ks; t->p[t->n].val = vs; t->n++; }
        }
        free(k); free(v);
    }
    if (pl) CFRelease(pl);
    if (data) CFRelease(data);
    return t;
}
static void tr_use(const char *code) {
    static char cur[16] = "en";
    static bool en_loaded;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    if (!en_loaded) { en_loaded = true; atomic_store(&tr_en, tr_load("en")); }
    if (strcmp(code, cur)) {
        strlcpy(cur, code, sizeof cur);
        atomic_store(&tr_cur, strcmp(code, "en") ? tr_load(code) : NULL);
    }
    os_unfair_lock_unlock(&lock);
}
// Same choice as the app: the "language" setting, otherwise the first system language that has a translation
// (English is the source language).
static void tr_pick(void) {
    char code[16] = "en";
    CFPropertyListRef lang = CFPreferencesCopyAppValue(CFSTR("language"), CFSTR("local.poe2pad"));
    if (lang && CFGetTypeID(lang) == CFStringGetTypeID())
        CFStringGetCString((CFStringRef)lang, code, sizeof code, kCFStringEncodingUTF8);
    else {
        CFArrayRef pl = CFLocaleCopyPreferredLanguages();
        for (CFIndex i = 0; pl && i < CFArrayGetCount(pl); i++) {
            char c[16];
            unsigned long sz;
            if (!CFStringGetCString(CFArrayGetValueAtIndex(pl, i), c, sizeof c, kCFStringEncodingUTF8)) continue;
            if (!strncmp(c, "en", 2)) break;
            // drop subtags from the end: zh-Hant-TW → zh-Hant → zh
            bool hit = false;
            for (char *dash; !(hit = tr_section(c, &sz) != NULL) && (dash = strrchr(c, '-'));) *dash = 0;
            if (hit) { strlcpy(code, c, sizeof code); break; }
        }
        if (pl) CFRelease(pl);
    }
    if (lang) CFRelease(lang);
    tr_use(code);
}

static _Atomic int glyph_pref;  // manually chosen button icon type (0: from the controller)
static _Atomic long swap_req;   // the app's "swapPlayers" counter: a change asks to swap the players' controllers
// The cursor in controller mode (the app's "cursorMode"): hidden; hidden after CURSOR_IDLE seconds without mouse
// events; shown. Unless it is hidden, mouse and trackpad events reach the game.
enum { CURSOR_HIDE, CURSOR_IDLE_HIDE, CURSOR_SHOW };
#define CURSOR_IDLE 5.0  // long enough to read a tooltip under a still cursor
static _Atomic int cursor_pref;
static long pref_long(CFStringRef key) {  // a number preference, 0 when missing
    CFPropertyListRef p = CFPreferencesCopyAppValue(key, CFSTR("local.poe2pad"));
    long v = 0;
    if (p && CFGetTypeID(p) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)p, kCFNumberLongType, &v);
    if (p) CFRelease(p);
    return v;
}
static void read_pref(void) {
    CFPreferencesAppSynchronize(CFSTR("local.poe2pad"));
    tr_pick();
    CFPropertyListRef lg = CFPreferencesCopyAppValue(CFSTR("logging"), CFSTR("local.poe2pad"));
    atomic_store(&log_on, lg && CFGetTypeID(lg) == CFBooleanGetTypeID() ? CFBooleanGetValue((CFBooleanRef)lg) : false);
    if (lg) CFRelease(lg);
    long gv = pref_long(CFSTR("glyphType"));  // 0 auto, 1 Xbox, 2 PlayStation
    atomic_store(&glyph_pref, gv == 1 || gv == 2 ? (int)gv : 0);
    atomic_store(&swap_req, pref_long(CFSTR("swapPlayers")));
    long cv = pref_long(CFSTR("cursorMode"));
    atomic_store(&cursor_pref, cv == CURSOR_IDLE_HIDE || cv == CURSOR_SHOW ? (int)cv : CURSOR_HIDE);
    static bool started;  // the first call is from the library constructor, before other threads exist
    if (!started) {
        started = true;
        CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("startGamepad"), CFSTR("local.poe2pad"));
        if (!v) v = CFPreferencesCopyAppValue(CFSTR("gamepadMode"), CFSTR("local.poe2pad"));  // preference of earlier versions
        bool on = v && CFGetTypeID(v) == CFBooleanGetTypeID() ? CFBooleanGetValue((CFBooleanRef)v) : true;
        if (v) CFRelease(v);
        atomic_store(&pad_mode, on);
        write_pref(on);
        say(tr("mode at game start: %s"), on ? tr("controller") : tr("mouse"));
    }
}

// ---------- Manager methods (called from any thread: library data only) ----------
typedef struct { uint32_t *b, *e, *c; } vec_t;                // 24 bytes: returned via x8
typedef struct { uint8_t d[29]; } state_t;                    // 29 bytes: returned via x8
typedef struct { int32_t type; uint8_t ok, pad[3]; } caps_t;  // 8 bytes: returned in x0
typedef void *(*alloc_t)(int tag, uint64_t size, uint64_t align, int a4, int a5);

static bool visible(void) { return atomic_load(&exposed) && atomic_load(&present); }
static bool live_id(uint32_t id) {  // a connected controller (not a held one)
    os_unfair_lock_lock(&lock);
    bool ok = id >= 1 && id <= PAD_MAX && pad[id - 1].live && !pad[id - 1].held;
    os_unfair_lock_unlock(&lock);
    return ok;
}
static unsigned live_mask(void) {  // connected controllers, bit id - 1
    unsigned m = 0;
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++) if (pad[i].live) m |= 1u << i;
    os_unfair_lock_unlock(&lock);
    return m;
}
// The controllers the game sees (bit id - 1), set on the main thread every frame (update_shown): the players'
// controllers, and in character selection another one while a button on it is pressed: that press makes the game
// assign it to the second player.
static _Atomic unsigned shown;
static bool is_ours(const uint32_t *id) {
    return id && visible() && *id >= 1 && *id <= PAD_MAX && (atomic_load(&shown) & live_mask() & (1u << (*id - 1)));
}

static void m_nop(void *self) {}

static void m_update(void *self) {
    // May run on a worker thread: no game objects here.
    static _Atomic long frames;
    if (atomic_fetch_add(&frames, 1) % 60 == 0) read_pref();
}

static vec_t m_devices(void *self) {
    vec_t v = {0, 0, 0};
    // The options tab enables the "Controller" item only if the manager reports a device. That request gets the
    // controller whenever one is physically connected, even while it is hidden from the game (mouse mode). The
    // request tail-calls here, so the return address is inside the options code.
    bool for_options = atomic_load(&present) && site_is(SITE_OPT_PADS_SITE, (uint64_t)__builtin_return_address(0));
    if (!visible() && !for_options) return v;
    uint32_t ids[PAD_MAX];
    int n = 0;
    unsigned m = live_mask() & (visible() ? atomic_load(&shown) : ~0u);
    for (int i = 0; i < PAD_MAX; i++) if (m & (1u << i)) ids[n++] = (uint32_t)i + 1;
    if (!n) return v;
    uint32_t *p = ((alloc_t)G(ALLOC))(108, sizeof(uint32_t) * (uint64_t)n, 16, 0, 1);  // freed by the game
    if (!p) return v;
    memcpy(p, ids, sizeof(uint32_t) * (size_t)n);
    v.b = p;
    v.e = v.c = p + n;
    return v;
}

static bool m_connected(void *self, const uint32_t *id) { return is_ours(id); }

static caps_t m_caps(void *self, const uint32_t *id) {
    caps_t c = {0, 0, {0}};
    if (is_ours(id)) {
        os_unfair_lock_lock(&lock);
        c.type = pad[*id - 1].type;
        os_unfair_lock_unlock(&lock);
        c.ok = 1;
        if (atomic_load(&glyph_pref)) c.type = atomic_load(&glyph_pref);
    }
    return c;
}

static state_t m_state(void *self, const uint32_t *id) {
    state_t s;
    memset(&s, 0, sizeof s);
    if (!is_ours(id) || !read_snap(*id, s.d)) return s;
    s.d[28] = 1;
    return s;
}

// ---------- Actions on the game (main thread only, from the input handler) ----------
// Notifies the manager's listeners the way the game does: list[0] is the dispatch context (re-entrancy), list[1]
// the record buffer; each record has a "size" method and a "notify" method.
static void dispatch(uint64_t *list, uint32_t id) {
    struct { uint64_t *list; uint64_t *cur; uint64_t saved; } ctx = {list, (uint64_t *)list[1], list[0]};
    list[0] = (uint64_t)&ctx;
    uint64_t *e = ctx.cur;
    while (*e) {
        uint64_t vt = *e;
        int64_t size = ((int64_t (*)(void *))(*(uint64_t *)(vt + OFF_LISTENER_SIZE)))(e);
        ctx.cur = (uint64_t *)((char *)e + size);
        ((void (*)(void *, uint32_t))(*(uint64_t *)(vt + OFF_LISTENER_CALL)))(e, id);
        e = ctx.cur;
        if (!e) return;  // the list was destroyed during the dispatch: nothing to restore
    }
    ctx.list[0] = ctx.saved;
}

static uint8_t *manager(void) { return *(uint8_t **)((uint8_t *)((void *(*)(void))G(MGR_SINGLETON))() + OFF_INPUT_MANAGER); }
static uint64_t get_mode(void) { return ((uint8_t (*)(void))G(GET_MODE))(); }

static bool switching;  // the library's own write is in progress: h_setting ignores it
static bool game_running;  // the main loop is running: setting changes during game load are not the player's choice
static int setting_mode(const wchar_t *key);  // input mode as stored in the game setting
static _Atomic int input_setting;  // last setting_mode(L"user_input_mode")
static int accept_kb;  // last_selected_KBM before the options panel's accept; cleared every frame
static void set_mode(uint64_t from, uint64_t to) {
    switching = true;
    void *cfg = ((void *(*)(void))G(SETTINGS))();
    // A switch not made from the game options writes the setting, as the game's own handlers do. If the setting
    // already holds this mode, nothing is written: the options panel would see a difference from its snapshot.
    if (setting_mode(L"user_input_mode") != (int)to) {
        ((void (*)(void *, uint64_t))G(SAVE_PREV))(cfg, from);
        ((void (*)(void *, uint64_t))G(SET_PREF))(cfg, to);
    }
    ((void (*)(uint64_t))G(SET_MODE))(to);
    switching = false;
    say(tr("input mode: %llu → %llu"), from, to);
}

static void *pads(void) { return ((void *(*)(void))G(PADS))(); }
static uint32_t p0_id(void) {  // id of the library's controller assigned to player 0, even if disconnected; 0: none
    uint64_t h = ((uint64_t (*)(void *, uint64_t))G(PAD_OF))(pads(), 0);
    uint32_t id = (uint32_t)h;
    return (h & 0xFF00000000ULL) && id >= 1 && id <= PAD_MAX ? id : 0;
}
static uint32_t p1_id(void) {  // id of the library's controller assigned to player 1 (local co-op); 0: none
    uint64_t h = ((uint64_t (*)(void *, uint64_t))G(PAD_OF))(pads(), 1);
    uint32_t id = (uint32_t)h;
    return (h & 0xFF00000000ULL) && id >= 1 && id <= PAD_MAX ? id : 0;
}
// Player 0's controller: the one used last (in the player's hands), otherwise the first one; never player 1's
// (local co-op): when player 0's controller is disconnected, player 0 waits for it. 0: none.
static uint32_t p0_candidate(void) {
    uint32_t p1 = p1_id(), id = 0;
    double best = -1;
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++)
        if (pad[i].live && !pad[i].held && (uint32_t)i + 1 != p1 && pad[i].last > best) { best = pad[i].last; id = (uint32_t)i + 1; }
    os_unfair_lock_unlock(&lock);
    return id;
}
static void assign_id(uint32_t id) {  // player 0 gets controller id (0: none)
    atomic_store(&p0_dev, id);  // at once: rescan holds player 0's controller by it when it is disconnected
    ((bool (*)(void *, uint64_t, uint64_t))G(PAD_ASSIGN))(pads(), 0, id ? id | (1ULL << 32) : 0);
    say(id ? tr("controller assigned to the player") : tr("controller unassigned from the player"));
}
static void assign(bool on) {
    uint32_t id = on ? p0_candidate() : 0;
    if (on && !id) return;
    assign_id(id);
}
// See shown. Player 0's controller is shown before it is assigned, as the game expects (connected, then assigned).
static void update_shown(bool select) {
    unsigned live = live_mask(), m = 0;
    if (select) {  // controllers with a button pressed: the second player joining
        os_unfair_lock_lock(&lock);
        for (int i = 0; i < PAD_MAX; i++) if (pad[i].live && !pad[i].held && any_input(pad[i].snap)) m |= 1u << i;
        os_unfair_lock_unlock(&lock);
    }
    uint32_t p0 = p0_id(), p1 = p1_id();
    atomic_store(&p0_dev, p0);
    atomic_store(&p1_dev, p1);
    static uint32_t last_p1;
    if (!p1 != !last_p1) say(p1 ? tr("local co-op: second player joined") : tr("local co-op: second player left"));
    last_p1 = p1;
    if (p0) m |= 1u << (p0 - 1);  // also while held
    if (!live_id(p0)) { uint32_t c = p0_candidate(); if (c) m |= 1u << (c - 1); }
    if (switch_to) m |= 1u << (switch_to - 1);  // shown before player 0 gets it
    if (p1) m |= 1u << (p1 - 1);
    atomic_store(&shown, m & live);
}
// For the app: the model of each player's controller, one per line, in ~/Library/Application Support/PoE2Pad/players, to
// label the menu rows. Done by a thread of the library's own, not in a game frame; the main thread only stores the
// players' controller ids (p0_dev, p1_dev).
static char players_dir[PATH_MAX], players_path[PATH_MAX], players_tmp[PATH_MAX];
static void *players_thread(void *arg) {
    char last[2][48] = {"\x01", ""};  // differs from any real value: the first check writes
    for (;;) {
        sleep(1);
        char m[2][48] = {"", ""};
        uint32_t ids[2] = {atomic_load(&p0_dev), atomic_load(&p1_dev)};
        os_unfair_lock_lock(&lock);
        for (int k = 0; k < 2; k++)
            if (ids[k] >= 1 && ids[k] <= PAD_MAX && pad[ids[k] - 1].live) strlcpy(m[k], slot_model[ids[k] - 1], sizeof m[k]);
        os_unfair_lock_unlock(&lock);
        if (!memcmp(m, last, sizeof m)) continue;
        memcpy(last, m, sizeof m);
        mkdir(players_dir, 0755);
        FILE *f = fopen(players_tmp, "w");
        if (f) { fprintf(f, "%s\n%s\n", m[0], m[1]); fclose(f); rename(players_tmp, players_path); }
    }
    return NULL;
}
static bool players_paths(void) {  // from the library constructor
    const char *home = getenv("HOME");
    if (!home) return false;
    snprintf(players_dir, sizeof players_dir, "%s/Library/Application Support/PoE2Pad", home);
    snprintf(players_path, sizeof players_path, "%s/players", players_dir);
    snprintf(players_tmp, sizeof players_tmp, "%s/.players.new", players_dir);
    return true;
}
static void players_start(void) {
    if (!players_paths()) return;
    pthread_t t;
    if (!pthread_create(&t, NULL, players_thread, NULL)) pthread_detach(t);
}
// For the app, in ~/Library/Application Support/PoE2Pad/loaded: this game's pid and whether the hooks are installed (1 or
// 0). The library file in a game copy can be PoE2Pad's while the running game has the original one loaded.
static void mark_loaded(bool hooked) {
    if (!players_paths()) return;
    char path[PATH_MAX], tmp[PATH_MAX];
    snprintf(path, sizeof path, "%s/loaded", players_dir);
    snprintf(tmp, sizeof tmp, "%s/.loaded.new", players_dir);
    mkdir(players_dir, 0755);
    FILE *f = fopen(tmp, "w");
    if (f) { fprintf(f, "%d\n%d\n", getpid(), hooked); fclose(f); rename(tmp, path); }
}
// Local co-op: swaps the controllers behind the two players' device ids (switch_controller). The game's assignments stay as
// they are; only the physical controllers change places.
static void swap_now(void) {
    uint32_t a = p0_id(), b = p1_id();
    if (!a || !b || a == b) return;
    os_unfair_lock_lock(&lock);
    pad_t t = pad[a - 1]; pad[a - 1] = pad[b - 1]; pad[b - 1] = t;
    char tm[48];
    memcpy(tm, slot_model[a - 1], sizeof tm); memcpy(slot_model[a - 1], slot_model[b - 1], sizeof tm); memcpy(slot_model[b - 1], tm, sizeof tm);
    os_unfair_lock_unlock(&lock);
    say(tr("local co-op: players' controllers swapped"));
}
// Swap in local co-op, otherwise move player 0 to the next connected controller. Asked by the app's item (swap_req) or
// by both sticks pressed in (L3 + R3) and held for 2 s on player 0's controller: only the active controller can do it, so
// nobody takes the game over from another one. Not Menu alone: holding it opens the game's radial menu; not View + Menu:
// macOS delivers the DualSense's Create only after it is released.
static void switch_controller(void) {
    uint32_t p0 = p0_id(), next = 0;
    if (p1_id()) { swap_now(); return; }
    for (uint32_t k = 1; k < PAD_MAX && p0 && !next; k++) {
        uint32_t id = (p0 - 1 + k) % PAD_MAX + 1;
        if (live_id(id)) next = id;
    }
    if (next) switch_to = next;
}
static void swap_players(void) {
    static long seen = -1;
    long r = atomic_load(&swap_req);
    if (seen >= 0 && r != seen) switch_controller();
    seen = r;  // the first call takes the counter as it is at game start
    static double since;
    static bool fired;
    uint8_t s[28];
    uint32_t a = p0_id();
    if (!(a && atomic_load(&exposed) && live_id(a) && read_snap(a, s) && (s[0] & 0xc0) == 0xc0)) { since = 0; fired = false; return; }
    double now = CFAbsoluteTimeGetCurrent();
    if (!since) since = now;
    if (!fired && now - since >= 2.0) { fired = true; switch_controller(); }
}
// A held controller is let go once player 0 no longer has it.
static void release_held(void) {
    uint32_t p0 = p0_id();
    os_unfair_lock_lock(&lock);
    for (int i = 0; i < PAD_MAX; i++) if (pad[i].held && (uint32_t)i + 1 != p0) memset(&pad[i], 0, sizeof pad[i]);
    os_unfair_lock_unlock(&lock);
}

// Connect and disconnect notifications of the devices, one per frame, as the game sends them. announced: the ids
// the listeners know (bit id - 1); main thread only. connect: only connect notifications; otherwise connect first, then
// disconnect. A disconnect of the controller that player 0 still has makes the game drop the session with
// auto_logout_on_controller_disconnect on, and otherwise switch to the mouse (in local co-op, show its waiting prompt),
// so player 0 is moved to another controller between the two.
static unsigned announced;
static bool sync_devices(bool show, bool connect) {
    unsigned want = show ? atomic_load(&shown) & live_mask() : 0;
    unsigned add = want & ~announced, del = connect ? 0 : announced & ~want, d = add ? add : del;
    if (!d) return false;
    unsigned bit = d & -d;
    announced ^= bit;
    dispatch((uint64_t *)(manager() + (add ? OFF_MANAGER_ON : OFF_MANAGER_OFF)), (uint32_t)__builtin_ctz(bit) + 1);
    return true;
}

static void *pad_scheme_gs;  // in-game state whose controller scheme is built
// In-game state where the mouse scheme is being built after the mode is turned off. Until it is built the world UI
// has no root, and the game dereferences the root unchecked: the controller stays assigned and exposed.
static void *mouse_pending;

// ---------- Screens above the world ----------
// SCREENS returns the screen stack (a shared_ptr via x8). A menu is a separate screen above the world, and its
// elements dereference the root of the world UI every frame without a null check. While the scheme is rebuilt there
// is no root, so mode changes and scheme rebuilds are deferred while another screen is above the world.
#define SCREENS RES[SY_SCREENS]
typedef struct { uint8_t *p; uint64_t *ctrl; uint64_t unused; } screens_ref_t;  // larger than 16 bytes: returned via x8
static screens_ref_t screens_get(void) {
    return ((screens_ref_t (*)(void))G(SCREENS))();
}
static void screens_put(screens_ref_t r) {
    if (r.ctrl) __atomic_fetch_sub(&r.ctrl[1], 1, __ATOMIC_ACQ_REL);  // release the shared_ptr copy the game returned
}
static bool screen_active(void *scr) {
    screens_ref_t r = screens_get();
    bool found = false;
    if (r.p)
        for (uint64_t *e = *(uint64_t **)(r.p + OFF_SCREENS_ACTIVE), *end = *(uint64_t **)(r.p + OFF_SCREENS_ACTIVE + 8); e && e < end; e += 2)
            if ((void *)e[0] == scr) { found = true; break; }
    screens_put(r);
    return found;
}
// The game's own rule for changing the input mode: its handlers [10] and [11] first ask the world screen, if it is
// active, through one of its methods. It refuses while a menu or the chat is open, during text input, while an item
// is dragged, and so on. The Esc menu in mouse mode is a world UI panel, not a screen, so overlay_open misses it.
static bool game_allows_switch(void *handler) {
    uint64_t *scr = *(uint64_t **)((uint8_t *)handler + OFF_HANDLER_SCREEN);
    if (!scr || ((uintptr_t)scr & 7) || !screen_active(scr)) return true;
    return ((bool (*)(void *))(((uint64_t *)*scr)[OFF_SCREEN_CAN_SWITCH / 8]))(scr);
}
static bool overlay_open(void) {
    screens_ref_t r = screens_get();
    bool over = false;
    if (r.p) {
        uint64_t *b = *(uint64_t **)(r.p + OFF_SCREENS_ALL), *e = *(uint64_t **)(r.p + OFF_SCREENS_ALL + 8);
        void *world = *(void **)(r.p + OFF_SCREENS_WORLD);
        if (world && b && e > b) {
            void *top = (void *)e[-2];
            over = top != world;
        }
    }
    screens_put(r);
    return over;
}
// ---------- Session, world entry, switching ----------
// The world is ready for the controller scheme: set by h_to_pad after SETTLE_S in this world, cleared in menus and
// on the first frame of a world. Without it h_ingame_update (which runs before h_to_pad) would build the controller
// scheme at world entry and h_to_pad would then go back to mouse: two overlapping UI builds crash the game.
static bool world_ready;
// World entry with the controller already on, decided by h_to_pad on the first frame for the world entry_gs:
// 1 stay on the controller (session notified), 2 go through mouse. upd_gs is the world of the last update.
static int entry_state;
static void *entry_gs, *upd_gs;

// World session: learned from a mode change notification, forgotten when its listener record is destroyed.
static void *session;
static _Atomic bool zone_reset;  // session destroyed: new area, the mode has to be set up again
static uint64_t h_sess_notify(uint64_t *entry, int from, int to) {
    session = (void *)entry[OFF_LISTENER_SESSION / 8];
    return ((uint64_t (*)(uint64_t *, int, int))G(RES[SY_SESS4]))(entry, from, to);
}
static uint64_t h_sess_dtor(uint64_t *entry) {  // destructors return this on Apple arm64: keep the return value
    if ((void *)entry[OFF_LISTENER_SESSION / 8] == session) { session = NULL; atomic_store(&zone_reset, true); }
    return ((uint64_t (*)(uint64_t *))G(RES[SY_SESS0]))(entry);
}
static void h_sess_ddtor(uint64_t *entry) {
    if ((void *)entry[OFF_LISTENER_SESSION / 8] == session) { session = NULL; atomic_store(&zone_reset, true); }
    ((void (*)(uint64_t *))G(RES[SY_SESS1]))(entry);
}

// Listener list for input mode changes: [1] is the start of the records, which run back to back up to a null one.
// Its address comes from the second ADRP+ADD pair in SET_MODE (the first is the input mode byte).
static uint64_t mode_subscribers(void) {
    static uint64_t list;
    if (list) return list;
    const uint32_t *c = (const uint32_t *)G(SET_MODE);
    for (int i = 0, pairs = 0; i < 24; i++) {
        uint32_t a = c[i], b = c[i + 1];
        if ((a & 0x9F000000) != 0x90000000 || (b & 0xFFC00000) != 0x91000000 || ((b >> 5) & 31) != (a & 31)) continue;
        int64_t imm = (int64_t)((((a >> 5) & 0x7FFFF) << 2) | ((a >> 29) & 3));
        imm = (int64_t)((uint64_t)imm << 43) >> 43;  // signed 21 bits
        if (++pairs == 2) { list = (((uint64_t)&c[i] & ~0xFFFULL) + (uint64_t)(imm << 12)) + ((b >> 10) & 0xFFF); break; }
    }
    return list;
}
// World entry already on the controller: no mode change happens, so the server is not told mode 2 and the session
// stays unknown (skills need it, h_slot20). Only the session's listener is notified, with the call SET_MODE makes;
// the input mode itself does not change. Returns false if the listener is not found.
static bool sess_announce(uint64_t from, uint64_t to) {
    uint64_t list = mode_subscribers();
    if (!list) return false;
    bool found = false;
    uint8_t *e = *(uint8_t **)(list + 8);
    for (int n = 0; e && *(uint64_t *)e && n < 512; n++) {
        uint64_t *vt = *(uint64_t **)e;
        uint64_t size = ((uint64_t (*)(void *))vt[OFF_LISTENER_SIZE / 8])(e);
        if ((uint64_t)vt == G(SESS_LISTENER_VT)) { ((uint64_t (*)(void *, int, int))vt[OFF_LISTENER_CALL / 8])(e, (int)from, (int)to); found = true; }
        if (!size) break;
        e += size;
    }
    return found && session;
}

// The player's input mode. The client sets it when the session is created, from the client's mode at that moment,
// and uses it to choose the skill packet format. Set through the player's own method, after checking the slot.
static void player_mode(uint8_t mode) {
    if (!session) return;
    uint8_t *pl = *(uint8_t **)((uint8_t *)session + OFF_SESSION_PLAYER);
    if (!pl || ((uintptr_t)pl & 7)) return;
    uint64_t *vt = *(uint64_t **)pl;
    if (!vt || ((uintptr_t)vt & 7) || vt[OFF_PLAYER_SET_MODE_SLOT / 8] != G(PLAYER_SET_MODE)) return;  // make sure this is the player
    uint8_t was = pl[OFF_PLAYER_MODE];
    if (was == mode) return;
    ((void (*)(void *, uint64_t))vt[OFF_PLAYER_SET_MODE_SLOT / 8])(pl, mode);
    say(tr("player input mode: %d → %d"), was, mode);
}

// One step of turning the controller on or off, per frame. The game calls [10] (h_to_pad) every frame, except in the
// world with two local players (local co-op): then the step is made from [13] (h_pad_auto), and the original [10],
// which the game does not call then, is not called either.
static uint64_t kb_mode = 1;  // mode to return to from the controller (1 mouse or 4 WASD)
static uint64_t pad_step(void *self, uint64_t site, bool coop) {
#define ORIG10() (coop ? 0 : ((uint64_t (*)(void *))G(TO_PAD_FN))(self))
    // Call site: the world, a menu (login, character selection) or elsewhere (e.g. loading). Elsewhere nothing is
    // turned on, so the UI is not switched in the middle of loading.
    bool ingame = coop || site_is(SITE_INGAME_SITE, site), menu = site_is(SITE_LOGIN_SITE, site) || site_is(SITE_SELECT_SITE, site);
    crash_hook_once();
    update_shown(site_is(SITE_SELECT_SITE, site));
    release_held();
    swap_players();
    accept_kb = 0;
    if (!game_running) {
        // The game setting may still hold "gamepad" from the previous run. If the start mode is mouse, the mouse
        // mode is written so that the options list shows it; with the controller, set_mode writes it on turn-on.
        game_running = true;
        atomic_store(&input_setting, setting_mode(L"user_input_mode"));
        if (!atomic_load(&pad_mode) && setting_mode(L"user_input_mode") == 2) {
            switching = true;
            ((void (*)(void *, uint64_t))G(SET_PREF))(((void *(*)(void))G(SETTINGS))(), kb_mode);
            switching = false;
            atomic_store(&input_setting, setting_mode(L"user_input_mode"));
            say(tr("game settings: input mode reset to the start mode (mouse)"));
        }
    }
    static CFAbsoluteTime ingame_since;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // New area: the session was recreated with controller mode still on. Treated as the first frame of a world.
    if (ingame && atomic_exchange(&zone_reset, false)) { ingame_since = 0; say(tr("new area: setting up the controller again")); }
    bool first = ingame && ingame_since == 0;  // first call in this world
    if (menu || first) world_ready = false;
    if (menu) { ingame_since = 0; pad_scheme_gs = NULL; mouse_pending = NULL; entry_state = 0; }  // the in-game state is gone
    else if (ingame && ingame_since == 0) ingame_since = now;
    // Local co-op stays on the controller even with every controller disconnected (the game allows no other input mode
    // with two players): the players wait for their controllers in the game's prompts.
    bool on = atomic_load(&pad_mode) && (atomic_load(&present) || p1_id());
    bool want = on && ((ingame && now - ingame_since > SETTLE_S) || menu);
    bool leave = !on;
    // Another screen is above the world, or the game does not allow a mode change now (Esc menu, chat, text input):
    // wait until it closes, as the game's own switch does.
    if (ingame && !first) {
        bool pending = (want && !(atomic_load(&exposed) && get_mode() == 2)) || (leave && atomic_load(&exposed));
        static bool told;
        if (pending && (overlay_open() || !game_allows_switch(self))) {
            if (!told) { told = true; say(tr("mode change deferred: a menu or window is open (will switch once it closes)")); }
            return ORIG10();
        }
        told = false;
    }
    uint64_t cur = get_mode();
    // The controller was turned on in a menu, so the new world starts in mode 2. The session sets the player's mode
    // itself, but no mode change is announced: its listener is notified (sess_announce) and the world UI is built
    // with the controller scheme at once (entry_state 1). If the listener is not found: mouse until the UI is built,
    // then the normal turn-on after SETTLE_S.
    if (first && cur == 2 && atomic_load(&exposed) && !menu) {
        entry_gs = upd_gs;
        if (sess_announce(kb_mode, 2)) {
            entry_state = 1;
            say(tr("entering the world on the controller: session notified"));
        } else {
            entry_state = 2;
            set_mode(2, kb_mode);
            return 1;
        }
    }
    if (want) {
        if (ingame) world_ready = true;
        if (!atomic_load(&exposed)) {
            atomic_store(&exposed, true);
            say(tr("controller shown to the game"));
        }
        if (sync_devices(true, true)) return 0;  // also controllers connected later
        uint32_t t = atomic_load(&switch_to);  // one player moves to another controller by the combination
        if (t && (!live_id(t) || t == p0_id() || p1_id())) atomic_store(&switch_to, 0);
        else if (t && (announced & (1u << (t - 1)))) { atomic_store(&switch_to, 0); assign_id(t); return 0; }
        if (!live_id(p0_id()) && p0_candidate()) { assign(true); return 0; }
        if (sync_devices(true, false)) return 0;  // disconnected ones, once player 0 has been moved off them
        if (!live_id(p0_id())) return ORIG10();  // local co-op, player 0 waits for a controller: the game shows its prompt
        if (cur == 1 || cur == 4) { kb_mode = cur; set_mode(cur, 2); return 1; }
        if (cur == 2) player_mode(2);
    } else if (leave && (atomic_load(&exposed) || announced)) {
        if (cur == 2) { set_mode(2, kb_mode); return 1; }
        if (pad_scheme_gs || mouse_pending) return ORIG10();  // wait for the mouse scheme (h_ingame_update)
        if (p0_id()) { assign(false); return 0; }
        if (atomic_exchange(&exposed, false)) say(tr("controller hidden from the game"));
        sync_devices(false, false);
        return 0;
    }
    return ORIG10();
}
#undef ORIG10

// [13] was called from the world and [10] has not followed it: two local players (main thread only).
static bool coop_pending;
// Hook for [10]. Called by the game every frame (in the world: right after [13], with one local player only).
static uint64_t h_to_pad(void *self) {
    if (!pthread_main_np()) return ((uint64_t (*)(void *))G(TO_PAD_FN))(self);
    uint64_t site = (uint64_t)__builtin_return_address(0);
    if (site_in_func(SITE_INGAME_SITE, site)) coop_pending = false;
    return pad_step(self, site, false);
}
// Hook for [13], player 0's controller auto-assignment. The world calls it every frame before [10]; if the previous
// call was not followed by [10], the world has two local players and the step is made here.
#define PAD_AUTO RES[SY_PAD_AUTO]
static uint64_t h_pad_auto(void *self) {
    uint64_t r = ((uint64_t (*)(void *))G(PAD_AUTO))(self);
    uint64_t site = (uint64_t)__builtin_return_address(0);
    if (!pthread_main_np() || !site_in_func(SITE_INGAME_SITE, site)) return r;
    if (coop_pending) pad_step(self, site, true);
    coop_pending = true;
    return r;
}

// ---------- Catching parse errors of incoming packets ----------
// On a packet it cannot parse the client throws Network::DeserialisationFailure; nothing catches it and the game
// terminates. It is caught around the in-game update calls: the packet number, name and first bytes are logged and
// the buffered input is discarded (the ring is already decrypted, so the cipher state is not affected).
#define SF(f, name) (*(uint64_t *)((uintptr_t)(f) + OFF_STREAM_##name))
static bool net_catch(const char *what) {  // called inside @catch; false: not handled, rethrow
    static int count;
    if (!RES_OK(PKT_HANDLE)) return false;  // stream field offsets are not confirmed (res_check_offsets)
    void *(*cur_type)(void) = dlsym(RTLD_DEFAULT, "__cxa_current_exception_type");
    void *(*prim)(void) = dlsym(RTLD_DEFAULT, "__cxa_current_primary_exception");
    void (*dec)(void *) = dlsym(RTLD_DEFAULT, "__cxa_decrement_exception_refcount");
    if (!cur_type || !prim || !dec) return false;
    void *ti = cur_type();
    if (!ti) return false;
    const char *name = (const char *)(*(uint64_t *)((char *)ti + 8) & 0x7fffffffffffffffULL);
    if (!name || !strstr(name, "DeserialisationFailure")) {
        // Another exception type, usually a consequence of a lost packet. The game would terminate anyway, so it
        // is logged and swallowed, at most 30 times per run.
        static int other;
        if (++other > 30) { say(tr("network: foreign exception \"%s\" (%s), limit reached, rethrowing"), name ? name : "?", what); return false; }
        say(tr("network: foreign exception \"%s\" (%s) suppressed (#%d)"), name ? name : "?", what, other);
        return true;
    }
    void *obj = prim();
    if (!obj) return false;
    const char *msg = ((const char *(*)(void *))(*(void **)((char *)*(void **)obj + 16)))(obj);
    uint8_t *f = *(uint8_t **)((char *)obj + OFF_PARSE_ERROR_STREAM);  // the receive stream the error occurred on
    say(tr("network: packet parse error caught (%s): %s"), what, msg ? msg : "?");
    bool ok = false;
    uint64_t cap = f ? SF(f, RING_END) - SF(f, RING) : 0;
    if (f && ((uintptr_t)f & 7) == 0 && SF(f, RING) && cap > 0 && cap <= 0x10000000ULL && SF(f, AVAIL) <= cap) {
        char hex[3 * 64 + 1]; int k = 0;
        uint64_t n = SF(f, AVAIL) < 64 ? SF(f, AVAIL) : 64;
        for (uint64_t i = 0; i < n; i++) k += snprintf(hex + k, sizeof hex - k, "%02x ", ((uint8_t *)SF(f, RING))[(SF(f, START) + i) % cap]);
        say(tr("network: last_pid=%u start=%llu available=%llu offset=%llu; packet bytes: %s"), *(uint32_t *)(f + OFF_STREAM_LAST_PID),
            (unsigned long long)SF(f, START), (unsigned long long)SF(f, AVAIL), (unsigned long long)SF(f, READ_POS), hex);
        if (++count <= 30) {
            SF(f, START) = (SF(f, START) + SF(f, AVAIL)) % cap;  // discard all buffered input
            SF(f, AVAIL) = 0;
            SF(f, READ_POS) = 0;
            f[OFF_STREAM_WAIT] = 0;
            ok = true;
        } else {
            say(tr("network: too many errors, no longer catching"));
        }
    } else {
        say(tr("network: stream not recognized, nothing reset"));
    }
    dec(obj);
    return ok;
}

static uint64_t guarded(uint64_t (*fn)(uint8_t *, void *, float), uint8_t *gs, void *a2, float dt, const char *what) {
    @try {
        return fn(gs, a2, dt);
    } @catch (...) {
        if (!net_catch(what)) @throw;
        return 0;
    }
}

// ---------- UI scheme, skills ----------
// Hook for the in-game state update. The original periodically compares the scheme of the built UI with the scheme
// derived from the setting and rebuilds the UI on a mismatch. On the Mac "gamepad" in the setting reads as mouse unless
// the mode read is corrected (below), so the controller scheme would be rebuilt endlessly. While the game is on the
// controller, scheme 1 is built once and the check is skipped; when the mode is turned off, scheme 0 is built once. The
// rest repeats the original: the timer, the build scheduler, the tail call to the rest of the update.
static void *mouse_gs;  // world where the mouse scheme was built once at entry in mode 2
// A scheme rebuild writes the input mode to the setting: marked as the library's own write (h_setting).
static void set_scheme(uint8_t *gs, int scheme) {
    switching = true;
    ((uint64_t (*)(uint8_t *, int))G(SET_UI_SCHEME))(gs, scheme);
    switching = false;
}
// Local co-op: the game has already built the world UI with the controller scheme and added the second player's
// widgets to it (they are added when that player joins, not when the UI is built). Such a UI is taken as it is: a
// rebuild would lose those widgets, and the game crashes on them. With one player the rebuild stays: the UI the game
// builds itself at world entry is incomplete without it (opening a menu crashes).
static bool built_controller_ui(uint8_t *gs) {
    uint64_t p1 = ((uint64_t (*)(void *, uint64_t))G(PAD_OF))(pads(), 1);
    uint8_t *h = *(uint8_t **)(gs + OFF_WORLD_HUD);
    return (p1 & 0xFF00000000ULL) && (uint64_t)h > 0x1000 && h[OFF_HUD_SCHEME_SET] && h[OFF_HUD_SCHEME] == 1;
}
// The world panel ([gs+WORLD_PANEL], made anew with each area) keeps an atomic pointer to its current object
// (PANEL_SEL) that its constructor leaves unset: whatever the memory held is read as a pointer when the inventory
// opens, and the game crashes. The game's own reset (PANEL_RESET) writes 0 there and PANEL_SEL_NONE into the object
// number (PANEL_SEL_ID); the panel's writer sets both together under the panel's mutex (PANEL_LOCK). A new panel whose
// number is still PANEL_SEL_NONE gets that 0, under the same mutex. The pointer does not own the object (the panel's
// cache does). Checked at the start of the world update and right after the planner tick: a panel made by a task run
// in that tick is handled in the same frame.
#define PANEL_SEL_NONE 125  // the number PANEL_RESET writes: the instruction is part of its signature
static void panel_init(uint8_t *gs) {
    if (!RES_OK(PANEL_RESET)) return;
    static uint8_t *done;  // the new panel is made while the old one still exists, so two panels in a row differ
    uint8_t *p = *(uint8_t **)(gs + OFF_WORLD_PANEL);
    if (!p || p == done) return;
    pthread_mutex_t *m = (pthread_mutex_t *)(p + OFF_PANEL_LOCK);
    if (pthread_mutex_trylock(m)) return;  // held by the game: try on the next call
    done = p;
    _Atomic uint64_t *sel = (_Atomic uint64_t *)(p + OFF_PANEL_SEL);
    uint64_t v = atomic_load(sel);
    if (v && *(int32_t *)(p + OFF_PANEL_SEL_ID) == PANEL_SEL_NONE) {
        atomic_store(sel, 0);
        say(tr("world panel: unset object pointer cleared (0x%llx)"), (unsigned long long)v);
    }
    pthread_mutex_unlock(m);
}
static uint64_t h_ingame_update(uint8_t *gs, void *a2, float dt) {
    panel_init(gs);
    // mode2: the input mode is the controller; m2: also with the controllers shown. When the last controller is gone, m2 is
    // false at once while the mode is still 2 until h_to_pad switches it (later if a window is open).
    bool mode2 = get_mode() == 2, m2 = visible() && mode2;
    // The controller scheme is built only when the world has settled and the previous UI build has finished: two
    // builds running on worker threads at once crash the game.
    bool pad = world_ready && m2 && atomic_load(&pad_mode);
    bool ours = pad_scheme_gs == gs;
    upd_gs = gs;
    if (!m2 && mouse_gs == gs) mouse_gs = NULL;
    if (mouse_pending == gs && *(gs + OFF_WORLD_UI_READY)) { mouse_pending = NULL; say(tr("UI scheme: mouse built")); }
    // Mode 2 in a world that is not ready (entered from a menu on the controller): the original check would rebuild
    // the UI endlessly, so the scheme is managed here.
    if (!pad && !ours && !mode2) {
        uint64_t r = guarded((uint64_t (*)(uint8_t *, void *, float))G(INGAME_UPDATE), gs, a2, dt, tr("world update"));
        panel_init(gs);  // the original update includes the planner tick
        return r;
    }
    float *timer = (float *)(gs + OFF_WORLD_UI_TIMER);
    bool check = true;
    if (*timer > 0) {
        float v = *timer - dt;
        *timer = v;
        if (v < 0) *timer = 0;
        else if (v > 0) check = false;
    }
    if (check) {
        if (pad && !ours) {
            if (*(gs + OFF_WORLD_UI_READY) && !overlay_open()) {
                pad_scheme_gs = gs;
                mouse_gs = NULL;
                if (built_controller_ui(gs)) say(tr("UI scheme: controller (already built)"));
                else { say(tr("UI scheme: controller")); set_scheme(gs, 1); }
            }
        } else if (!pad && ours && !mode2 && !overlay_open()) {
            // Turn-off follows the game's order: the input mode leaves the controller first (h_to_pad), while the
            // controller UI still exists and open panels can rebuild, then the mouse scheme is built. In the
            // opposite order the panels get the mode change with no UI root and the game crashes.
            pad_scheme_gs = NULL;
            mouse_pending = gs;
            say(tr("UI scheme: mouse"));
            set_scheme(gs, 0);
        } else if (!pad && !ours && mouse_gs != gs && !overlay_open()) {
            // World entry on the controller. The first UI build waits for h_to_pad's decision, otherwise a return
            // to mouse would overlap it with a second build. Decision 1: the controller scheme at once. Decision 2,
            // or no decision within 2 s (h_to_pad missed the first frame of this world): the mouse scheme.
            static void *wait_gs;
            static float waited;
            if (wait_gs != gs) { wait_gs = gs; waited = 0; }
            waited += dt;
            bool decided = entry_gs == gs;
            if (decided && entry_state == 1 && atomic_load(&pad_mode)) {
                pad_scheme_gs = gs;
                if (built_controller_ui(gs)) say(tr("UI scheme: controller (already built)"));
                else { say(tr("UI scheme: controller (entering the world)")); set_scheme(gs, 1); }
            } else if ((decided && entry_state == 2) || waited > 2) {
                mouse_gs = gs;
                say(tr("UI scheme: mouse (entering the world)"));
                set_scheme(gs, 0);
            }
        }
    }
    ((void (*)(void *))G(PLANNER_TICK))(((void *(*)(void))G(PLANNER_GET))());
    panel_init(gs);
    return guarded((uint64_t (*)(uint8_t *, void *, float))G(INGAME_UPDATE_REST), gs, a2, dt, tr("world update (tail)"));
}

// ---------- Input mode read: hardware breakpoint ----------
// The game reads the input mode setting (GENERAL/user_input_mode) in one function, MODE_READ, called directly from
// everywhere: the action dispatcher's scheme check, the world's scheme check, the options. The Mac build does not
// recognise "gamepad" there: the value falls through to the end (MODE_READ_ELSE, a call to a flag getter whose result
// is dropped), and the function returns 1, mouse. Code pages cannot be written, so a hardware breakpoint (the CPU's
// breakpoint registers, set on every thread) stops a thread on that call. The library's exception thread reads the
// setting string from the function's frame: for "gamepad" while the game is on the controller (GET_MODE 2) it makes the
// function return 2 as on Windows (x19 = 2, on to the return path, which frees the string); otherwise it makes the call
// as the thread would have (lr = pc + 4, pc = callee). With the setting read right, the dispatcher passes controller
// skills by itself and the UI panels see the real scheme, so h_slot20 makes no scheme override. While the game is on
// the mouse, "gamepad" still reads as 1, as before: the setting can hold "gamepad" then (the game started in controller
// mode with no controller connected; "Controller" chosen and the switch postponed), and the world would otherwise
// rebuild its UI for the controller. If the breakpoint cannot be set, or another handler later takes the breakpoint
// exceptions, the override is used.
#define MODE_READ RES[SY_MODE_READ]
#define MODE_READ_ELSE SITE_AT[SITE_MODE_READ_ELSE]  // slid return address of that call (0: not found)
static uint64_t mrb_pc, mrb_callee, mrb_ret;  // slid: the call (the breakpoint), its callee, the return path after "w19 = 1"
static _Atomic bool mrb_on;                  // the breakpoint is set: h_slot20 makes no override
static _Atomic uint64_t mrb_hits, mrb_fixed;  // calls caught; of them, read as the controller
static arm_debug_state64_t mrb_ds;           // breakpoint 0 at mrb_pc
static dispatch_source_t mrb_timer;          // watches the exception port; sets the breakpoint on new threads if needed

// The setting string in MODE_READ's frame: a libc++ std::wstring at sp + 8 (long: data, size, capacity with the top bit
// of its last byte set; short: the characters inline, the size in the last byte). mrb_install checks the instructions
// of the function that read it this way.
static bool mrb_gamepad(uint64_t sp) {
    const uint8_t *s = (const uint8_t *)(sp + 8);
    bool lng = (int8_t)s[23] < 0;
    uint64_t n = lng ? *(const uint64_t *)(s + 8) : s[23];
    const wchar_t *d = lng ? *(const wchar_t *const *)s : (const wchar_t *)s;
    return n == 7 && !wmemcmp(d, L"gamepad", 7);
}

// Exception messages of the behaviour EXCEPTION_STATE | MACH_EXCEPTION_CODES with ARM_THREAD_STATE64 (mach_exc.defs:
// mach_exception_raise_state, id 2406; the reply id is the request's + 100). The kernel always sends both codes.
#pragma pack(push, 4)
typedef struct {
    mach_msg_header_t head;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t code_n;
    int64_t code[2];
    int flavor;
    mach_msg_type_number_t state_n;
    natural_t state[ARM_THREAD_STATE64_COUNT];
} mrb_req_t;
typedef struct {
    mach_msg_header_t head;
    NDR_record_t ndr;
    kern_return_t ret;
    int flavor;
    mach_msg_type_number_t state_n;
    natural_t state[ARM_THREAD_STATE64_COUNT];
} mrb_rep_t;
#pragma pack(pop)

// Runs while the thread that hit the breakpoint is suspended: it only reads memory and takes no lock the game may hold.
static kern_return_t mrb_handle(arm_thread_state64_t *ts) {
    if (ts->__pc != mrb_pc) return KERN_FAILURE;  // not ours (a brk trap): the next handler gets it, a crash goes on as usual
    atomic_fetch_add(&mrb_hits, 1);
    if (get_mode() == 2 && mrb_gamepad(ts->__sp)) {
        ts->__x[19] = 2;
        ts->__pc = mrb_ret;
        atomic_fetch_add(&mrb_fixed, 1);
    } else {
        ts->__lr = mrb_pc + 4;
        ts->__pc = mrb_callee;
    }
    return KERN_SUCCESS;
}

static void *mrb_server(void *arg) {
    mach_port_t port = (mach_port_t)(uintptr_t)arg;
    pthread_setname_np("PoE2Pad mode read");
    for (;;) {
        union { mrb_req_t req; uint8_t buf[1024]; } in;
        mach_msg_return_t r = mach_msg(&in.req.head, MACH_RCV_MSG, 0, sizeof in, port, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (r == MACH_RCV_INVALID_NAME || r == MACH_RCV_PORT_DIED) return NULL;
        if (r != MACH_MSG_SUCCESS) continue;
        mrb_rep_t out;
        memset(&out, 0, sizeof out);
        kern_return_t kr = KERN_FAILURE;
        if (in.req.head.msgh_id == 2406 && in.req.code_n == 2 && in.req.flavor == ARM_THREAD_STATE64 &&
            in.req.state_n == ARM_THREAD_STATE64_COUNT) {
            arm_thread_state64_t ts;
            memcpy(&ts, in.req.state, sizeof ts);
            kr = mrb_handle(&ts);
            memcpy(out.state, &ts, sizeof ts);
        }
        out.head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(in.req.head.msgh_bits), 0);
        out.head.msgh_remote_port = in.req.head.msgh_remote_port;
        out.head.msgh_id = in.req.head.msgh_id + 100;
        out.ndr = NDR_record;
        out.ret = kr;
        out.flavor = ARM_THREAD_STATE64;
        out.state_n = kr == KERN_SUCCESS ? ARM_THREAD_STATE64_COUNT : 0;
        out.head.msgh_size = kr == KERN_SUCCESS ? (mach_msg_size_t)sizeof out : (mach_msg_size_t)offsetof(mrb_rep_t, flavor);
        mach_msg(&out.head, MACH_SEND_MSG, out.head.msgh_size, 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    }
}

// Sets the breakpoint registers on every thread of the game; returns the number of threads set. A failure is reported
// in *fn and *err. The system stops each thread (other than the caller) for the moment of thread_set_state.
static int mrb_apply(const char **fn, kern_return_t *err) {
    thread_act_array_t th;
    mach_msg_type_number_t n;
    kern_return_t kr = task_threads(mach_task_self(), &th, &n);
    if (kr != KERN_SUCCESS) { *fn = "task_threads"; *err = kr; return 0; }
    int ok = 0;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        kr = thread_set_state(th[i], ARM_DEBUG_STATE64, (thread_state_t)&mrb_ds, ARM_DEBUG_STATE64_COUNT);
        if (kr == KERN_SUCCESS) ok++;
        else { *fn = "thread_set_state"; *err = kr; }
        mach_port_deallocate(mach_task_self(), th[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
    return ok;
}

static void mrb_install(void) {
    uint64_t ret = MODE_READ_ELSE;
    if (!MODE_READ || !ret) { say(tr("mode read: no breakpoint, targets not found; the scheme override is used")); return; }
    const uint32_t *w = (const uint32_t *)(ret - 4);
    // The call, then "mov w19, #1" and the return path's "ldrsb w8, [sp, #0x1f]"; before it the reads of the frame string:
    // "ldrb w9, [sp, #0x1f]" (flag and short size), "ldr x10, [sp, #0x10]" (long size), "ldr x9, [sp, #0x8]" (long data).
    if ((w[0] & 0xFC000000) != 0x94000000 || w[1] != 0x52800033 || w[2] != 0x39C07FE8 || w[-16] != 0x39407FE9 ||
        w[-14] != 0xF9400BEA || w[-9] != 0xF94007E9) {
        say(tr("mode read: no breakpoint, unexpected code at %llx; the scheme override is used"),
            (unsigned long long)(ret - 4 - (uint64_t)slide));
        return;
    }
    mrb_pc = ret - 4;
    mrb_callee = mrb_pc + (uint64_t)((int64_t)((uint64_t)(w[0] & 0x03FFFFFF) << 38) >> 36);  // BL offset: signed 26 bits × 4
    mrb_ret = mrb_pc + 8;
    mach_port_t task = mach_task_self(), port = MACH_PORT_NULL;
    const char *fn = "mach_port_allocate";
    kern_return_t kr = mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr == KERN_SUCCESS) {
        fn = "mach_port_insert_right";
        kr = mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND);
        if (kr != KERN_SUCCESS) mach_port_mod_refs(task, port, MACH_PORT_RIGHT_RECEIVE, -1);
    }
    pthread_t t;
    if (kr == KERN_SUCCESS) {
        fn = "pthread_create";
        kr = pthread_create(&t, NULL, mrb_server, (void *)(uintptr_t)port);  // an errno value
        if (kr) mach_port_destruct(task, port, -1, 0);
    }
    if (kr != KERN_SUCCESS) {
        say(tr("mode read: no breakpoint, %s: error %d; the scheme override is used"), fn, kr);
        return;
    }
    pthread_detach(t);
    exception_mask_t masks[EXC_TYPES_COUNT];
    exception_handler_t old[EXC_TYPES_COUNT];
    exception_behavior_t beh[EXC_TYPES_COUNT];
    thread_state_flavor_t fl[EXC_TYPES_COUNT];
    mach_msg_type_number_t nold = EXC_TYPES_COUNT;
    kr = task_swap_exception_ports(task, EXC_MASK_BREAKPOINT, port, (exception_behavior_t)(EXCEPTION_STATE | MACH_EXCEPTION_CODES),
                                   ARM_THREAD_STATE64, masks, &nold, old, beh, fl);
    if (kr != KERN_SUCCESS) {
        mach_port_destruct(task, port, -1, 0);  // the exception thread sees the port die and ends
        say(tr("mode read: no breakpoint, %s: error %d; the scheme override is used"), "task_swap_exception_ports", kr);
        return;
    }
    mrb_ds.__bvr[0] = mrb_pc;
    mrb_ds.__bcr[0] = 1 | 2 << 1 | 0xF << 5;  // enabled, user mode (EL0), all four bytes of the instruction
    // New threads inherit the task-wide state; if the system refuses it, the timer below sets the breakpoint on them.
    kern_return_t tw = task_set_state(task, ARM_DEBUG_STATE64, (thread_state_t)&mrb_ds, ARM_DEBUG_STATE64_COUNT);
    kern_return_t err = KERN_SUCCESS;
    int n = mrb_apply(&fn, &err);
    if (n <= 0) {  // undo: no breakpoint, the previous handlers back, the exception thread ends
        const char *fn2;
        kern_return_t err2;
        memset(&mrb_ds, 0, sizeof mrb_ds);
        task_set_state(task, ARM_DEBUG_STATE64, (thread_state_t)&mrb_ds, ARM_DEBUG_STATE64_COUNT);
        mrb_apply(&fn2, &err2);
        for (mach_msg_type_number_t i = 0; i < nold; i++) {
            task_set_exception_ports(task, masks[i], old[i], beh[i], fl[i]);
            if (MACH_PORT_VALID(old[i])) mach_port_deallocate(task, old[i]);
        }
        mach_port_destruct(task, port, -1, 0);
        say(tr("mode read: no breakpoint, %s: error %d; the scheme override is used"), fn, err);
        return;
    }
    for (mach_msg_type_number_t i = 0; i < nold; i++)
        if (MACH_PORT_VALID(old[i])) {
            say(tr("mode read: the game's breakpoint exception handler is replaced"));
            mach_port_deallocate(task, old[i]);
        }
    atomic_store(&mrb_on, true);
    say(tr("mode read: breakpoint set on %d threads"), n);
    if (tw != KERN_SUCCESS) say(tr("mode read: new threads get the breakpoint within 2 s (task state: error %d)"), tw);
    bool reapply = tw != KERN_SUCCESS;  // stopping every thread every 2 s only if new threads do not inherit the breakpoint
    mrb_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(mrb_timer, dispatch_time(DISPATCH_TIME_NOW, 2 * (int64_t)NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(mrb_timer, ^{
        static bool seen, fixed;
        static int ticks;
        static uint64_t last, peak;
        const char *fn2;
        kern_return_t err2;
        // If another handler takes the breakpoint exceptions, every stop would go there (a crash): the breakpoint is
        // removed and h_slot20 makes the override again.
        exception_mask_t m[EXC_TYPES_COUNT];
        exception_handler_t h[EXC_TYPES_COUNT];
        exception_behavior_t b[EXC_TYPES_COUNT];
        thread_state_flavor_t f[EXC_TYPES_COUNT];
        mach_msg_type_number_t c = EXC_TYPES_COUNT;
        bool ours = true;  // also when the ports cannot be read
        if (task_get_exception_ports(mach_task_self(), EXC_MASK_BREAKPOINT, m, &c, h, b, f) == KERN_SUCCESS) {
            ours = false;
            for (mach_msg_type_number_t i = 0; i < c; i++) {
                if (h[i] == port) ours = true;
                if (MACH_PORT_VALID(h[i])) mach_port_deallocate(mach_task_self(), h[i]);
            }
        }
        if (!ours) {
            memset(&mrb_ds, 0, sizeof mrb_ds);
            task_set_state(mach_task_self(), ARM_DEBUG_STATE64, (thread_state_t)&mrb_ds, ARM_DEBUG_STATE64_COUNT);
            mrb_apply(&fn2, &err2);
            atomic_store(&mrb_on, false);
            say(tr("mode read: another handler took the breakpoint exceptions; breakpoint removed, the scheme override is used"));
            dispatch_source_cancel(mrb_timer);
            return;
        }
        if (reapply) mrb_apply(&fn2, &err2);
        if (!seen && atomic_load(&mrb_hits)) { seen = true; say(tr("mode read: first call caught")); }
        if (!fixed && atomic_load(&mrb_fixed)) { fixed = true; say(tr("mode read: \"gamepad\" read as the controller")); }
        if (++ticks % 30 == 0) {  // each stop costs the thread a few microseconds: the peak rate is the most it costs the game
            uint64_t hits = atomic_load(&mrb_hits), r = hits - last;
            last = hits;
            if (r > peak) { peak = r; say(tr("mode read: new peak, %llu calls a minute"), (unsigned long long)r); }
        }
    });
    dispatch_resume(mrb_timer);
}

// The player's controller handler (PLAYER_VT[20]) ends up in the action dispatcher, which refuses when the scheme of
// the built UI (1, controller) differs from the scheme derived from the setting. Without the breakpoint of the mode
// read (above) the setting reads as mouse (0) on the Mac, so controller skills silently do nothing. Then, for the
// duration of the handler call, the scheme object is made to say "scheme 0"; both bytes are restored right after the
// call. UI panels the handler calls directly see that 0 too (the "Overlay Map" action on the "Secondary Skill Set"
// crashes this way).
static uint8_t *ov_hud;       // the scheme object while the override is on (main thread only)
static uint8_t ov_s0, ov_s1;  // real values of the scheme byte and the "scheme is set" byte
static bool ov_on;            // the override is currently applied

static uint64_t h_slot20(uint8_t *self, uint64_t a2, float dt) {
    uint8_t *gs = pad_scheme_gs;
    ov_hud = NULL;
    // Not while D-pad, Start, Back, L3 or R3 is pressed (byte 0 of the state): the handler passes these straight to
    // UI panels, which read the same scheme and, seeing 0, dereference a null pointer.
    if (!atomic_load(&mrb_on) && gs && session && atomic_load(&pad_mode) && visible() && get_mode() == 2 &&
        !self[OFF_PLAYER_INPUT_IDLE] && *(gs + OFF_WORLD_UI_READY) && !snap_b0_any()) {
        uint64_t h = *(uint64_t *)(gs + OFF_WORLD_HUD);
        if (h > 0x1000) {
            ov_hud = (uint8_t *)h; ov_s0 = ov_hud[OFF_HUD_SCHEME]; ov_s1 = ov_hud[OFF_HUD_SCHEME_SET];
            ov_hud[OFF_HUD_SCHEME_SET] = 1; ov_hud[OFF_HUD_SCHEME] = 0; ov_on = true;
        }
    }
    uint64_t r = ((uint64_t (*)(uint8_t *, uint64_t, float))G(RES[SY_SLOT20]))(self, a2, dt);
    if (ov_hud && ov_on) { ov_hud[OFF_HUD_SCHEME] = ov_s0; ov_hud[OFF_HUD_SCHEME_SET] = ov_s1; }
    ov_on = false;
    ov_hud = NULL;
    return r;
}

// Action execution (PLAYER_VT[25]) is called by the dispatcher after its check. The UI panels it calls read the same
// scheme and with 0 take the mouse-layout branch, where the widgets are null. The real scheme is restored for the
// duration of the execution.
static uint64_t h_slot25(uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7, uint64_t a8) {
    bool was = ov_on && ov_hud;
    if (was) { ov_hud[OFF_HUD_SCHEME] = ov_s0; ov_hud[OFF_HUD_SCHEME_SET] = ov_s1; }
    uint64_t r = ((uint64_t (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t))G(RES[SY_SLOT25]))(a1, a2, a3, a4, a5, a6, a7, a8);
    if (was && ov_on && ov_hud) { ov_hud[OFF_HUD_SCHEME_SET] = 1; ov_hud[OFF_HUD_SCHEME] = 0; }
    return r;
}

// Logs the number of a packet the client could not parse, before the game terminates on it.
#define PKT_HANDLER_VT VTB[VT_PKT_HANDLER_VT]  // the session's incoming packet parser: [2] (object, pid, stream) → bool "parsed"
#define PKT_HANDLE RES[SY_PKT_HANDLE]
static bool h_pkt_handle(uint8_t *h, uint64_t pid, void *stream) {
    bool ok = ((bool (*)(uint8_t *, uint64_t, void *))G(PKT_HANDLE))(h, pid, stream);
    if (!ok && pid) say(tr("incoming packet not parsed: pid %llu"), (unsigned long long)pid);
    return ok;
}

// ---------- Input mode in the game options ----------
// Hook for [11]: while the game is on the controller, mouse and keyboard input does not switch it away.
static uint64_t h_to_kb(void *self) {
    if (atomic_load(&pad_mode) && visible() && get_mode() == 2) return 0;
    return ((uint64_t (*)(void *))G(TO_KB_FN))(self);
}

// Hook for [0]. On a change of GENERAL/user_input_mode the game sets the input mode from the setting again, and the Mac
// client reads "gamepad" as mouse unless the mode read is corrected. The reaction is skipped for "gamepad", where it
// would set the mouse, and while the game is on the controller, where it would switch the mode at once, past the
// switching conditions.
#define CFG_SET RES[SY_CFG_SET]
static void cfg_write(const wchar_t *key, const wchar_t *val) {  // GENERAL/key = val, marked as the library's own write
    void *cfg = *(void **)((uint8_t *)((void *(*)(void))G(SETTINGS))() + OFF_SETTINGS_CONFIG);
    switching = true;
    ((uint64_t (*)(void *, const wchar_t *, uint64_t, const wchar_t *, uint64_t, const wchar_t *, uint64_t))G(CFG_SET))(
        cfg, L"GENERAL", 7, key, wcslen(key), val, wcslen(val));
    switching = false;
}
static bool in_accept(void) {  // the options panel's accept is on the call stack
    void *bt[16];
    int n = backtrace(bt, 16);
    for (int i = 0; i < n; i++)
        if (site_is(SITE_OPT_ACCEPT_SITE, (uint64_t)bt[i])) return true;
    return false;
}
static void h_setting(void *self, void *cfg, const wchar_t *sec, uint64_t sec_n, const wchar_t *key, uint64_t key_n) {
    bool general = sec_n == 7 && !wmemcmp(sec, L"GENERAL", 7);
    bool input_mode = general && key_n == 15 && !wmemcmp(key, L"user_input_mode", 15);
    bool last_kbm = general && key_n == 28 && !wmemcmp(key, L"last_selected_KBM_input_mode", 28);
    // The options panel's accept ("Save", saving on exit) takes a snapshot and then rewrites the input mode from what
    // the game reads, followed by last_selected_KBM. On the Mac that is mouse instead of "gamepad" unless the mode read
    // is corrected (then nothing changes and nothing is notified). The mouse is not the player's choice: the previous
    // values are restored at once, before the save to disk and the comparison with the snapshot. The notification loop
    // allows a nested write.
    if (!switching && game_running) {
        if (input_mode && atomic_load(&input_setting) == 2 && setting_mode(L"user_input_mode") != 2 && in_accept()) {
            accept_kb = setting_mode(L"last_selected_KBM_input_mode");  // SET_PREF overwrites it next
            cfg_write(L"user_input_mode", L"gamepad");
            return;
        }
        if (last_kbm && (accept_kb == 1 || accept_kb == 4) && in_accept()) {
            cfg_write(L"last_selected_KBM_input_mode", accept_kb == 4 ? L"wasd" : L"mouse_and_keyboard");
            accept_kb = 0;
            return;
        }
    }
    if (input_mode) atomic_store(&input_setting, setting_mode(L"user_input_mode"));
    // The setting is the source of the player's choice: the options list, "Cancel" (back to the snapshot), "Save".
    // "gamepad" turns controller mode on, mouse and WASD turn it off; h_to_pad does the switch.
    if (input_mode && !switching && game_running) {
        int m = setting_mode(L"user_input_mode");
        if (m == 2 && !atomic_load(&pad_mode)) {
            atomic_store(&pad_mode, true); write_pref(true);
            int kb = setting_mode(L"last_selected_KBM_input_mode");  // mode to return to, from the setting (after "Cancel", from the snapshot)
            if (kb == 1 || kb == 4) kb_mode = (uint64_t)kb;
            say(tr("game settings: input mode — controller"));
        } else if (m == 1 || m == 4) {
            kb_mode = (uint64_t)m;
            if (atomic_load(&pad_mode)) { atomic_store(&pad_mode, false); write_pref(false); say(tr("game settings: input mode — %s"), m == 4 ? "WASD" : tr("mouse")); }
        }
        if (m == 2) return;  // off the controller, "gamepad" reads as mouse: the reaction would set the mouse
    }
    if ((switching || (visible() && get_mode() == 2)) && input_mode) return;
    ((void (*)(void *, void *, const wchar_t *, uint64_t, const wchar_t *, uint64_t))G(SETTING_FN))(self, cfg, sec, sec_n, key, key_n);
}

// The "Input method set to …" message is shown by a settings listener in the world UI, called through the thunk
// TOAST_VT[0] with an adjusted this. It names the mode the game reads, which on the Mac is mouse for "gamepad" unless
// the mode read is corrected; it is corrected only while the game is on the controller, and the game usually gets there
// only after the write. So for "gamepad" the message is shown here with mode 2. The options panel's accept does not
// change the mode (see h_setting), so no message is shown there.
#define TOAST_THUNK RES[SY_TOAST_THUNK]
#define MODE_TOAST RES[SY_MODE_TOAST]
static void h_toast(void *self, void *cfg, const wchar_t *sec, uint64_t sec_n, const wchar_t *key, uint64_t key_n) {
    if (key_n == 15 && !wmemcmp(key, L"user_input_mode", 15)) {
        if (in_accept()) return;
        if (setting_mode(L"user_input_mode") == 2) {
            int64_t to_top = (*(int64_t **)self)[-2];  // offset to the top of the object, as in the thunk
            ((void (*)(void *, uint64_t, uint64_t, uint64_t))G(MODE_TOAST))((uint8_t *)self + to_top, 2, 0, 0);
            return;
        }
    }
    ((void (*)(void *, void *, const wchar_t *, uint64_t, const wchar_t *, uint64_t))G(TOAST_THUNK))(self, cfg, sec, sec_n, key, key_n);
}

// The "Input Method" list on the Mac has only mouse (1) and WASD (4); the set is hard-coded. Items are added with
// DROPDOWN_VT[174]: (dropdown, const wstring *label, value, 1, 0), where value is {function, mode byte}. After the
// WASD item (value 4 and the stock WASD label) "Controller" is added: value 2 and the stock label.
// The list's own handler writes the player's choice to GENERAL/user_input_mode, and SET_PREF(2) writes "gamepad".
// The options panel keeps a snapshot of the settings: while they differ it shows Save/Cancel, and Cancel restores the
// snapshot. So the setting string is the source of the choice: h_setting turns the mode on and off from it and
// h_set_sel selects the list item from it. The game's own comparisons read "gamepad" as mouse unless the mode read is
// corrected, and are worked around.
#define ADD_ITEM RES[SY_ADD_ITEM]
#define SET_SEL RES[SY_SET_SEL]
#define LABEL_TEXT RES[SY_LABEL_TEXT]
#define CFG_GET RES[SY_CFG_GET]
enum { LABEL_PAD = 6377, LABEL_WASD = 7248 };
typedef struct { uint64_t w[3]; } wstr_t;               // libc++ std::wstring: long form if the top bit of w[2] is set
typedef struct { uint64_t fn; uint64_t data; } value_t;  // item value: {function, mode byte}
static bool game_on_pad(void);
static wstr_t label_text(uint32_t id) { return ((wstr_t (*)(uint64_t))G(LABEL_TEXT))(id); }  // returned via x8
static void wstr_free(wstr_t *s) {
    static void (*del)(void *);
    if (!del) del = (void (*)(void *))dlsym(RTLD_MAIN_ONLY, "_ZdlPv");  // the string was allocated by the game's allocator
    if ((s->w[2] >> 63) && del) del((void *)s->w[0]);
}
static bool wstr_eq(const wstr_t *a, const wstr_t *b) {
    bool la = a->w[2] >> 63, lb = b->w[2] >> 63;
    size_t na = la ? a->w[1] : (uint8_t)(a->w[2] >> 56), nb = lb ? b->w[1] : (uint8_t)(b->w[2] >> 56);
    return na == nb && !wmemcmp(la ? (const wchar_t *)a->w[0] : (const wchar_t *)a, lb ? (const wchar_t *)b->w[0] : (const wchar_t *)b, na);
}
// CFG_GET result; st: 0 found, 2 missing.
typedef struct { uint32_t st, pad; wstr_t s; } cfg_val_t;
// key: L"user_input_mode" or L"last_selected_KBM_input_mode" (GENERAL section).
static int setting_mode(const wchar_t *key) {  // 2 gamepad, 1 mouse, 4 WASD, 0 missing or unreadable
    void *cfg = *(void **)((uint8_t *)((void *(*)(void))G(SETTINGS))() + OFF_SETTINGS_CONFIG);
    if (!cfg) return 0;
    cfg_val_t r = ((cfg_val_t (*)(void *, const wchar_t *, uint64_t, const wchar_t *, uint64_t))G(CFG_GET))(cfg, L"GENERAL", 7,
                                                                                                         key, wcslen(key));
    bool lng = r.s.w[2] >> 63;
    size_t n = lng ? r.s.w[1] : (uint8_t)(r.s.w[2] >> 56);
    const wchar_t *p = lng ? (const wchar_t *)r.s.w[0] : (const wchar_t *)&r.s;
    int m = 0;
    if (r.st == 0) {
        if (n == 7 && !wmemcmp(p, L"gamepad", 7)) m = 2;
        else if (n == 18 && !wmemcmp(p, L"mouse_and_keyboard", 18)) m = 1;
        else if (n == 4 && !wmemcmp(p, L"wasd", 4)) m = 4;
    }
    wstr_free(&r.s);
    return m;
}
typedef uint64_t (*add_item_t)(uint8_t *, const wstr_t *, value_t *, uint64_t, uint64_t);
static void *opt_dropdown;     // the input method dropdown with the added item (pointer comparison only)
static uint64_t opt_pad_index; // index of the "Controller" item
static uint64_t h_add_item(uint8_t *dd, const wstr_t *label, value_t *val, uint64_t a4, uint64_t a5) {
    bool wasd = val && val->fn && (uint8_t)val->data == 4;
    uint64_t fn = wasd ? val->fn : 0;
    if (wasd) { wstr_t w = label_text(LABEL_WASD); wasd = wstr_eq(label, &w); wstr_free(&w); }
    uint64_t r = ((add_item_t)G(ADD_ITEM))(dd, label, val, a4, a5);
    if (wasd) {
        uint64_t n = (*(uint64_t *)(dd + OFF_DROPDOWN_ITEMS_END) - *(uint64_t *)(dd + OFF_DROPDOWN_ITEMS)) / 16;  // index of the next item
        wstr_t pl = label_text(LABEL_PAD);
        value_t pv = {fn, 2};
        ((add_item_t)G(ADD_ITEM))(dd, &pl, &pv, 1, 0);
        if (pv.fn) ((void (*)(uint64_t, value_t *, void *, void *, void *))pv.fn)(0, &pv, 0, 0, 0);  // as the game does after adding an item
        wstr_free(&pl);
        opt_dropdown = dd; opt_pad_index = n;
        say(tr("game settings: added \"Controller\" to the input method list (item %llu)"), (unsigned long long)n);
    }
    return r;
}
static uint64_t h_set_sel(uint8_t *dd, uint64_t idx) {
    // The game selects the item from the setting when the list is built and when any setting changes (also after
    // "Cancel"), and on the Mac that yields the controller only while the mode read is corrected. If the setting holds
    // "gamepad", these two selections are redirected to "Controller". The player's own selection is left alone.
    if (dd == opt_dropdown && idx != opt_pad_index) {
        uint64_t ret = (uint64_t)__builtin_return_address(0);  // reached through a tail call
        if ((site_is(SITE_OPT_SEL_BUILD, ret) || site_is(SITE_OPT_SEL_REFRESH, ret)) && setting_mode(L"user_input_mode") == 2) idx = opt_pad_index;
    }
    return ((uint64_t (*)(uint8_t *, uint64_t))G(SET_SEL))(dd, idx);
}
// "Input" options tab. One game function decides what is shown for the input mode: it hides everything that depends on
// the mode, then shows the mouse/WASD rows and elements, or for the controller the "Controller #…" sections and two
// more elements. The controller branch is intact but taken only while the mode read is corrected; otherwise the mode is
// read as mouse. While the setting holds "gamepad", the tab's per-frame update (slot 45) forces the visibility of the
// controller branch. SET_VISIBLE and ROW_HIDE do nothing if the element is already in that state.
#define PAGE_UPDATE RES[SY_PAGE_UPDATE]
#define ROW_HIDE RES[SY_ROW_HIDE]
#define SET_VISIBLE RES[SY_SET_VISIBLE]
static void ui_visible(uint8_t *page, int off, bool on) {
    void *e = *(void **)(page + off);
    if (e) ((void (*)(void *, int))G(SET_VISIBLE))(e, on);
}
static void row_hide(uint8_t *page, int idx_off, int has_off) {
    if (page[has_off]) ((void (*)(void *, uint64_t))G(ROW_HIDE))(*(void **)(page + OFF_PAGE_ROWS), *(uint64_t *)(page + idx_off));
}
static uint64_t h_page_update(uint8_t *page, float a, float b) {
    uint64_t r = ((uint64_t (*)(uint8_t *, float, float))G(PAGE_UPDATE))(page, a, b);
    if (atomic_load(&input_setting) == 2 && *(void **)(page + OFF_PAGE_ROWS)) {
        ui_visible(page, OFF_PAGE_AIM_LIST, false);
        ui_visible(page, OFF_PAGE_KEYS_TABLE, false);
        row_hide(page, OFF_PAGE_ROW_KEYS_RESET, OFF_PAGE_ROW_KEYS_RESET_HAS);
        row_hide(page, OFF_PAGE_ROW_KEYS_HINT, OFF_PAGE_ROW_KEYS_HINT_HAS);
        row_hide(page, OFF_PAGE_ROW_AIM, OFF_PAGE_ROW_AIM_HAS);
        row_hide(page, OFF_PAGE_ROW_CURSOR, OFF_PAGE_ROW_CURSOR_HAS);
        for (void **e = *(void ***)(page + OFF_PAGE_PAD_SECTIONS), **end = *(void ***)(page + OFF_PAGE_PAD_SECTIONS_END); e && e != end; e++)
            ((void (*)(void *, int))G(SET_VISIBLE))(*e, true);
        ui_visible(page, OFF_PAGE_PAD_A, true);
        ui_visible(page, OFF_PAGE_PAD_B, true);
    }
    return r;
}

// ---------- Build plans: watching the plan files ----------
// The game watches its build plan folder (Preferences/BuildPlanner) and every plan file in it with kqueue
// (EVFILT_VNODE, NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB) and reloads all plans on any event. On the Mac
// NOTE_ATTRIB keeps arriving on the plan files (why is not established), so the plans reload many times a second: the
// plan list stays empty and the gem panels keep jumping to the first skill. The game's vnode watches are registered
// without NOTE_ATTRIB, all of them, not only the plans': only attribute changes stop being noticed; a plan is still
// reloaded when it is written, extended or deleted. Calls from other images pass unchanged. The library's own image
// is not interposed, so the calls below are the real kevent.
static int h_kevent(int kq, const struct kevent *ch, int nch, struct kevent *ev, int nev, const struct timespec *to) {
    static __thread struct kevent *buf;
    static __thread int cap;
    int k = nch;  // first entry to change; nch: none
    if (nch > 0 && in_text((uint64_t)__builtin_return_address(0)))
        for (k = 0; k < nch && !(ch[k].filter == EVFILT_VNODE && (ch[k].fflags & NOTE_ATTRIB)); k++) {}
    if (k >= nch) return kevent(kq, ch, nch, ev, nev, to);
    if (nch > cap) {
        struct kevent *b = realloc(buf, (size_t)nch * sizeof *b);
        if (!b) return kevent(kq, ch, nch, ev, nev, to);
        buf = b;
        cap = nch;
    }
    memcpy(buf, ch, (size_t)nch * sizeof *buf);
    for (int i = k; i < nch; i++)
        if (buf[i].filter == EVFILT_VNODE) buf[i].fflags &= ~(uint32_t)NOTE_ATTRIB;
    static _Atomic bool told;
    if (!atomic_exchange(&told, true)) say(tr("build plans: the game's file watch registered without NOTE_ATTRIB"));
    return kevent(kq, buf, nch, ev, nev, to);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *repl, *orig; } kevent_interpose[] = {
    {(const void *)h_kevent, (const void *)kevent}};

// ---------- Installing the hooks ----------
// Slots are written only if every one of them holds exactly the expected function; otherwise nothing is touched.
typedef struct { uint64_t table; int first, n; const uint64_t *expect, *repl; const char *what; } site_t;

static bool matches(const site_t *t) {
    uint64_t *vt = (uint64_t *)G(t->table);
    for (int i = 0; i < t->n; i++)
        if (vt[t->first + i] != G(t->expect[i])) {
            say(tr("%s: slot %d = %llx, expected %llx — a different function in the slot, installing no hooks"), t->what, t->first + i,
                vt[t->first + i] - (uint64_t)slide, t->expect[i]);
            return false;
        }
    return true;
}

static bool write_slots(const site_t *t) {
    uint64_t *vt = (uint64_t *)G(t->table);
    long pg = sysconf(_SC_PAGESIZE);
    uintptr_t a = (uintptr_t)&vt[t->first] & ~(uintptr_t)(pg - 1);
    uintptr_t e = ((uintptr_t)&vt[t->first + t->n] + pg - 1) & ~(uintptr_t)(pg - 1);
    if (mprotect((void *)a, e - a, PROT_READ | PROT_WRITE)) { say(tr("%s: mprotect, error %d"), t->what, errno); return false; }
    for (int i = 0; i < t->n; i++) vt[t->first + i] = t->repl[i];
    mprotect((void *)a, e - a, PROT_READ);
    return true;
}

// The game is actually on the controller, not merely asked to be. The cursor and mouse follow this: while a mode
// change is deferred (a menu above the world) the previous mode is still in effect and is used to close the menu.
static bool game_on_pad(void) { return atomic_load(&present) && atomic_load(&exposed) && get_mode() == 2; }

// The game does not hide the system cursor in controller mode. It is hidden while the game is on the controller and
// active, menus included, as the cursor setting says (cursor_pref). Main thread only.
static bool cursor_hidden;
static void cursor_set(bool hide) {
    if (hide == cursor_hidden) return;
    cursor_hidden = hide;
    if (hide) { [NSCursor hide]; CGDisplayHideCursor(kCGDirectMainDisplay); }
    else { [NSCursor unhide]; CGDisplayShowCursor(kCGDirectMainDisplay); }
    say(hide ? tr("cursor hidden (controller mode)") : tr("cursor shown"));
}
static NSTimeInterval mouse_at;  // the last mouse or trackpad event in the game app, seconds since boot
static void cursor_tick(void) {
    int m = atomic_load(&cursor_pref);
    bool want = game_on_pad() && NSApp.isActive && m != CURSOR_SHOW &&
                !(m == CURSOR_IDLE_HIDE && NSProcessInfo.processInfo.systemUptime - mouse_at < CURSOR_IDLE);
    cursor_set(want);
}

// No hooks installed: the app must not show the start mode or the players of an earlier launch as the game's.
static void inactive(void) {
    write_pref(false);
    if (players_paths()) unlink(players_path);
    mark_loaded(false);
}

__attribute__((constructor)) static void start(void) {
    log_trim();
    read_pref();  // also decides whether to log
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (_dyld_get_image_header(i)->filetype == MH_EXECUTE) {
            slide = _dyld_get_image_vmaddr_slide(i);
            exe_mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
            break;
        }
    say(tr("loaded, slide %lx"), (long)slide);
    if (!exe_mh || !resolve_all()) { say(tr("core targets not found (different game build?), no hooks installed")); inactive(); return; }

    uint64_t h0_exp[1] = {SETTING_FN}, h10_exp[2] = {TO_PAD_FN, TO_KB_FN};
    uint64_t s_exp[5] = {RES[SY_SESS0], RES[SY_SESS1], RES[SY_SESS2], RES[SY_SESS3], RES[SY_SESS4]};
    uint64_t u_exp[1] = {INGAME_UPDATE};
    const uint64_t mgr[10] = {(uint64_t)m_nop, (uint64_t)m_nop, (uint64_t)m_nop, (uint64_t)m_nop, (uint64_t)m_update,
                              (uint64_t)m_nop, (uint64_t)m_devices, (uint64_t)m_connected, (uint64_t)m_caps, (uint64_t)m_state};
    const uint64_t h0[1] = {(uint64_t)h_setting}, h10[2] = {(uint64_t)h_to_pad, (uint64_t)h_to_kb};
    const uint64_t s_new[5] = {(uint64_t)h_sess_dtor, (uint64_t)h_sess_ddtor, G(RES[SY_SESS2]), G(RES[SY_SESS3]), (uint64_t)h_sess_notify};
    const uint64_t u_new[1] = {(uint64_t)h_ingame_update};
    uint64_t p_exp[1] = {RES[SY_SLOT20]}, q_exp[1] = {RES[SY_SLOT25]}, k_exp[1] = {PKT_HANDLE};
    const uint64_t p_new[1] = {(uint64_t)h_slot20}, q_new[1] = {(uint64_t)h_slot25}, k_new[1] = {(uint64_t)h_pkt_handle};
    // Everything is mandatory except the network part and the input mode change message.
    site_t sites[5 + 1 + 3 + 2 * VTB_MULTI + 3] = {
        {MGR_VT_BASE, 3, 10, MGR_STUBS, mgr, tr("controller manager")},
        {HANDLER_VT, 0, 1, h0_exp, h0, tr("input handler [0]")},
        {HANDLER_VT, 10, 2, h10_exp, h10, tr("input handler [10..11]")},
        {SESS_LISTENER_VT, 0, 5, s_exp, s_new, tr("session listener")},
        {INGAME_VT, 2, 1, u_exp, u_new, tr("in-world state update")},
    };
    int ns = 5;
    // Local co-op: the world does not call [10] with two local players; the step is made from [13] then.
    uint64_t a_exp[1] = {PAD_AUTO};
    const uint64_t a_new[1] = {(uint64_t)h_pad_auto};
    sites[ns++] = (site_t){HANDLER_VT, 13, 1, a_exp, a_new, tr("input handler [13]")};
    sites[ns++] = (site_t){VTB[VT_PLAYER_VT], 20, 1, p_exp, p_new, tr("player controller handler")};
    sites[ns++] = (site_t){VTB[VT_PLAYER_VT], 25, 1, q_exp, q_new, tr("action execution")};
    if (!feat_pkt) say(tr("network disabled (parse error catching): required targets not found"));
    else if (VTB[VT_PKT_HANDLER_VT]) sites[ns++] = (site_t){VTB[VT_PKT_HANDLER_VT], 2, 1, k_exp, k_new, tr("incoming packet parsing")};
    else say(tr("network: numbers of unparsed packets are not logged: parser vtable not found"));
    uint64_t ai_exp[1] = {ADD_ITEM}, ss_exp[1] = {SET_SEL}, pu_exp[1] = {PAGE_UPDATE}, to_exp[1] = {TOAST_THUNK};
    const uint64_t ai_new[1] = {(uint64_t)h_add_item}, ss_new[1] = {(uint64_t)h_set_sel}, pu_new[1] = {(uint64_t)h_page_update},
                   to_new[1] = {(uint64_t)h_toast};
    // Subclasses of the dropdown share the add and select methods: every vtable found is hooked.
    for (int t = 0; t < VTB_CNT[VT_DROPDOWN_VT]; t++) {
        sites[ns++] = (site_t){VTB_ALL[VT_DROPDOWN_VT][t], 174, 1, ai_exp, ai_new, tr("dropdown: add item")};
        sites[ns++] = (site_t){VTB_ALL[VT_DROPDOWN_VT][t], 196, 1, ss_exp, ss_new, tr("dropdown: select item")};
    }
    say(tr("input method in game settings: dropdown vtables %d"), VTB_CNT[VT_DROPDOWN_VT]);
    sites[ns++] = (site_t){VTB[VT_OPT_PAGE_VT], 45, 1, pu_exp, pu_new, tr("settings: Input page update")};
    if (RES_OK(TOAST_THUNK) && RES_OK(MODE_TOAST) && VTB[VT_TOAST_VT])
        sites[ns++] = (site_t){VTB[VT_TOAST_VT], 0, 1, to_exp, to_new, tr("input mode change message")};
    else say(tr("input mode change message disabled: required targets not found"));
    for (int i = 0; i < ns; i++) if (!matches(&sites[i])) { inactive(); return; }
    for (int i = 0; i < ns; i++)
        if (!write_slots(&sites[i])) { say(tr("hook installation aborted at step %d"), i); inactive(); return; }
    say(tr("hooks installed (%d)"), ns);
    mark_loaded(true);
    mrb_install();
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { rescan(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidDisconnectNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { rescan(); }];
        rescan();
        hid_start();
        steam_start();
        players_start();
        // In controller mode with the cursor hidden for good, mouse and trackpad events are dropped: otherwise the
        // game highlights elements under the hidden cursor. With the other settings they pass and show the cursor.
        [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged |
                                                       NSEventMaskOtherMouseDragged | NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
                                                       NSEventMaskRightMouseDown | NSEventMaskRightMouseUp | NSEventMaskOtherMouseDown |
                                                       NSEventMaskOtherMouseUp | NSEventMaskScrollWheel)
                                              handler:^NSEvent *(NSEvent *e) {
            mouse_at = NSProcessInfo.processInfo.systemUptime;  // in mouse mode too: a switch by mouse keeps the cursor
            if (!game_on_pad() || !NSApp.isActive) return e;
            if (atomic_load(&cursor_pref) == CURSOR_HIDE) return nil;
            cursor_tick();
            return e;
        }];
        [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) { cursor_tick(); }];
    });
}
