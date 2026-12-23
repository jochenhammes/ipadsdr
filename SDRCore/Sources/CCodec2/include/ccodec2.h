/* Der Teil von codec2.h, den die App braucht. Eigene Datei: Das Original verlangt erzeugte Dateien im Suchpfad. */

#ifndef CCODEC2_H
#define CCODEC2_H

struct CODEC2;

enum { CCODEC2_3200 = 0, CCODEC2_1600 = 2 };

struct CODEC2 *codec2_create(int mode);
void codec2_destroy(struct CODEC2 *codec2_state);
void codec2_encode(struct CODEC2 *codec2_state, unsigned char bytes[], short speech_in[]);
void codec2_decode(struct CODEC2 *codec2_state, short speech_out[], const unsigned char bytes[]);
int codec2_samples_per_frame(struct CODEC2 *codec2_state);

#endif
