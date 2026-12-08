#pragma once
#include <math.h>
#include <stdint.h>

// The scrolling entry sits above section zero and never changes native paths.
enum { SCMEntryHeight = 52 };
static inline int SCMEntryVisible(double top, double bottom, double viewportHeight) {
    return viewportHeight > 0 && top < viewportHeight && bottom > 0;
}
static inline double SCMGradientPhase(double time) {
    return isfinite(time) ? -fmod(fmax(0,time),2.4)/2.4 : 0;
}
static inline double SCMEntryHue(unsigned long index,unsigned long length) {
    return length>1 ? .79*index/(length-1) : 0;
}

// Compact SCUM+ cards and the native single-choice rows, in points.
enum { SCMCardMargin=24, SCMCardLeading=16, SCMCardTrailing=16, SCMCardRadius=9,
       SCMCardRowHeight=50, SCMFirstGroupTop=18, SCMNextGroupTop=22,
       SCMGroupTitleHeight=22, SCMGroupTitleGap=8, SCMHeaderHeight=56,
       SCMQualityRowHeight=44 };
static inline long SCMQualityHeight(long count) {
    return count>0 && count<=INT32_MAX ? count*SCMQualityRowHeight : 0;
}
// A grouped table can reserve space above row zero even with its header removed.
static inline double SCMQualitySpan(long count, double firstTop, double lastBottom) {
    long minimum = SCMQualityHeight(count);
    if (!minimum || !isfinite(firstTop) || !isfinite(lastBottom) || firstTop < 0) return minimum;
    return fmax(minimum,ceil(lastBottom-firstTop));
}
static inline int SCMPartialSheet(double top, double height, double safe, double viewport) {
    return top > safe+72 || height < viewport*.79;
}

static inline int SCMCanReuseQuality(int paused, int unchanged, int sameSource,
                                     double previousLength, double length) {
    return paused && unchanged && sameSource &&
           (!(length > 0 && previousLength > 0) || fabs(length - previousLength) <= 2.);
}

// An offline asset can still be a playlist. Absence of HLS variants or a
// local cache alone must never be treated as evidence of a plain audio file.
typedef enum { SCMPathUnknown, SCMPathHLS, SCMPathProgressive, SCMPathFile } SCMPathKind;
static inline SCMPathKind SCMPlaybackPath(int hls, int progressive, int logFile, int variantCount) {
    if (hls || variantCount > 0) return SCMPathHLS;
    if (progressive) return SCMPathProgressive;
    if (logFile) return SCMPathFile;
    return SCMPathUnknown;
}

// A preset is only a rendition label, never a measured rate. Accept a
// standalone "NNk" or "NNNk" token, not a substring of an ID or sample rate.
static inline int SCMPresetKbps(const char *text) {
    if (!text) return 0;
    int result = 0;
    for (const char *p=text; *p;) {
        const char *start = p;
        while (*p && *p!='_' && *p!='-') ++p;
        long len = (long)(p-start);
        if ((len==3 || len==4) && (p[-1]=='k' || p[-1]=='K')) {
            int rate = 0;
            for (const char *digit=start; digit<p-1; ++digit) {
                if (*digit<'0' || *digit>'9') { rate=0; break; }
                rate = rate*10 + *digit-'0';
            }
            if (rate>=16 && rate<=512) {
                if (result && result!=rate) return 0;
                result = rate;
            }
        }
        if (*p) ++p;
    }
    return result;
}

// Average bitrate stored in an ISO BMFF 'btrt' atom, excluding its box header.
static inline double SCMBoxAverage(const uint8_t *p, unsigned long length) {
    if (!p || length != 12) return 0;
    uint32_t rate = ((uint32_t)p[8] << 24) | ((uint32_t)p[9] << 16) | ((uint32_t)p[10] << 8) | p[11];
    return rate >= 8000 && rate <= 4000000 ? rate : 0;
}

static inline double SCMAudioBandwidth(int audioOnly, double bps) {
    return audioOnly && isfinite(bps) && bps >= 8000 && bps <= 2000000 ? bps : 0;
}

typedef enum { SCMRateMissing, SCMRateAverage, SCMRateEstimate } SCMRateSource;
typedef struct { SCMRateSource source; int kbps; } SCMRate;

