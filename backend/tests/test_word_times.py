"""When each word is spoken: the marks of a stream, and Kokoro's own times.

The last test needs the Kokoro model and is skipped without it.
"""
import json
from pathlib import Path

import numpy as np
import pytest

import word_times
from server import Engine, SAMPLE_RATE, mark

MODELS = Path.home() / "Library/Application Support/Yap/models"


def test_a_mark_can_be_read_back_from_its_own_length():
    raw = mark("Déjà vu.", 2400, 1200, [[0.0, 0.05], [0.05, 0.1]])
    assert raw[:1] == b"M"
    size = int.from_bytes(raw[1:5], "little")
    assert len(raw) == 5 + size
    assert json.loads(raw[5:]) == {"text": "Déjà vu.", "samples": 2400, "silence": 1200,
                                   "times": [[0.0, 0.05], [0.05, 0.1]]}


def test_a_word_that_matched_nothing_lies_between_its_neighbours():
    out = word_times.fill([[0.1, 0.4], None, [1.0, 1.3]], ["the", "eleven", "ships"], 1.5)
    assert out == [[0.1, 0.4], [0.4, 1.0], [1.0, 1.3]]


def test_words_that_could_begin_anywhere_in_a_long_stretch_get_no_time():
    out = word_times.fill([[0.1, 0.4], None, None, [2.0, 2.3]], ["the", "eleven", "old", "ships"], 2.5)
    assert out == [[0.1, 0.4], None, None, [2.0, 2.3]]


def test_times_that_match_hardly_anything_are_not_given():
    assert word_times.fill([[0.1, 0.4], None, None, None], ["a", "b", "c", "d"], 2.0) is None


def test_a_time_is_never_before_the_sound_or_after_it():
    assert word_times.fill([[-0.04, 0.2], [0.2, 2.2]], ["one", "two"], 2.0) == [[0.0, 0.2], [0.2, 2.0]]


def test_the_model_is_loaded_from_a_copy_that_does_not_stay(tmp_path, monkeypatch):
    model = tmp_path / "kokoro.onnx"
    model.write_bytes(b"model")
    seen = []

    def session(path, providers):
        seen.append((path, open(path, "rb").read()))
        return type("Session", (), {})()

    monkeypatch.setattr("onnxruntime.InferenceSession", session)
    assert word_times.load_session(model, "CPUExecutionProvider")._session._model_path == str(model)
    path, held = seen[0]
    assert held == b"model" + word_times.more_output() and word_times.DURATIONS.encode() in held
    assert model.read_bytes() == b"model" and not word_times.Path(path).exists()


def test_kokoro_gives_every_word_a_time_inside_its_audio():
    if not (MODELS / "kokoro-v1.0.onnx").exists() or not (MODELS / "voices-v1.0.bin").exists():
        pytest.skip("Kokoro model not present")
    engine = Engine(MODELS)
    engine.load()
    assert engine.kokoro is not None, engine.error
    text = "The gate is open, and all eleven ships went home."
    times: list = []
    audio = engine.synth(text, "am_puck", 1.0, "en-us", times)
    assert len(times) == 1 and len(times[0]) == len(text.split())
    starts = [a for a, _ in times[0]]
    assert starts == sorted(starts) and len(set(starts)) == len(starts)
    assert starts[0] < 0.4 and times[0][-1][1] <= len(audio) / SAMPLE_RATE
    # The comma's rest is real sound: quiet just before "and" begins.
    at = int(starts[4] * SAMPLE_RATE)
    rest = np.abs(audio[at - 1440:at - 480].astype(np.float32)).mean()
    assert rest < np.abs(audio.astype(np.float32)).mean() / 2
