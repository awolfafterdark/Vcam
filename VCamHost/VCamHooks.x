// VCamHooks.x -- Frame substitution in the capture graph, with fallbacks
//
// ===========================================================================
//  THE BOOT-LOOP TRAP -- read before touching this file
// ===========================================================================
//  -[BWStillImageSampleBufferSinkNode initWithInputMediaType:sinkID:] takes an
//  OSType (a uint32 FourCC, 'vide' == 0x76696465) as its FIRST argument, not an
//  Objective-C object. Hooking it with an `id` parameter makes ARC -- or any
//  %orig bridging -- retain the integer 0x76696465 as if it were a pointer.
//  That dereferences unmapped memory inside cameracaptured, which crashes.
//  SpringBoard waits synchronously on cameracaptured's torch XPC service during
//  startup, so a crash loop there hangs the device at the Apple logo.
//
//  This file therefore NEVER hooks that initialiser. Only
//  -renderSampleBuffer:forInput: is hooked, whose signature is object-typed and
//  stable from iOS 15 through 26.
// ===========================================================================
//
// Tiers. Each is a different route for our pixels, and the arbiter escalates
// when it observes real frames flowing with none of them being replaced:
//
//   0  sink hooks        -- substitute at the six sink selectors. Preferred:
//                           each sink knows the exact shape its client asked
//                           for, so substitution is format-honest.
//   1  emit replacement  -- substitute at BWNodeOutput emitSampleBuffer:, the
//                           one point every frame passes through. Coarser (one
//                           shape for all consumers downstream) but it works
//                           when no sink selector could be hooked.
//   2  discovered hooks  -- enumerate the runtime for any *SinkNode class
//                           responding to renderSampleBuffer:forInput: and hook
//                           whatever turns up. This is the insurance policy
//                           against Apple renaming these classes.
//   3  client side       -- give up in-daemon and let the app-side library own
//                           it. Published for the app to act on.
//
// Format contract: every substitution derives its shape from the sample buffer
// being replaced, so a connection that asked for 640x480 BGRA gets exactly
// that. `fallbackFormat` below applies only when a buffer declares no format at
// all -- a compressed still, usually.

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#import <substrate.h>
#include <stdatomic.h>
#include <mach/mach_time.h>

#import "VCamTypes.h"
#import "VCamSharedState.h"
#import "VCamDiagnostics.h"
#import "VCamFrameEngine.h"
#import "VCamAudioEngine.h"
#import "VCamPaths.h"
#import "VCamFrameVariant.h"
#import "VCamPixelConverter.h"

extern int vcam_ios_major(void);

// -- Remote debug switches + trace ------------------------------------------
// A tiny file next to the config, WamBamVCam/debug.flags, holds one integer that
// is re-read every couple of seconds. Bit 0 (1) disables the movie-recording hook,
// bit 1 (2) disables the microphone hook, bit 2 (4) turns on the trace log
// WamBamVCam/trace.log. It lets a misbehaving hook be isolated on a live device
// without a rebuild. Absent file == 0 == normal behaviour, nothing logged.
#include <os/lock.h>
#include <stdarg.h>
#include <sys/stat.h>
#import <pthread.h>

static _Atomic uint32_t g_dbgFlags = 0;
#define kVCamDbgNoVideoHook 1u
#define kVCamDbgNoAudioHook 2u
#define kVCamDbgTrace       4u

static void vcam_refresh_debug_flags(void) {
    @autoreleasepool {
        NSString *p = [VCamLibraryDir() stringByAppendingPathComponent:@"debug.flags"];
        NSString *s = [NSString stringWithContentsOfFile:p
                                                encoding:NSUTF8StringEncoding error:nil];
        uint32_t v = s ? (uint32_t)strtoul(s.UTF8String, NULL, 0) : 0;
        atomic_store_explicit(&g_dbgFlags, v, memory_order_relaxed);
    }
}

static inline uint32_t vcam_dbg(void) {
    return atomic_load_explicit(&g_dbgFlags, memory_order_relaxed);
}

// Bit 3 (8)  : leave the real frame's crop/zoom geometry attachments alone.
// Bit 4 (16) : flip the direction of the landscape-buffer pre-rotation.
// Bit 5 (32) : disable the pre-rotation altogether.
// Bit 6 (64) : switch off the engine's synthetic 30Hz drive (frames it pushes of
//              its own when the real graph goes quiet, e.g. during a camera flip).
#define kVCamDbgKeepGeometry 8u
#define kVCamDbgNoDrive      64u
uint32_t vcam_debug_flags(void) { return vcam_dbg(); }

static uint64_t vcam_us_since(uint64_t t0) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return ((mach_absolute_time() - t0) * tb.numer / tb.denom) / 1000ull;
}

static void vcam_trace(const char *fmt, ...) {
    if (!(vcam_dbg() & kVCamDbgTrace)) return;
    static _Atomic uint32_t n = 0;
    uint32_t i = atomic_fetch_add_explicit(&n, 1, memory_order_relaxed);
    if (i > 2500 && (i % 30) != 0) return;         // dense start, sparse after
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static const char *path = NULL;
    char line[320];
    va_list ap; va_start(ap, fmt); vsnprintf(line, sizeof line, fmt, ap); va_end(ap);
    os_unfair_lock_lock(&lock);
    if (!path) {
        path = strdup([[VCamLibraryDir() stringByAppendingPathComponent:@"trace.log"]
                          fileSystemRepresentation]);
    }
    FILE *f = fopen(path, "a");
    if (f) {
        if (ftell(f) < 600000) {
            fprintf(f, "%.3f t%x %s\n", CFAbsoluteTimeGetCurrent(),
                    (unsigned)pthread_mach_thread_np(pthread_self()), line);
        }
        fclose(f);
        chmod(path, 0666);
    }
    os_unfair_lock_unlock(&lock);
}

// -- Natural-render tracking ----------------------------------------------
// Mach time of the last time the real graph drove a remote sink. The frame
// engine only pushes its own frames once this has gone stale, so a healthy
// graph is never doubled up.
static _Atomic uint64_t g_lastNaturalRender = 0;

void vcam_note_natural_render(void) {
    atomic_store_explicit(&g_lastNaturalRender, mach_absolute_time(),
                          memory_order_relaxed);
}

uint64_t vcam_last_natural_render(void) {
    return atomic_load_explicit(&g_lastNaturalRender, memory_order_relaxed);
}

// -- Tier state -----------------------------------------------------------
static _Atomic uint32_t g_activeTier = VCamTierSinkHooks;

static inline BOOL vcam_tier_is(VCamTier t) {
    return atomic_load_explicit(&g_activeTier, memory_order_relaxed) == (uint32_t)t;
}

static void vcam_set_tier(VCamTier t) {
    uint32_t prev = atomic_exchange_explicit(&g_activeTier, (uint32_t)t,
                                             memory_order_relaxed);
    if (prev != (uint32_t)t) {
        VCamLogI("tier: %{public}s -> %{public}s",
                 vcam_diag_tier_name(prev), vcam_diag_tier_name(t));
        vcam_diag_set_active_tier((uint32_t)t);
    }
}

// -- Hook bookkeeping -----------------------------------------------------
typedef void (*VCamEmitFn)(id, SEL, CMSampleBufferRef);
typedef void (*VCamRenderFn)(id, SEL, CMSampleBufferRef, id);

