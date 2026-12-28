"""One loudness for every built-in voice, as it is heard.

The voices come out of their models far apart. Each gets one fixed gain that brings
it to TARGET, and a limiter holds the few peaks that would then pass CEILING. A voice
with no entry here (a clone follows its own recording) is left as it is.

The numbers are ISO 532-1 time-varying loudness (N5, in phon) of what each model
returns at speed 1.0 (Pocket after `trim_padding`), with what a small speaker drops
(below 180 Hz) taken off, averaged over several texts: a Kokoro voice in its own
language, every Pocket catalog voice in English, the only model Yap loads for it. Not
LUFS: voices matched in LUFS still differed by several phon. Measure again with
`scripts/measure_voice_levels.py` if a model or its voices file changes, or a voice
is added (`test_every_pocket_catalog_voice_has_a_level`).
"""
from __future__ import annotations

from typing import Optional

import numpy as np

SAMPLE_RATE = 24000

# In phon, with full scale taken as 88 dB SPL. About -20 LUFS, level with what speech
# apps play.
TARGET = 81.5

# The app's time-pitch unit plays a shifted voice quieter than an unshifted one.
# (semitones, dB given back), measured over Yap's voices at 1.25x.
PITCH_MAKEUP = ((-6, 3.5), (-4, 2.7), (-2, 1.7), (-1, 1.2), (0, 0.0), (1, 1.0), (4, 1.2))

CEILING = 10 ** (-4 / 20)   # -4 dBFS: the time-pitch unit can raise a peak by over 3 dB

KOKORO: dict[str, float] = {
    "af_alloy": 77.5, "af_aoede": 82.4, "af_bella": 79.7, "af_heart": 79.5,
    "af_jessica": 81.0, "af_kore": 81.5, "af_nicole": 77.6, "af_nova": 73.6,
    "af_river": 81.8, "af_sarah": 82.0, "af_sky": 76.8, "am_adam": 84.1, "am_echo": 77.0,
    "am_eric": 78.9, "am_fenrir": 83.2, "am_liam": 80.1, "am_michael": 77.7,
    "am_onyx": 76.0, "am_puck": 82.6, "am_santa": 80.8, "bf_alice": 81.7, "bf_emma": 83.3,
    "bf_isabella": 83.2, "bf_lily": 80.7, "bm_daniel": 79.6, "bm_fable": 76.8,
    "bm_george": 78.3, "bm_lewis": 79.3, "ef_dora": 79.6, "em_alex": 79.4, "em_santa": 80.6,
    "ff_siwis": 82.0, "hf_alpha": 82.1, "hf_beta": 82.2, "hm_omega": 82.6, "hm_psi": 81.4,
    "if_sara": 87.1, "im_nicola": 78.7, "jf_alpha": 82.5, "jf_gongitsune": 78.6,
    "jf_nezumi": 81.7, "jf_tebukuro": 80.6, "jm_kumo": 79.7, "pf_dora": 79.7,
    "pm_alex": 79.3, "pm_santa": 80.2, "zf_xiaobei": 82.1, "zf_xiaoni": 83.3,
    "zf_xiaoxiao": 84.1, "zf_xiaoyi": 81.8, "zm_yunjian": 80.4, "zm_yunxi": 80.5,
    "zm_yunxia": 81.4, "zm_yunyang": 79.6,
}
POCKET: dict[str, float] = {
    "alba": 79.7, "anna": 81.3, "azelma": 80.5, "bill_boerst": 72.4, "caro_davy": 75.5,
    "charles": 76.8, "cosette": 72.7, "eponine": 80.5, "estelle": 76.8, "eve": 81.3,
    "fantine": 79.6, "george": 82.3, "giovanni": 70.6, "jane": 81.2, "javert": 75.5,
    "jean": 80.4, "juergen": 68.1, "lola": 81.9, "marius": 71.3, "mary": 82.5,
    "michael": 77.8, "paul": 82.6, "peter_yearsley": 69.8, "rafael": 70.7,
    "stuart_bell": 65.6, "vera": 80.9,
}


def limit(samples: np.ndarray, ceiling: float = CEILING) -> np.ndarray:
    """Turn the gain down around each peak that would pass `ceiling`: 5 ms before
    it, and back over about 60 ms. Everything else comes out as it went in, and the
    waveform is never bent or cut."""
    block, reach = SAMPLE_RATE // 1000, 5
    peaks = np.abs(samples)
    if peaks.size == 0 or peaks.max() <= ceiling:
        return samples
    count = -(-peaks.size // block)
    padded = np.zeros(count * block, dtype=peaks.dtype)
    padded[: peaks.size] = peaks
    need = np.minimum(1.0, ceiling / np.maximum(padded.reshape(count, block).max(axis=1), 1e-9))
    # The lowest gain any block within `reach` needs, so it is already down when the
    # peak arrives and stays there through the smoothing below.
    held = np.lib.stride_tricks.sliding_window_view(np.pad(need, reach, mode="edge"), 2 * reach + 1).min(axis=1)
    release = 1 - np.exp(-1 / 60)
    gain = np.empty(count)
    last = 1.0
    for i, floor in enumerate(held.tolist()):
        last = min(floor, last + (1 - last) * release)
        gain[i] = last
    half = reach // 2
    smooth = np.convolve(np.pad(gain, half, mode="edge"), np.ones(2 * half + 1) / (2 * half + 1), mode="valid")
    curve = np.interp(np.arange(peaks.size), np.arange(count) * block + (block - 1) / 2, smooth)
    return (samples * curve).astype(samples.dtype)


def level(samples: np.ndarray, loudness: Optional[float], pitch: float = 0.0) -> np.ndarray:
    """`samples` of a voice that measures `loudness`, brought to TARGET for a player
    that will shift it by `pitch` semitones. `loudness` None (a voice never measured)
    returns them untouched."""
    if loudness is None:
        return samples
    semitones, makeup = zip(*PITCH_MAKEUP)
    db = TARGET - loudness + np.interp(pitch, semitones, makeup)
    return limit(samples * np.float32(10 ** (db / 20)))
