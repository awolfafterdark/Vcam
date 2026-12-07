// VCamClient.x -- Per-app gating + camera-position reporting, injected into apps
// (The in-app HUD described in point 2 below is currently DISABLED; see the note
// above vcam_client_show_hud.)
//
// Two jobs, both because the daemon serves every app from one process and cannot
// cleanly tell apps apart from inside:
//
//   1. Per-app gating. When the app starts a capture session it publishes the
//      verdict for its own bundle identifier into shared memory; the daemon then
//      honours clientAllowed. In system-wide mode the verdict is always YES, so
//      this is a no-op and the tweak works even if this dylib fails to load.
//
//   2. The floating HUD, OVER THE APP. A window created in SpringBoard is
//      composited beneath a foreground app's own scene on modern iOS, so it is
//      invisible while an app is up -- which is exactly when the user wants the
//      controls. The fix is to put the pill in the app's OWN active scene, from
//      inside the app, at UIWindowLevelAlert. We raise it while a capture session
//      is running (the only time the camera controls are useful) and take it down
//      when the session stops. The shared VCamFloatingHUD is the same pill the
//      SpringBoard HUD shows; this is just the app-side trigger.
//
// Everything here is wrapped so a failure degrades to "no in-app HUD", never a
// crashed host app.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "../Shared/VCamSharedState.h"
#import "../Shared/VCamConfig.h"
#import "../Shared/VCamTypes.h"
#import "../Shared/VCamPaths.h"
#include <execinfo.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdarg.h>
#include <sys/stat.h>
#import <objc/runtime.h>
#import <substrate.h>

#include <mach/mach.h>
#include <dlfcn.h>

// VCamClientAudio.m -- replaces the microphone inside apps that capture audio with
// their own AudioUnit / AudioQueue / AVAudioEngine instead of an AVCaptureSession.
void vcam_client_audio_install(void);
void vcam_client_audio_reload(void);

// -- Client-side crash / lifecycle log -----------------------------------------
// When an app dies after we hooked it, the system crash report is often missing
// (ReportCrash is memory-limited and gets jetsam-killed on big apps such as
// TikTok), which leaves "it crashed" with no stack. When WamBamVCam/debug.flags
// has the trace bit (value 4) set, every app we are injected into records, to
// WamBamVCam/client.log (or, if that is not writable from the app sandbox, to the
// app's own tmp/wbfc-client.log): capture-session lifecycle (inputs, camera
// position, active format), every NSException at the moment it is thrown (with a
// stack), a native stack for fatal signals, and a 2-second heartbeat carrying the
// process memory footprint (an app that dies with no signal line and a climbing
// footprint was jetsam-killed). Off by default: nothing is installed or written.
static int    g_clientLogFD    = -1;
static BOOL   g_crashLogOn     = NO;
static size_t g_clientLogBytes = 0;
static char   g_bidC[96]       = "?";
static struct sigaction g_prevSA[32];

static uint32_t vcam_footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &cnt) != KERN_SUCCESS) return 0;
    return (uint32_t)(info.phys_footprint >> 20);
}

