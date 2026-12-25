"""When each word of a Kokoro segment is spoken, from the model itself.

Kokoro decides how long every phoneme lasts before it makes the sound, but its ONNX
file only hands back the sound. `load_session` asks the same file for that decision
as a second output, so the times are the ones the audio was made from, not a guess
about it afterwards, and they cost nothing extra. The audio is unchanged.

Pocket has no such decision to read; the app places its words with the speech model.
"""
from __future__ import annotations

import difflib
import functools
import logging
import shutil
import subprocess
import tempfile
from pathlib import Path

import numpy as np

log = logging.getLogger("yap")

SAMPLE_RATE = 24000
# The model's own unit of duration: 600 samples, 25 ms.
FRAME = 600
DURATIONS = "/encoder/Clip_output_0"
# A phoneme is heard this long before the frame it was given: 47 to 48 ms against a
# forced aligner and 26 to 48 against the energy, the same in four voices.
EARLY = 0.045
# Seconds. In more than this, where one of several unmatched words begins is a guess.
ROOM = 0.6


def _length(n: int) -> bytes:
    out = b""
    while n > 127:
        out += bytes([n & 127 | 128])
        n >>= 7
    return out + bytes([n])


def more_output() -> bytes:
    """What makes a model file list the duration tensor as an output.

    Protobuf merges a message that appears twice, so adding an output is appending
    `ModelProto{graph{output{name}}}` to the file: no onnx package needed.
    """
    name = DURATIONS.encode()
    value = b"\x0a" + _length(len(name)) + name            # ValueInfoProto.name = 1
    graph = b"\x62" + _length(len(value)) + value          # GraphProto.output = 12
    return b"\x3a" + _length(len(graph)) + graph           # ModelProto.graph = 7


class TimedSession:
    """Stands in for the ONNX session inside `Kokoro`: `run` returns what it always
    did and keeps the durations of the calls since `begin`."""

    def __init__(self, session):
        self._session = session
        self.calls: list[tuple[list[int], np.ndarray, np.ndarray]] = []

    def __getattr__(self, name):
        return getattr(self._session, name)

    def begin(self) -> None:
        self.calls = []

    def run(self, _outputs, inputs):
        audio, durations = self._session.run(["audio", DURATIONS], inputs)
        self.calls.append((list(inputs["tokens"][0]), np.ravel(durations), audio))
        return [audio]


def load_session(model_path: Path, provider: str):
    """A session that also gives durations, or None when this model cannot.

    It is loaded from a copy that is gone again once it has been read, because a model
    handed over in memory keeps 0.9 GB more. `cp -c` clones the file on the Mac's disk
    and copies nothing."""
    try:
        import onnxruntime as rt
        with tempfile.TemporaryDirectory(prefix="yap-model-") as folder:
            copy = Path(folder) / model_path.name
            if subprocess.run(["/bin/cp", "-c", str(model_path), str(copy)], capture_output=True).returncode:
                shutil.copyfile(model_path, copy)
            with copy.open("ab") as f:
                f.write(more_output())
            session = rt.InferenceSession(str(copy), providers=[provider])
        session._model_path = str(model_path)   # kokoro-onnx checks that the file is there
        return TimedSession(session)
    except Exception as e:  # noqa: BLE001
        log.warning("no word times from this Kokoro model: %s", e)
        return None


@functools.lru_cache(maxsize=4096)
def _alone(tokenizer, word: str, lang: str) -> str:
    return tokenizer.phonemize(word, lang).replace(" ", "")


def word_times(kokoro, text: str, lang: str, samples: int) -> list[list[float]] | None:
    """[start, end] in seconds for every whitespace-separated word of `text`, which
    `kokoro.create` has just spoken as `samples` samples. None when they cannot be told."""
    from kokoro_onnx.trim import trim as trim_audio
    chars: list[str] = []
    times: list[tuple[float, float]] = []
    letter = {v: k for k, v in kokoro.tokenizer.vocab.items()}
    before = 0
    for tokens, durations, audio in kokoro.sess.calls:
        if len(tokens) != len(durations):
            return None
        kept, (first, _last) = trim_audio(audio)
        ends = np.cumsum(durations) * FRAME
        for token, start, end in zip(tokens[1:-1], ends[:-2], ends[1:-1]):
            if letter.get(token, " ") == " ":
                continue
            chars.append(letter[token])
            times.append(tuple(float(before + at - first) / SAMPLE_RATE - EARLY for at in (start, end)))
        before += len(kept)
    if before != samples or not chars:
        return None   # not the call that made this audio

    # espeak runs some words together ("of the") and spells others out ("11"), so
    # spaces do not say which phoneme is whose. Each word's own phonemes do.
    words = text.split()
    owner: list[int] = []
    alone = ""
    for i, w in enumerate(words):
        own = _alone(kokoro.tokenizer, w, lang)
        alone += own
        owner += [i] * len(own)
    found: list[list[float] | None] = [None] * len(words)
    for a, b, size in difflib.SequenceMatcher(None, alone, "".join(chars), autojunk=False).get_matching_blocks():
        for k in range(size):
            i, (start, end) = owner[a + k], times[b + k]
            found[i] = [found[i][0] if found[i] else start, end]
    return fill(found, words, samples / SAMPLE_RATE)


def fill(found: list, words: list[str], seconds: float) -> list[list[float] | None] | None:
    """Times for the words that matched nothing: shared out, by length, over the time
    between their neighbours, or None for several with more than `ROOM` between them.
    None for all when hardly anything matched."""
    spoken = [i for i, w in enumerate(words) if any(c.isalnum() for c in w)]
    if not spoken or sum(found[i] is not None for i in spoken) * 2 < len(spoken):
        return None
    out: list[list[float]] = []
    unsure: set[int] = set()
    i = 0
    while i < len(words):
        if found[i] is not None:
            out.append([max(0.0, found[i][0]), min(seconds, found[i][1])])
            i += 1
            continue
        j = i
        while j < len(words) and found[j] is None:
            j += 1
        start = out[-1][1] if out else 0.0
        end = max(start, found[j][0] if j < len(words) else seconds)
        weights = [sum(c.isalnum() for c in w) for w in words[i:j]]
        total = sum(weights)
        if sum(w > 0 for w in weights) > 1 and end - start > ROOM:
            unsure.update(range(i, j))
        for w in weights:
            stop = start + (end - start) * (w / total if total else 0)
            out.append([start, stop])
            start = stop
        i = j
    return [None if k in unsure else [round(a, 3), round(b, 3)] for k, (a, b) in enumerate(out)]
