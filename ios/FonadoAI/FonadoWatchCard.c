#include "FonadoWatchCard.h"
#include <linphone/core.h>
#include <mediastreamer2/mssndcard.h>
#include <mediastreamer2/msticker.h>
#include <os/lock.h>
#include <string.h>

// The app serializes call state. Only these two bounded sample FIFOs are
// shared between the app transport and the SDK's media ticker. Neither filter
// opens the iPhone's microphone, speaker, network or filesystem.
enum { sampleRate = 16000, fifoSize = sampleRate * 180 / 1000 };

typedef struct {
    int16_t pcm[fifoSize];
    size_t first, length;
    MSFilter *owner;
    bool running, muted;
} Pipeline;

static os_unfair_lock audioLock = OS_UNFAIR_LOCK_INIT;
static Pipeline uplink, downlink;
static bool active;

static void appendPCM(Pipeline *p, const void *input, size_t count) {
    const unsigned char *src = input;
    if (count > fifoSize) {
        src += (count - fifoSize) * sizeof(int16_t);
        count = fifoSize;
    }
    const size_t tail = (p->first + p->length) % fifoSize;
    const size_t first = count < fifoSize - tail ? count : fifoSize - tail;
    memcpy(p->pcm + tail, src, first * sizeof(int16_t));
    memcpy(p->pcm, src + first * sizeof(int16_t), (count - first) * sizeof(int16_t));
    p->length += count;
    if (p->length > fifoSize) {
        // Drop the oldest samples rather than replaying a growing delay.
        p->first = (tail + count) % fifoSize;
        p->length = fifoSize;
    }
}

static size_t takePCM(Pipeline *p, void *output, size_t capacity) {
    const size_t count = capacity < p->length ? capacity : p->length;
    const size_t first = count < fifoSize - p->first ? count : fifoSize - p->first;
    memcpy(output, p->pcm + p->first, first * sizeof(int16_t));
    memcpy((unsigned char *)output + first * sizeof(int16_t), p->pcm, (count - first) * sizeof(int16_t));
    p->first = (p->first + count) % fifoSize;
    p->length -= count;
    return count;
}

static void reset(bool enabled) {
    os_unfair_lock_lock(&audioLock);
    active = enabled;
    memset(&uplink, 0, sizeof(uplink));
    memset(&downlink, 0, sizeof(downlink));
    os_unfair_lock_unlock(&audioLock);
}

void fonado_watch_start(void) { reset(true); }
void fonado_watch_stop(void) { reset(false); }

bool fonado_watch_ready(void) {
    os_unfair_lock_lock(&audioLock);
    bool ready = active && uplink.running && downlink.running;
    os_unfair_lock_unlock(&audioLock);
    return ready;
}

void fonado_watch_write(const int16_t *samples, size_t count) {
    if (!samples || !count || count > SIZE_MAX / sizeof(int16_t)) return;
    os_unfair_lock_lock(&audioLock);
    if (active && uplink.running && !uplink.muted) appendPCM(&uplink, samples, count);
    os_unfair_lock_unlock(&audioLock);
}

size_t fonado_watch_read(int16_t *samples, size_t capacity) {
    if (!samples || !capacity) return 0;
    os_unfair_lock_lock(&audioLock);
    size_t read = active && downlink.running && !downlink.muted ? takePCM(&downlink, samples, capacity) : 0;
    os_unfair_lock_unlock(&audioLock);
    return read;
}

// Bind a filter instance only once, at creation. A late tick or postprocess
// from a previous call cannot access buffers belonging to a later call.
static Pipeline *direction(MSFilter *f) { return f->desc->ninputs ? &downlink : &uplink; }

static void bindFilter(MSFilter *f) {
    Pipeline *p = direction(f);
    os_unfair_lock_lock(&audioLock);
    if (active && !p->owner) p->owner = f;
    os_unfair_lock_unlock(&audioLock);
}

static void suspendFilter(MSFilter *f) {
    Pipeline *p = direction(f);
    os_unfair_lock_lock(&audioLock);
    if (p->owner == f) {
        p->running = false;
        p->length = 0;
        memset(p->pcm, 0, sizeof(p->pcm));
    }
    os_unfair_lock_unlock(&audioLock);
}

static void releaseFilter(MSFilter *f) {
    Pipeline *p = direction(f);
    os_unfair_lock_lock(&audioLock);
    if (p->owner == f) memset(p, 0, sizeof(*p));
    os_unfair_lock_unlock(&audioLock);
}

static void capture(MSFilter *f) {
    // The SDK drives timing even when no Watch microphone frame has arrived.
    if (!f->outputs[0] || f->ticker->interval <= 0 || f->ticker->interval > 100) return;
    const size_t count = (size_t)f->ticker->interval * (sampleRate / 1000);
    mblk_t *block = allocb(count * sizeof(int16_t), 0);
    if (!block) return;
    size_t copied = 0;
    if (os_unfair_lock_trylock(&audioLock)) {
        if (active && uplink.owner == f) {
            uplink.running = true;
            if (!uplink.muted) copied = takePCM(&uplink, block->b_wptr, count);
        }
        os_unfair_lock_unlock(&audioLock);
    }
    memset(block->b_wptr + copied * sizeof(int16_t), 0, (count - copied) * sizeof(int16_t));
    block->b_wptr += count * sizeof(int16_t);
    mblk_set_timestamp_info(block, (uint32_t)(f->ticker->time * (sampleRate / 1000)));
    ms_queue_put(f->outputs[0], block);
}