// Not static: VCamClientAudio.m logs through it as well.
void vcam_clog(const char *fmt, ...) {
    if (g_clientLogFD < 0 || g_clientLogBytes > 3u * 1024u * 1024u) return;
    char line[700];
    int n = snprintf(line, sizeof line, "%.3f pid%d %s mem=%uMB ",
                     CFAbsoluteTimeGetCurrent(), (int)getpid(), g_bidC,
                     (unsigned)vcam_footprint_mb());
    if (n < 0) return;
    va_list ap; va_start(ap, fmt);
    int m = vsnprintf(line + n, sizeof line - (size_t)n - 2, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    n += m;
    if (n > (int)sizeof line - 2) n = (int)sizeof line - 2;
    line[n++] = '\n';
    if (write(g_clientLogFD, line, (size_t)n) > 0) g_clientLogBytes += (size_t)n;
}

static void vcam_crash_sig(int sig, siginfo_t *info, void *ctx) {
    // A crash-reporting SDK that handles a trap and returns makes the CPU re-execute
    // the same instruction, so the same signal can arrive thousands of times a
    // second. Log the first few only.
    static volatile int hits = 0;
    char hdr[200];
    int n = snprintf(hdr, sizeof hdr, "%.3f pid%d %s *** FATAL SIGNAL %d addr=%p\n",
                     CFAbsoluteTimeGetCurrent(), (int)getpid(), g_bidC, sig,
                     info ? info->si_addr : NULL);
    if (g_clientLogFD >= 0 && n > 0 && ++hits <= 4 &&
        g_clientLogBytes < 3u * 1024u * 1024u) {
        (void)write(g_clientLogFD, hdr, (size_t)n);
        void *frames[64];
        int c = backtrace(frames, 64);
        backtrace_symbols_fd(frames, c, g_clientLogFD);
        fsync(g_clientLogFD);
    }
    struct sigaction prev = g_prevSA[sig];
    if ((prev.sa_flags & SA_SIGINFO) && prev.sa_sigaction &&
        prev.sa_sigaction != vcam_crash_sig) {
        prev.sa_sigaction(sig, info, ctx);
    } else if (!(prev.sa_flags & SA_SIGINFO) && prev.sa_handler &&
               prev.sa_handler != SIG_DFL && prev.sa_handler != SIG_IGN) {
        prev.sa_handler(sig);
    } else {
        signal(sig, SIG_DFL);
        raise(sig);
    }
}

/// (Re)installs the handlers, chaining to whatever was there. Apps with their own
/// crash SDK replace handlers after launch, so this is called again at session
/// start; it is a no-op for any signal still pointing at ours.
static void vcam_install_crash_signals(void) {
    if (!g_crashLogOn) return;
    const int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP, SIGFPE };
    for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) {
        int s = sigs[i];
        struct sigaction cur;
        if (sigaction(s, NULL, &cur) != 0) continue;
        if ((cur.sa_flags & SA_SIGINFO) && cur.sa_sigaction == vcam_crash_sig) continue;
        g_prevSA[s] = cur;
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = vcam_crash_sig;
        sa.sa_flags = SA_SIGINFO;
        sigemptyset(&sa.sa_mask);
        sigaction(s, &sa, NULL);
    }
}

static void vcam_log_session(const char *what, AVCaptureSession *session) {
    if (!g_crashLogOn || !session) return;
    @try {
        NSMutableString *s = [NSMutableString string];
        for (AVCaptureInput *input in session.inputs) {
            if (![input isKindOfClass:AVCaptureDeviceInput.class]) continue;
            AVCaptureDevice *dev = [(AVCaptureDeviceInput *)input device];
            if (![dev hasMediaType:AVMediaTypeVideo]) {
                [s appendString:@" [audio-in]"];
                continue;
            }
            CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription);
            FourCharCode sub = CMFormatDescriptionGetMediaSubType(dev.activeFormat.formatDescription);
            [s appendFormat:@" [video pos=%ld %dx%d sub=%08x zoom=%.2f]", (long)dev.position,
                (int)d.width, (int)d.height, (unsigned)sub, (double)dev.videoZoomFactor];
        }
        NSMutableString *o = [NSMutableString string];
        for (AVCaptureOutput *out in session.outputs) {
            [o appendFormat:@" %@", NSStringFromClass(out.class)];
        }
        vcam_clog("%s preset=%s running=%d%s | outputs:%s", what,
                  session.sessionPreset.UTF8String ?: "?", (int)session.isRunning,
                  s.UTF8String, o.UTF8String);
    } @catch (NSException *ex) { VCAM_UNUSED(ex); }
}

// -- NSException tracing -----------------------------------------------------------
// objc_exception_throw is hooked by address (not %hookf) so no declaration from
// the ARC-unavailable runtime header is needed, and only when logging is switched
// on. Apps throw and catch plenty of harmless exceptions, so a stack is recorded
// for the first 60 and for any that mention AV / capture / camera.
typedef void (*VCamThrowFn)(id);
static VCamThrowFn g_origThrow = NULL;
static volatile int g_throwCount = 0;