static VCamEmitFn   orig_emitSampleBuffer    = NULL;
static VCamRenderFn orig_imageQueue_render   = NULL;
static VCamRenderFn orig_remoteQueue_render  = NULL;
static VCamRenderFn orig_photoEncoder_render = NULL;
static VCamRenderFn orig_stillImage_render   = NULL;
static VCamRenderFn orig_stillScaler_render  = NULL;
static VCamRenderFn orig_videoComp_render    = NULL;
static VCamRenderFn orig_audioConv_render    = NULL;

static uint32_t g_hooksAttempted = 0;
static uint32_t g_hooksInstalled = 0;

/// Originals for classes found by discovery. Each discovered class gets its own
/// slot so its %orig can be called without a lookup on the hot path.
#define kVCamMaxDiscovered 12
static struct {
    Class        cls;
    VCamRenderFn orig;
} g_discovered[kVCamMaxDiscovered];
static int g_discoveredCount = 0;

// =========================================================================
//  Gating
// =========================================================================
static inline BOOL vcam_should_replace(void) {
    VCamSharedState st;
    vcam_shm_read(&st);

    if (!st.enabled || st.paused) return NO;

    // Per-app mode honours the verdict published by VCamClient from inside the
    // app. In system-wide mode the flag is ignored entirely, so a VCamClient
    // that failed to load cannot break the common case.
    if (st.perAppEnabled && !st.clientAllowed) return NO;

    // Camera scope. Only gate when the user restricted it AND the client has
    // actually reported which camera is live -- if we do not know yet, replacing
    // is the safe default (the previous behaviour), so an app whose client never
    // reported is not silently left on the real camera.
    if (st.cameraScope != VCamCameraBoth &&
        st.activeCameraPos != VCamCamPosUnknown) {
        if (st.cameraScope == VCamCameraBack  && st.activeCameraPos != VCamCamPosBack)  return NO;
        if (st.cameraScope == VCamCameraFront && st.activeCameraPos != VCamCamPosFront) return NO;
    }

    return YES;
}

/// Audio + movie-recording hooks touch more fragile parts of the graph than the
/// preview sinks. A user whose app crashes on those paths can switch them off and
/// keep preview substitution. Default on.
static inline BOOL vcam_advanced_hooks_on(void) {
    VCamSharedState st;
    vcam_shm_read(&st);
    return st.advancedHooks != 0;
}

// =========================================================================
//  Replacement sample buffer
// =========================================================================
// -- Attachment carry-over -------------------------------------------------
// The capture graph hangs its per-frame metadata dictionary on the sample buffer
// as an attachment, and nodes DOWNSTREAM of our substitution read and WRITE it.
// BWVISNode (video stabilisation / digital zoom -- the node every BACK camera
// path runs through, the front camera mostly does not) does
// CFDictionarySetValue() into it unconditionally. Strip it and that call gets a
// NULL dictionary and cameracaptured dies with SIGSEGV at address 0 (crash log:
// -[BWVISNode _addVISDigitalZoomToMetadata:sampleBuffer:forReprocessing:] ->
// CFDictionarySetValue -> CF_IS_OBJC). That is the "front camera works, flip to
// back and the app crashes" bug.
//
// So the substituted frame carries the real frame's metadata -- but never a
// companion IMAGE (depth / disparity / matte, i.e. anything that is itself a
// pixel buffer or sample buffer), because that would point at a buffer that is
// not ours. Dictionaries are copied so downstream mutation cannot alias the
// original frame's.
static BOOL vcam_value_is_companion(CFTypeRef v, int depth) {
    if (!v) return NO;
    CFTypeID t = CFGetTypeID(v);
    if (t == CVPixelBufferGetTypeID() || t == CMSampleBufferGetTypeID()) return YES;
    if (depth >= 3) return NO;
    if (t == CFDictionaryGetTypeID()) {
        CFIndex n = CFDictionaryGetCount((CFDictionaryRef)v);
        if (n <= 0 || n > 256) return NO;
        const void **vals = (const void **)malloc((size_t)n * sizeof(void *));
        if (!vals) return NO;
        CFDictionaryGetKeysAndValues((CFDictionaryRef)v, NULL, vals);
        BOOL hit = NO;
        for (CFIndex i = 0; i < n && !hit; i++) hit = vcam_value_is_companion(vals[i], depth + 1);
        free(vals);
        return hit;
    }
    if (t == CFArrayGetTypeID()) {
        CFIndex n = CFArrayGetCount((CFArrayRef)v);
        for (CFIndex i = 0; i < n && i < 256; i++) {
            if (vcam_value_is_companion(CFArrayGetValueAtIndex((CFArrayRef)v, i), depth + 1))
                return YES;
        }
    }
    return NO;
}

/// Returns a +1 copy of `v` that is safe to hand to a downstream node that may
/// mutate it. Dictionaries become mutable copies; everything else is retained.
static CFTypeRef vcam_copy_value(CFTypeRef v) {
    if (CFGetTypeID(v) == CFDictionaryGetTypeID()) {
        CFTypeRef deep = CFPropertyListCreateDeepCopy(kCFAllocatorDefault, v,
                                                      kCFPropertyListMutableContainers);
        if (deep) return deep;
        return CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, (CFDictionaryRef)v);
    }
    return CFRetain(v);
}

typedef struct { CMSampleBufferRef out; CMAttachmentMode mode; } VCamBufAttCtx;

static void vcam_copy_buffer_attachment(const void *key, const void *value, void *ctx) {
    VCamBufAttCtx *c = (VCamBufAttCtx *)ctx;
    if (!key || !value || !c || !c->out) return;
    if (vcam_value_is_companion(value, 0)) return;
    CFTypeRef copy = vcam_copy_value(value);
    if (!copy) return;
    CMSetAttachment(c->out, (CFStringRef)key, copy, c->mode);
    CFRelease(copy);
}

static void vcam_copy_sample_attachment(const void *key, const void *value, void *ctx) {
    if (!key || !value || !ctx) return;
    if (vcam_value_is_companion(value, 0)) return;
    CFTypeRef copy = vcam_copy_value(value);
    if (!copy) return;
    CFDictionarySetValue((CFMutableDictionaryRef)ctx, key, copy);
    CFRelease(copy);
}

