// VCamClientAudio.m -- Microphone replacement INSIDE apps that capture audio themselves
//
// The daemon-side microphone hook (VCamHooks.x, BWAudioConverterNode) only sees audio
// that flows through an AVCaptureSession. Many apps -- TikTok, Instagram, Snapchat,
// most recorders -- skip that and run their own AudioUnit / AudioQueue / AVAudioEngine
// input, which never touches cameracaptured, so the real microphone reached them
// untouched (the video's sound was never heard, or was drowned out by the mic).
//
// This file replaces the microphone inside the app instead:
//
//   * AudioUnitRender on bus 1 of a RemoteIO / VoiceProcessingIO unit (the classic
//     capture path): after the real render, the buffers are overwritten.
//   * AudioQueueNewInput / AudioQueueNewInputWithDispatchQueue: the app's callback is
//     wrapped so each filled buffer is overwritten before the app sees it.
//   * AVAudioEngine input-node taps: the tap block is wrapped the same way.
//
// What goes in follows the audio mode, exactly like the daemon engine:
//   None -> silence, Video -> the video's own audio track, Custom -> the custom file,
//   Microphone -> the real mic (silence while muted from the HUD).
// If a file cannot be produced (not decoded yet, no audio track, unsupported buffer
// format) the buffer becomes SILENCE: the real microphone is never allowed to leak
// through while a replacement mode is active.
//
// Threading: the render callbacks are real-time-ish, so they only memcpy already
// decoded samples out of a ring and never allocate or block on I/O; all AVAssetReader
// decoding happens on a private queue.
//
// Scope: only real apps that declare a microphone usage string, and no Apple apps
// other than Camera and Voice Memos, so a bug here cannot reach the system.

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <substrate.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include <sys/stat.h>

#import "../Shared/VCamSharedState.h"
#import "../Shared/VCamTypes.h"
#import "../Shared/VCamPaths.h"

// Provided by VCamClient.x
extern void vcam_clog(const char *fmt, ...);

// =========================================================================
//  Decoded PCM stream: float32 interleaved, one rate / channel count
// =========================================================================
@interface VCamPCMStream : NSObject
- (instancetype)initWithRate:(double)rate channels:(UInt32)channels;
- (void)setURL:(nullable NSURL *)url stamp:(double)stamp;
/// Copies `frames` interleaved float frames into `dst`; anything not decoded yet is
/// zero-filled. Never blocks, never allocates. Returns YES when file audio was copied.
- (BOOL)readFrames:(UInt32)frames into:(float *)dst;
@end

@implementation VCamPCMStream {
    double                    _rate;
    UInt32                    _ch;
    dispatch_queue_t          _q;
    // `_q` only
    NSURL                    *_url;
    double                    _stamp;
    AVAssetReader            *_reader;
    AVAssetReaderTrackOutput *_out;
    BOOL                      _noTrack;
    NSData                   *_pending;
    size_t                    _pendingOff;
    // under _lock
    os_unfair_lock            _lock;
    uint8_t                  *_buf;
    size_t                    _cap;          // bytes, a whole number of frames
    size_t                    _rd;
    size_t                    _count;
    _Atomic bool              _scheduled;
}

- (instancetype)initWithRate:(double)rate channels:(UInt32)channels {
    if (!(self = [super init])) return nil;
    _rate = rate;
    _ch   = channels;
    _q    = dispatch_queue_create("com.yiffysec.vcam.clientaudio", DISPATCH_QUEUE_SERIAL);
    _lock = OS_UNFAIR_LOCK_INIT;
    size_t frameBytes = (size_t)channels * sizeof(float);
    size_t frames = (size_t)(rate * 0.5);
    if (frames < 4096) frames = 4096;
    _cap = frames * frameBytes;
    _buf = (uint8_t *)calloc(1, _cap);
    atomic_store(&_scheduled, false);
    return self;
}

- (void)dealloc {
    free(_buf);
}

