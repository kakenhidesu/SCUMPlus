#pragma once
#include <math.h>
#include <stdint.h>
#include <string.h>

// Portable parts of the equaliser: filters, and the AAC packets of an fMP4
// segment. tests/equalizer.c runs these and SCMRender.h on the host.

// ---- Filters ----

enum { SCMEQBands = 10, SCMEQLimit = 12, SCMEQFade = 1024, SCMEQAllowance = 2, SCMEQHighest = 10 };
static const double SCMEQFrequency[SCMEQBands] = {31,62,125,250,500,1000,2000,4000,8000,16000};
// Rough level of each octave in modern music, in dB. Only used to judge how much
// louder a setting makes a track.
static const double SCMEQMusic[SCMEQBands] = {-8,0,-2,-5,-7,-10,-13,-17,-22,-32};

typedef struct { double b0, b1, b2, a1, a2; } SCMBiquad;
typedef struct {
    double gain;
    SCMBiquad filter[SCMEQBands];
    double state[SCMEQBands][2][2];
} SCMEqualizer;

static inline double SCMEQClamp(double value) {
    return isfinite(value) ? fmax(-SCMEQLimit,fmin(SCMEQLimit,value)) : 0;
}
// Response of the bands alone in dB, without the overall gain.
static inline double SCMEQResponse(const SCMEqualizer *eq, double rate, double frequency) {
    double w = 2*M_PI*frequency/rate, c1 = cos(w), s1 = sin(w), c2 = cos(2*w), s2 = sin(2*w), total = 0;
    for (int i = 0; i < SCMEQBands; i++) {
        const SCMBiquad *f = &eq->filter[i];
        double nr = f->b0+f->b1*c1+f->b2*c2, ni = f->b1*s1+f->b2*s2;
        double dr = 1+f->a1*c1+f->a2*c2, di = f->a1*s1+f->a2*s2;
        total += 10*log10((nr*nr+ni*ni)/(dr*dr+di*di));
    }
    return total;
}
// One filter of the parametric equaliser.
typedef enum { SCMEQPeak, SCMEQLowShelf, SCMEQHighShelf } SCMEQShape;
typedef struct { int shape; double frequency, gain, q; } SCMEQPoint;
static const double SCMEQLowest = 20, SCMEQTop = 20000, SCMEQWide = .3, SCMEQNarrow = 10;

static inline double SCMEQWithin(double value, double low, double high, double other) {
    return isfinite(value) ? fmax(low,fmin(high,value)) : other;
}
static inline SCMEQPoint SCMEQClampPoint(SCMEQPoint p) {
    if (p.shape != SCMEQLowShelf && p.shape != SCMEQHighShelf) p.shape = SCMEQPeak;
    p.frequency = SCMEQWithin(p.frequency,SCMEQLowest,SCMEQTop,1000);
    p.gain = SCMEQClamp(p.gain);
    p.q = SCMEQWithin(p.q,SCMEQWide,SCMEQNarrow,1.4);
    return p;
}
// Flat, on the frequencies of the ten faders and about as wide.
static inline SCMEQPoint SCMEQDefaultPoint(int index) {
    return (SCMEQPoint){SCMEQPeak,SCMEQFrequency[index],0,1.4};
}
// Round steps for the controls.
static inline double SCMEQFrequencyStep(double f) {
    return f < 200 ? 1 : f < 1000 ? 5 : f < 2000 ? 10 : f < 10000 ? 50 : 100;
}
static inline double SCMEQWidthStep(double q) { return q < 3 ? .05 : .1; }
static inline double SCMEQGainStep(double gain) { (void)gain; return .5; }
static inline double SCMEQSnap(double value, double step) { return round(value/step)*step+0.; } // no negative zero

