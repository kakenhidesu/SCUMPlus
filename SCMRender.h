#pragma once
#include "SCMEqualizerCore.h"
#include <stdatomic.h>
#include <stdlib.h>

// The real-time half of the equaliser. The control side publishes complete scenes
// and frees them again. The audio thread only swaps pointers: it never locks,
// allocates or frees. Positions are frames of the track at its own sample rate.

enum { SCMSceneChunks = 8, SCMSlice = 64, SCMRamp = 441 };

// Decoded audio of one segment, interleaved stereo.
typedef struct {
    atomic_int users;
    int64_t start, frames;
    float pcm[];
} SCMChunk;
static inline SCMChunk *SCMChunkNew(int64_t start, int64_t frames) {
    SCMChunk *chunk = calloc(1,sizeof *chunk+(size_t)frames*2*sizeof(float));
    if (!chunk) return 0;
    atomic_init(&chunk->users,1);
    chunk->start = start;
    chunk->frames = frames;
    return chunk;
}
static inline void SCMChunkRelease(SCMChunk *chunk) {
    if (chunk && atomic_fetch_sub(&chunk->users,1) == 1) free(chunk);
}

typedef struct SCMScene {
    struct SCMScene *next;
    uintptr_t track;       // identity only
    double rate;           // sample rate
    double host, time;     // at this host time the player is at this media time
    unsigned jump;         // changes when the player has moved to another place
    int playing, audible;
    float volume;
    int64_t end;           // last frame of the track once it is decoded, else 0
    unsigned generation;   // of the equaliser settings
    SCMEqualizer eq;
    int count;
    SCMChunk *chunks[SCMSceneChunks];
} SCMScene;

typedef struct {
    _Atomic(SCMScene *) mailbox, trash;
    atomic_uint beats, gaps, moves, longest; // longest: ms between two calls
    // Audio thread only, or either side while the engine is stopped.
    SCMScene *scene, *pending;
    int64_t frame;
    int placed;
    double called, early, late; // range of the offset from the player, in frames
    long watched;
    float gain, volume;
    unsigned generation;
    long fade;
    SCMEqualizer live, previous;
    SCMLimiter limiter;
    long quiet;            // silent frames already sent into the limiter
} SCMRenderer;

// ---- Control side ----

// The player's position as a steady line. Single odd readings, such as around
// locking and waking the device, are ignored. A real seek is confirmed by the next
// reading, at least 10 ms later, and counted in jumps.
typedef struct {
    int known, playing;
    double host, time, suspect;
    unsigned jumps;
} SCMClock;
static inline void SCMClockFeed(SCMClock *c, double host, double time, int playing) {
    double expected = c->time+(c->playing ? host-c->host : 0), off = time-expected;
    if (!c->known || (fabs(off) > .25 && c->suspect > 0 && host-c->suspect >= .01)) {
        c->known = 1;
        c->jumps++;
        c->time = time;
        c->suspect = 0;
    } else if (fabs(off) > .25) {
        c->time = expected;
        if (!(c->suspect > 0)) c->suspect = host;
    } else {
        c->time = expected+(playing ? .1 : 1)*off;
        c->suspect = 0;
    }
    c->host = host;
    c->playing = playing;
}

static inline void SCMSceneAdd(SCMScene *scene, SCMChunk *chunk) {
    if (scene->count >= SCMSceneChunks) return;
    atomic_fetch_add(&chunk->users,1);
    scene->chunks[scene->count++] = chunk;
}
static inline void SCMSceneFree(SCMScene *scene) {
    if (!scene) return;
    for (int i = 0; i < scene->count; i++) SCMChunkRelease(scene->chunks[i]);
    free(scene);
}
static inline void SCMPublish(SCMRenderer *r, SCMScene *scene) {
    SCMSceneFree(atomic_exchange(&r->mailbox,scene));
    for (SCMScene *old = atomic_exchange(&r->trash,(SCMScene *)0), *next; old; old = next) {
        next = old->next;
        SCMSceneFree(old);
    }
}
// Only while no audio thread is running.
static inline void SCMRendererReset(SCMRenderer *r) {
    SCMPublish(r,0);
    SCMSceneFree(r->scene);
    SCMSceneFree(r->pending);
    r->scene = r->pending = 0;
    r->placed = 0;
    r->gain = 0;
    r->called = 0;
    r->generation = 0; // filters depend on the sample rate
    memset(&r->limiter,0,sizeof r->limiter);
}
// End of the decoded audio that continues without a gap from this frame.
static inline int64_t SCMReach(SCMChunk *const *chunks, int count, int64_t from) {
    for (int i = 0; i < count; i++)
        if (from >= chunks[i]->start && from < chunks[i]->start+chunks[i]->frames) {
            from = chunks[i]->start+chunks[i]->frames;
            i = -1;
        }
    return from;
}

// ---- Audio thread ----

