#pragma once

#include <os/lock.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// When the Mac is busy, sound from the VM arrives late and then all at once.
// This buffer stays about `target` frames ahead of the speakers to hide that.
// The target grows when it was not enough, and shrinks when part of it was never
// used. To keep to it, and to follow the speakers' clock, playback runs 0.5%
// faster or slower for a while. Otherwise samples pass through unchanged.
enum {
    PlaybackMillisecond = 48, // frames
    PlaybackTargetMin = 60 * PlaybackMillisecond,
    PlaybackTargetMax = 200 * PlaybackMillisecond,
    PlaybackTargetStep = 20 * PlaybackMillisecond,
    PlaybackResume = 20 * PlaybackMillisecond, // after running dry
    PlaybackSlack = 15 * PlaybackMillisecond,  // around the target: packets come in bursts
    // Above the target, skip. After running dry, sound is broken already, and playing
    // all of the late part would delay everything after it. Before that, only the
    // speakers were slow to open, and skipping would cut the start of the sound.
    PlaybackExcess = 200 * PlaybackMillisecond,
    PlaybackExcessBroken = 60 * PlaybackMillisecond,
    PlaybackReview = 60000 * PlaybackMillisecond, // how long to watch before lowering the target
    PlaybackSpare = PlaybackTargetStep + 10 * PlaybackMillisecond, // never used in that time
    PlaybackCapacity = PlaybackTargetMax + PlaybackExcess + 10 * PlaybackMillisecond,
};

typedef struct { int16_t left, right; } PlaybackFrame;

typedef struct {
    os_unfair_lock lock; // lends the render thread's priority to the writer
    PlaybackFrame frames[PlaybackCapacity];
    uint32_t head, count, target;
    uint32_t watched, lowest; // since the target last changed or was reviewed
    uint32_t gap; // silent frames since it ran dry
    bool playing, started, broken; // broken: this sound ran dry
    bool ending, ended; // the stream is over; so is its sound
    int correction; // 1 to play faster, -1 slower
    double level; // frames held, averaged over about a second
    double phase; // position between the first two frames
} PlaybackBuffer;

static inline void PlaybackBufferSetTarget(PlaybackBuffer *b, uint32_t target) {
    b->target = target < PlaybackTargetMin ? PlaybackTargetMin : target > PlaybackTargetMax ? PlaybackTargetMax : target;
    b->watched = 0;
    b->lowest = PlaybackCapacity;
}

// Empties a buffer, or sets up a zeroed one. A new stream keeps the target that
// the last one needed.
static inline void PlaybackBufferReset(PlaybackBuffer *b) {
    os_unfair_lock_lock(&b->lock);
    b->head = b->count = 0;
    PlaybackBufferSetTarget(b, b->target);
    b->playing = b->started = b->broken = b->ending = b->ended = false;
    b->correction = 0;
    b->phase = 0;
    os_unfair_lock_unlock(&b->lock);
}

// No more sound will come. Play what is left, however little.
static inline void PlaybackBufferFinish(PlaybackBuffer *b) {
    os_unfair_lock_lock(&b->lock);
    b->ending = true;
    b->ended = false;
    os_unfair_lock_unlock(&b->lock);
}

// Whether everything written before PlaybackBufferFinish was heard.
static inline bool PlaybackBufferEnded(PlaybackBuffer *b) {
    os_unfair_lock_lock(&b->lock);
    bool ended = b->ended;
    os_unfair_lock_unlock(&b->lock);
    return ended;
}

static inline void PlaybackBufferDrop(PlaybackBuffer *b, uint32_t frames) {
    b->head = (b->head + frames) % PlaybackCapacity;
    b->count -= frames;
}