static void vcam_hook_throw(id exception) {
    if (g_crashLogOn) {
        @try {
            NSException *ex = [exception isKindOfClass:NSException.class] ? (NSException *)exception : nil;
            NSString *nm = ex.name ?: NSStringFromClass([exception class]) ?: @"?";
            NSString *rs = ex.reason ?: @"";
            if (rs.length > 300) rs = [rs substringToIndex:300];
            int count = ++g_throwCount;
            NSString *hay = [NSString stringWithFormat:@"%@ %@", nm, rs];
            BOOL interesting = count <= 60 ||
                [hay rangeOfString:@"AV"].location != NSNotFound ||
                [hay rangeOfString:@"capture" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [hay rangeOfString:@"camera" options:NSCaseInsensitiveSearch].location != NSNotFound;
            vcam_clog("*** NSException #%d %s: %s", count, nm.UTF8String, rs.UTF8String);
            if (interesting) {
                NSArray<NSString *> *bt = NSThread.callStackSymbols;
                for (NSUInteger i = 0; i < bt.count && i < 25; i++) vcam_clog("  %s", bt[i].UTF8String);
            }
        } @catch (...) {}
    }
    if (g_origThrow) g_origThrow(exception);
    abort();   // objc_exception_throw does not return
}

static void vcam_install_exception_trace(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sym = dlsym(RTLD_DEFAULT, "objc_exception_throw");
        if (sym) MSHookFunction(sym, (void *)vcam_hook_throw, (void **)&g_origThrow);
    });
}

static dispatch_source_t g_hbTimer;
static void vcam_start_heartbeat(void) {
    if (g_hbTimer) return;
    g_hbTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(g_hbTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              2 * NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(g_hbTimer, ^{
        if (g_crashLogOn) vcam_clog("hb");
    });
    dispatch_resume(g_hbTimer);
}

/// Re-reads debug.flags (at most once a second) and switches client logging on
/// when the trace bit (4) is set. Called at load and from every session hook, so
/// flipping the flag takes effect without relaunching the app.
static void vcam_client_refresh_log(void) {
    // This dylib is loaded into daemons and extensions as well; only real apps
    // (bundle path ends in .app) ever get the logger.
    static BOOL isApp, checked;
    if (!checked) {
        isApp = [NSBundle.mainBundle.bundlePath hasSuffix:@".app"];
        checked = YES;
    }
    if (!isApp) return;

    static double lastCheck = 0;
    double now = CFAbsoluteTimeGetCurrent();
    if (now - lastCheck < 1.0) return;
    lastCheck = now;

    uint32_t flags = 0;
    @try {
        NSString *fp = [VCamLibraryDir() stringByAppendingPathComponent:@"debug.flags"];
        NSString *txt = [NSString stringWithContentsOfFile:fp encoding:NSUTF8StringEncoding error:nil];
        flags = (uint32_t)strtoul((txt ?: @"0").UTF8String, NULL, 10);
    } @catch (NSException *ex) { VCAM_UNUSED(ex); }

    BOOL want = (flags & 4u) != 0;
    if (!want) { g_crashLogOn = NO; return; }
    if (g_crashLogOn) { vcam_install_crash_signals(); return; }

    if (g_clientLogFD < 0) {
        NSString *lp = [VCamLibraryDir() stringByAppendingPathComponent:@"client.log"];
        int fd = open(lp.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0666);
        if (fd < 0) {
            NSString *alt = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wbfc-client.log"];
            fd = open(alt.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0666);
        }
        if (fd < 0) return;
        g_clientLogFD = fd;
    }
    g_crashLogOn = YES;
    vcam_clog("--- client logging ON (flags=%u) ---", flags);
    vcam_install_crash_signals();
    vcam_install_exception_trace();
    vcam_start_heartbeat();
}

static NSString *vcam_own_bundle_id(void) {
    static NSString *bid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    });
    return bid;
}

/// Publishes whether the vcam should apply to this process.
static void vcam_publish_client_verdict(void) {
    if (vcam_shm_open() != 0) return;

    VCamConfig *cfg = [VCamConfig shared];
    [cfg reload];

    NSString *bid = vcam_own_bundle_id();
    BOOL allowed  = [cfg isAppEnabled:bid];

    vcam_shm_set_client_allowed(allowed ? 1 : 0);   // one field, never the whole state

    vcam_notify_post(kVCamNotifyClientChanged);

    VCamLogI("VCamClient: %{public}@ -> allowed=%d (perApp=%d)",
             bid, (int)allowed, (int)cfg.perAppEnabled);
}

