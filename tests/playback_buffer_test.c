#include "../ScorpiViewer/PlaybackBuffer.h"

#include <assert.h>
#include <stdio.h>

enum { Packet = 10 * PlaybackMillisecond, Render = 512 };

static PlaybackBuffer buffer = {.lock = OS_UNFAIR_LOCK_INIT};
static uint32_t sent;
static double made, played; // frames not yet sent or played
static uint32_t reads, corrected;

static void feed(uint32_t frames) {
    PlaybackFrame pcm[Packet];
    while (frames) {
        uint32_t n = frames < Packet ? frames : Packet;
        for (uint32_t i = 0; i < n; i++, sent++)
            pcm[i] = (PlaybackFrame){sent % 30000, -(int)(sent % 30000)};
        PlaybackBufferWrite(&buffer, pcm, n);
        frames -= n;
    }
}

// Runs `ms` of real time. The VM's clock is off by `drift`, and nothing arrives
// for the first `stall` ms of every second. Returns how often sound ran out.
static unsigned run(uint32_t ms, double drift, uint32_t stall) {
    unsigned dry = 0;
    for (uint32_t t = 0; t < ms; t++) {
        made += PlaybackMillisecond * (1 + drift);
        if (t % 1000 >= stall && made >= Packet) {
            uint32_t n = (uint32_t)(made / Packet) * Packet;
            feed(n);
            made -= n;
        }
        for (played += PlaybackMillisecond; played >= Render; played -= Render) {
            PlaybackFrame out[Render];
            bool was = buffer.playing;
            uint32_t n = PlaybackBufferRead(&buffer, out, Render);
            dry += was && n < Render;
            reads++;
            corrected += buffer.phase > 0 || buffer.correction;
            for (uint32_t i = 0; i < n; i++) assert(out[i].right == -out[i].left);
            for (uint32_t i = 1; i < n; i++) {
                int step = out[i].left - out[i - 1].left;
                assert((step >= 0 && step <= 2) || step < -14000 || out[i].left < 30 || out[i - 1].left > 29970);
            }
            for (uint32_t i = n; i < Render; i++) assert(!out[i].left && !out[i].right);
        }
        assert(buffer.count <= PlaybackCapacity);
    }
    return dry;
}

static void reset(void) { buffer.target = 0; PlaybackBufferReset(&buffer); sent = 0; made = played = 0; }

int main(void) {
    // Without drift the samples pass through unchanged.
    reset();
    feed(PlaybackTargetMin - Render);
    for (uint32_t i = 0, next = 0; i < 1000; i++) {
        PlaybackFrame out[Render];
        feed(Render);
        assert(PlaybackBufferRead(&buffer, out, Render) == Render);
        for (uint32_t j = 0; j < Render; j++, next++) assert(out[j].left == (int)(next % 30000));
    }

    // Every frame of a sound is played, also of one shorter than the reserve and
    // when sound piled up before the speakers were open. Its end is no dropout.
    uint32_t lengths[] = {5, 30, 110, 1000};
    for (unsigned i = 0; i < 4; i++) {
        reset();
        uint32_t heard = 0, length = lengths[i] * PlaybackMillisecond, piled = length < 5280 ? length : 5280;
        feed(piled);
        for (uint32_t t = 0; !PlaybackBufferEnded(&buffer); t++) {
            assert(t < 1000);
            if (sent < length) feed(length - sent < Render ? length - sent : Render);
            if (sent == length) PlaybackBufferFinish(&buffer);
            PlaybackFrame out[Render];
            heard += PlaybackBufferRead(&buffer, out, Render);
        }
        assert(heard <= length && heard >= length - length / 200 - 2); // 0.5% faster at most
        assert(buffer.target == PlaybackTargetMin && !buffer.started && !buffer.count);
    }

    // The stream closes too late: still not a dropout.
    reset();
    run(1000, 0, 0);
    for (int i = 0; i < 20; i++) PlaybackBufferRead(&buffer, (PlaybackFrame[Render]){0}, Render);
    PlaybackBufferFinish(&buffer);
    for (int i = 0; i < 3; i++) PlaybackBufferRead(&buffer, (PlaybackFrame[Render]){0}, Render);
    assert(PlaybackBufferEnded(&buffer) && buffer.target == PlaybackTargetMin);

    // Ten minutes with clocks 0.05% apart: no gap, and the delay stays put.
    for (int sign = -1; sign <= 1; sign += 2) {
        reset();
        corrected = reads = 0;
        assert(run(600000, sign * 0.0005, 0) == 0);
        assert(corrected < reads / 5); // samples mostly pass through unchanged
        assert(buffer.level > PlaybackTargetMin - 40 * PlaybackMillisecond &&
               buffer.level < PlaybackTargetMin + 40 * PlaybackMillisecond);
    }

    // Short stalls are hidden. Longer ones make the reserve grow until they are.
    reset();
    run(5000, 0, 0);
    assert(run(20000, 0, 30) == 0 && buffer.target == PlaybackTargetMin);
    unsigned dry = run(60000, 0, 120);
    assert(dry > 0 && dry < 10);
    assert(run(300000, 0, 120) == 0);
    uint32_t grown = buffer.target;
    assert(grown > PlaybackTargetMin && grown <= PlaybackTargetMax);
    PlaybackBufferReset(&buffer);
    assert(buffer.target == grown && buffer.count == 0);

    // Once nothing uses the extra reserve, it shrinks again without a gap.
    run(1000, 0, 0);
    assert(run(600000, 0, 0) == 0);
    assert(buffer.target == PlaybackTargetMin);
    assert(buffer.level < PlaybackTargetMin + 40 * PlaybackMillisecond);

    // After a gap that no reserve can hide, sound is on time again at once.
    reset();
    run(5000, 0, 0);
    assert(run(1000, 0, 400) == 1);
    assert(buffer.target == PlaybackTargetMin && buffer.count <= PlaybackTargetMin + PlaybackExcessBroken);
    assert(run(20000, 0, 0) == 0 && buffer.level < PlaybackTargetMin + PlaybackSlack);

    // Far too much at once is skipped, not played late.
    feed(500 * PlaybackMillisecond);
    assert(buffer.count <= PlaybackTargetMin + PlaybackExcess);
    puts("playback buffer: ok");
    return 0;
}