/// Trace-only: lists the metadata the real frame carried -- key names, plus the
/// values of anything that looks like a crop / zoom / scale -- so a geometry bug
/// (our already-framed picture being cropped or zoomed AGAIN downstream) can be
/// pinned to the exact key. A few frames at the start, then rarely.
static void vcam_trace_attachments(CMSampleBufferRef original) {
    static _Atomic uint32_t n = 0;
    uint32_t i = atomic_fetch_add_explicit(&n, 1, memory_order_relaxed);
    if (i > 4 && (i % 400) != 0) return;
    @autoreleasepool {
        for (int pass = 0; pass < 2; pass++) {
            CMAttachmentMode mode = pass ? kCMAttachmentMode_ShouldNotPropagate
                                         : kCMAttachmentMode_ShouldPropagate;
            NSDictionary *d = (__bridge_transfer NSDictionary *)
                CMCopyDictionaryOfAttachments(kCFAllocatorDefault, original, mode);
            for (id k in d) {
                id v = d[k];
                NSMutableString *line = [NSMutableString stringWithFormat:@"att[%s] %@ (%@)",
                    pass ? "noprop" : "prop", k, NSStringFromClass([v class])];
                if ([v isKindOfClass:NSNumber.class]) {
                    [line appendFormat:@" VAL=%@", v];
                } else if ([v isKindOfClass:NSDictionary.class] &&
                           [[NSString stringWithFormat:@"%@", k] containsString:@"Rect"]) {
                    NSString *dv = [[v description] stringByReplacingOccurrencesOfString:@"\n"
                                                                              withString:@" "];
                    [line appendFormat:@" VAL=%@", dv];
                }
                if ([v isKindOfClass:NSDictionary.class]) {
                    for (id k2 in (NSDictionary *)v) {
                        NSString *name = [NSString stringWithFormat:@"%@", k2];
                        BOOL geo = [name rangeOfString:@"Crop" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                   [name rangeOfString:@"Zoom" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                   [name rangeOfString:@"Rect" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                   [name rangeOfString:@"Scale" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                   [name rangeOfString:@"ROI" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                                   [name rangeOfString:@"Region" options:NSCaseInsensitiveSearch].location != NSNotFound;
                        if (geo) {
                            NSString *val = [[NSString stringWithFormat:@"%@", ((NSDictionary *)v)[k2]]
                                             stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                            if (val.length > 90) val = [val substringToIndex:90];
                            [line appendFormat:@" {%@=%@}", name, val];
                        } else {
                            [line appendFormat:@" %@", name];
                        }
                        if (line.length > 1500) break;
                    }
                }
                // vcam_trace's buffer is 320 bytes; emit in slices.
                const char *c = line.UTF8String;
                size_t len = strlen(c);
                for (size_t off = 0; off < len && off < 1800; off += 280) {
                    vcam_trace("%.*s", 280, c + off);
                }
            }
        }
    }
}

/// The real frame carries geometry describing how IT was cropped and zoomed out
/// of the sensor (PrimaryCaptureRect, OverCaptureStitchedValidBufferRect, the zoom
/// factors). Our substituted frame is already framed to fill its buffer, so a
/// downstream node applying those crops again zooms and shifts our picture --
/// the "photos are zoomed in and off-centre" bug. Rewrite them to "the whole
/// buffer, no zoom", in whichever units (normalised or pixels) the original used.
static void vcam_neutralise_geometry(CMSampleBufferRef out, CVPixelBufferRef px) {
    if (vcam_dbg() & kVCamDbgKeepGeometry) return;
    size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px);
    NSArray<NSString *> *rects = @[ @"PrimaryCaptureRect",
                                    @"PrimaryCaptureRectBeforeCropping",
                                    @"OverCaptureStitchedValidBufferRect" ];
    for (NSString *key in rects) {
        CMAttachmentMode mode = kCMAttachmentMode_ShouldPropagate;
        CFTypeRef cur = CMGetAttachment(out, (__bridge CFStringRef)key, &mode);
        if (!cur || CFGetTypeID(cur) != CFDictionaryGetTypeID()) continue;
        NSDictionary *d = (__bridge NSDictionary *)cur;
        double ow = [d[@"Width"] doubleValue], oh = [d[@"Height"] doubleValue];
        BOOL normalised = (ow <= 1.0001 && oh <= 1.0001);
        NSDictionary *full = normalised
            ? @{ @"X": @0.0, @"Y": @0.0, @"Width": @1.0, @"Height": @1.0 }
            : @{ @"X": @0.0, @"Y": @0.0, @"Width": @((double)w), @"Height": @((double)h) };
        CMSetAttachment(out, (__bridge CFStringRef)key, (__bridge CFTypeRef)full, mode);
    }
    for (NSString *key in @[ @"TotalZoomFactor", @"UIZoomFactor" ]) {
        CMAttachmentMode mode = kCMAttachmentMode_ShouldPropagate;
        CFTypeRef cur = CMGetAttachment(out, (__bridge CFStringRef)key, &mode);
        if (cur && CFGetTypeID(cur) == CFNumberGetTypeID()) {
            CMSetAttachment(out, (__bridge CFStringRef)key, (__bridge CFTypeRef)@1.0, mode);
        }
    }
}

// -- Template for synthetic frames ------------------------------------------------
// The engine's 30Hz drive (VCamFrameEngine -driveRemoteSinks) pushes frames of its
// own when the real graph stops pulling -- above all at a front/back camera flip,
// when the old stream has ended and the new one has not started. Those frames used
// to be built bare: no capture metadata, no per-sample attachments, no colour tags.
// A real camera frame always carries all of them, and apps rely on that: TikTok
// copies the frame's attachment dictionary and CFRelease()s the result without a
// NULL check, so the first bare frame after the flip killed the app with
//   "*** CFRelease() called with NULL ***"   (EXC_BREAKPOINT inside CoreFoundation)
// -- the "front camera works, flip it and the app crashes" bug.
//
// So we remember what the last REAL frame carried (snapshotted about once a second,
// taken from our own finished replacement, so the geometry is already neutralised
// and no companion images are in it) and stamp the same set onto every synthetic
// frame. Until a real frame has been seen there is no template, and nothing is
// driven: a bare frame is worse than no frame.
static os_unfair_lock          g_tmplLock    = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef  g_tmplProp    = NULL;   // buffer-level, ShouldPropagate
static CFMutableDictionaryRef  g_tmplNonProp = NULL;   // buffer-level, ShouldNotPropagate
static CFMutableDictionaryRef  g_tmplSample  = NULL;   // per-sample attachment dictionary
static CFMutableDictionaryRef  g_tmplImage   = NULL;   // pixel-buffer colour tags etc.

// Only frames headed for a third-party app's remote queue shape the template: the
// preview, still and recording sinks use other sizes and formats, and a synthetic
// frame must look like what that app was actually receiving.
static __thread BOOL t_inRemoteQueueCall = NO;
static size_t  g_tmplW = 0, g_tmplH = 0;
static OSType  g_tmplPixFmt = 0;

static CFMutableDictionaryRef vcam_snapshot_dict(CFDictionaryRef src) {
    if (!src) return NULL;
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (d) CFDictionaryApplyFunction(src, vcam_copy_sample_attachment, d);
    return d;
}

static void vcam_template_capture(CMSampleBufferRef out, CVPixelBufferRef px) {
    if (!t_inRemoteQueueCall) return;
    static _Atomic uint64_t lastMs = 0;
    uint64_t nowMs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
    if (g_tmplProp && nowMs - atomic_load_explicit(&lastMs, memory_order_relaxed) < 1000) return;
    atomic_store_explicit(&lastMs, nowMs, memory_order_relaxed);

    CFMutableDictionaryRef prop = NULL, non = NULL, samp = NULL, img = NULL;
    CFDictionaryRef d = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, out,
                                                      kCMAttachmentMode_ShouldPropagate);
    if (d) { prop = vcam_snapshot_dict(d); CFRelease(d); }
    d = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, out,
                                      kCMAttachmentMode_ShouldNotPropagate);
    if (d) { non = vcam_snapshot_dict(d); CFRelease(d); }
    CFArrayRef sa = CMSampleBufferGetSampleAttachmentsArray(out, false);
    if (sa && CFArrayGetCount(sa) > 0) {
        CFDictionaryRef sd = (CFDictionaryRef)CFArrayGetValueAtIndex(sa, 0);
        if (sd) samp = vcam_snapshot_dict(sd);
    }
    d = CVBufferCopyAttachments((CVBufferRef)px, kCVAttachmentMode_ShouldPropagate);
    if (d) { img = vcam_snapshot_dict(d); CFRelease(d); }

    // A snapshot of "nothing" is still a valid template (the real frames carried
    // nothing either), but it must exist for the drive to be allowed.
    if (!prop) prop = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    os_unfair_lock_lock(&g_tmplLock);
    CFMutableDictionaryRef o1 = g_tmplProp, o2 = g_tmplNonProp, o3 = g_tmplSample, o4 = g_tmplImage;
    g_tmplProp = prop; g_tmplNonProp = non; g_tmplSample = samp; g_tmplImage = img;
    g_tmplW = CVPixelBufferGetWidth(px);
    g_tmplH = CVPixelBufferGetHeight(px);
    g_tmplPixFmt = CVPixelBufferGetPixelFormatType(px);
    os_unfair_lock_unlock(&g_tmplLock);
    if (o1) CFRelease(o1);
    if (o2) CFRelease(o2);
    if (o3) CFRelease(o3);
    if (o4) CFRelease(o4);
}

/// Whether the engine may push synthetic frames right now: a real frame has been
/// seen (so there is a template to copy) and the drive is not switched off.
BOOL vcam_drive_allowed(void) {
    if (vcam_dbg() & kVCamDbgNoDrive) return NO;
    os_unfair_lock_lock(&g_tmplLock);
    BOOL have = (g_tmplProp != NULL);
    os_unfair_lock_unlock(&g_tmplLock);
    return have;
}

/// Size and pixel format of the last frame delivered to a third-party app's queue,
/// so a synthetic frame matches what the app was receiving. NO when none seen.
BOOL vcam_template_shape(size_t *w, size_t *h, OSType *fmt) {
    os_unfair_lock_lock(&g_tmplLock);
    BOOL ok = (g_tmplProp != NULL && g_tmplW > 0 && g_tmplH > 0);
    if (ok) { if (w) *w = g_tmplW; if (h) *h = g_tmplH; if (fmt) *fmt = g_tmplPixFmt; }
    os_unfair_lock_unlock(&g_tmplLock);
    return ok;
}

/// Wraps `frame` (the engine's own picture, with no real frame to copy from) in a
/// sample buffer that carries the same metadata a real camera frame does. Returns
/// +1, or NULL when no template exists yet or the drive is switched off.
CMSampleBufferRef vcam_make_driven_sample(CVPixelBufferRef frame, CMTime pts, CMTime dur)
                                          CF_RETURNS_RETAINED {
    if (!frame || (vcam_dbg() & kVCamDbgNoDrive)) return NULL;

    CMSampleBufferRef out = NULL;
    os_unfair_lock_lock(&g_tmplLock);
    if (g_tmplProp) {
        if (g_tmplImage && CFDictionaryGetCount(g_tmplImage) > 0) {
            CVBufferSetAttachments((CVBufferRef)frame, g_tmplImage,
                                   kCVAttachmentMode_ShouldPropagate);
        }
        CMVideoFormatDescriptionRef fmt = NULL;
        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, frame,
                                                         &fmt) == noErr && fmt) {
            CMSampleTimingInfo timing = {
                .duration              = dur,
                .presentationTimeStamp = pts,
                .decodeTimeStamp       = kCMTimeInvalid,
            };
            if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, frame, fmt,
                                                         &timing, &out) != noErr) {
                out = NULL;
            }
            CFRelease(fmt);
        }
        if (out) {
            VCamBufAttCtx ctx = { out, kCMAttachmentMode_ShouldPropagate };
            CFDictionaryApplyFunction(g_tmplProp, vcam_copy_buffer_attachment, &ctx);
            if (g_tmplNonProp) {
                ctx.mode = kCMAttachmentMode_ShouldNotPropagate;
                CFDictionaryApplyFunction(g_tmplNonProp, vcam_copy_buffer_attachment, &ctx);
            }
            if (g_tmplSample && CFDictionaryGetCount(g_tmplSample) > 0) {
                CFArrayRef dstAtt = CMSampleBufferGetSampleAttachmentsArray(out, true);
                if (dstAtt && CFArrayGetCount(dstAtt) > 0) {
                    CFMutableDictionaryRef dd =
                        (CFMutableDictionaryRef)CFArrayGetValueAtIndex(dstAtt, 0);
                    if (dd) CFDictionaryApplyFunction(g_tmplSample, vcam_copy_sample_attachment, dd);
                }
            }
            // Pixel-unit crop rects in the template describe the REAL frame's size.
            vcam_neutralise_geometry(out, frame);
        }
    }
    os_unfair_lock_unlock(&g_tmplLock);
    return out;
}

