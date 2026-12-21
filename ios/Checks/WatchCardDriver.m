#import <Foundation/Foundation.h>
#include "FonadoWatchCard.h"
#include <linphone/core.h>
#include <mediastreamer2/mssndcard.h>
#include <mediastreamer2/msticker.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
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
int main(void) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        puts("TEST Start");
        LinphoneFactory *f = linphone_factory_get();
        LinphoneConfig *cfg = linphone_factory_create_config_from_string(
            f, "[sip]\nstore_auth_info=0\nsip_port=0\nsip_tcp_port=0\nsip_tls_port=0\n[storage]\nuri="
               "null\ncall_logs_db_uri=null\n[net]\nauto_net_state_mon=0\n");
        LinphoneCore *lc = linphone_factory_create_core_with_config_3(f, cfg, NULL);
        CHECK(lc);
        linphone_core_set_auto_iterate_enabled(lc, false);
        linphone_core_set_network_reachable(lc, false);
        CHECK(linphone_core_start(lc) == 0);
        CHECK(linphone_core_get_account_list(lc) == NULL);
        puts("TEST SDK started, no accounts");
        char *beforeIn = strdup(cardID(linphone_core_get_default_input_audio_device(lc)));
        char *beforeOut = strdup(cardID(linphone_core_get_default_output_audio_device(lc)));
        printf("TEST Before: %s / %s\n", beforeIn, beforeOut);
        CHECK(fonado_watch_register(lc));
        linphone_core_reload_sound_devices(lc);
        CHECK(fonado_watch_register(lc));
        linphone_core_reload_sound_devices(lc);
        bctbx_list_t *list = linphone_core_get_extended_audio_devices(lc);
        LinphoneAudioDevice *watch = NULL;
        int seen = 0;
        for (bctbx_list_t *i = list; i; i = i->next) {
            LinphoneAudioDevice *dev = i->data;
            const char *name = linphone_audio_device_get_device_name(dev);
            const char *driverName = linphone_audio_device_get_driver_name(dev);
            printf("TEST Device: %s | %s | %s\n", name, driverName, cardID(dev));
            if (strcmp(driverName, "FonadoWatch") == 0 && strcmp(name, "Fonado Watch") == 0) {
                watch = dev;
                seen++;
            }
        }
        CHECK(seen == 1 && watch);
        CHECK(linphone_audio_device_has_capability(watch, LinphoneAudioDeviceCapabilityRecord));
        CHECK(linphone_audio_device_has_capability(watch, LinphoneAudioDeviceCapabilityPlay));
        CHECK(!strcmp(beforeIn, cardID(linphone_core_get_default_input_audio_device(lc))));
        CHECK(!strcmp(beforeOut, cardID(linphone_core_get_default_output_audio_device(lc))));
        puts("TEST PASS: one Watch device, both capabilities, defaults unchanged");
        LinphoneCallParams *params = linphone_core_create_call_params(lc, NULL);
        CHECK(params);
        linphone_call_params_set_input_audio_device(params, watch);
        linphone_call_params_set_output_audio_device(params, watch);
        CHECK(!strcmp(cardID(watch), cardID(linphone_call_params_get_input_audio_device(params))));
        CHECK(!strcmp(cardID(watch), cardID(linphone_call_params_get_output_audio_device(params))));
        puts("TEST PASS: per-call duplex device roundtrip");
        MSSndCardManager *manager = ms_factory_get_snd_card_manager(linphone_core_get_ms_factory(lc));
        MSSndCard *card =
            ms_snd_card_manager_get_card_by_type(manager, MS_SND_CARD_DEVICE_TYPE_HEADSET, "FonadoWatch");
        CHECK(card);
        printf("TEST card ref_count = %d\n", card->ref_count);
        fonado_watch_start();
        MSFilter *mic = ms_snd_card_create_reader(card), *output = ms_snd_card_create_writer(card);
        CHECK(mic && output);
        CHECK(!ms_filter_link(mic, 0, output, 0));
        int rate = 0;
        CHECK(ms_filter_call_method(mic, MS_FILTER_GET_SAMPLE_RATE, &rate) == 0 && rate == 16000);
        MSTicker *ticker = ms_ticker_new();
        CHECK(ms_ticker_attach(ticker, mic) == 0);
        for (int i = 0; i < 100 && !fonado_watch_ready(); i++)
            usleep(10000);
        CHECK(fonado_watch_ready());
        int16_t packet[160];
        for (int i = 0; i < 160; i++)
            packet[i] = i + 1;
        fonado_watch_write(packet, 160);
        int16_t data[3200];
        size_t n = 0;
        for (int i = 0; i < 20 && n < 3200; i++) {
            n += fonado_watch_read(data + n, 3200 - n);
            usleep(10000);
        }
        int matched = 0;
        for (int i = 0; i + 160 <= n; i++)
            if (!memcmp(data + i, packet, sizeof(packet))) {
                matched++;
                break;
            }
        CHECK(matched);
        CHECK(ms_ticker_detach(ticker, mic) == 0);
        CHECK(!fonado_watch_ready());
        ms_ticker_destroy(ticker);
        ms_filter_unlink(mic, 0, output, 0);
        ms_filter_destroy(mic);
        ms_filter_destroy(output);
        fonado_watch_stop();
        puts("TEST PASS: real SDK ticker and bit-exact 16kHz mono software loopback");
        linphone_call_params_unref(params);
        bctbx_list_free_with_data(list, (bctbx_list_free_func)linphone_audio_device_unref);
        free(beforeIn);
        free(beforeOut);
        linphone_core_stop(lc);
        linphone_core_unref(lc);
        linphone_config_unref(cfg);
        puts("TEST PASS: shutdown");
    }
    return 0;
}
