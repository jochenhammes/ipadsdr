/* Schmale Schnittstelle zum Empfänger von RADE V1 (rade_c) und zur Sprachausgabe FARGAN (Opus). */

#ifndef CRADE_H
#define CRADE_H

enum {
    CRADE_MODEM_RATE = 8000,
    CRADE_SPEECH_RATE = 16000,
    CRADE_SPEECH_FRAME = 160,       /* 10 ms */
    CRADE_FEATURES = 36             /* je Sprachrahmen */
};

typedef struct crade_receiver crade_receiver;

/* NULL, wenn der Speicher nicht reicht. */
crade_receiver *crade_receiver_open(void);
void crade_receiver_close(crade_receiver *r);

/* So viele I/Q-Paare braucht der nächste Aufruf; die Zahl schwankt. */
int crade_receiver_needed(const crade_receiver *r);
int crade_receiver_needed_max(const crade_receiver *r);
int crade_receiver_features_max(const crade_receiver *r);

/* iq: abwechselnd I und Q. Gibt die Zahl der Werte in `features` zurück, 0 ohne Gleichlauf.
   `ended` meldet das Ende einer Sendung. */
int crade_receiver_process(crade_receiver *r, const float *iq, float *features, int *ended);

int crade_receiver_is_synced(const crade_receiver *r);
/* Beides nur bei Gleichlauf gültig. */
float crade_receiver_offset(const crade_receiver *r);
float crade_receiver_snr(const crade_receiver *r);

typedef struct crade_speech crade_speech;

crade_speech *crade_speech_open(void);
void crade_speech_close(crade_speech *s);
/* Vergisst das Gesprochene, vor jeder neuen Sendung. */
void crade_speech_reset(crade_speech *s);
/* Aus CRADE_FEATURES Werten werden CRADE_SPEECH_FRAME Abtastwerte in ±1. */
void crade_speech_frame(crade_speech *s, const float *features, float *pcm);

#endif