static inline void SCMDiscard(SCMRenderer *r, SCMScene *scene) {
    scene->next = atomic_load(&r->trash);
    while (!atomic_compare_exchange_weak(&r->trash,&scene->next,scene)) {}
}
static inline void SCMRead(const SCMScene *scene, int64_t from, float *out, long frames) {
    memset(out,0,(size_t)frames*2*sizeof(float));
    for (int i = 0; i < scene->count; i++) {
        const SCMChunk *chunk = scene->chunks[i];
        int64_t a = chunk->start > from ? chunk->start : from;
        int64_t b = chunk->start+chunk->frames, to = from+frames;
        if (b > to) b = to;
        if (a < b) memcpy(out+(a-from)*2,chunk->pcm+(a-chunk->start)*2,(size_t)(b-a)*2*sizeof(float));
    }
}
static inline void SCMAdoptFilter(SCMRenderer *r) {
    const SCMScene *s = r->scene;
    if (s->generation == r->generation) return;
    if (r->gain > 0) {
        if (r->fade < SCMEQFade) return; // finish the running blend first
        r->previous = r->live;
        r->fade = 0;
    } else {
        memset(r->live.state,0,sizeof r->live.state);
        r->fade = SCMEQFade;
    }
    memcpy(r->live.filter,s->eq.filter,sizeof r->live.filter);
    r->live.gain = s->eq.gain;
    r->generation = s->generation;
}
// now is the host time of this call, in the same clock as SCMScene.host.
static inline void SCMRender(SCMRenderer *r, double now, float *left, float *right, long frames) {
    atomic_fetch_add(&r->beats,1);
    if (r->called > 0) {
        unsigned gap = (unsigned)(fmin(60,fmax(0,now-r->called))*1000);
        if (gap > atomic_load(&r->longest)) atomic_store(&r->longest,gap);
    }
    r->called = now;
    SCMScene *fresh = atomic_exchange(&r->mailbox,(SCMScene *)0);
    if (fresh) {
        if (r->pending) SCMDiscard(r,r->pending);
        r->pending = fresh;
    }
    for (long n = 0; n < frames; n += SCMSlice) {
        long run = frames-n < SCMSlice ? frames-n : SCMSlice;
        int leaving = 0, finishing = 0;
        if (r->pending) {
            SCMScene *s = r->scene, *p = r->pending;
            int same = s && s->track == p->track;
            // The output may trail the player a little. When the queue moves on by
            // itself, play the last moment of the old track before the new one.
            finishing = s && !same && r->gain > 0 && s->end > r->frame && s->end-r->frame < (int64_t)(.7*s->rate);
            if (!s || same || r->gain <= 0) {
                if (!same || s->jump != p->jump) r->placed = 0;
                if (s) SCMDiscard(r,s);
                r->scene = p;
                r->pending = 0;
                finishing = 0;
            } else leaving = !finishing;
        }
        SCMScene *s = r->scene;
        int on = s && s->audible && s->playing && !leaving;
        if (on && !finishing) {
            double wanted = (s->time+now-s->host)*s->rate+n, off = wanted-(double)r->frame;
            // With a locked screen the system asks for many blocks at once and then
            // pauses. Within such a batch the output seems to run ahead, so one
            // reading proves nothing: move only if a whole two seconds agree.
            if (r->gain <= 0 && (off < -.5*s->rate || off > .6*s->rate)) r->placed = 0;
            if (r->placed) {
                if (off < r->early) r->early = off;
                if (off > r->late) r->late = off;
                if ((r->watched += run) > 2*s->rate) {
                    if (r->late < -.3*s->rate || r->early > .6*s->rate) r->placed = 0;
                    r->early = r->late = off;
                    r->watched = 0;
                }
            }
            if (!r->placed) {
                if (r->gain > 0) on = 0; // fade out before every jump
                else {
                    // Never cut off the beginning of a track.
                    r->frame = wanted < .5*s->rate ? 0 : (int64_t)wanted;
                    r->placed = 1;
                    r->early = r->late = wanted-(double)r->frame;
                    r->watched = 0;
                    r->volume = s->volume;
                    atomic_fetch_add(&r->moves,1);
                }
            }
        }
        if (on) {
            int64_t need = r->frame+run+SCMRamp;
            if (SCMReach(s->chunks,s->count,r->frame) < need) {
                if (r->gain >= 1 && !s->end) atomic_fetch_add(&r->gaps,1);
                on = 0;
            }
        }
        if (!on && r->gain <= 0) {
            memset(left+n,0,(size_t)run*sizeof *left);
            memset(right+n,0,(size_t)run*sizeof *right);
            // The limiter still holds the end of the last sound.
            if (r->quiet < SCMLook) {
                SCMLimit(&r->limiter,left+n,right+n,run);
                r->quiet += run;
            }
            continue;
        }
        r->quiet = 0;
        float pcm[SCMSlice*2];
        SCMAdoptFilter(r);
        SCMRead(s,r->frame,pcm,run);
        SCMEQProcess(&r->live,&r->previous,&r->fade,pcm,run);
        for (long i = 0; i < run; i++) {
            r->gain += (on ? 1.f : -1.f)/SCMRamp;
            r->gain = r->gain > 1 ? 1 : r->gain < 0 ? 0 : r->gain;
            r->volume += (s->volume-r->volume)/256;
            left[n+i] = pcm[i*2]*r->gain*r->volume;
            right[n+i] = pcm[i*2+1]*r->gain*r->volume;
        }
        SCMLimit(&r->limiter,left+n,right+n,run);
        r->frame += run;
    }
}