/// Wraps our pixel buffer in a sample buffer that inherits the original's timing
/// (AVFoundation asserts on CMTime monotonicity), a format description matching
/// our pixels, and the original's metadata attachments (see above) minus any
/// companion image buffers.
static CMSampleBufferRef vcam_wrap(CMSampleBufferRef original,
                                    CVPixelBufferRef replacement)
                                    CF_RETURNS_RETAINED {
    if (!replacement) return NULL;

    // Colour primaries / transfer function / YCbCr matrix etc., so our pixels
    // describe themselves correctly and the original format description matches.
    CVImageBufferRef origImage =
        original ? CMSampleBufferGetImageBuffer(original) : NULL;
    if (origImage) {
        CVBufferPropagateAttachments((CVBufferRef)origImage, (CVBufferRef)replacement);
    }

    CMFormatDescriptionRef fmt = NULL;

    CMFormatDescriptionRef origFmt =
        original ? CMSampleBufferGetFormatDescription(original) : NULL;
    if (origFmt &&
        CMVideoFormatDescriptionMatchesImageBuffer(origFmt, replacement)) {
        // Same dimensions, format and colour: its extensions describe our buffer
        // just as well, and a format description references no companion data.
        fmt = (CMFormatDescriptionRef)CFRetain(origFmt);
    } else {
        OSStatus derr = CMVideoFormatDescriptionCreateForImageBuffer(
                            kCFAllocatorDefault, replacement, &fmt);
        if (derr != noErr || !fmt) {
            VCamLogE("wrap: format description failed err=%d", (int)derr);
            return NULL;
        }
    }

    CMSampleTimingInfo timing = {
        .duration              = CMTimeMake(1, kVCamTargetFPS),
        .presentationTimeStamp = kCMTimeInvalid,
        .decodeTimeStamp       = kCMTimeInvalid,
    };

    if (original) {
        CMSampleTimingInfo inherited = {0};
        if (CMSampleBufferGetSampleTimingInfo(original, 0, &inherited) == noErr) {
            if (CMTIME_IS_VALID(inherited.presentationTimeStamp)) {
                timing.presentationTimeStamp = inherited.presentationTimeStamp;
            }
            if (CMTIME_IS_VALID(inherited.duration) &&
                CMTimeCompare(inherited.duration, kCMTimeZero) > 0) {
                timing.duration = inherited.duration;
            }
        }
    }

    if (!CMTIME_IS_VALID(timing.presentationTimeStamp)) {
        timing.presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock());
    }

    CMSampleBufferRef out = NULL;
    OSStatus err = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,
                                                             replacement, fmt,
                                                             &timing, &out);
    CFRelease(fmt);

    if (err != noErr || !out) {
        VCamLogE("wrap: CMSampleBufferCreateReadyWithImageBuffer err=%d", (int)err);
        return NULL;
    }

    if (original) {
        // Buffer-level attachments: where the capture graph's metadata dictionary lives.
        VCamBufAttCtx ctx = { out, kCMAttachmentMode_ShouldPropagate };
        CFDictionaryRef prop = CMCopyDictionaryOfAttachments(
            kCFAllocatorDefault, original, kCMAttachmentMode_ShouldPropagate);
        if (prop) { CFDictionaryApplyFunction(prop, vcam_copy_buffer_attachment, &ctx); CFRelease(prop); }
        ctx.mode = kCMAttachmentMode_ShouldNotPropagate;
        CFDictionaryRef nonprop = CMCopyDictionaryOfAttachments(
            kCFAllocatorDefault, original, kCMAttachmentMode_ShouldNotPropagate);
        if (nonprop) { CFDictionaryApplyFunction(nonprop, vcam_copy_buffer_attachment, &ctx); CFRelease(nonprop); }

        // Per-sample attachments (orientation, exposure, etc).
        CFArrayRef srcAtt = CMSampleBufferGetSampleAttachmentsArray(original, false);
        CFArrayRef dstAtt = CMSampleBufferGetSampleAttachmentsArray(out, true);
        if (srcAtt && dstAtt && CFArrayGetCount(srcAtt) > 0 && CFArrayGetCount(dstAtt) > 0) {
            CFDictionaryRef sd = (CFDictionaryRef)CFArrayGetValueAtIndex(srcAtt, 0);
            CFMutableDictionaryRef dd = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(dstAtt, 0);
            if (sd && dd) CFDictionaryApplyFunction(sd, vcam_copy_sample_attachment, dd);
        }
        if (vcam_dbg() & kVCamDbgTrace) vcam_trace_attachments(original);
        vcam_neutralise_geometry(out, replacement);
        vcam_template_capture(out, replacement);   // what a synthetic frame must carry
    }

    return out;
}