- (void)setURL:(NSURL *)url stamp:(double)stamp {
    dispatch_async(_q, ^{
        BOOL same = (url == nil && self->_url == nil) ||
                    ([url.path isEqualToString:self->_url.path] && stamp == self->_stamp);
        if (same) return;
        self->_url   = url;
        self->_stamp = stamp;
        self->_noTrack = NO;
        self->_pending = nil;
        self->_pendingOff = 0;
        [self teardown];
        os_unfair_lock_lock(&self->_lock);
        self->_rd = 0;
        self->_count = 0;
        os_unfair_lock_unlock(&self->_lock);
        if (url) [self refill];
    });
}

- (BOOL)readFrames:(UInt32)frames into:(float *)dst {
    size_t want = (size_t)frames * _ch * sizeof(float);
    size_t got  = 0;
    size_t left = 0;
    os_unfair_lock_lock(&_lock);
    got = want < _count ? want : _count;
    if (got) {
        size_t first = _cap - _rd;
        if (first > got) first = got;
        memcpy(dst, _buf + _rd, first);
        if (got > first) memcpy((uint8_t *)dst + first, _buf, got - first);
        _rd = (_rd + got) % _cap;
        _count -= got;
    }
    left = _count;
    os_unfair_lock_unlock(&_lock);
    if (got < want) memset((uint8_t *)dst + got, 0, want - got);
    if (left < _cap / 2) [self schedule];
    return got > 0;
}

- (void)schedule {
    bool expected = false;
    if (!atomic_compare_exchange_strong(&_scheduled, &expected, true)) return;
    dispatch_async(_q, ^{
        @try { [self refill]; } @catch (NSException *ex) { VCAM_UNUSED(ex); }
        atomic_store(&self->_scheduled, false);
    });
}

/// `_q` only. Tops the ring up from the file, looping at the end.
- (void)refill {
    if (!_url || _noTrack) return;
    int empties = 0;
    for (;;) {
        // 1. Drain what is left of the previous chunk into the ring.
        if (_pending) {
            os_unfair_lock_lock(&_lock);
            size_t room = _cap - _count;
            size_t avail = _pending.length - _pendingOff;
            size_t n = room < avail ? room : avail;
            if (n) {
                size_t wr = (_rd + _count) % _cap;
                size_t first = _cap - wr;
                if (first > n) first = n;
                const uint8_t *p = (const uint8_t *)_pending.bytes + _pendingOff;
                memcpy(_buf + wr, p, first);
                if (n > first) memcpy(_buf, p + first, n - first);
                _count += n;
            }
            os_unfair_lock_unlock(&_lock);
            _pendingOff += n;
            if (_pendingOff >= _pending.length) { _pending = nil; _pendingOff = 0; }
            else return;                                // ring is full
        }

        // 2. Fetch the next decoded chunk.
        if (!_reader && ![self build]) return;
        NSData *chunk = [self nextChunk];
        if (!chunk) {
            if (++empties > 2) return;
            [self teardown];                            // end of file: loop from the top
            continue;
        }
        empties = 0;
        size_t frameBytes = (size_t)_ch * sizeof(float);
        size_t usable = chunk.length - (chunk.length % frameBytes);
        if (usable == 0) continue;
        _pending = usable == chunk.length ? chunk : [chunk subdataWithRange:NSMakeRange(0, usable)];
        _pendingOff = 0;
    }
}

- (BOOL)build {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:_url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (!tracks.count) {
        _noTrack = YES;
        vcam_clog("clientaudio: %s has no audio track", _url.lastPathComponent.UTF8String ?: "?");
        return NO;
    }
    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader) {
        vcam_clog("clientaudio: reader init failed: %s", err.localizedDescription.UTF8String ?: "?");
        return NO;
    }
    NSDictionary *settings = @{
        AVFormatIDKey:               @(kAudioFormatLinearPCM),
        AVSampleRateKey:             @(_rate),
        AVNumberOfChannelsKey:       @(_ch),
        AVLinearPCMBitDepthKey:      @32,
        AVLinearPCMIsFloatKey:       @YES,
        AVLinearPCMIsBigEndianKey:   @NO,
        AVLinearPCMIsNonInterleaved: @NO,
    };
    AVAssetReaderTrackOutput *out =
        [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tracks.firstObject
                                                   outputSettings:settings];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out]) { vcam_clog("clientaudio: reader rejected format"); return NO; }
    [reader addOutput:out];
    if (![reader startReading]) {
        vcam_clog("clientaudio: startReading failed: %s", reader.error.localizedDescription.UTF8String ?: "?");
        return NO;
    }
    _reader = reader;
    _out    = out;
    return YES;
}