static void playout(MSFilter *f) {
    if (!f->inputs[0]) return;
    // A silent peer may not send packets. The sink is a pump so that an
    // actual tick with a connected input can also confirm the route.
    if (os_unfair_lock_trylock(&audioLock)) {
        if (active && downlink.owner == f) downlink.running = true;
        os_unfair_lock_unlock(&audioLock);
    }
    mblk_t *block;
    while ((block = ms_queue_get(f->inputs[0])) != NULL) {
        if (os_unfair_lock_trylock(&audioLock)) {
            if (active && downlink.owner == f && !downlink.muted) {
                for (mblk_t *part = block; part; part = part->b_cont) {
                    size_t size = (size_t)(part->b_wptr - part->b_rptr);
                    if (size && size % sizeof(int16_t) == 0)
                        appendPCM(&downlink, part->b_rptr, size / sizeof(int16_t));
                }
            }
            os_unfair_lock_unlock(&audioLock);
        }
        freemsg(block);
    }
}

static int mute(MSFilter *f, void *arg) {
    Pipeline *p = direction(f);
    os_unfair_lock_lock(&audioLock);
    if (p->owner == f) {
        p->muted = *(const int *)arg != 0;
        if (p->muted) p->length = 0;
    }
    os_unfair_lock_unlock(&audioLock);
    return 0;
}

// A fixed hardware format lets mediastreamer2 insert its codec resamplers.
static int getRate(MSFilter *f, void *arg) { (void)f; *(int *)arg = sampleRate; return 0; }
static int setRate(MSFilter *f, void *arg) { (void)f; return *(int *)arg == sampleRate ? 0 : -1; }
static int getChannels(MSFilter *f, void *arg) { (void)f; *(int *)arg = 1; return 0; }
static int setChannels(MSFilter *f, void *arg) { (void)f; return *(int *)arg == 1 ? 0 : -1; }
static MSFilterMethod methods[] = {
    {MS_FILTER_GET_SAMPLE_RATE, getRate}, {MS_FILTER_SET_SAMPLE_RATE, setRate},
    {MS_FILTER_GET_NCHANNELS, getChannels}, {MS_FILTER_SET_NCHANNELS, setChannels},
    {MS_AUDIO_CAPTURE_MUTE, mute}, {MS_AUDIO_PLAYBACK_MUTE, mute}, {0, NULL}
};

static MSFilterDesc source = {
    .id = MS_FILTER_PLUGIN_ID, .name = "FonadoWatchInput", .text = "Fonado Watch microphone",
    .category = MS_FILTER_OTHER, .noutputs = 1, .flags = MS_FILTER_IS_PUMP, .methods = methods,
    .init = bindFilter, .process = capture, .postprocess = suspendFilter, .uninit = releaseFilter
};

static MSFilterDesc sink = {
    .id = MS_FILTER_PLUGIN_ID, .name = "FonadoWatchOutput", .text = "Fonado Watch speaker",
    .category = MS_FILTER_OTHER, .ninputs = 1, .flags = MS_FILTER_IS_PUMP, .methods = methods,
    .init = bindFilter, .process = playout, .postprocess = suspendFilter, .uninit = releaseFilter
};

static MSFilter *reader(MSSndCard *card) {
    return ms_factory_create_filter_from_desc(ms_snd_card_get_factory(card), &source);
}

static MSFilter *writer(MSSndCard *card) {
    return ms_factory_create_filter_from_desc(ms_snd_card_get_factory(card), &sink);
}

static void detect(MSSndCardManager *manager);
static MSSndCardDesc driver = {
    .driver_type = "FonadoWatch", .detect = detect, .create_reader = reader, .create_writer = writer
};

static void detect(MSSndCardManager *manager) {
    MSSndCard *card = ms_snd_card_new_with_name(&driver, "Fonado Watch");
    if (!card) return;
    card->device_type = MS_SND_CARD_DEVICE_TYPE_HEADSET;
    card->preferred_sample_rate = sampleRate;
    card->capabilities = MS_SND_CARD_CAP_CAPTURE | MS_SND_CARD_CAP_PLAYBACK | MS_SND_CARD_CAP_BUILTIN_ECHO_CANCELLER;
    ms_snd_card_manager_add_card(manager, card); // Appends and takes the card's reference.
}

bool fonado_watch_register(void *linphoneCore) {
    if (!linphoneCore) return false;
    MSFactory *factory = linphone_core_get_ms_factory((LinphoneCore *)linphoneCore);
    MSSndCardManager *manager = factory ? ms_factory_get_snd_card_manager(factory) : NULL;
    if (!manager) return false;
    ms_snd_card_manager_register_desc(manager, &driver);
    return ms_snd_card_manager_get_card_by_type(manager, MS_SND_CARD_DEVICE_TYPE_HEADSET, driver.driver_type) != NULL;
}