/// The body every sink hook shares. Derives the shape from `sb`, substitutes if
/// possible, and otherwise passes the real frame through untouched -- a
/// substitution we cannot do correctly is always worse than not doing it.
static inline void vcam_substitute(id self, SEL _cmd, CMSampleBufferRef sb,
                                    id input, VCamRenderFn orig,
                                    OSType fallbackFormat) {
    if (!orig) return;

    if (!vcam_should_replace()) { orig(self, _cmd, sb, input); return; }

    // Anything our building path can raise (CoreImage, CoreMedia) is caught here
    // and degraded to the real frame -- an exception escaping into the capture
    // graph would crash the daemon and take the host app with it.
    CMSampleBufferRef replacement = NULL;
    uint64_t tBuild = mach_absolute_time();
    BOOL traceOn = (vcam_dbg() & kVCamDbgTrace) != 0;
    @try {
        CVPixelBufferRef frame =
            [VCamFrameEngine.sharedEngine frameForSampleBuffer:sb
                                               fallbackFormat:fallbackFormat];
        if (frame) {
            replacement = vcam_wrap(sb, frame);
            CVPixelBufferRelease(frame);
        }
    } @catch (NSException *ex) {
        VCamLogE("substitute: %{public}@ -- passing the real frame", ex.reason);
        replacement = NULL;
    }
    uint64_t buildUs = traceOn ? vcam_us_since(tBuild) : 0;

    uint64_t tOrig = mach_absolute_time();
    if (replacement) {
        orig(self, _cmd, replacement, input);
        if (traceOn) {
            CVPixelBufferRef ib = CMSampleBufferGetImageBuffer(sb);
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
            vcam_trace("%s REPLACED in=%08x %zux%zu pts=%.3f build=%lluus down=%lluus",
                       class_getName(object_getClass(self)),
                       ib ? (unsigned)CVPixelBufferGetPixelFormatType(ib) : 0,
                       ib ? CVPixelBufferGetWidth(ib) : 0,
                       ib ? CVPixelBufferGetHeight(ib) : 0,
                       CMTimeGetSeconds(pts),
                       (unsigned long long)buildUs,
                       (unsigned long long)vcam_us_since(tOrig));
        }
        CFRelease(replacement);
        vcam_diag_note_replacement();
    } else {
        if (traceOn) {
            CVPixelBufferRef ib = CMSampleBufferGetImageBuffer(sb);
            vcam_trace("%s PASSTHRU (no replacement) in=%08x %zux%zu build=%lluus",
                       class_getName(object_getClass(self)),
                       ib ? (unsigned)CVPixelBufferGetPixelFormatType(ib) : 0,
                       ib ? CVPixelBufferGetWidth(ib) : 0,
                       ib ? CVPixelBufferGetHeight(ib) : 0,
                       (unsigned long long)buildUs);
        }
        orig(self, _cmd, sb, input);
    }
}

// =========================================================================
//  Tier 0 -- the six sink selectors
// =========================================================================

// BWNodeOutput -emitSampleBuffer: is the universal point. At tier 0 it only
// measures: geometry for the engine's default, and the frame counter the
// arbiter compares against. At tier 1 it also substitutes.
static void hook_emitSampleBuffer(id self, SEL _cmd, CMSampleBufferRef sb) {
    if (sb) {
        vcam_diag_note_frame_seen();

        CVPixelBufferRef real = CMSampleBufferGetImageBuffer(sb);
        if (real) {
            [VCamFrameEngine.sharedEngine
                notifyRealCameraSize:CGSizeMake(CVPixelBufferGetWidth(real),
                                                CVPixelBufferGetHeight(real))];
        }
    }

    if (!orig_emitSampleBuffer) return;

    // Tier 1: substitute here instead. Only when the sink hooks are not the
    // active route, so a healthy tier 0 is never double-substituted.
    if (vcam_tier_is(VCamTierEmitReplacement) && vcam_should_replace() && sb) {
        CVPixelBufferRef frame =
            [VCamFrameEngine.sharedEngine
                frameForSampleBuffer:sb
                      fallbackFormat:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange];
        if (frame) {
            CMSampleBufferRef replacement = vcam_wrap(sb, frame);
            CVPixelBufferRelease(frame);
            if (replacement) {
                orig_emitSampleBuffer(self, _cmd, replacement);
                CFRelease(replacement);
                vcam_diag_note_replacement();
                return;
            }
        }
    }

    orig_emitSampleBuffer(self, _cmd, sb);
}

static void hook_imageQueue_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    vcam_substitute(self, _cmd, sb, in, orig_imageQueue_render,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
}

static void hook_remoteQueue_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    // Registering the node lets the engine push frames at a steady 30Hz when
    // the graph stalls -- without that drive, third-party apps show a frozen
    // first frame or nothing at all.
    [VCamFrameEngine.sharedEngine registerRemoteQueueSinkNode:self input:in];

    // Record that the real graph is pulling, so the engine's timer stays out of
    // the way instead of doubling every frame.
    vcam_note_natural_render();

    t_inRemoteQueueCall = YES;   // lets vcam_wrap record the template for synthetic frames
    vcam_substitute(self, _cmd, sb, in, orig_remoteQueue_render,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    t_inRemoteQueueCall = NO;
}

static void hook_photoEncoder_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    vcam_substitute(self, _cmd, sb, in, orig_photoEncoder_render,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
}

