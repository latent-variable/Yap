"""Every built-in voice is heard at one loudness (voice_levels.py). No model is loaded."""
import numpy as np
import pytest

import server
import voice_levels
from pocket_engine import CATALOG_NAMES

RATE = voice_levels.SAMPLE_RATE
T = np.arange(RATE) / RATE


def _tones(*hz, amp=0.1):
    x = sum(np.sin(2 * np.pi * f * T) for f in hz)
    return (amp * x / np.sqrt(len(hz))).astype(np.float32)     # same power however many


SPEECH = _tones(220, 700, 1800)


def _db(samples):
    return 10 * np.log10(np.mean(np.square(samples, dtype=np.float64)))


def _speak(monkeypatch, engine, voice, pitch=0.0, raw=SPEECH):
    """What the server hands on for `voice`, its model replaced by one that always
    returns `raw`, so any difference between voices is the server's own doing."""
    class Kokoro:
        kokoro = object()

        def synth(self, *_a):
            return raw.copy()

    monkeypatch.setattr(server, "engine", Kokoro(), raising=False)
    monkeypatch.setattr(server.pk_engine, "load", lambda: True)
    monkeypatch.setattr(server.pk_engine, "synth", lambda *_a: raw.copy())
    req = server.SynthReq(text="hi", voice=voice, engine=engine, pitch=pitch)
    return server._segment_synth(req)("hi")


@pytest.mark.parametrize("engine,voice", [
    ("kokoro", "af_nova"), ("kokoro", "if_sara"), ("pocket", "stuart_bell"), ("pocket", "alba"),
])
def test_a_voice_gets_the_gain_that_brings_it_to_the_target(monkeypatch, engine, voice):
    table = voice_levels.KOKORO if engine == "kokoro" else voice_levels.POCKET
    raw = SPEECH * 0.05                                      # no peak near the limiter
    out = _speak(monkeypatch, engine, voice, raw=raw)
    assert out.dtype == np.float32
    assert _db(out) - _db(raw) == pytest.approx(voice_levels.TARGET - table[voice], abs=0.05)


def test_a_shifted_voice_is_given_back_what_the_shift_costs(monkeypatch):
    raw = SPEECH * 0.05
    plain = _db(_speak(monkeypatch, "pocket", "vera", raw=raw))
    assert _db(_speak(monkeypatch, "pocket", "vera", pitch=-2, raw=raw)) - plain == pytest.approx(1.7, abs=0.05)
    assert _db(_speak(monkeypatch, "kokoro", "af_sarah", pitch=-1.5, raw=raw)) - _db(
        _speak(monkeypatch, "kokoro", "af_sarah", raw=raw)) == pytest.approx(1.45, abs=0.05)


def test_a_clone_and_an_unknown_voice_are_left_alone(monkeypatch, tmp_path):
    monkeypatch.setenv("PARLEY_HD_VOICES", str(tmp_path))
    (tmp_path / "eve.wav").write_bytes(b"RIFF")   # named like a catalog voice
    monkeypatch.setattr(server.pk_engine, "has_cloning", True)
    hot = SPEECH * 8
    assert np.array_equal(_speak(monkeypatch, "pocket", "eve", pitch=-2, raw=hot), hot)
    assert np.array_equal(_speak(monkeypatch, "kokoro", "xx_new", raw=hot), hot)


def test_every_pocket_catalog_voice_has_a_level():
    assert set(voice_levels.POCKET) == CATALOG_NAMES


def test_the_limiter_holds_a_peak_without_bending_the_wave():
    x = SPEECH.copy()
    x[12000:12100] *= 12                                     # one short burst, far over
    out = voice_levels.limit(x)
    assert np.abs(out).max() <= voice_levels.CEILING + 1e-6
    before, after = slice(0, 11500), slice(20000, RATE)
    assert np.array_equal(out[before], x[before])            # nothing before it moves
    assert np.allclose(out[after], x[after], atol=1e-3)      # and it has let go after
    loud = np.abs(x) > 0.01
    gain = out[loud] / x[loud]
    assert np.all((gain > 0) & (gain <= 1 + 1e-6))
    steps = np.abs(np.diff(gain))[np.diff(np.flatnonzero(loud)) == 1]
    assert steps.max() < 0.02                                # the gain glides


@pytest.mark.parametrize("size", [0, 1, 23, 25, 2401])
def test_the_limiter_takes_any_length(size):
    out = voice_levels.limit(np.full(size, 2.0, dtype=np.float32))
    assert out.size == size and out.dtype == np.float32
    assert size == 0 or out.max() <= voice_levels.CEILING + 1e-6