// Filters as in the Audio EQ Cookbook.
static inline void SCMEQMake(SCMBiquad *f, double rate, SCMEQPoint p) {
    *f = (SCMBiquad){1,0,0,0,0};
    if (fabs(p.gain) < .01) return;
    double w = 2*M_PI*fmin(p.frequency,rate*.45)/rate, c = cos(w), a = pow(10,p.gain/40), alpha = sin(w)/(2*p.q), a0;
    if (p.shape == SCMEQPeak) {
        a0 = 1+alpha/a;
        f->b0 = (1+alpha*a)/a0;
        f->b1 = f->a1 = -2*c/a0;
        f->b2 = (1-alpha*a)/a0;
        f->a2 = (1-alpha/a)/a0;
        return;
    }
    // The high shelf is the low shelf with the spectrum turned around.
    double side = p.shape == SCMEQLowShelf ? 1 : -1, s = 2*sqrt(a)*alpha;
    c *= side;
    a0 = (a+1)+(a-1)*c+s;
    f->b0 = a*((a+1)-(a-1)*c+s)/a0;
    f->b1 = side*2*a*((a-1)-(a+1)*c)/a0;
    f->b2 = a*((a+1)-(a-1)*c-s)/a0;
    f->a1 = side*-2*((a-1)+(a+1)*c)/a0;
    f->a2 = ((a+1)+(a-1)*c-s)/a0;
}
// One-octave peaking filters of the faders.
static inline void SCMEQBand(SCMBiquad *f, double rate, double frequency, double gain) {
    SCMEQMake(f,rate,(SCMEQPoint){SCMEQPeak,frequency,frequency < rate*.45 ? gain : 0,M_SQRT2});
}
// Lowering everything by the highest boost would make a track quieter when only a
// band with little content is raised. Go by how much louder typical music gets, and
// leave the rest to the limiter. No frequency rises by more than SCMEQHighest.
// Narrow peaks need more samples, or they fit in between.
static inline void SCMEQLevel(SCMEqualizer *eq, double rate, double preamp, int samples) {
    double peak = 0, plain = 0, shaped = 0;
    for (int i = 0; i <= samples; i++) {
        double frequency = 20*pow(1000,i/(double)samples);
        if (frequency >= rate*.5) break;
        double gain = SCMEQResponse(eq,rate,frequency);
        double place = fmax(0,fmin(SCMEQBands-1.001,log2(frequency/31.25)));
        int band = (int)place;
        double power = pow(10,(SCMEQMusic[band]+(place-band)*(SCMEQMusic[band+1]-SCMEQMusic[band]))/10);
        peak = fmax(peak,gain);
        plain += power;
        shaped += power*pow(10,gain/10);
    }
    double louder = 10*log10(shaped/plain);
    double lower = fmax(0,fmax(louder-SCMEQAllowance,peak-SCMEQHighest));
    eq->gain = pow(10,(SCMEQClamp(preamp)-lower)/20);
}
// Both keep the filter memory of a running stream.
static inline void SCMEQConfigure(SCMEqualizer *eq, double rate, const double *gains, double preamp) {
    double own[SCMEQBands];
    for (int i = 0; i < SCMEQBands; i++) SCMEQBand(&eq->filter[i],rate,SCMEQFrequency[i],own[i] = SCMEQClamp(gains[i]));
    // Neighbouring bands overlap and would add up to more than the faders show.
    // Correct each band until the sum passes through the fader positions.
    for (int round = 0; round < 12; round++) {
        double error[SCMEQBands];
        for (int i = 0; i < SCMEQBands; i++)
            error[i] = SCMEQFrequency[i] < rate*.45 ? SCMEQClamp(gains[i])-SCMEQResponse(eq,rate,SCMEQFrequency[i]) : 0;
        for (int i = 0; i < SCMEQBands; i++) {
            own[i] = fmax(-2*SCMEQLimit,fmin(2*SCMEQLimit,own[i]+.8*error[i]));
            SCMEQBand(&eq->filter[i],rate,SCMEQFrequency[i],own[i]);
        }
    }
    SCMEQLevel(eq,rate,preamp,240);
}
// Every point is exactly the filter it says. Overlapping points add up.
static inline void SCMEQConfigurePoints(SCMEqualizer *eq, double rate, const SCMEQPoint *points, double preamp) {
    for (int i = 0; i < SCMEQBands; i++) SCMEQMake(&eq->filter[i],rate,SCMEQClampPoint(points[i]));
    SCMEQLevel(eq,rate,preamp,720);
}
static inline double SCMEQSample(SCMEqualizer *eq, int channel, double x) {
    for (int i = 0; i < SCMEQBands; i++) {
        const SCMBiquad *f = &eq->filter[i];
        double *z = eq->state[i][channel], y = f->b0*x+z[0];
        z[0] = f->b1*x-f->a1*y+z[1];
        z[1] = f->b2*x-f->a2*y;
        x = y;
    }
    return x*eq->gain;
}
// Interleaved stereo. While *fade is below SCMEQFade, blend from the previous
// settings. The blend can span any number of calls.
static inline void SCMEQProcess(SCMEqualizer *eq, SCMEqualizer *previous, long *fade, float *pcm, long frames) {
    for (long n = 0; n < frames; n++) {
        int blend = *fade < SCMEQFade;
        double mix = blend ? (double)++*fade/SCMEQFade : 1;
        for (int c = 0; c < 2; c++) {
            double x = pcm[n*2+c], y = SCMEQSample(eq,c,x);
            if (blend) y = y*mix+SCMEQSample(previous,c,x)*(1-mix);
            pcm[n*2+c] = (float)y;
        }
    }
    // Decaying filters otherwise reach denormals during digital silence.
    for (int i = 0; i < SCMEQBands; i++) for (int c = 0; c < 2; c++) for (int k = 0; k < 2; k++)
        if (fabs(eq->state[i][c][k]) < 1e-20) eq->state[i][c][k] = 0;
}