// Still paths default to BGRA when a buffer declares no format -- but the shape
// still comes from the buffer when it has one, so a still sink handing us 420v
// gets 420v back.
static void hook_stillImage_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    vcam_substitute(self, _cmd, sb, in, orig_stillImage_render,
                    kCVPixelFormatType_32BGRA);
}

static void hook_stillScaler_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    vcam_substitute(self, _cmd, sb, in, orig_stillScaler_render,
                    kCVPixelFormatType_32BGRA);
}

// BWVideoCompressorNode receives the UNCOMPRESSED frame on its way into the
// H.264/HEVC encoder that feeds movie recording (BWQuickTimeMovieFileSinkNode).
// The preview sinks are a parallel branch, so without this hook a recording
// captured the real sensor even while the preview showed our media. Substituting
// the compressor's input -- an uncompressed 420v frame, same as the video sinks
// -- puts our content into the recorded file. We hook the input, never the
// movie-file sink, which only sees already-compressed data.
static void hook_videoComp_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    if (!orig_videoComp_render) return;
    if (!vcam_advanced_hooks_on() || (vcam_dbg() & kVCamDbgNoVideoHook)) {
        orig_videoComp_render(self, _cmd, sb, in);
        return;
    }
    // The compressor also receives marker / end-of-stream / format-change samples
    // that carry no picture and often no valid timestamp. They are control flow,
    // not frames: replacing one with a picture is what stalled the recording
    // timer and wedged the pipeline. Only genuine frames are substituted.
    if (!sb || !CMSampleBufferGetImageBuffer(sb) ||
        !CMTIME_IS_VALID(CMSampleBufferGetPresentationTimeStamp(sb))) {
        vcam_trace("BWVideoCompressorNode MARKER passthrough (no image/invalid pts)");
        orig_videoComp_render(self, _cmd, sb, in);
        return;
    }
    vcam_substitute(self, _cmd, sb, in, orig_videoComp_render,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
}

// BWAudioConverterNode receives the microphone audio before it splits to the
// recording file and to apps. Replacing it here covers every audio consumer at
// once. The audio engine decides per mode: pass the real mic through (NULL),
// silence it (None or muted), or fill it with the video's / a custom file's
// audio -- always in the original buffer's exact format, so the stream's shape
// is untouched.
static void hook_audioConv_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    if (!orig_audioConv_render) return;

    if (!vcam_advanced_hooks_on() || (vcam_dbg() & kVCamDbgNoAudioHook) ||
        !vcam_should_replace()) {
        orig_audioConv_render(self, _cmd, sb, in);
        return;
    }

    VCamSharedState st;
    vcam_shm_read(&st);

    CMSampleBufferRef replacement = NULL;
    @try {
        replacement =
            [VCamAudioEngine.sharedEngine replacementForBuffer:sb
                                                          mode:st.audioMode
                                                         muted:(st.audioMuted != 0)];
    } @catch (NSException *ex) {
        VCamLogE("audioConv: %{public}@ -- passing the real mic", ex.reason);
        replacement = NULL;
    }

    vcam_trace("audioConv mode=%u muted=%u replacement=%s pts=%.3f", (unsigned)st.audioMode,
               (unsigned)st.audioMuted, replacement ? "yes" : "no(real mic)",
               CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)));
    if (replacement) {
        orig_audioConv_render(self, _cmd, replacement, in);
        CFRelease(replacement);
    } else {
        orig_audioConv_render(self, _cmd, sb, in);   // pass the real mic through
    }
}

// =========================================================================
//  Tier 2 -- discovered classes
// =========================================================================
// One shared hook for everything discovery turns up. The original is found by
// class identity, walking the superclass chain because the receiver may be a
// subclass of the class we hooked.
static void hook_discovered_render(id self, SEL _cmd, CMSampleBufferRef sb, id in) {
    VCamRenderFn orig = NULL;
    for (Class c = object_getClass(self); c && !orig; c = class_getSuperclass(c)) {
        for (int i = 0; i < g_discoveredCount; i++) {
            if (g_discovered[i].cls == c) { orig = g_discovered[i].orig; break; }
        }
    }
    if (!orig) return;   // cannot call through; dropping is safer than guessing

    vcam_substitute(self, _cmd, sb, in, orig,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
}

// =========================================================================
//  Exported: push straight to a remote sink
// =========================================================================
// Called by the engine's 30Hz timer. Goes to the ORIGINAL implementation on
// purpose: the buffer is already ours, so routing back through the hook would
// re-fetch the current frame and do the work twice.
void vcam_push_to_remote_sink(id node, CMSampleBufferRef sb, id input) {
    if (!node || !sb || !orig_remoteQueue_render) return;
    @try {
        orig_remoteQueue_render(node, @selector(renderSampleBuffer:forInput:),
                                sb, input);
    } @catch (NSException *ex) {
        VCamLogE("push_to_remote_sink: %{public}@", ex.reason);
    }
}

// =========================================================================
//  Installation
// =========================================================================

/// Verifies a selector exists AND that its shape matches what we expect before
/// swapping the implementation. A signature change in a future iOS release then
/// degrades into "this hook is skipped and logged", never into a crash.
static BOOL vcam_signature_ok(Class cls, const char *clsName, SEL sel,
                               unsigned expectedArgc) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        VCamLogE("hook: %{public}s has no %{public}s",
                 clsName, sel_getName(sel));
        return NO;
    }

    unsigned argc = method_getNumberOfArguments(m);
    if (argc != expectedArgc) {
        VCamLogE("hook: %{public}s %{public}s argc=%u expected %u -- skipping",
                 clsName, sel_getName(sel), argc, expectedArgc);
        return NO;
    }

    char ret[16] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    if (ret[0] != 'v') {
        VCamLogE("hook: %{public}s %{public}s returns '%{public}s' not void -- "
                 "skipping", clsName, sel_getName(sel), ret);
        return NO;
    }

    return YES;
}

static BOOL vcam_hook_render(const char *clsName, VCamRenderFn replacement,
                              VCamRenderFn *origSlot, uint32_t bit) {
    g_hooksAttempted |= bit;

    Class cls = objc_getClass(clsName);
    if (!cls) {
        VCamLogI("hook: class %{public}s absent on this release", clsName);
        return NO;
    }

    SEL sel = @selector(renderSampleBuffer:forInput:);
    if (!vcam_signature_ok(cls, clsName, sel, 4)) return NO;

    MSHookMessageEx(cls, sel, (IMP)replacement, (IMP *)origSlot);
    if (!*origSlot) {
        VCamLogE("hook: %{public}s produced no original", clsName);
        return NO;
    }

    g_hooksInstalled |= bit;
    VCamLogI("hook: %{public}s installed", clsName);
    return YES;
}

static BOOL vcam_hook_emit(void) {
    g_hooksAttempted |= kVCamHookEmit;

    Class cls = objc_getClass("BWNodeOutput");
    if (!cls) {
        VCamLogE("hook: BWNodeOutput absent");
        return NO;
    }

    SEL sel = @selector(emitSampleBuffer:);
    if (!vcam_signature_ok(cls, "BWNodeOutput", sel, 3)) return NO;

    MSHookMessageEx(cls, sel, (IMP)hook_emitSampleBuffer,
                    (IMP *)&orig_emitSampleBuffer);
    if (!orig_emitSampleBuffer) return NO;

    g_hooksInstalled |= kVCamHookEmit;
    VCamLogI("hook: BWNodeOutput emitSampleBuffer: installed");
    return YES;
}