- (NSData *)nextChunk {
    if (!_out) return nil;
    CMSampleBufferRef sb = [_out copyNextSampleBuffer];
    if (!sb) return nil;
    NSData *result = nil;
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
    if (block) {
        size_t len = CMBlockBufferGetDataLength(block);
        if (len > 0) {
            NSMutableData *d = [NSMutableData dataWithLength:len];
            if (CMBlockBufferCopyDataBytes(block, 0, len, d.mutableBytes) == noErr) result = d;
        }
    }
    CFRelease(sb);
    return result;
}

- (void)teardown {
    [_reader cancelReading];
    _reader = nil;
    _out    = nil;
}
@end

// =========================================================================
//  Source resolution + stream slots
// =========================================================================
#define VCAM_SLOTS 8

static os_unfair_lock           g_mgrLock = OS_UNFAIR_LOCK_INIT;
static __strong VCamPCMStream  *g_slotStream[VCAM_SLOTS];
static const void              *g_slotOwner[VCAM_SLOTS];
static double                   g_slotRate[VCAM_SLOTS];
static UInt32                   g_slotCh[VCAM_SLOTS];
static CFAbsoluteTime           g_slotUsed[VCAM_SLOTS];

static NSURL                   *g_url;
static double                   g_urlStamp;
static int                      g_urlMode = -1;
static dispatch_queue_t         g_resolveQ;
static _Atomic bool             g_resolving;
static _Atomic int              g_ownAllowed = -1;     // per-app verdict for THIS app; -1 unknown

static NSURL *vcam_audio_resolve_url(VCamAudioMode mode) {
    if (mode != VCamAudioVideo && mode != VCamAudioCustom) return nil;
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:VCamConfigPath()] ?: @{};
    NSFileManager *fm = NSFileManager.defaultManager;

    if (mode == VCamAudioCustom) {
        NSString *a = cfg[@kVCamPrefAudioPath];
        if ([a isKindOfClass:NSString.class] && a.length && [fm isReadableFileAtPath:a]) {
            return [NSURL fileURLWithPath:a];
        }
        for (NSString *ext in @[@"m4a", @"mp3", @"wav", @"aac", @"caf", @"aiff", @"mp4"]) {
            NSString *p = [VCamAudioBasePath() stringByAppendingPathExtension:ext];
            if ([fm isReadableFileAtPath:p]) return [NSURL fileURLWithPath:p];
        }
        return nil;
    }

    // The video's own audio: the explicit source path if it is a readable video,
    // else the conventional source.<ext>.
    NSArray *vexts = @[@"mov", @"mp4", @"m4v"];
    NSString *explicit = cfg[@kVCamPrefSourcePath];
    if ([explicit isKindOfClass:NSString.class] && explicit.length &&
        [vexts containsObject:explicit.pathExtension.lowercaseString] &&
        [fm isReadableFileAtPath:explicit]) {
        return [NSURL fileURLWithPath:explicit];
    }
    for (NSString *ext in vexts) {
        NSString *p = [VCamMediaBasePath() stringByAppendingPathExtension:ext];
        if ([fm isReadableFileAtPath:p]) return [NSURL fileURLWithPath:p];
    }
    return nil;
}

static double vcam_file_stamp(NSURL *url) {
    struct stat sb;
    if (!url || stat(url.fileSystemRepresentation, &sb) != 0) return 0;
    return (double)sb.st_mtimespec.tv_sec + (double)sb.st_mtimespec.tv_nsec * 1e-9;
}