// ---- Limiter ----

// Looks 255 frames ahead and lowers the level smoothly before a peak arrives, so
// nothing passes the ceiling and quieter audio is only delayed. All zero is ready.
enum { SCMLook = 256 };
typedef struct {
    float delay[SCMLook][2];
    double reduction[SCMLook], sum, held;
    double queue[SCMLook];  // falling maxima of the window
    uint32_t place[SCMLook], first, last, now;
} SCMLimiter;
static inline void SCMLimit(SCMLimiter *m, float *left, float *right, long frames) {
    const double ceiling = .98;
    const uint32_t mask = SCMLook-1;
    for (long i = 0; i < frames; i++, m->now++) {
        double peak = fmax(fabs(left[i]),fabs(right[i])), need = peak > ceiling ? 1-ceiling/peak : 0;
        if (m->first != m->last && m->now-m->place[m->first&mask] >= SCMLook) m->first++;
        while (m->first != m->last && m->queue[(m->last-1)&mask] <= need) m->last--;
        m->queue[m->last&mask] = need;
        m->place[m->last++&mask] = m->now;
        double most = m->queue[m->first&mask];
        // Down at once, up again within about 0.1 s. The average makes it smooth.
        m->held = most > m->held ? most : m->held+(most-m->held)/4096;
        if (m->held < 1e-9) m->held = 0;
        m->sum += m->held-m->reduction[m->now&mask];
        m->reduction[m->now&mask] = m->held;
        float *in = m->delay[m->now&mask], *out = m->delay[(m->now+1)&mask];
        in[0] = left[i];
        in[1] = right[i];
        float gain = (float)(1-m->sum/SCMLook);
        left[i] = fmaxf(-1,fminf(1,out[0]*gain));
        right[i] = fmaxf(-1,fminf(1,out[1]*gain));
    }
}

// ---- fMP4 ----

typedef struct { uint32_t offset, length; } SCMSpan;
typedef struct { uint32_t rate, channels, timescale; SCMSpan cookie; } SCMAudioFormat;

