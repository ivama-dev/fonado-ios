#import <Foundation/Foundation.h>
#include "FonadoWatchCard.h"
#include <linphone/core.h>
#include <linphone/core_utils.h>
#include <mediastreamer2/mssndcard.h>
#include <mediastreamer2/msticker.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <math.h>

#define CHECK(v)                                                                                             \
    do {                                                                                                     \
        if (!(v)) {                                                                                          \
            fprintf(stderr, "CHECK FAILED: %s (%d)\n", #v, __LINE__);                                        \
            return 2;                                                                                        \
        }                                                                                                    \
    } while (0)
static const char *cardID(const LinphoneAudioDevice *a) {
    return a ? linphone_audio_device_get_id(a) : "(none)";
}
static void fake(MSSndCardManager *m);
static MSFilter *dummyReader(MSSndCard *c) {
    return ms_factory_create_filter(ms_snd_card_get_factory(c), MS_VOID_SOURCE_ID);
}
static MSFilter *dummyWriter(MSSndCard *c) {
    return ms_factory_create_filter(ms_snd_card_get_factory(c), MS_VOID_SINK_ID);
}
static MSSndCardDesc fakeDriver = {
    .driver_type = "NoHardware", .detect = fake, .create_reader = dummyReader, .create_writer = dummyWriter};
static void fake(MSSndCardManager *m) {
    MSSndCard *d = ms_snd_card_new_with_name(&fakeDriver, "Silent");
    d->capabilities = MS_SND_CARD_CAP_CAPTURE | MS_SND_CARD_CAP_PLAYBACK;
    d->device_type = MS_SND_CARD_DEVICE_TYPE_EARPIECE;
    d->preferred_sample_rate = 16000;
    ms_snd_card_manager_add_card(m, d);
}

static int peer(LinphoneCore **dst, bool receiver) {
    LinphoneFactory *f = linphone_factory_get();
    LinphoneConfig *cfg = linphone_factory_create_config_from_string(
        f,
        "[sip]\nstore_auth_info=0\nsip_port=-1\nsip_tcp_port=0\nsip_tls_port=0\nbind_address=127.0.0.1\nauto_"
        "net_state_mon=0\nuse_ipv6=0\n[rtp]\nport=-1\naudio_rtp_port=-1\nipv4_sdp_address=127.0.0.1\nbind_"
        "address=127.0.0.1\n[storage]\nuri=null\ncall_logs_db_uri=null\n[sound]\nuse_native_ringing=0\n");
    LinphoneCore *lc = linphone_factory_create_core_with_config_3(f, cfg, NULL);
    CHECK(lc);
    linphone_core_set_auto_iterate_enabled(lc, false);
    linphone_core_enable_callkit(lc, receiver);
    linphone_core_set_network_reachable(lc, false);
    linphone_core_enable_ipv6(lc, false);
    linphone_core_enable_video_capture(lc, false);
    linphone_core_enable_video_display(lc, false);
    linphone_core_enable_echo_cancellation(lc, false);
    linphone_core_set_audio_port(lc, -1);
    linphone_core_set_guess_hostname(lc, false);
    linphone_core_set_primary_contact(lc, receiver ? "sip:watch@127.0.0.1" : "sip:caller@127.0.0.1");
    CHECK(linphone_core_start(lc) == 0);
    CHECK(!linphone_core_get_account_list(lc));
    linphone_core_enable_native_ringing(lc, false);
    linphone_core_set_ring(lc, NULL);
    linphone_core_set_ringback(lc, NULL);
    linphone_core_set_media_encryption(lc, LinphoneMediaEncryptionSRTP);
    linphone_core_set_media_encryption_mandatory(lc, true);
    MSSndCardManager *mgr = ms_factory_get_snd_card_manager(linphone_core_get_ms_factory(lc));
    for (int k = 0; mgr->descs && k < 32; k++)
        ms_snd_card_manager_unregister_desc(mgr, mgr->descs->data);
    CHECK(!mgr->descs);
    ms_snd_card_manager_register_desc(mgr, &fakeDriver);
    linphone_core_reload_sound_devices(lc);
    bctbx_list_t *list = linphone_core_get_extended_audio_devices(lc);
    CHECK(list && !list->next);
    LinphoneAudioDevice *silent = list->data;
    CHECK(!strcmp(linphone_audio_device_get_driver_name(silent), "NoHardware"));
    linphone_core_set_default_input_audio_device(lc, silent);
    linphone_core_set_default_output_audio_device(lc, silent);
    CHECK(!strcmp(cardID(silent), cardID(linphone_core_get_default_input_audio_device(lc))));
    CHECK(!strcmp(cardID(silent), cardID(linphone_core_get_default_output_audio_device(lc))));
    bctbx_list_free_with_data(list, (bctbx_list_free_func)linphone_audio_device_unref);
    if (!receiver) {
        linphone_core_set_use_files(lc, true);
        const char *source = [[[NSBundle mainBundle] pathForResource:@"Tone"
                                                              ofType:@"wav"] fileSystemRepresentation];
        CHECK(source);
        linphone_core_set_play_file(lc, source);
        linphone_core_set_record_file(
            lc, [[NSTemporaryDirectory() stringByAppendingPathComponent:@"SynthOnly.wav"]
                    fileSystemRepresentation]);
    }
    linphone_core_set_network_reachable(lc, true);
    *dst = lc;
    return 0;
}
static void step(LinphoneCore *a, LinphoneCore *b) {
    linphone_core_iterate(a);
    linphone_core_iterate(b);
    usleep(10000);
}
int main(void) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        puts("TEST Start");
        LinphoneCore *a, *b;
        CHECK(!peer(&a, false));
        CHECK(!peer(&b, true));
        puts("TEST Both cores started without accounts, physical sound drivers removed");
        for (int i = 0; i < 20; i++)
            step(a, b);
        LinphoneTransports *t = linphone_core_get_transports_used(b);
        int port = linphone_transports_get_udp_port(t);
        CHECK(port > 0 && port <= 65535);
        char uri[80];
        snprintf(uri, sizeof(uri), "sip:watch@127.0.0.1:%d;transport=udp", port);
        LinphoneAddress *addr = linphone_address_new(uri);
        LinphoneCallParams *out = linphone_core_create_call_params(a, NULL);
        linphone_call_params_enable_video(out, false);
        linphone_call_params_enable_audio(out, true);
        LinphoneCall *calling = linphone_core_invite_address_with_params(a, addr, out);
        CHECK(calling);
        linphone_call_ref(calling);
        LinphoneCall *called = NULL;
        for (int i = 0; i < 400 && !called; i++) {
            step(a, b);
            const bctbx_list_t *l = linphone_core_get_calls(b);
            if (l && linphone_call_get_state(l->data) == LinphoneCallStateIncomingReceived)
                called = linphone_call_ref(l->data);
        }
        CHECK(called);
        CHECK(!strcmp(linphone_address_get_domain(linphone_call_get_remote_address(called)), "127.0.0.1"));
        puts("TEST PASS: synthetic incoming call 127.0.0.1 with mandatory SRTP");
        CHECK(fonado_watch_register(b));
        linphone_core_reload_sound_devices(b);
        bctbx_list_t *list = linphone_core_get_extended_audio_devices(b);
        LinphoneAudioDevice *watch = NULL;
        for (bctbx_list_t *i = list; i; i = i->next) {
            const char *driver = linphone_audio_device_get_driver_name(i->data);
            CHECK(!strcmp(driver, "NoHardware") || !strcmp(driver, "FonadoWatch"));
            if (!strcmp(driver, "FonadoWatch"))
                watch = i->data;
        }
        CHECK(watch);
        LinphoneCallParams *in = linphone_core_create_call_params(b, called);
        linphone_call_params_enable_video(in, false);
        linphone_call_params_enable_audio(in, true);
        linphone_call_params_set_input_audio_device(in, watch);
        linphone_call_params_set_output_audio_device(in, watch);
        fonado_watch_start();
        linphone_core_enable_mic(b, false);
        linphone_call_set_input_audio_device(called, watch);
        linphone_call_set_output_audio_device(called, watch);
        printf("TEST before accept: %s %s\n", cardID(linphone_call_get_input_audio_device(called)),
               cardID(linphone_call_get_output_audio_device(called)));
        CHECK(!strcmp(cardID(watch), cardID(linphone_call_get_input_audio_device(called))));
        CHECK(!strcmp(cardID(watch), cardID(linphone_call_get_output_audio_device(called))));
        CHECK(!linphone_call_accept_with_params(called, in));
        linphone_core_activate_audio_session(b, true);
        for (int i = 0; i < 400 && (linphone_call_get_state(called) != LinphoneCallStateStreamsRunning ||
                                    !fonado_watch_ready());
             i++)
            step(a, b);
        printf("TEST state=%d, ready=%d, input=%s output=%s\n", linphone_call_get_state(called),
               fonado_watch_ready(), cardID(linphone_call_get_input_audio_device(called)),
               cardID(linphone_call_get_output_audio_device(called)));
        CHECK(linphone_call_get_state(called) == LinphoneCallStateStreamsRunning);
        CHECK(fonado_watch_ready());
        CHECK(!strcmp(cardID(watch), cardID(linphone_call_get_input_audio_device(called))));
        CHECK(!strcmp(cardID(watch), cardID(linphone_call_get_output_audio_device(called))));
        CHECK(linphone_call_params_get_media_encryption(linphone_call_get_current_params(called)) ==
              LinphoneMediaEncryptionSRTP);
        puts("TEST PASS: accepted call reached StreamsRunning with both Watch filters and SRTP");
        linphone_core_enable_mic(b, true);
        int16_t send[160], recv[960];
        int max = 0;
        for (int i = 0; i < 160; i++)
            send[i] = 9000 * sin(2 * M_PI * 800 * i / 16000.);
        for (int i = 0; i < 130; i++) {
            step(a, b);
            fonado_watch_write(send, 160);
            size_t n = fonado_watch_read(recv, 960);
            for (size_t j = 0; j < n; j++)
                if (abs(recv[j]) > max)
                    max = abs(recv[j]);
        }
        printf("TEST remote test tone peak=%d\n", max);
        linphone_call_terminate(called);
        for (int i = 0; i < 100 && linphone_call_get_state(calling) != LinphoneCallStateReleased; i++)
            step(a, b);
        linphone_core_activate_audio_session(b, false);
        fonado_watch_stop();
        CHECK(!fonado_watch_ready());
        CHECK(max > 500);
        NSData *rec = [NSData
            dataWithContentsOfFile:[NSTemporaryDirectory() stringByAppendingPathComponent:@"SynthOnly.wav"]];
        CHECK(rec && rec.length > 1024);
        int16_t *samples = (int16_t *)rec.bytes;
        max = 0;
        for (size_t i = 256; i < rec.length / 2; i++)
            if (abs(samples[i]) > max)
                max = abs(samples[i]);
        printf("TEST local test tone peak=%d\n", max);
        CHECK(max > 500);
        puts("TEST PASS: synthetic tones arrived in both directions, filters stopped");
        CHECK(!strcmp("NoHardware", linphone_audio_device_get_driver_name(
                                        linphone_core_get_default_input_audio_device(b))));
        CHECK(!strcmp("NoHardware", linphone_audio_device_get_driver_name(
                                        linphone_core_get_default_output_audio_device(b))));
        puts("TEST PASS: original defaults retained after hangup");
        linphone_core_stop(a);
        linphone_core_stop(b);
        linphone_core_unref(a);
        linphone_core_unref(b);
    }
    return 0;
}