/// Re-reads the audio mode / source and this app's per-app verdict. Cheap, asynchronous,
/// and safe to call from anywhere (config-changed notification, render threads).
void vcam_client_audio_reload(void) {
    if (!g_resolveQ) return;
    bool expected = false;
    if (!atomic_compare_exchange_strong(&g_resolving, &expected, true)) return;
    dispatch_async(g_resolveQ, ^{
        @try {
            VCamSharedState st;
            vcam_shm_read(&st);
            VCamAudioMode mode = (VCamAudioMode)st.audioMode;
            NSURL *url = vcam_audio_resolve_url(mode);
            double stamp = vcam_file_stamp(url);

            // Per-app verdict for this process, computed here so the render threads
            // never touch the config file. The plist is read directly: VCamConfig's
            // -reload republishes the whole configuration into shared memory, which a
            // pure audio path must not do.
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:VCamConfigPath()] ?: @{};
            NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
            BOOL perApp = [plist[@kVCamPrefPerAppEnabled] boolValue];
            NSArray *list = plist[@kVCamPrefPerAppList];
            BOOL allowed = !perApp ||
                ([list isKindOfClass:NSArray.class] && [list containsObject:bid]);
            atomic_store(&g_ownAllowed, allowed ? 1 : 0);

            NSMutableArray<VCamPCMStream *> *streams = [NSMutableArray array];
            os_unfair_lock_lock(&g_mgrLock);
            g_url = url;
            g_urlStamp = stamp;
            g_urlMode = (int)mode;
            for (int i = 0; i < VCAM_SLOTS; i++) if (g_slotStream[i]) [streams addObject:g_slotStream[i]];
            os_unfair_lock_unlock(&g_mgrLock);
            for (VCamPCMStream *s in streams) [s setURL:url stamp:stamp];
            vcam_clog("clientaudio: mode=%d source=%s ownAllowed=%d", (int)mode,
                      url.lastPathComponent.UTF8String ?: "(none)",
                      atomic_load(&g_ownAllowed));
        } @catch (NSException *ex) { VCAM_UNUSED(ex); }
        atomic_store(&g_resolving, false);
    });
}

/// Finds (or creates) the stream for this capture owner. Never allocates when the
/// stream already exists; evicts the least recently used slot when full.
static VCamPCMStream *vcam_audio_stream(const void *owner, double rate, UInt32 ch, int curMode) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    VCamPCMStream *s = nil;
    BOOL created = NO, needReload = NO;
    os_unfair_lock_lock(&g_mgrLock);
    int free_ = -1, oldest = 0;
    for (int i = 0; i < VCAM_SLOTS; i++) {
        if (g_slotStream[i] && g_slotOwner[i] == owner && g_slotRate[i] == rate && g_slotCh[i] == ch) {
            s = g_slotStream[i];
            g_slotUsed[i] = now;
            break;
        }
        if (!g_slotStream[i] && free_ < 0) free_ = i;
        if (g_slotStream[i] && g_slotUsed[i] < g_slotUsed[oldest]) oldest = i;
    }
    if (!s) {
        int i = free_ >= 0 ? free_ : oldest;
        s = [[VCamPCMStream alloc] initWithRate:rate channels:ch];
        g_slotStream[i] = s;
        g_slotOwner[i]  = owner;
        g_slotRate[i]   = rate;
        g_slotCh[i]     = ch;
        g_slotUsed[i]   = now;
        [s setURL:g_url stamp:g_urlStamp];
        created = YES;
    }
    needReload = (g_urlMode != curMode);
    os_unfair_lock_unlock(&g_mgrLock);
    if (created) vcam_clog("clientaudio: stream %.0fHz x%u created for owner %p", rate, (unsigned)ch, owner);
    if (needReload) vcam_client_audio_reload();
    return s;
}

// =========================================================================
//  The fill
// =========================================================================
static __thread float  *t_scratch    = NULL;
static __thread size_t  t_scratchCap = 0;