static inline SCMRate SCMResolveRate(double average, double estimate) {
    double values[] = { average, estimate };
    for (int i = 0; i < 2; i++) {
        double bps = values[i];
        if (isfinite(bps) && bps >= 500 && bps < 1e9)
            return (SCMRate){ i ? SCMRateEstimate : SCMRateAverage, (int)(bps / 1000. + .5) };
    }
    return (SCMRate){ SCMRateMissing, 0 };
}

static inline int SCMMatchesDuration(double displayed, double candidate) {
    return !(isfinite(candidate) && candidate > 0 && displayed > 0)
        || fabs(displayed - candidate) <= fmax(2., displayed * .005);
}

// A rate from a playlist is useful only when the active rendition is unambiguous.
static inline int SCMRateMatches(double declared, double logged) {
    return isfinite(declared) && isfinite(logged) && declared > 0 && logged > 0 &&
           fabs(declared-logged) <= fmax(1., logged * .001);
}

static inline double SCMMetadataRate(double track, double audioOnlyAverage, double variantAverage) {
    if (SCMResolveRate(0,track).kbps) return track;
    if (SCMResolveRate(0,audioOnlyAverage).kbps) return audioOnlyAverage;
    return variantAverage;
}

static inline int SCMWaitForTransition(double age, int sameItem, int changed) {
    return changed && sameItem && age >= 0 && age < 2.5;
}

// Media seconds, NOT transfer seconds. Container overhead makes this approximate.
static inline double SCMSegmentEstimate(int audioOnly, double bytes, double mediaSeconds) {
    if (!audioOnly || !isfinite(bytes) || bytes <= 0 || !isfinite(mediaSeconds) || mediaSeconds < 6) return 0;
    double bps = bytes * 8 / mediaSeconds;
    return bps >= 8000 && bps <= 2000000 ? bps : 0;
}

// Measure only growth in contiguous buffered media, never elapsed network time.
typedef struct { double start, end, bytes, bps; int valid; } SCMBufferSample;
static inline double SCMBufferRate(SCMBufferSample *s, int eligible, double start, double end, double bytes) {
    if (!eligible || !isfinite(start) || !isfinite(end) || !isfinite(bytes) ||
        start < 0 || end <= start || bytes <= 0) {
        *s = (SCMBufferSample){0};
        return 0;
    }
    if (!s->valid || start > s->end+.1 || end < s->end-.1 || bytes < s->bytes ||
        start < s->start-.1 || end - s->end > 120) {
        *s = (SCMBufferSample){start,end,bytes,0,1};
    } else if (end - s->end >= 12 && bytes > s->bytes) {
        double rate = SCMSegmentEstimate(1,bytes-s->bytes,end-s->end);
        *s = (SCMBufferSample){start,end,bytes,rate,1};
    }
    return s->bps;
}

static inline const char *SCMCodec(uint32_t type) {
    switch (type) {
        case 'aac ': case 'aach': case 'aacp': case 'aacl': case 'aace':
        case 'aacf': case 'aacg': case 'aacs': return "AAC";
        case 'usac': return "xHE-AAC";
        case '.mp3': case 'mp3 ': return "MP3";
        case 'opus': case 'Opus': return "Opus";
        case 'flac': return "FLAC";
        case 'alac': return "ALAC";
        case 'ac-3': return "AC-3";
        case 'ec-3': return "E-AC-3";
        case 'vorb': return "Vorbis";
        default: return "";
    }
}

// Custom geometry depends exclusively on the viewport, never the moving native waveform.
static inline double SCMSeekRatio(double x, double width) {
    if (!isfinite(x) || !isfinite(width) || width <= 0) return 0;
    return fmin(1.,fmax(0.,x / width));
}

static inline double SCMSeekPosition(double ratio, double duration) {
    if (!isfinite(duration) || duration <= 0 || !isfinite(ratio)) return -1;
    // Avoid firing the player's end-of-item action at the right edge.
    return fmin(fmax(0., duration-.25),SCMSeekRatio(ratio,1)*duration);
}

