#include "config.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "crade.h"
#include "rade_rx.h"
#include "arch.h"
#include "lpcnet.h"
#include "fargan.h"


_Static_assert(CRADE_SPEECH_FRAME == FARGAN_FRAME_SIZE, "Rahmenlänge von FARGAN");
_Static_assert(CRADE_FEATURES == NB_TOTAL_FEATURES, "Merkmale je Rahmen");
_Static_assert(CRADE_MODEM_RATE == RADE_FS, "Abtastrate des Modems");

/* Sonst in celt.c. */
void celt_fatal(const char *str, const char *file, int line)
{
    fprintf(stderr, "Opus: %s (%s:%d)\n", str, file, line);
    abort();
}

struct crade_receiver {
    rade_rx_state rx;
};

crade_receiver *crade_receiver_open(void)
{
    crade_receiver *r = calloc(1, sizeof(*r));
    if (r == NULL) return NULL;
    /* Wie rade_open(): Engpass 3, mit Hilfsdaten, mit Eingangsfilter. */
    if (rade_rx_init(&r->rx, NULL, 3, 1, 1) != 0) {
        free(r);
        return NULL;
    }
    r->rx.verbose = 0;
    return r;
}

void crade_receiver_close(crade_receiver *r) { free(r); }

int crade_receiver_needed(const crade_receiver *r) { return rade_rx_nin(&r->rx); }
int crade_receiver_needed_max(const crade_receiver *r) { return rade_rx_nin_max(&r->rx); }
int crade_receiver_features_max(const crade_receiver *r) { return rade_rx_n_features_out(&r->rx); }

int crade_receiver_process(crade_receiver *r, const float *iq, float *features, int *ended)
{
    float eoo[(RADE_NS - 1) * RADE_NC * 2];
    int flags = rade_rx_process(&r->rx, features, eoo, (const RADE_COMP *)iq);
    *ended = (flags & 2) != 0;
    return (flags & 1) ? rade_rx_n_features_out(&r->rx) : 0;
}

int crade_receiver_is_synced(const crade_receiver *r) { return rade_rx_sync(&r->rx); }
float crade_receiver_offset(const crade_receiver *r) { return rade_rx_freq_offset(&r->rx); }
float crade_receiver_snr(const crade_receiver *r) { return rade_rx_snrdB_3k_est(&r->rx); }

struct crade_speech {
    FARGANState st;
};

crade_speech *crade_speech_open(void)
{
    crade_speech *s = calloc(1, sizeof(*s));
    if (s != NULL) crade_speech_reset(s);
    return s;
}

void crade_speech_close(crade_speech *s) { free(s); }

void crade_speech_reset(crade_speech *s)
{
    /* FARGAN setzt an vorhandene Sprache an; hier ist das Stille. */
    float pcm[FARGAN_CONT_SAMPLES] = {0};
    float features[5 * NB_TOTAL_FEATURES] = {0};
    fargan_init(&s->st);
    fargan_cont(&s->st, pcm, features);
}

void crade_speech_frame(crade_speech *s, const float *features, float *pcm)
{
    fargan_synthesize(&s->st, pcm, features);
}