/// Overwrites `abl` (laid out as `a`) with the replacement audio. Returns NO when the
/// real microphone should be left alone (replacement off, mic mode, not our app...).
static BOOL vcam_audio_fill(AudioBufferList *abl, const AudioStreamBasicDescription *a,
                            UInt32 frames, const void *owner) {
    if (!abl || !a || frames == 0 || a->mFormatID != kAudioFormatLinearPCM) return NO;

    VCamSharedState st;
    vcam_shm_read(&st);
    if (!st.enabled || st.paused || !st.advancedHooks) return NO;
    if (st.perAppEnabled) {
        int own = atomic_load(&g_ownAllowed);
        BOOL ok = own >= 0 ? (own != 0) : (st.clientAllowed != 0);
        if (!ok) return NO;
    }
    VCamAudioMode mode = (VCamAudioMode)st.audioMode;
    if (mode == VCamAudioMicrophone && !st.audioMuted) return NO;          // the real mic, as asked
    if (mode != VCamAudioNone && mode != VCamAudioMicrophone &&
        mode != VCamAudioVideo && mode != VCamAudioCustom) return NO;
    // Microphone here means "muted"; a photo has no sound track of its own.
    BOOL wantSilence = (mode == VCamAudioNone || mode == VCamAudioMicrophone ||
                        (mode == VCamAudioVideo && st.sourceType == VCamSourcePhoto));

    UInt32 ch = a->mChannelsPerFrame;
    if (ch == 0 || ch > 8) return NO;
    BOOL isFloat  = (a->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL nonInter = (a->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    BOOL bigEnd   = (a->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0;
    UInt32 bits   = a->mBitsPerChannel;
    UInt32 frac   = (a->mFormatFlags & kLinearPCMFormatFlagsSampleFractionMask)
                        >> kLinearPCMFormatFlagsSampleFractionShift;
    BOOL supported = !bigEnd && ((isFloat && bits == 32) || (!isFloat && (bits == 16 || bits == 32)));

    BOOL haveAudio = NO;
    float *src = NULL;
    UInt32 sch = ch >= 2 ? 2 : 1;
    if (!wantSilence && supported) {
        size_t need = (size_t)frames * sch;
        if (t_scratchCap < need) {
            free(t_scratch);
            t_scratch = (float *)malloc(need * sizeof(float));
            t_scratchCap = t_scratch ? need : 0;
        }
        if (t_scratch) {
            VCamPCMStream *s = vcam_audio_stream(owner, a->mSampleRate, sch, (int)mode);
            if (s) haveAudio = [s readFrames:frames into:t_scratch];
            src = t_scratch;
        }
    }

    UInt32 bytesPerSample = bits / 8;
    if (bytesPerSample == 0) bytesPerSample = 1;
    for (UInt32 b = 0; b < abl->mNumberBuffers; b++) {
        AudioBuffer *buf = &abl->mBuffers[b];
        if (!buf->mData || buf->mDataByteSize == 0) continue;
        if (!supported || !src || !haveAudio) {            // silence, never the real mic
            memset(buf->mData, 0, buf->mDataByteSize);
            continue;
        }
        UInt32 bufCh = buf->mNumberChannels ? buf->mNumberChannels : 1;
        UInt32 cap = buf->mDataByteSize / (bytesPerSample * bufCh);
        UInt32 n = cap > frames ? frames : cap;
        for (UInt32 i = 0; i < n; i++) {
            for (UInt32 c = 0; c < bufCh; c++) {
                UInt32 dstCh = nonInter ? b : c;
                UInt32 sc = dstCh < sch ? dstCh : sch - 1;
                float x = src[i * sch + sc];
                if (x > 1.0f) x = 1.0f; else if (x < -1.0f) x = -1.0f;
                size_t idx = (size_t)i * bufCh + c;
                if (isFloat) {
                    ((float *)buf->mData)[idx] = x;
                } else if (bits == 16) {
                    ((int16_t *)buf->mData)[idx] = (int16_t)lrintf(x * 32767.0f);
                } else {
                    double scale = frac ? (double)(1u << frac) : 2147483647.0;
                    ((int32_t *)buf->mData)[idx] = (int32_t)(x * scale);
                }
            }
        }
        if (n < cap) {                                      // tail beyond `frames`
            memset((char *)buf->mData + (size_t)n * bufCh * bytesPerSample, 0,
                   buf->mDataByteSize - (size_t)n * bufCh * bytesPerSample);
        }
    }
    return YES;
}

// =========================================================================
//  1. AudioUnitRender on an I/O unit's input bus
// =========================================================================
typedef struct {
    AudioUnit                   unit;
    int8_t                      kind;        // 1 = RemoteIO / VPIO, 0 = anything else
    AudioStreamBasicDescription asbd;
    BOOL                        haveASBD;
    CFAbsoluteTime              stamp;
} VCamUnitInfo;

#define VCAM_UNITS 32
static VCamUnitInfo    g_units[VCAM_UNITS];
static int             g_unitNext = 0;
static os_unfair_lock  g_unitLock = OS_UNFAIR_LOCK_INIT;

static OSStatus (*orig_AudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *,
                                        const AudioTimeStamp *, UInt32, UInt32,
                                        AudioBufferList *);

static void vcam_unit_classify(AudioUnit unit, VCamUnitInfo *info) {
    memset(info, 0, sizeof *info);
    info->unit = unit;
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    AudioComponentDescription d;
    if (comp && AudioComponentGetDescription(comp, &d) == noErr &&
        d.componentType == kAudioUnitType_Output &&
        (d.componentSubType == kAudioUnitSubType_RemoteIO ||
         d.componentSubType == kAudioUnitSubType_VoiceProcessingIO)) {
        info->kind = 1;
        UInt32 sz = sizeof(info->asbd);
        info->haveASBD = (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                               kAudioUnitScope_Output, 1,
                                               &info->asbd, &sz) == noErr);
    }
    info->stamp = CFAbsoluteTimeGetCurrent();
}

static void vcam_unit_store(const VCamUnitInfo *info) {
    os_unfair_lock_lock(&g_unitLock);
    int slot = -1;
    for (int i = 0; i < VCAM_UNITS; i++) if (g_units[i].unit == info->unit) { slot = i; break; }
    if (slot < 0) { slot = g_unitNext; g_unitNext = (g_unitNext + 1) % VCAM_UNITS; }
    g_units[slot] = *info;
    os_unfair_lock_unlock(&g_unitLock);
}

static OSStatus hook_AudioUnitRender(AudioUnit unit, AudioUnitRenderActionFlags *flags,
                                     const AudioTimeStamp *ts, UInt32 bus, UInt32 frames,
                                     AudioBufferList *io) {
    OSStatus st = orig_AudioUnitRender(unit, flags, ts, bus, frames, io);
    if (st != noErr || bus != 1 || !io || frames == 0) return st;

    @try {
        VCamUnitInfo info;
        BOOL found = NO;
        os_unfair_lock_lock(&g_unitLock);
        for (int i = 0; i < VCAM_UNITS; i++) {
            if (g_units[i].unit == unit) { info = g_units[i]; found = YES; break; }
        }
        os_unfair_lock_unlock(&g_unitLock);

        // The format is app-chosen and normally fixed, so it is read once and then
        // only re-read every few seconds, or at once if the buffer size no longer
        // matches what it implies. Both happen on this unit's own render thread.
        BOOL refresh = !found;
        if (found && info.kind == 1) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - info.stamp > 3.0) refresh = YES;
            if (info.haveASBD && io->mNumberBuffers > 0 && io->mBuffers[0].mData) {
                UInt32 per = (info.asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
                                 ? info.asbd.mBitsPerChannel / 8 : info.asbd.mBytesPerFrame;
                if (per && io->mBuffers[0].mDataByteSize != per * frames && now - info.stamp > 0.25)
                    refresh = YES;
            }
        }
        if (refresh) {
            vcam_unit_classify(unit, &info);
            vcam_unit_store(&info);
            if (!found) {
                vcam_clog("clientaudio: AudioUnitRender bus1 unit=%p kind=%d fmt=%.0fHz ch=%u bits=%u flags=0x%x",
                          (void *)unit, (int)info.kind, info.asbd.mSampleRate,
                          (unsigned)info.asbd.mChannelsPerFrame,
                          (unsigned)info.asbd.mBitsPerChannel, (unsigned)info.asbd.mFormatFlags);
            }
        }
        if (info.kind == 1 && info.haveASBD) vcam_audio_fill(io, &info.asbd, frames, (const void *)unit);
    } @catch (NSException *ex) { VCAM_UNUSED(ex); }
    return st;
}

// =========================================================================
//  2. AudioQueue input
// =========================================================================
typedef struct {
    AudioQueueInputCallback     cb;
    void                       *ud;
    AudioStreamBasicDescription fmt;
} VCamAQCtx;

static void vcam_aq_fill(AudioQueueBufferRef buf, const AudioStreamBasicDescription *fmt,
                         const void *owner) {
    if (!buf || !fmt || fmt->mBytesPerFrame == 0) return;
    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = fmt->mChannelsPerFrame;
    abl.mBuffers[0].mDataByteSize   = buf->mAudioDataByteSize;
    abl.mBuffers[0].mData           = buf->mAudioData;
    vcam_audio_fill(&abl, fmt, buf->mAudioDataByteSize / fmt->mBytesPerFrame, owner);
}

static void vcam_aq_tramp(void *ud, AudioQueueRef aq, AudioQueueBufferRef buf,
                          const AudioTimeStamp *ts, UInt32 npd,
                          const AudioStreamPacketDescription *pd) {
    VCamAQCtx *c = (VCamAQCtx *)ud;
    @try { vcam_aq_fill(buf, &c->fmt, c); } @catch (NSException *ex) { VCAM_UNUSED(ex); }
    c->cb(c->ud, aq, buf, ts, npd, pd);
}

static OSStatus (*orig_AudioQueueNewInput)(const AudioStreamBasicDescription *,
                                           AudioQueueInputCallback, void *, CFRunLoopRef,
                                           CFStringRef, UInt32, AudioQueueRef *);

static OSStatus hook_AudioQueueNewInput(const AudioStreamBasicDescription *fmt,
                                        AudioQueueInputCallback cb, void *ud,
                                        CFRunLoopRef rl, CFStringRef mode, UInt32 flags,
                                        AudioQueueRef *out) {
    if (fmt && cb && fmt->mFormatID == kAudioFormatLinearPCM) {
        VCamAQCtx *c = (VCamAQCtx *)calloc(1, sizeof(VCamAQCtx));   // lives as long as the queue
        if (c) {
            c->cb = cb; c->ud = ud; c->fmt = *fmt;
            vcam_clog("clientaudio: AudioQueueNewInput %.0fHz ch=%u bits=%u",
                      fmt->mSampleRate, (unsigned)fmt->mChannelsPerFrame, (unsigned)fmt->mBitsPerChannel);
            return orig_AudioQueueNewInput(fmt, vcam_aq_tramp, c, rl, mode, flags, out);
        }
    }
    return orig_AudioQueueNewInput(fmt, cb, ud, rl, mode, flags, out);
}

static OSStatus (*orig_AudioQueueNewInputWithDispatchQueue)(AudioQueueRef *,
        const AudioStreamBasicDescription *, UInt32, dispatch_queue_t,
        AudioQueueInputCallbackBlock);

static OSStatus hook_AudioQueueNewInputWithDispatchQueue(AudioQueueRef *out,
        const AudioStreamBasicDescription *fmt, UInt32 flags, dispatch_queue_t q,
        AudioQueueInputCallbackBlock block) {
    if (fmt && block && fmt->mFormatID == kAudioFormatLinearPCM) {
        AudioStreamBasicDescription f = *fmt;
        AudioQueueInputCallbackBlock orig = [block copy];
        const void *owner = (__bridge const void *)orig;
        vcam_clog("clientaudio: AudioQueueNewInputWithDispatchQueue %.0fHz ch=%u bits=%u",
                  f.mSampleRate, (unsigned)f.mChannelsPerFrame, (unsigned)f.mBitsPerChannel);
        AudioQueueInputCallbackBlock wrapped = ^(AudioQueueRef aq, AudioQueueBufferRef buf,
                                                 const AudioTimeStamp *ts, UInt32 npd,
                                                 const AudioStreamPacketDescription *pd) {
            @try { vcam_aq_fill(buf, &f, owner); } @catch (NSException *ex) { VCAM_UNUSED(ex); }
            orig(aq, buf, ts, npd, pd);
        };
        return orig_AudioQueueNewInputWithDispatchQueue(out, fmt, flags, q, wrapped);
    }
    return orig_AudioQueueNewInputWithDispatchQueue(out, fmt, flags, q, block);
}

// =========================================================================
//  3. AVAudioEngine input-node taps
// =========================================================================
static void (*orig_installTap)(id, SEL, AVAudioNodeBus, AVAudioFrameCount, AVAudioFormat *,
                               AVAudioNodeTapBlock);

static void hook_installTap(id self, SEL _cmd, AVAudioNodeBus bus, AVAudioFrameCount size,
                            AVAudioFormat *fmt, AVAudioNodeTapBlock block) {
    if (block && [self isKindOfClass:AVAudioInputNode.class]) {
        AVAudioNodeTapBlock orig = [block copy];
        const void *owner = (__bridge const void *)self;
        vcam_clog("clientaudio: installTapOnBus on an input node");
        block = ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
            @try {
                const AudioStreamBasicDescription *a = buffer.format.streamDescription;
                if (a) vcam_audio_fill(buffer.mutableAudioBufferList, a, buffer.frameLength, owner);
            } @catch (NSException *ex) { VCAM_UNUSED(ex); }
            orig(buffer, when);
        };
    }
    orig_installTap(self, _cmd, bus, size, fmt, block);
}