// -- Active camera position ----------------------------------------------
// The daemon cannot tell front from back reliably; the app can, by reading the
// session's device input. Publishing it lets the user scope the vcam to one
// camera (a feature, and a lever when one camera's path crashes an app).
static void vcam_publish_camera_position(AVCaptureSession *session) {
    if (!session) return;
    VCamCameraPos pos = VCamCamPosUnknown;
    @try {
        for (AVCaptureInput *input in session.inputs) {
            if (![input isKindOfClass:AVCaptureDeviceInput.class]) continue;
            AVCaptureDevice *dev = [(AVCaptureDeviceInput *)input device];
            if (![dev hasMediaType:AVMediaTypeVideo]) continue;
            if (dev.position == AVCaptureDevicePositionBack)  { pos = VCamCamPosBack;  break; }
            if (dev.position == AVCaptureDevicePositionFront) { pos = VCamCamPosFront; break; }
        }
    } @catch (NSException *ex) { VCAM_UNUSED(ex); }

    if (pos == VCamCamPosUnknown) return;   // keep the last known position
    if (vcam_shm_open() != 0) return;

    vcam_shm_set_active_camera_pos((uint8_t)pos);   // one field, never the whole state
}

// -- In-app HUD -- DISABLED --------------------------------------------------
// Raising a UIWindow inside every host app on startRunning destabilised camera
// apps across the board (and showed a second pill alongside the SpringBoard one).
// Until it can be done without touching the host app's own camera UI, the HUD is
// SpringBoard-only. The per-app verdict and camera-position reporting below do
// NOT create any UI, so they stay -- they are just shared-memory writes.
static void vcam_client_show_hud(void) { /* disabled: see note above */ }
static void vcam_client_hide_hud(void) { /* disabled: see note above */ }

%hook AVCaptureSession

- (void)startRunning {
    vcam_client_refresh_log();
    @try {
        vcam_publish_client_verdict();
        vcam_publish_camera_position(self);
    } @catch (NSException *ex) {
        VCamLogE("VCamClient: verdict publish threw %{public}@", ex.reason);
    }
    vcam_log_session("startRunning(pre)", self);
    %orig;
    vcam_log_session("startRunning(post)", self);
    // The camera is live in this app now: raise the controls over it.
    vcam_client_show_hud();
}

- (void)stopRunning {
    vcam_log_session("stopRunning(pre)", self);
    %orig;
    vcam_log_session("stopRunning(post)", self);
    vcam_client_hide_hud();
}

- (void)removeInput:(AVCaptureInput *)input {
    vcam_log_session("removeInput(pre)", self);
    %orig;
    vcam_log_session("removeInput(post)", self);
}

- (void)commitConfiguration {
    %orig;
    vcam_client_refresh_log();
    vcam_log_session("commitConfiguration", self);
}

- (void)addInput:(AVCaptureInput *)input {
    vcam_client_refresh_log();
    %orig;
    vcam_log_session("addInput", self);
    // Publish early too: some apps configure inputs well before startRunning,
    // and a few third-party SDKs drive the graph without calling startRunning
    // on the public class at all.
    @try {
        vcam_publish_client_verdict();
        vcam_publish_camera_position(self);
    } @catch (NSException *ex) {
        VCAM_UNUSED(ex);
    }
}

%end

%ctor {
    // Only meaningful inside real apps. Skip daemons and SpringBoard.
    @autoreleasepool {
        if (!NSBundle.mainBundle.bundleIdentifier) return;
        if ([vcam_own_bundle_id() isEqualToString:@"com.apple.springboard"]) return;

        vcam_shm_open();

        strlcpy(g_bidC, vcam_own_bundle_id().UTF8String ?: "?", sizeof g_bidC);
        vcam_client_refresh_log();   // opt-in diagnostics (debug.flags trace bit)

        // In-app microphone replacement (real apps only; gated inside).
        vcam_client_audio_install();

        // Keep the verdict current, and the HUD in step, if the user flips
        // settings while the app sits in the foreground.
        vcam_notify_observe(kVCamNotifyConfigChanged,
                            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            vcam_publish_client_verdict();
            vcam_client_audio_reload();   // new audio mode / source / per-app verdict
        });

        %init;
    }
}