static inline uint32_t SCMRead32(const uint8_t *p) {
    return (uint32_t)p[0]<<24 | (uint32_t)p[1]<<16 | (uint32_t)p[2]<<8 | p[3];
}
static inline int SCMBoxIs(const uint8_t *box, const char *type) { return !memcmp(box+4,type,4); }
// Size of the box at offset, or 0 if it does not fit before end. Media parts are
// far below 4 GB, so 64-bit and to-end-of-file sizes are treated as unsupported.
static inline uint32_t SCMBoxSize(const uint8_t *data, uint32_t offset, uint32_t end) {
    if (offset > end || end-offset < 8) return 0;
    uint32_t size = SCMRead32(data+offset);
    return size >= 8 && size <= end-offset ? size : 0;
}
// First child of that type between start and end. count receives how many exist.
static inline SCMSpan SCMBoxFind(const uint8_t *data, uint32_t start, uint32_t end, const char *type, int *count) {
    SCMSpan found = {0,0};
    int matches = 0;
    for (uint32_t size; (size = SCMBoxSize(data,start,end)); start += size)
        if (SCMBoxIs(data+start,type) && !matches++) found = (SCMSpan){start,size};
    if (count) *count = matches;
    return found;
}
static inline uint32_t SCMDescriptor(const uint8_t *data, uint32_t *at, uint32_t end, uint8_t tag) {
    if (*at >= end || data[(*at)++] != tag) return 0;
    uint32_t length = 0;
    for (int i = 0; i < 4 && *at < end; i++) {
        uint8_t byte = data[(*at)++];
        length = length<<7 | (byte&127);
        if (!(byte&128)) return length <= end-*at ? length : 0;
    }
    return 0;
}
// Accept exactly one clear AAC-LC track with 1024-sample frames and no SBR.
static inline int SCMReadFormat(const uint8_t *data, uint32_t length, SCMAudioFormat *format) {
    int tracks = 0;
    memset(format,0,sizeof *format);
    SCMSpan moov = SCMBoxFind(data,0,length,"moov",0);
    if (!moov.length) return 0;
    SCMSpan box = SCMBoxFind(data,moov.offset+8,moov.offset+moov.length,"trak",&tracks);
    if (tracks != 1) return 0;
    SCMSpan mdia = SCMBoxFind(data,box.offset+8,box.offset+box.length,"mdia",0);
    if (!mdia.length) return 0;
    SCMSpan mdhd = SCMBoxFind(data,mdia.offset+8,mdia.offset+mdia.length,"mdhd",0);
    if (mdhd.length < 32) return 0;
    uint32_t clock = data[mdhd.offset+8] ? 28 : 20;
    format->timescale = SCMRead32(data+mdhd.offset+clock);
    box = SCMBoxFind(data,mdia.offset+8,mdia.offset+mdia.length,"minf",0);
    if (!box.length) return 0;
    box = SCMBoxFind(data,box.offset+8,box.offset+box.length,"stbl",0);
    if (!box.length) return 0;
    box = SCMBoxFind(data,box.offset+8,box.offset+box.length,"stsd",0);
    if (box.length < 16 || SCMRead32(data+box.offset+12) != 1) return 0;
    uint32_t entry = box.offset+16, size = SCMBoxSize(data,entry,box.offset+box.length);
    // An encrypted track is "enca". A QuickTime entry has a non-zero version.
    if (size < 44 || !SCMBoxIs(data+entry,"mp4a") || data[entry+16] || data[entry+17]) return 0;
    box = SCMBoxFind(data,entry+36,entry+size,"esds",0);
    if (box.length < 14) return 0;
    uint32_t at = box.offset+12, end = box.offset+box.length;
    format->cookie = (SCMSpan){at,end-at};
    if (SCMDescriptor(data,&at,end,3) < 3 || end-at < 3) return 0;
    uint8_t flags = data[at+2];
    at += 3;
    if (flags&0xE0) return 0;
    if (SCMDescriptor(data,&at,end,4) < 13 || end-at < 13 || data[at] != 0x40) return 0;
    at += 13;
    uint32_t config = SCMDescriptor(data,&at,end,5);
    if (config < 2) return 0;
    static const uint32_t rates[] = {96000,88200,64000,48000,44100,32000};
    unsigned bits = (unsigned)data[at]<<8 | data[at+1], index = bits>>7&15, channels = bits>>3&15;
    if (bits>>11 != 2 || index >= 6 || channels < 1 || channels > 2 || bits&7) return 0;
    // Backward-compatible signalling: 0x2B7, object type 5, SBR present.
    if (config >= 5 && data[at+2] == 0x56 && data[at+3] == 0xE5 && data[at+4]&0x80) return 0;
    format->rate = rates[index];
    format->channels = channels;
    return format->timescale > 0;
}