// =========================================================================
//  Logging only: which audio components does this app create?
// =========================================================================
static OSStatus (*orig_AudioComponentInstanceNew)(AudioComponent, AudioComponentInstance *);

static void vcam_fourcc(UInt32 v, char out[5]) {
    out[0] = (char)(v >> 24); out[1] = (char)(v >> 16); out[2] = (char)(v >> 8); out[3] = (char)v;
    out[4] = 0;
    for (int i = 0; i < 4; i++) if (out[i] < 32 || out[i] > 126) out[i] = '?';
}

static OSStatus hook_AudioComponentInstanceNew(AudioComponent comp, AudioComponentInstance *out) {
    OSStatus r = orig_AudioComponentInstanceNew(comp, out);
    AudioComponentDescription d;
    if (comp && AudioComponentGetDescription(comp, &d) == noErr) {
        char t[5], s[5];
        vcam_fourcc(d.componentType, t);
        vcam_fourcc(d.componentSubType, s);
        vcam_clog("clientaudio: AudioComponentInstanceNew type=%s sub=%s", t, s);
    }
    return r;
}

// =========================================================================
//  Installation
// =========================================================================
void vcam_client_audio_install(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *mb = NSBundle.mainBundle;
        NSString *bid = mb.bundleIdentifier ?: @"";
        if (![mb.bundlePath hasSuffix:@".app"]) return;
        if ([bid hasPrefix:@"com.apple."] &&
            ![bid isEqualToString:@"com.apple.camera"] &&
            ![bid isEqualToString:@"com.apple.VoiceMemos"]) return;
        if (![mb objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"]) return;   // cannot use the mic

        g_resolveQ = dispatch_queue_create("com.yiffysec.vcam.clientaudio.resolve",
                                           DISPATCH_QUEUE_SERIAL);
        vcam_client_audio_reload();

        MSHookFunction((void *)AudioUnitRender, (void *)hook_AudioUnitRender,
                       (void **)&orig_AudioUnitRender);
        MSHookFunction((void *)AudioQueueNewInput, (void *)hook_AudioQueueNewInput,
                       (void **)&orig_AudioQueueNewInput);
        MSHookFunction((void *)AudioQueueNewInputWithDispatchQueue,
                       (void *)hook_AudioQueueNewInputWithDispatchQueue,
                       (void **)&orig_AudioQueueNewInputWithDispatchQueue);
        MSHookFunction((void *)AudioComponentInstanceNew,
                       (void *)hook_AudioComponentInstanceNew,
                       (void **)&orig_AudioComponentInstanceNew);

        SEL tapSel = @selector(installTapOnBus:bufferSize:format:block:);
        if (class_getInstanceMethod(AVAudioNode.class, tapSel)) {
            MSHookMessageEx(AVAudioNode.class, tapSel, (IMP)hook_installTap, (IMP *)&orig_installTap);
        }
        vcam_clog("clientaudio: hooks installed in %s", bid.UTF8String);
    });
}
