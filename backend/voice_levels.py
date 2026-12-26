"""One loudness for every built-in voice.

The voices come out of their models up to 20 dB apart. Each gets one fixed gain that
brings it to TARGET_LUFS, so nothing moves during a read: no compression, no pumping.
A voice with no entry here (a clone follows its own recording) is left as it is.

The numbers are each voice's integrated loudness (ITU-R BS.1770, what the model
returns at speed 1.0, Pocket after `trim_padding`), averaged over three texts in its
language; Pocket's catalog voices all read English. Texts differ by under 2 dB
(Pocket's marius: 5). Measure again if a model or its voices file changes, or a
voice is added (`test_every_pocket_catalog_voice_has_a_level`).
"""
from __future__ import annotations

from typing import Optional

import numpy as np

# Low on purpose: several voices have peaks 23 dB above their loudness, and at -24
# even those stay under full scale without being touched.
TARGET_LUFS = -24.0

# Only for a line that peaks higher than any that was measured: samples above KNEE
# are bent smoothly toward CEILING instead of being cut off flat.
KNEE = 0.89      # -1 dBFS
CEILING = 0.99

KOKORO = {
    "af_alloy": -22.9, "af_aoede": -18.0, "af_bella": -20.8, "af_heart": -22.1,
    "af_jessica": -22.1, "af_kore": -18.5, "af_nicole": -21.4, "af_nova": -27.4,
    "af_river": -21.6, "af_sarah": -20.6, "af_sky": -24.3, "am_adam": -18.3,
    "am_echo": -23.0, "am_eric": -21.6, "am_fenrir": -19.1, "am_liam": -21.7,
    "am_michael": -23.7, "am_onyx": -24.2, "am_puck": -19.2, "am_santa": -22.5,
    "bf_alice": -20.7, "bf_emma": -20.1, "bf_isabella": -18.0, "bf_lily": -21.5,
    "bm_daniel": -21.4, "bm_fable": -22.8, "bm_george": -21.6, "bm_lewis": -23.4,
    "ef_dora": -23.2, "em_alex": -22.7, "em_santa": -22.3, "ff_siwis": -19.4,
    "hf_alpha": -16.7, "hf_beta": -18.2, "hm_omega": -17.5, "hm_psi": -19.1,
    "if_sara": -14.8, "im_nicola": -19.9, "jf_alpha": -19.8, "jf_gongitsune": -20.6,
    "jf_nezumi": -20.0, "jf_tebukuro": -20.5, "jm_kumo": -20.4, "pf_dora": -23.2,
    "pm_alex": -22.8, "pm_santa": -22.6, "zf_xiaobei": -20.1, "zf_xiaoni": -17.9,
    "zf_xiaoxiao": -16.6, "zf_xiaoyi": -19.1, "zm_yunjian": -20.6, "zm_yunxi": -21.9,
    "zm_yunxia": -20.2, "zm_yunyang": -23.7,
}
POCKET = {
    "alba": -18.2, "anna": -18.5, "azelma": -18.9, "bill_boerst": -27.2,
    "caro_davy": -24.9, "charles": -21.5, "cosette": -28.4, "eponine": -19.8,
    "estelle": -20.2, "eve": -20.9, "fantine": -19.9, "george": -19.8,
    "giovanni": -27.3, "jane": -20.3, "javert": -24.3, "jean": -17.8,
    "juergen": -29.6, "lola": -18.9, "marius": -28.0, "mary": -18.3,
    "michael": -21.4, "paul": -18.8, "peter_yearsley": -30.4, "rafael": -27.8,
    "stuart_bell": -34.3, "vera": -19.2,
}


def level(samples: np.ndarray, loudness: Optional[float]) -> np.ndarray:
    """`samples` of a voice that measures `loudness` LUFS, brought to TARGET_LUFS.
    `loudness` None (a voice never measured) returns them untouched."""
    if loudness is None:
        return samples
    out = samples * np.float32(10 ** ((TARGET_LUFS - loudness) / 20))
    over = np.abs(out) > KNEE
    if over.any():
        room = CEILING - KNEE
        out[over] = np.sign(out[over]) * (KNEE + room * np.tanh((np.abs(out[over]) - KNEE) / room))
    return out