/// Tier 2. Walks the entire class list for anything that looks like a capture
/// sink and responds to the selector we know how to drive. Deliberately
/// conservative about what it will touch: a false positive here runs our
/// substitution inside an unrelated subsystem.
static int vcam_install_discovered_hooks(void) {
    unsigned count = 0;
    Class *classes = objc_copyClassList(&count);
    if (!classes) return 0;

    SEL sel = @selector(renderSampleBuffer:forInput:);
    int installed = 0;

    for (unsigned i = 0; i < count && g_discoveredCount < kVCamMaxDiscovered; i++) {
        Class cls = classes[i];
        const char *name = class_getName(cls);
        if (!name) continue;

        // Must look like a capture-graph sink.
        if (strncmp(name, "BW", 2) != 0 && strstr(name, "CaptureSink") == NULL) {
            continue;
        }
        if (strstr(name, "Sink") == NULL && strstr(name, "Encoder") == NULL) {
            continue;
        }

        // Already covered by tier 0.
        if (strcmp(name, "BWImageQueueSinkNode") == 0            ||
            strcmp(name, "BWRemoteQueueSinkNode") == 0           ||
            strcmp(name, "BWPhotoEncoderNode") == 0              ||
            strcmp(name, "BWStillImageSampleBufferSinkNode") == 0 ||
            strcmp(name, "BWStillImageScalerNode") == 0) {
            continue;
        }

        // The selector must be implemented by this class itself, not inherited
        // -- hooking an inherited method would hook the superclass for every
        // subclass at once, which is both redundant and hard to reason about.
        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        BOOL declaresItself = NO;
        if (methods) {
            for (unsigned int m = 0; m < methodCount; m++) {
                if (method_getName(methods[m]) == sel) { declaresItself = YES; break; }
            }
            free(methods);
        }
        if (!declaresItself) continue;

        if (!vcam_signature_ok(cls, name, sel, 4)) continue;

        VCamRenderFn orig = NULL;
        MSHookMessageEx(cls, sel, (IMP)hook_discovered_render, (IMP *)&orig);
        if (!orig) {
            VCamLogE("discovery: %{public}s produced no original", name);
            continue;
        }

        g_discovered[g_discoveredCount].cls  = cls;
        g_discovered[g_discoveredCount].orig = orig;
        g_discoveredCount++;
        installed++;

        VCamLogI("discovery: hooked %{public}s", name);
    }

    free(classes);

    if (installed > 0) {
        g_hooksInstalled |= kVCamHookDiscovered;
        vcam_diag_add_installed_hook(kVCamHookDiscovered);
    }
    return installed;
}