// List the packets of one media segment and its first decode time. Returns 0 if
// any structure is outside this narrow contract.
static inline uint32_t SCMSegmentPackets(const uint8_t *data, uint32_t length, SCMSpan *packets,
                                         uint32_t capacity, uint64_t *start) {
    uint32_t at = 0, count = 0, moof = 0, pending = 0;
    int timed = 0;
    for (uint32_t size; at < length; at += size) {
        if (!(size = SCMBoxSize(data,at,length))) return 0;
        const uint8_t *box = data+at;
        if (SCMBoxIs(box,"mdat")) {
            // The preceding moof must describe all of this payload, in order.
            if (!moof || pending != at+size) return 0;
            moof = 0;
        } else if (SCMBoxIs(box,"moof")) {
            int fragments = 0, runs = 0;
            SCMSpan traf = SCMBoxFind(data,at+8,at+size,"traf",&fragments);
            if (moof || fragments != 1) return 0;
            moof = 1;
            pending = 0;
            uint32_t child = traf.offset+8, end = traf.offset+traf.length;
            for (uint32_t part; child < end; child += part) {
                if (!(part = SCMBoxSize(data,child,end))) return 0;
                const uint8_t *p = data+child;
                if (SCMBoxIs(p,"tfhd")) {
                    if (part < 16 || p[11]&1) return 0; // absolute base offset
                } else if (SCMBoxIs(p,"tfdt")) {
                    if (part < (p[8] ? 20u : 16u)) return 0;
                    uint64_t time = p[8] ? (uint64_t)SCMRead32(p+12)<<32 | SCMRead32(p+16) : SCMRead32(p+12);
                    if (!timed++) *start = time;
                } else if (SCMBoxIs(p,"trun")) {
                    if (part < 20) return 0;
                    uint32_t flags = SCMRead32(p+8)&0xFFFFFF, samples = SCMRead32(p+12), field = 20;
                    if ((flags&0x201) != 0x201 || flags&~0xF05u) return 0;
                    uint32_t source = at+SCMRead32(p+16);
                    if (!runs++) {
                        // The payload starts after the header of the next mdat.
                        if (source < at+size+8 || source > length || !SCMBoxIs(data+source-8,"mdat")) return 0;
                    } else if (source != pending) return 0;
                    if (flags&4) field += 4;
                    uint32_t before = flags&0x100 ? 4 : 0;
                    uint32_t stride = before+4+(flags&0x400 ? 4 : 0)+(flags&0x800 ? 4 : 0);
                    if (field > part || samples > (part-field)/stride || samples > capacity-count) return 0;
                    for (uint32_t i = 0; i < samples; i++, field += stride, count++) {
                        uint32_t bytes = SCMRead32(p+field+before);
                        if (!bytes || bytes > length-source) return 0;
                        packets[count] = (SCMSpan){source,bytes};
                        source += bytes;
                    }
                    pending = source;
                } else if (!SCMBoxIs(p,"sgpd") && !SCMBoxIs(p,"sbgp") && !SCMBoxIs(p,"free")) {
                    return 0; // includes senc, saiz and saio of encrypted media
                }
            }
            if (!runs) return 0;
        } else if (!SCMBoxIs(box,"styp") && !SCMBoxIs(box,"sidx") && !SCMBoxIs(box,"prft") &&
                   !SCMBoxIs(box,"emsg") && !SCMBoxIs(box,"free") && !SCMBoxIs(box,"skip")) {
            return 0;
        }
    }
    return moof || !timed ? 0 : count;
}
