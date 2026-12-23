# RADE V1 und FARGAN

| Ordner | Quelle | Lizenz |
|---|---|---|
| `rade/` | <https://github.com/freedv/rade_c>, Stand `9d7a950dd613`, nur der Empfänger für V1 | BSD 2, siehe `rade/LICENSE` |
| `opus/` | [Opus 1.6.1](https://opus-codec.org), nur FARGAN und das neuronale Netz | BSD 3, siehe `opus/COPYING` |

Zwei Abweichungen vom Original:

- `rade_dec_data.c` und `fargan_data.c` sind mit `unifdef -DDISABLE_DEBUG_FLOAT -UUSE_WEIGHTS_FILE` gekürzt. Es fehlen
  nur Gewichte zur Fehlersuche, die der übersetzte Code ohnehin nicht benutzt.
- In `nnet.c` steht `MAX_CONV_INPUTS_ALL` auf 2048, wie es der Build von `rade_c` macht.

Neu sind `include/crade.h`, `crade.c` und `opus/config.h`.