// =========================================================================
//  Capture-graph dump (diagnostics, not a hook)
// =========================================================================
// Writes every BW* node class present on this device, flagging which respond to
// the render selector we drive and which look recording-related, to a
// world-readable text file the app can show. The point is to identify the nodes
// we do NOT yet hook -- above all the movie-recording encoder, which is why a
// recorded clip still captures the real camera -- without guessing a class name
// and risking a daemon crash by hooking the wrong one.
static void vcam_dump_graph_classes(void) {
    unsigned count = 0;
    Class *classes = objc_copyClassList(&count);
    if (!classes) return;

    SEL render = @selector(renderSampleBuffer:forInput:);
    SEL emit   = @selector(emitSampleBuffer:);

    NSMutableString *dump = [NSMutableString string];
    [dump appendString:@"# Wam Bam VCam -- capture graph node classes\n"];
    [dump appendString:@"# flags: [R]=renderSampleBuffer:forInput:  "
                        "[E]=emitSampleBuffer:  [*]=looks recording-related\n\n"];

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (unsigned i = 0; i < count; i++) {
        const char *n = class_getName(classes[i]);
        if (!n || strncmp(n, "BW", 2) != 0) continue;
        [names addObject:@(n)];
    }
    free(classes);
    [names sortUsingSelector:@selector(caseInsensitiveCompare:)];

    for (NSString *name in names) {
        Class cls = objc_getClass(name.UTF8String);
        if (!cls) continue;
        BOOL r = [cls instancesRespondToSelector:render];
        BOOL e = [cls instancesRespondToSelector:emit];

        // Only list nodes that actually move sample buffers, or whose name
        // points at the recording/encode/write path -- the full BW* list is
        // long and mostly irrelevant.
        BOOL recordish =
            [name containsString:@"Encoder"] || [name containsString:@"Record"] ||
            [name containsString:@"Movie"]   || [name containsString:@"Writer"]  ||
            [name containsString:@"File"]     || [name containsString:@"Video"];
        if (!r && !e && !recordish) continue;

        [dump appendFormat:@"%@%@%@ %@\n",
            r ? @"[R]" : @"[ ]",
            e ? @"[E]" : @"[ ]",
            recordish ? @"[*]" : @"[ ]",
            name];
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:VCamLibraryDir()
  withIntermediateDirectories:YES
                   attributes:@{ NSFilePosixPermissions: @(0777) }
                        error:nil];
    NSString *path = VCamGraphDumpPath();
    [dump writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [fm setAttributes:@{ NSFilePosixPermissions: @(0644) }
         ofItemAtPath:path error:nil];

    VCamLogI("graph: dumped %lu node classes to %{public}@",
             (unsigned long)names.count, path);
}

// =========================================================================
//  The arbiter
// =========================================================================
// Escalates when real frames are flowing and none of them are being replaced.
// That is the only symptom common to every way tier 0 can silently fail: a
// renamed class, a changed signature, a sink we do not know about, or a
// substitution that is being built but rejected downstream.
static dispatch_source_t g_arbiterTimer = nil;

static void vcam_arbiter_tick(void) {
    vcam_refresh_debug_flags();
    static uint64_t lastSeen    = 0;
    static uint64_t lastHandled = 0;
    static int      quietTicks  = 0;

    VCamSharedState st;
    vcam_shm_read(&st);

    VCamDiagnostics d;
    vcam_diag_read(&d);

    uint64_t seen     = atomic_load_explicit(&d.framesSeen,     memory_order_relaxed);
    uint64_t replaced = atomic_load_explicit(&d.framesReplaced, memory_order_relaxed);
    uint64_t driven   = atomic_load_explicit(&d.framesDriven,   memory_order_relaxed);
    uint64_t declined = atomic_load_explicit(&d.framesDeclined, memory_order_relaxed);

    // "Handled" is substituted OR deliberately passed through. A decline is a
    // correct decision (the app asked for a format we must not fake), not a
    // failure -- counting it as handled is what stops one unusual app from
    // escalating the whole daemon, and from there into the risky discovered
    // hooks, which is a route to crashing other apps.
    uint64_t handled = replaced + driven + declined;

    uint64_t seenDelta    = seen    - lastSeen;
    uint64_t handledDelta = handled - lastHandled;

    lastSeen    = seen;
    lastHandled = handled;

    // Only judge when we are meant to be substituting and the camera is running.
    if (!st.enabled || st.paused || seenDelta == 0) {
        quietTicks = 0;
        return;
    }

    if (handledDelta > 0) {
        quietTicks = 0;
        return;
    }

    // Frames are flowing and we are neither substituting nor deliberately
    // declining them -- a genuine failure to intercept.
    if (++quietTicks < 3) return;   // ~6s of evidence before acting
    quietTicks = 0;

    // Escalation is deliberately limited to the emit-replacement route, which is
    // the same BWNodeOutput we already hook used a different way -- safe, and it
    // also reaches the recording branch. We do NOT auto-install the discovered
    // hooks: hooking arbitrary *SinkNode/*Encoder classes whose buffer contracts
    // we do not know is a real way to crash a host app, and a silent
    // pass-through is strictly better than that. Discovery remains available for
    // a deliberate, opt-in future use, not as an automatic fallback.
    //
    // BUT never leave tier 0 while any sink hook is installed. "Frames seen, none
    // substituted" is the NORMAL state whenever the camera is running without a
    // preview/record sink attached yet (warming up, switching photo<->video,
    // flipping cameras). Escalating then switched the daemon to emit-level
    // substitution for the rest of its life, which rewrites every node's output
    // with one fixed shape and breaks the shutter and record buttons outright.
    // Tier 1 is only for the case where no sink selector could be hooked at all,
    // and install already picks it then.
    const uint32_t kSinkBits = kVCamHookImageQueue | kVCamHookRemoteQueue |
                               kVCamHookPhotoEncoder | kVCamHookStillImage |
                               kVCamHookStillScaler | kVCamHookVideoComp;
    if (g_hooksInstalled & kSinkBits) {
        VCamLogI("arbiter: %llu frames seen, none handled -- sink hooks are "
                 "installed, staying on tier 0", (unsigned long long)seenDelta);
        return;
    }

    switch ((VCamTier)atomic_load_explicit(&g_activeTier, memory_order_relaxed)) {
        case VCamTierSinkHooks:
            if (orig_emitSampleBuffer) {
                VCamLogE("arbiter: %llu frames seen, none handled -- escalating to "
                         "emit replacement", (unsigned long long)seenDelta);
                vcam_set_tier(VCamTierEmitReplacement);
            } else {
                VCamLogE("arbiter: no emit hook to fall back to -- handing off to "
                         "the client side");
                vcam_set_tier(VCamTierClientSide);
            }
            break;

        case VCamTierEmitReplacement:
            VCamLogE("arbiter: emit replacement is not landing either -- handing "
                     "off to the client side");
            vcam_set_tier(VCamTierClientSide);
            break;

        case VCamTierDiscoveredHooks:
        case VCamTierClientSide:
            break;   // nothing further to try automatically
    }

    vcam_diag_set_hooks(g_hooksAttempted, g_hooksInstalled);
}

static void vcam_start_arbiter(void) {
    if (g_arbiterTimer) return;

    g_arbiterTimer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));

    dispatch_source_set_timer(g_arbiterTimer,
                               dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                               2ull * NSEC_PER_SEC,
                               (uint64_t)(0.5 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(g_arbiterTimer, ^{
        @try {
            vcam_arbiter_tick();
        } @catch (NSException *ex) {
            VCamLogE("arbiter: %{public}@", ex.reason);
        }
    });
    dispatch_resume(g_arbiterTimer);

    VCamLogI("arbiter: watching");
}

// =========================================================================
//  Public installation
// =========================================================================
void vcam_install_hooks(void) {
    VCamLogI("install: starting on iOS %d", vcam_ios_major());

    g_hooksAttempted = 0;
    g_hooksInstalled = 0;
    vcam_refresh_debug_flags();

    @try {
        // The universal point first: it is both tier 1 and the arbiter's only
        // source of "real frames are flowing" evidence, so losing it costs more
        // than losing any single sink.
        vcam_hook_emit();

        vcam_hook_render("BWImageQueueSinkNode",
                         hook_imageQueue_render, &orig_imageQueue_render,
                         kVCamHookImageQueue);

        vcam_hook_render("BWRemoteQueueSinkNode",
                         hook_remoteQueue_render, &orig_remoteQueue_render,
                         kVCamHookRemoteQueue);

        vcam_hook_render("BWPhotoEncoderNode",
                         hook_photoEncoder_render, &orig_photoEncoder_render,
                         kVCamHookPhotoEncoder);

        // NOTE: renderSampleBuffer:forInput: only. See the boot-loop trap at
        // the top of this file -- initWithInputMediaType:sinkID: is off limits.
        vcam_hook_render("BWStillImageSampleBufferSinkNode",
                         hook_stillImage_render, &orig_stillImage_render,
                         kVCamHookStillImage);

        vcam_hook_render("BWStillImageScalerNode",
                         hook_stillScaler_render, &orig_stillScaler_render,
                         kVCamHookStillScaler);

        // Movie recording: substitute the uncompressed frame entering the video
        // encoder, so a recorded clip contains our media rather than the real
        // sensor feed the parallel preview branch never touched.
        vcam_hook_render("BWVideoCompressorNode",
                         hook_videoComp_render, &orig_videoComp_render,
                         kVCamHookVideoComp);

        // Microphone: substitute the audio entering the converter, before it
        // splits to the recording and to apps.
        vcam_hook_render("BWAudioConverterNode",
                         hook_audioConv_render, &orig_audioConv_render,
                         kVCamHookAudioConv);
    } @catch (NSException *ex) {
        VCamLogE("install: exception %{public}@ -- keeping the partial hook set",
                 ex.reason);
    }

    // Decide where to start. If not one sink selector took, substituting at
    // emitSampleBuffer: is better than doing nothing; if even that is missing,
    // go straight to discovery rather than waiting for the arbiter.
    uint32_t sinkBits = kVCamHookImageQueue | kVCamHookRemoteQueue |
                        kVCamHookPhotoEncoder | kVCamHookStillImage |
                        kVCamHookStillScaler | kVCamHookVideoComp;

    if (g_hooksInstalled & sinkBits) {
        vcam_set_tier(VCamTierSinkHooks);
    } else if (g_hooksInstalled & kVCamHookEmit) {
        VCamLogE("install: no sink hooks took -- starting at emit replacement");
        vcam_set_tier(VCamTierEmitReplacement);
    } else {
        VCamLogE("install: nothing known could be hooked -- trying discovery");
        if (vcam_install_discovered_hooks() > 0) {
            vcam_set_tier(VCamTierDiscoveredHooks);
        } else {
            vcam_set_tier(VCamTierClientSide);
            vcam_diag_set_last_error(VCamDiagErrorNoHooks);
        }
    }

    vcam_diag_set_hooks(g_hooksAttempted, g_hooksInstalled);
    // vcam_set_tier only publishes on a CHANGE, so a fresh daemon starting at tier 0
    // would leave the previous daemon's tier sitting in the shared region.
    vcam_diag_set_active_tier((uint32_t)atomic_load(&g_activeTier));

    // Record the graph so the recording node can be identified from the app.
    @try { vcam_dump_graph_classes(); }
    @catch (NSException *ex) { VCamLogE("graph dump: %{public}@", ex.reason); }

    vcam_start_arbiter();

    VCamLogI("install: complete -- attempted 0x%02x installed 0x%02x tier %{public}s",
             g_hooksAttempted, g_hooksInstalled,
             vcam_diag_tier_name(atomic_load(&g_activeTier)));
}

// The BW* graph lives in CMCapture.framework on iOS 14+ and Celestial before
// that, but the selectors we rely on are identical, so one implementation
// serves every supported release.
void vcam_install_hooks_ios18(void) { vcam_install_hooks(); }
void vcam_install_hooks_ios17(void) { vcam_install_hooks(); }
