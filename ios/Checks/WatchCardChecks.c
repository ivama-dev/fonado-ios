// Exercise the real card filters using only the SDK headers and a local
// one-block queue. This is not a test of iOS device selection or the network.
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../FonadoAI/FonadoWatchCard.c"

mblk_t *allocb(size_t size, int unused) {
    (void)unused;
    mblk_t *m = calloc(1, sizeof(*m) + size);
    assert(m);
    m->b_rptr = m->b_wptr = (unsigned char *)(m + 1);
    return m;
}
void freemsg(mblk_t *m) {
    if (m->b_cont) freemsg(m->b_cont);
    free(m);
}
void putq(queue_t *q, mblk_t *m) {
    assert(!q->_q_stopper.b_next);
    q->_q_stopper.b_next = m;
}
mblk_t *getq(queue_t *q) {
    mblk_t *m = q->_q_stopper.b_next;
    q->_q_stopper.b_next = NULL;
    return m;
}

static void checkTick(MSFilter *filter, const int16_t *expected, size_t count) {
    filter->desc->process(filter);
    mblk_t *m = ms_queue_get(filter->outputs[0]);
    assert(m && m->b_wptr - m->b_rptr == 320);
    if (count) assert(memcmp(m->b_rptr, expected, count * sizeof(int16_t)) == 0);
    for (size_t i = count * sizeof(int16_t); i < 320; i++) assert(m->b_rptr[i] == 0);
    freemsg(m);
}

static mblk_t *audio(const int16_t *samples, size_t n) {
    mblk_t *m = allocb(n * sizeof(int16_t), 0);
    memcpy(m->b_wptr, samples, n * sizeof(int16_t));
    m->b_wptr += n * sizeof(int16_t);
    return m;
}

int main(void) {
    MSTicker clock = {.interval = 10};
    MSQueue micQueue = {0}, speakerQueue = {0};
    MSQueue *outputs[] = {&micQueue}, *inputs[] = {&speakerQueue};
    MSFilter mic = {.desc = &source, .ticker = &clock, .outputs = outputs};
    MSFilter speaker = {.desc = &sink, .ticker = &clock, .inputs = inputs};
    int16_t sent[2 * fifoSize], received[2 * fifoSize];
    for (int i = 0; i < 2 * fifoSize; i++) sent[i] = i - fifoSize / 2;

    fonado_watch_start();
    assert(!fonado_watch_ready());
    source.init(&mic);
    sink.init(&speaker);
    checkTick(&mic, NULL, 0);
    assert(!fonado_watch_ready());
    sink.process(&speaker);
    assert(fonado_watch_ready());
    fonado_watch_write(sent, 190);
    checkTick(&mic, sent, 160);
    checkTick(&mic, sent + 160, 30);
    assert(fonado_watch_read(received, 100) == 0);

    mblk_t *msg = audio(sent, 400);
    msg->b_cont = audio(sent + 400, 80);
    ms_queue_put(&speakerQueue, msg);
    sink.process(&speaker);
    assert(fonado_watch_read(received, 150) == 150);
    assert(fonado_watch_read(received + 150, 500) == 330);
    assert(memcmp(received, sent, 480 * sizeof(int16_t)) == 0);
    puts("PASS: duplex PCM, split reads, underrun silence and silent-peer startup");

    fonado_watch_write(sent, 2 * fifoSize);
    checkTick(&mic, sent + fifoSize, 160);
    ms_queue_put(&speakerQueue, audio(sent, fifoSize - 1));
    sink.process(&speaker);
    ms_queue_put(&speakerQueue, audio(sent + fifoSize - 1, 53));
    sink.process(&speaker);
    assert(fonado_watch_read(received, 2 * fifoSize) == fifoSize);
    assert(memcmp(received, sent + 52, fifoSize * sizeof(int16_t)) == 0);
    int muted = 1;
    mute(&mic, &muted);
    fonado_watch_write(sent, 160);
    checkTick(&mic, NULL, 0);
    muted = 0;
    mute(&mic, &muted);
    checkTick(&mic, NULL, 0);
    puts("PASS: bounded latency, wrap, overflow and microphone mute");

    fonado_watch_write(sent, 160);
    ms_queue_put(&speakerQueue, audio(sent, 160));
    sink.process(&speaker);
    fonado_watch_stop();
    assert(!fonado_watch_ready() && !fonado_watch_read(received, 160));
    checkTick(&mic, NULL, 0);
    MSFilter mic2 = mic, speaker2 = speaker;
    fonado_watch_start();
    source.init(&mic2);
    sink.init(&speaker2);
    checkTick(&mic2, NULL, 0);
    sink.process(&speaker2);
    assert(fonado_watch_ready() && !fonado_watch_read(received, 160));
    fonado_watch_write(sent, 160);
    checkTick(&mic, NULL, 0);
    ms_queue_put(&speakerQueue, audio(sent, 160));
    sink.process(&speaker);
    assert(!fonado_watch_read(received, 160));
    source.uninit(&mic);
    sink.uninit(&speaker);
    assert(fonado_watch_ready());
    checkTick(&mic2, sent, 160);
    sink.postprocess(&speaker2);
    assert(!fonado_watch_ready());
    source.uninit(&mic2);
    sink.uninit(&speaker2);
    fonado_watch_stop();
    puts("PASS: termination, stale filter isolation and restart");
}