static inline double SCMBarPeak(const float *data, unsigned long count, unsigned long i, unsigned long bars) {
    if (!data || !count || !bars || i >= bars) return 0;
    unsigned long start = i*count/bars, end = (i+1)*count/bars;
    if (end <= start) end = start+1;
    double peak = 0;
    for (unsigned long n=start; n<end; n++) if (isfinite(data[n])) peak = fmax(peak,data[n]);
    return fmin(1.,peak);
}

// All measurements are in points relative to the presenting view.
typedef struct { double top, bottom, footer; } SCMPlayerBand;
static inline SCMPlayerBand SCMFixedBand(double h, double inset) {
    double footer = h - fmax(72, inset + 63);
    double bottom = footer - fmin(128,fmax(108,h*.148));
    return (SCMPlayerBand){bottom - fmin(94,fmax(52,h*.108)),bottom,footer};
}

// Centers of the five action groups on the expanded player.
static inline unsigned SCMActionIndex(double x) {
    return x < .26 ? 0 : x < .46 ? 1 : x < .63 ? 2 : x < .81 ? 3 : 4;
}

// The compact player's transport, device picker and like button are excluded.
static inline int SCMMiniTitleHit(double width, double height, double centerY, double screenW,
                                   double screenH, double x, int named, int matchesTitle) {
    return (named || matchesTitle) && screenW>0 && screenH>0 && width>=screenW*.70 &&
        width<=screenW*1.05 && height>=36 && height<=100 && centerY>screenH*.66 &&
        centerY<screenH-35 && x>=width*.17 && x<=width*.73;
}

// SoundCloud expresses progress as a fraction of the full duration. A preview
// can have a smaller playable range. Never seek outside that range.
static inline double SCMPlayableFraction(double progress, double playable, double full) {
    if (!isfinite(progress) || !isfinite(playable) || !isfinite(full) || playable<=0 || full<=0) return 0;
    return fmin(SCMSeekRatio(playable,full),SCMSeekRatio(progress,1));
}

// Return +1 for a leftward page turn (next), -1 for rightward (previous).
static inline int SCMPageDirection(double dx, double dy, double vx, double width) {
    if (!(isfinite(dx) && isfinite(dy) && isfinite(vx) && isfinite(width)) || width<=0 ||
        fabs(dx)<1.45*fabs(dy) || fabs(dx)<20) return 0;
    if (fabs(dx)<fmax(46,width*.2) && !(fabs(vx)>=500 && vx*dx>0)) return 0;
    return dx<0 ? 1 : -1;
}

// One page per swipe. Beyond the queue ends, resist rather than exposing a blank page.
static inline double SCMCoverOffset(double dx, double width, int hasPrevious, int hasNext) {
    if (!isfinite(dx) || !isfinite(width) || width <= 0) return 0;
    if (dx < 0 ? hasNext : hasPrevious) return fmax(-width, fmin(width,dx));
    return copysign(width*.13*(1.-1./(1.+fabs(dx)/width*3.)),dx);
}
static inline double SCMCoverDuration(double offset, double target, double velocity, double width) {
    if (!isfinite(offset) || !isfinite(target) || !isfinite(velocity) || !isfinite(width) || width<=0) return 0;
    double distance = fabs(target-offset);
    if (distance < .5) return 0;
    double speed = (target-offset)*velocity>0 ? fabs(velocity) : 0;
    return fmin(.30, fmax(.13, distance/fmax(width*2.8,speed)));
}

// SoundCloud 8.73 PlayerItemService.playerState / TrackPlayerPresenter.
enum { SCMTransportUnknown=-1, SCMTransportLoading=0, SCMTransportPlaying=1,
       SCMTransportPaused=2, SCMTransportEnded=3, SCMTransportError=4, SCMTransportUnavailable=5 };
typedef enum { SCMNoCommand, SCMPlayCommand, SCMPauseCommand } SCMTransportCommand;
static inline SCMTransportCommand SCMCommandForState(long state) {
    switch (state) {
        case SCMTransportLoading: case SCMTransportPlaying: return SCMPauseCommand;
        case SCMTransportPaused: case SCMTransportEnded: case SCMTransportError: return SCMPlayCommand;
        default: return SCMNoCommand;
    }
}


