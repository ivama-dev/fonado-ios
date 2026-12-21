#ifndef FONADO_WATCH_CARD_H
#define FONADO_WATCH_CARD_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Call on the core's queue, before refreshing the SDK's extended device list.
// The caller selects the card only on the accepted call, never as the default.
bool fonado_watch_register(void *linphoneCore);

// One call at a time. Start before creating the media graph. Stop even on errors.
void fonado_watch_start(void);
void fonado_watch_stop(void);
bool fonado_watch_ready(void);

// Signed 16-bit mono PCM, 16 kHz. Count and capacity are samples, not bytes.
// Call only after validating the Watch session and current call identifier.
void fonado_watch_write(const int16_t *samples, size_t count); // Watch -> remote
size_t fonado_watch_read(int16_t *samples, size_t capacity);   // remote -> Watch

#endif