static inline void PlaybackBufferWrite(PlaybackBuffer *b, const void *pcm, uint32_t frames) {
    os_unfair_lock_lock(&b->lock);
    b->ending = b->ended = false;
    if (b->count + frames > b->target + (b->broken ? PlaybackExcessBroken : PlaybackExcess)) {
        PlaybackBufferDrop(b, b->count > b->target ? b->count - b->target : 0);
        b->level = b->count;
    }
    uint32_t end = (b->head + b->count) % PlaybackCapacity;
    uint32_t first = frames < PlaybackCapacity - end ? frames : PlaybackCapacity - end;
    memcpy(b->frames + end, pcm, first * sizeof(PlaybackFrame));
    memcpy(b->frames, (const PlaybackFrame *)pcm + first, (frames - first) * sizeof(PlaybackFrame));
    b->count += frames;
    os_unfair_lock_unlock(&b->lock);
}

// How much faster than real time to play. Goes all the way back to the target,
// so that corrections stay short and rare.
static inline double PlaybackBufferRate(PlaybackBuffer *b) {
    double error = b->ending ? 0 : b->level - b->target;
    const double slack = PlaybackSlack;
    if (error > slack) b->correction = 1;
    else if (error < -slack) b->correction = -1;
    else if (error * b->correction <= 0) b->correction = 0;
    return b->correction * 0.005;
}

// Fills `out` and returns the number of frames that are sound. The rest is silence.
static inline uint32_t PlaybackBufferRead(PlaybackBuffer *b, PlaybackFrame *out, uint32_t frames) {
    uint32_t done = 0;
    os_unfair_lock_lock(&b->lock);
    if (b->ending && !b->count) b->ended = true; // the last of it was played by now
    if (!b->playing && b->count &&
        (b->ending || b->count >= (b->started ? PlaybackResume : b->target))) {
        if (!b->started) b->level = b->count;
        // The sound came back, so it was late. More reserve could have hidden that.
        else if (!b->ending && b->gap <= PlaybackTargetMax) PlaybackBufferSetTarget(b, b->target + PlaybackTargetStep);
        b->playing = b->started = true;
        b->gap = 0;
    }
    if (b->playing) {
        b->level += (b->count - b->level) * frames / (1000 * PlaybackMillisecond);
        double rate = PlaybackBufferRate(b);
        // Go back to whole frames, which need no interpolation.
        bool settle = rate == 0 && b->phase > 0;
        if (settle) rate = 0.002;
        for (; done < frames && (rate != 0 || b->phase > 0) && b->count > 1; done++) {
            PlaybackFrame from = b->frames[b->head], to = b->frames[(b->head + 1) % PlaybackCapacity];
            out[done].left = from.left + (to.left - from.left) * b->phase;
            out[done].right = from.right + (to.right - from.right) * b->phase;
            b->phase += 1 + rate;
            uint32_t passed = b->phase;
            if (passed > b->count) passed = b->count;
            PlaybackBufferDrop(b, passed);
            b->phase -= passed;
            if (settle && passed == 2) b->phase = rate = 0;
        }
        if (rate == 0 && b->phase == 0) {
            uint32_t whole = frames - done < b->count ? frames - done : b->count;
            uint32_t first = whole < PlaybackCapacity - b->head ? whole : PlaybackCapacity - b->head;
            memcpy(out + done, b->frames + b->head, first * sizeof(PlaybackFrame));
            memcpy(out + done + first, b->frames, (whole - first) * sizeof(PlaybackFrame));
            PlaybackBufferDrop(b, whole);
            done += whole;
        }
        if (b->count < b->lowest) b->lowest = b->count;
        b->watched += frames;
        if (done < frames) {
            b->playing = false;
            b->broken = !b->ending;
            if (b->ending) {
                PlaybackBufferDrop(b, b->count);
                b->started = false; // what comes next is a new sound
            }
        } else if (b->watched >= PlaybackReview) {
            bool spare = b->lowest >= PlaybackSpare;
            PlaybackBufferSetTarget(b, spare ? b->target - PlaybackTargetStep : b->target);
        }
    }
    if (b->started && b->gap <= PlaybackTargetMax) b->gap += frames - done;
    os_unfair_lock_unlock(&b->lock);
    memset(out + done, 0, (frames - done) * sizeof(PlaybackFrame));
    return done;
}
