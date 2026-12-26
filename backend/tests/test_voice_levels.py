"""Every built-in voice reads at one loudness (voice_levels.py). No model is loaded."""
import numpy as np
import pytest

import server
import voice_levels
from pocket_engine import CATALOG_NAMES

SPEECH = np.sin(np.linspace(0, 2000, 24000), dtype=np.float32) * 0.2


def _db(samples):
    return 20 * np.log10(np.sqrt(np.mean(np.square(samples, dtype=np.float64))))


def _speak(monkeypatch, engine, voice):
    """What the server hands on for `voice`, its model replaced by one that always
    returns SPEECH, so any difference between voices is the server's own gain."""
    class Kokoro:
        kokoro = object()

        def synth(self, *_a):
            return SPEECH.copy()

    monkeypatch.setattr(server, "engine", Kokoro(), raising=False)
    monkeypatch.setattr(server.pk_engine, "load", lambda: True)
    monkeypatch.setattr(server.pk_engine, "synth", lambda *_a: SPEECH.copy())
    return server._segment_synth(server.SynthReq(text="hi", voice=voice, engine=engine))("hi")


@pytest.mark.parametrize("engine,voice,loudness", [
    ("kokoro", "af_nova", -27.4), ("kokoro", "if_sara", -14.8),
    ("pocket", "stuart_bell", -34.3), ("pocket", "alba", -18.2),
])
def test_a_voice_is_brought_to_the_target(monkeypatch, engine, voice, loudness):
    out = _speak(monkeypatch, engine, voice)
    assert out.dtype == np.float32
    assert _db(out) - _db(SPEECH) == pytest.approx(voice_levels.TARGET_LUFS - loudness, abs=0.05)


def test_a_clone_and_an_unknown_voice_are_left_alone(monkeypatch, tmp_path):
    monkeypatch.setenv("PARLEY_HD_VOICES", str(tmp_path))
    (tmp_path / "eve.wav").write_bytes(b"RIFF")   # named like a catalog voice
    monkeypatch.setattr(server.pk_engine, "has_cloning", True)
    assert np.array_equal(_speak(monkeypatch, "pocket", "eve"), SPEECH)
    assert np.array_equal(_speak(monkeypatch, "kokoro", "xx_new"), SPEECH)


def test_every_pocket_catalog_voice_has_a_level():
    assert set(voice_levels.POCKET) == CATALOG_NAMES


def test_no_gain_can_cut_a_peak_flat():
    hot = np.linspace(-1.5, 1.5, 3001, dtype=np.float32)
    out = voice_levels.level(hot, voice_levels.TARGET_LUFS)   # unit gain
    assert np.abs(out).max() <= voice_levels.CEILING
    assert np.all(np.diff(out) >= 0)                          # bent, never folded
    quiet = np.abs(hot) <= voice_levels.KNEE
    assert np.array_equal(out[quiet], hot[quiet])
