"""Yap Kokoro TTS backend.

Local FastAPI sidecar. Loads Kokoro once, keeps it warm, streams raw PCM for
low-latency playback. No cloud, no telemetry.

All endpoints except /verify require a shared-secret Bearer token (see the auth
section near the FastAPI app) and reject browser-originated requests.

Endpoints:
  GET  /verify?nonce=         -> HMAC(token, nonce) — auth-exempt identity proof
  GET  /health                -> readiness + model status
  GET  /voices                -> available voices grouped by language
  GET  /models                -> model file status in models dir
  POST /synthesize            -> stream raw int16 PCM mono (X-Sample-Rate header)
  POST /prepare               -> make a text's speech ahead, held in memory for a while
  POST /synthesize?format=wav -> full WAV blob (for export)
"""
from __future__ import annotations

import argparse
import gc
import hashlib
import hmac
import io
import json
import logging
import os
import re
import secrets
import stat
import sys
import tempfile
import threading
import wave
from pathlib import Path
from typing import Callable, Iterator, Optional

import numpy as np
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO, format="%(asctime)s yap %(levelname)s %(message)s")
log = logging.getLogger("yap")

SAMPLE_RATE = 24000  # Kokoro native

# Seconds an idle connection is held open (see main() for why this is not
# uvicorn's 5s default). Only has to outlast a socket buffer draining at
# playback rate; 15 minutes is orders of magnitude past any real buffer.
KEEP_ALIVE = 900

# Language code per voice prefix (first two chars of voice name).
LANG_BY_PREFIX = {
    "af": "en-us", "am": "en-us",
    "bf": "en-gb", "bm": "en-gb",
    "ef": "es", "em": "es",
    "ff": "fr-fr",
    "hf": "hi", "hm": "hi",
    "if": "it", "im": "it",
    "jf": "ja", "jm": "ja",
    "pf": "pt-br", "pm": "pt-br",
    "zf": "cmn", "zm": "cmn",   # espeak uses "cmn" (Mandarin), not "zh"
}
LANG_LABEL = {
    "en-us": "English (US)", "en-gb": "English (UK)", "es": "Spanish",
    "fr-fr": "French", "hi": "Hindi", "it": "Italian", "ja": "Japanese",
    "pt-br": "Portuguese (BR)", "cmn": "Chinese (Mandarin)",
}


def lang_for_voice(voice: str) -> str:
    return LANG_BY_PREFIX.get(voice[:2], "en-us")


# --- sentence-ish chunking, abbreviation aware ----------------------------------
_ABBREV = {
    "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e",
    "fig", "inc", "ltd", "co", "no", "vol", "approx", "dept", "univ", "min", "max",
    "u.s", "u.k",
}
_SENT_END = re.compile(r"([.!?]+[\"')\]]?)(\s+)")


def split_sentences(text: str) -> list[str]:
    text = text.strip()
    if not text:
        return []
    out: list[str] = []
    parts = _SENT_END.split(text)
    # parts: [chunk, punct, space, chunk, punct, space, ...]
    buf = ""
    i = 0
    while i < len(parts):
        buf += parts[i]
        if i + 1 < len(parts):
            punct = parts[i + 1]
            buf += punct
            words = re.split(r"\s+", buf.strip())
            # Strip delimiters both ends: an abbreviation is still one when it
            # opens a bracket or a quote — "(e.g." must match `e.g`.
            last_word = words[-1].rstrip(".!?\"')]").lstrip("([{\"'").lower()
            # A bare number ending the FIRST word of the buffer is a list marker
            # ("10. End of line."), not a sentence. The one-word test is what
            # keeps a real boundary intact: in "The answer is 42. Next one." the
            # buffer holds four words, so 42 stays a sentence end.
            is_list_item = len(words) == 1 and last_word.isdigit()
            if last_word in _ABBREV or is_list_item:
                buf += parts[i + 2] if i + 2 < len(parts) else ""
                i += 3
                continue
            out.append(buf.strip())
            buf = ""
            i += 3
        else:
            i += 1
    if buf.strip():
        out.append(buf.strip())
    return out


# Silence (seconds) inserted AFTER a segment, by the boundary it ends on. These
# are what give speech its natural cadence instead of one run-on stream.
GAP_SENTENCE = 0.18   # between sentences in the same line/paragraph
GAP_LINE = 0.28       # at a single line break (lists, headings, wrapped lines)
GAP_PARAGRAPH = 0.5   # between paragraphs (blank line)


# Structural-line detection, so a sentence that's merely hard-wrapped across
# lines isn't read as two clipped fragments with a pause between them. Only a
# line break that ends a sentence, or starts/ends a list item or heading, is a
# real boundary; everything else is a soft wrap and gets rejoined.
_LIST_RE = re.compile(r"^\s*([-*+•]|\d+[.)]|[A-Za-z][.)])\s+")
_HEADING_RE = re.compile(r"^\s*#{1,6}\s+")
_ENDS_SENTENCE_RE = re.compile(r"[.!?…][\"')\]]*$")


def _is_soft_wrap(cur: str, nxt: str) -> bool:
    """True if the break between `cur` and `nxt` is a mid-sentence wrap (join
    them), not a structural boundary (keep the pause)."""
    cur = cur.rstrip()
    if not cur or not nxt.strip():
        return False
    # cur completes a sentence, or is a deliberate lead-in (colon) → real break.
    if _ENDS_SENTENCE_RE.search(cur) or cur.endswith(":"):
        return False
    # cur is a heading, or nxt starts a new block (list item / heading) → real
    # break. (A wrapped list item — cur is a bullet, nxt is plain text — still
    # joins, so a long bullet reads as one line.)
    if _HEADING_RE.match(cur):
        return False
    if _LIST_RE.match(nxt) or _HEADING_RE.match(nxt):
        return False
    # A wrapped sentence flows into a lowercase continuation. A line that starts
    # with a capital (or digit/symbol) is its own unit — e.g. a bare list of
    # capitalized items — so don't swallow it into the previous line.
    if not nxt.strip()[0].islower():
        return False
    return True


def _reflow_lines(raw_lines: list[str]) -> list[str]:
    """Merge soft-wrapped continuation lines into logical lines (stripped,
    non-empty), so each logical line is a real structural unit."""
    out: list[str] = []
    buf = ""
    for ln in raw_lines:
        if not ln.strip():
            continue
        if buf and _is_soft_wrap(buf, ln):
            buf = buf.rstrip() + " " + ln.strip()
        else:
            if buf:
                out.append(buf)
            buf = ln.strip()
    if buf:
        out.append(buf)
    return out


def _hardwrap(sentence: str, max_chars: int) -> list[str]:
    if len(sentence) <= max_chars:
        return [sentence]
    out, line = [], ""
    for w in sentence.split(" "):
        if len(line) + len(w) + 1 > max_chars:
            out.append(line.strip()); line = w
        else:
            line = f"{line} {w}".strip()
    if line:
        out.append(line.strip())
    return out


def speakable(piece: str) -> bool:
    """Is there anything here to pronounce?

    A markdown rule (`---`, `___`), a code fence (```` ``` ````), a table divider
    or bare punctuation phonemizes to the empty string, and Kokoro's `create()`
    then does `np.concatenate([])` and raises. `/synthesize` streaming swallowed
    that per segment, so every rule in every document logged a synth error;
    **WAV export has no such guard and returned HTTP 500 for any text containing
    one.** Dropping these at the source fixes both, and is what the caller wanted
    anyway — there is no audio to emit for a horizontal rule.

    `isalnum` is Unicode-aware, so CJK/Cyrillic/Arabic text counts as speakable;
    `\\w` would not work here because it also matches the `_` in `___`.
    """
    return any(ch.isalnum() for ch in piece)


def segment_text(text: str, max_chars: int = 320) -> list[tuple[str, float]]:
    """Split into speakable segments, each tagged with the silence to play
    after it. Respects paragraphs (blank lines), single line breaks, and
    sentences so the audio gets real pauses where the writing has structure.
    """
    segs: list[tuple[str, float]] = []
    paragraphs = [p for p in re.split(r"\n\s*\n", text)]
    for pi, para in enumerate(paragraphs):
        if not para.strip():
            continue
        last_para = pi == len(paragraphs) - 1
        # Rejoin soft-wrapped lines first so a wrapped sentence stays one unit
        # (no spurious GAP_LINE mid-sentence); real boundaries survive.
        lines = _reflow_lines(para.split("\n"))
        for li, line in enumerate(lines):
            last_line = li == len(lines) - 1
            sentences = split_sentences(line) or [line]
            for si, sent in enumerate(sentences):
                last_sent = si == len(sentences) - 1
                pieces = _hardwrap(sent.strip(), max_chars)
                for k, piece in enumerate(pieces):
                    if not piece:
                        continue
                    last_piece = k == len(pieces) - 1
                    if last_piece and last_sent and last_line and last_para:
                        gap = 0.0
                    elif last_piece and last_sent and last_line:
                        gap = GAP_PARAGRAPH
                    elif last_piece and last_sent:
                        gap = GAP_LINE
                    elif last_piece:
                        gap = GAP_SENTENCE
                    else:
                        gap = GAP_SENTENCE * 0.5  # mid-sentence hard wrap
                    if not speakable(piece):
                        # Keep the pause the rule/fence stood for: roll its gap
                        # into the previous segment rather than losing the beat.
                        if segs and gap > 0:
                            segs[-1] = (segs[-1][0], max(segs[-1][1], gap))
                        continue
                    segs.append((piece, gap))
    return segs


# --- quick start ----------------------------------------------------------------
# A sentence is made whole before any of it is heard, so a long first one is a long
# wait. A caller that asks for a quick start has it cut in two at a clause.
QUICK_OVER = 100        # characters: a shorter first sentence is left alone
QUICK_FIRST = (40, 90)  # where the first piece may end
_CLAUSE_END = re.compile(r"[,;:](?=\s)")   # the space keeps "1,000" and "10:30" whole
_SINGLE_OPEN = re.compile(r"(?<!\w)['‘](?=\w)")
_SINGLE_CLOSE = re.compile(r"(?<=[\w.,;:!?])['’](?!\w)")


def _in_quotation(text: str, at: int) -> bool:
    """Whether a cut at `at` falls inside quotation marks. A text may begin in the
    middle of one, so a closing mark further on counts too. When in doubt, yes."""
    head, tail = text[:at], text[at:]
    if head.count('"') % 2 or text.count('"') % 2:
        return True
    opening, closing = tail.find("“"), tail.find("”")
    if head.count("“") > head.count("”") or (closing >= 0 and not 0 <= opening < closing):
        return True
    if len(_SINGLE_OPEN.findall(head)) > len(_SINGLE_CLOSE.findall(head)):
        return True
    close, reopen = _SINGLE_CLOSE.search(tail), _SINGLE_OPEN.search(tail)
    return bool(close) and not (reopen and reopen.start() < close.start())


def quick_cut(sentence: str) -> Optional[int]:
    """Where to cut a long sentence so its first piece is soon made: after the last
    `,` `;` or `:` that ends a piece of 40 to 90 characters, never between two
    numbers, after an abbreviation or in a quotation. None when there is no such
    place: a cut anywhere else sounds worse than the wait."""
    if len(sentence) <= QUICK_OVER:
        return None
    for mark_ in reversed(list(_CLAUSE_END.finditer(sentence))):
        end = mark_.end()
        if not QUICK_FIRST[0] <= end <= QUICK_FIRST[1]:
            continue
        word, after = sentence[:end - 1].split()[-1], sentence[end:].lstrip()
        if word.endswith(".") or (word[-1].isdigit() and after[:1].isdigit()):
            continue
        if not _in_quotation(sentence, end):
            return end
    return None


def quick_segments(segments: list[tuple[str, float]],
                   made: Callable[[str], bool]) -> list[tuple[str, float]]:
    """`segments` with the first one in two, when it is long and can be cut. One
    whose speech is already made (`made`) is left whole: it starts at once."""
    text, gap = segments[0]
    end = quick_cut(text)
    if end is None or made(text):
        return segments
    return [(text[:end], GAP_SENTENCE * 0.5), (text[end:].lstrip(), gap), *segments[1:]]


# --- engine ---------------------------------------------------------------------
# onnxruntime execution-provider selection. CoreML routes to Apple GPU/ANE,
# but for an 82M model like Kokoro it benchmarks ~even-to-slower than the
# vectorized CPU EP (most ops fall back to CPU). So "auto" picks CPU; users can
# force CoreML. CPU is always appended as the implicit fallback either way.
PROVIDER_ALIASES = {
    "cpu": "CPUExecutionProvider",
    "coreml": "CoreMLExecutionProvider",
}


def resolve_provider(mode: str) -> str:
    mode = (mode or "auto").lower()
    if mode == "auto":
        return "CPUExecutionProvider"
    return PROVIDER_ALIASES.get(mode, mode)


# espeak-ng copies its data path into a fixed 160-byte buffer (N_PATH_HOME). A
# longer path is dropped for the build machine's path (/Users/runner/...), espeak
# prints "Error processing file ... phontab" and the process dies loading Kokoro.
# Measured 2026-10-18 with one bundle: 107 chars (/Applications) works, 160 (a deep
# checkout's dist/) dies. Below this length the package's own path is used as is.
# Bytes, not characters: the buffer holds the encoded path, and é or ü takes two.
ESPEAK_PATH_LIMIT = 150


def _path_bytes(p) -> int:
    return len(os.fsencode(str(p)))


def espeak_data_path(real: Optional[str] = None, base: Optional[str] = None,
                     version: Optional[str] = None) -> Optional[str]:
    """None when espeak-ng can hold the package's data path; otherwise a copy of
    the data (19 MB) under `base`, made once per espeakng-loader version.

    A copy, not a symlink: phonemizer resolve()s the path it is given, which
    walks a symlink straight back to the long one. The copy is built under a
    unique name and renamed into place whole, so a half-copied directory is
    never used, and nothing is ever deleted."""
    if real is None or version is None:
        try:
            import espeakng_loader
            from importlib.metadata import version as pkg_version
        except ImportError:
            return None
        real = real or espeakng_loader.get_data_path()
        try:
            version = version or pkg_version("espeakng-loader")
        except Exception:  # noqa: BLE001
            version = "unknown"
    if _path_bytes(real) < ESPEAK_PATH_LIMIT:
        return None
    if not base:
        return None
    dest = Path(base) / f"espeak-ng-data-{version}"
    if _path_bytes(dest) >= ESPEAK_PATH_LIMIT:
        log.warning("espeak data path is %d bytes and %s is too long too; Kokoro may fail", _path_bytes(real), dest)
        return None
    if not (dest / ".complete").exists():
        import shutil
        tmp = dest.with_name(f"{dest.name}.partial-{secrets.token_hex(6)}")
        try:
            shutil.copytree(real, tmp)
            (tmp / ".complete").write_text(real)
            os.rename(tmp, dest)
        except OSError as e:
            if not (dest / ".complete").exists():   # a concurrent load may have won
                log.warning("could not copy espeak data to %s (%s); Kokoro may fail", dest, e)
                return None
    log.info("espeak data path is %d bytes; using %s", _path_bytes(real), dest)
    return str(dest)


class Engine:
    def __init__(self, models_dir: Path, provider_mode: str = "auto"):
        self.models_dir = models_dir
        self.kokoro = None
        self.model_path = models_dir / "kokoro-v1.0.onnx"
        self.voices_path = models_dir / "voices-v1.0.bin"
        self.error: Optional[str] = None
        self.provider_mode = provider_mode
        self.active_providers: list[str] = []
        # Serialize load/unload/synth: FastAPI sync endpoints run in a threadpool,
        # so /synthesize and /engines/kokoro/unload can land concurrently. Without
        # this, unload() nulling self.kokoro mid-synth is a use-after-free race.
        # load() is only ever called OUTSIDE a held lock (no locked section
        # re-enters it), mirroring PocketEngine's contract.
        self._lock = threading.Lock()

    def files_present(self) -> bool:
        return self.model_path.exists() and self.voices_path.exists()

    def load(self) -> None:
        with self._lock:
            if self.kokoro is not None:
                return
            if not self.files_present():
                self.error = "model files missing"
                return
            chosen = resolve_provider(self.provider_mode)
            if self._try_load(chosen):
                return
            # fall back to CPU if the requested provider failed to build a session
            if chosen != "CPUExecutionProvider":
                log.warning("provider %s failed, falling back to CPU", chosen)
                self._try_load("CPUExecutionProvider")

    def _try_load(self, provider: str) -> bool:
        try:
            from kokoro_onnx import Kokoro
            os.environ["ONNX_PROVIDER"] = provider  # kokoro-onnx reads this
            log.info("loading Kokoro from %s (provider=%s)", self.models_dir, provider)
            kwargs = {}
            short = espeak_data_path(base=str(self.models_dir.parent))
            if short:
                from kokoro_onnx.config import EspeakConfig
                kwargs["espeak_config"] = EspeakConfig(data_path=short)
            timed = word_times.load_session(self.model_path, provider)
            kokoro = (Kokoro.from_session(timed, str(self.voices_path), **kwargs) if timed
                      else Kokoro(str(self.model_path), str(self.voices_path), **kwargs))
            kokoro.create("Ready.", voice="af_heart", speed=1.0, lang="en-us")  # warm
            self.kokoro = kokoro
            self.active_providers = list(kokoro.sess.get_providers())
            self.error = None
            log.info("Kokoro warm on %s, %d voices", self.active_providers, len(kokoro.get_voices()))
            return True
        except Exception as e:  # noqa: BLE001
            self.error = str(e)
            log.exception("failed to load Kokoro on %s", provider)
            return False

    def unload(self) -> bool:
        """Drop the loaded Kokoro session to free memory. Idempotent; synth()
        lazily reloads on the next read. Files stay on disk (files_present holds),
        so readiness/health don't read as broken. Locked so it can't null the
        session out from under an in-flight synth()."""
        with self._lock:
            if self.kokoro is None:
                return False
            self.kokoro = None
            self.active_providers = []
        gc.collect()
        log.info("Kokoro unloaded")
        return True

    def available_providers(self) -> list[str]:
        try:
            import onnxruntime as ort
            return list(ort.get_available_providers())
        except Exception:  # noqa: BLE001
            return []

    def voices(self) -> list[str]:
        if self.kokoro is None:
            return []
        return sorted(self.kokoro.get_voices())

    def synth(self, text: str, voice: str, speed: float, lang: Optional[str],
              times: Optional[list] = None) -> np.ndarray:
        """`times`, when given, gets the word times of this text (word_times.py) or None."""
        if self.kokoro is None:
            self.load()  # called outside the lock; load() takes it itself
        lang = lang or lang_for_voice(voice)
        with self._lock:
            # Re-check inside the lock: a concurrent unload() could have nulled
            # the session between load() above and here.
            if self.kokoro is None:
                raise RuntimeError(self.error or "engine not loaded")
            timed = isinstance(self.kokoro.sess, word_times.TimedSession)
            if timed:
                self.kokoro.sess.begin()
            samples, _sr = self.kokoro.create(text, voice=voice, speed=speed, lang=lang)
            if times is not None:
                try:
                    times.append(word_times.word_times(self.kokoro, text, lang, len(samples)) if timed else None)
                except Exception as e:  # noqa: BLE001  the words are still spoken
                    log.warning("no word times for a segment: %s", e)
                    times.append(None)
        return np.asarray(samples, dtype=np.float32)


def pcm16(samples: np.ndarray) -> bytes:
    if samples.dtype == np.int16:   # prepared: it is that already
        return samples.tobytes()
    clipped = np.clip(samples, -1.0, 1.0)
    return (clipped * 32767.0).astype("<i2").tobytes()


def wav_bytes(samples: np.ndarray) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SAMPLE_RATE)
        w.writeframes(pcm16(samples))
    return buf.getvalue()


# --- app ------------------------------------------------------------------------
import voice_levels
import word_times
from pocket_engine import (PocketEngine, CATALOG_NAMES,
                           cloning_weights_ready, ensure_cloning_weights_stream)
from prepared import Prepared, Sentence

engine: Engine  # set in main
pk_engine = PocketEngine()  # optional HD/cloning engine; lazy, no torch import yet
prepared = Prepared()


class SynthReq(BaseModel):
    text: str
    voice: str = "am_puck"      # kokoro voice id, OR pocket catalog name / cloned ref id
    speed: float = Field(1.0, ge=0.25, le=4.0)
    lang: Optional[str] = None
    pause_scale: float = Field(1.0, ge=0.0, le=10.0)    # multiplies the gaps between sentences/lines/paragraphs
    engine: str = "kokoro"      # "kokoro" | "pocket"
    marks: bool = False         # tell which text each stretch of the PCM stream is (see `synthesize`)
    pitch: float = Field(0.0, ge=-24.0, le=24.0)        # semitones the player will shift by; only sets the level
    quick_start: bool = False   # a long first sentence may be cut at a clause, so sound comes sooner


# Reference voice clips for the Pocket cloning engine live here.
def hd_voices_dir() -> Path:
    d = Path(os.environ.get("YAP_HD_VOICES") or os.environ.get("PARLEY_HD_VOICES") or
             (Path.home() / "Library/Application Support/Yap/hd-voices"))
    d.mkdir(parents=True, exist_ok=True)
    return d


def hd_voice_path(voice_id: str) -> Optional[Path]:
    # voice_id comes straight from the synth request — reject anything but a
    # bare safe id and confirm the resolved path stays inside hd_voices_dir, so
    # a crafted "../" can't read arbitrary .wav files off disk.
    if not re.match(r"^[A-Za-z0-9_-]+$", voice_id):
        return None
    base = hd_voices_dir().resolve()
    p = (base / f"{voice_id}.wav").resolve()
    if p.parent != base:
        return None
    return p if p.exists() else None


# ---------------------------------------------------------------------------
# Loopback auth. The sidecar binds 127.0.0.1, which is reachable by every local
# process AND by `fetch()` from any website the user visits. Two holes that
# closes: (1) a website CSRFing a no-body POST (e.g. the multi-GB pip install),
# and (2) Yap reusing an impostor that squatted the port and then receiving
# captured selected text. Defense: a shared secret in a 0600 file both the app
# and this backend read-or-create. Every request must carry it as a Bearer
# token; cross-user processes can't read the file, so they can't forge it. The
# app proves a *reused* backend is genuine via /verify (HMAC challenge) before
# trusting it. Same-user attackers are out of scope — they already own the
# user's data and Accessibility grants.
def _load_or_create_token() -> Optional[str]:
    # Explicit path wins (the app passes it when spawning us); else the default
    # app-support location, which the app uses too. A hand-started dev backend
    # creates the file; a later app launch reads the same one.
    path = os.environ.get("YAP_AUTH_TOKEN_FILE")
    if not path:
        path = str(Path.home() / "Library/Application Support/Yap/auth-token")
    # An inline token override (env) is honored without touching disk.
    inline = os.environ.get("YAP_AUTH_TOKEN")
    if inline:
        return inline.strip() or None
    p = Path(path)
    try:
        if p.exists():
            # Refuse a token file any group/other can access — someone may have
            # pre-created it (e.g. a custom YAP_AUTH_TOKEN_FILE in a shared dir)
            # to read or fix the secret. Recreate it 0600 instead of trusting it.
            if p.stat().st_mode & (stat.S_IRWXG | stat.S_IRWXO):
                # nosemgrep: python.lang.security.audit.logging.logger-credential-leak.python-logger-credential-disclosure -- logs the file's path, never its contents
                log.warning("auth: token file %s has loose perms; recreating 0600", p)
                p.unlink()
            else:
                tok = p.read_text().strip()
                if tok:
                    return tok
        p.parent.mkdir(parents=True, exist_ok=True)
        tok = secrets.token_urlsafe(32)
        # Write 0600 atomically: create with restrictive mode, then write.
        fd = os.open(str(p), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, stat.S_IRUSR | stat.S_IWUSR)
        with os.fdopen(fd, "w") as f:
            f.write(tok)
        os.chmod(str(p), stat.S_IRUSR | stat.S_IWUSR)
        return tok
    except OSError as e:
        # Fail open on the Bearer check rather than bricking TTS, but the Origin
        # guard below still runs, so CSRF stays closed even here.
        # nosemgrep: python.lang.security.audit.logging.logger-credential-leak.python-logger-credential-disclosure -- an OSError carries errno and path, never the file's contents
        log.warning("auth: could not load/create token (%s); Bearer auth disabled", e)
        return None


AUTH_TOKEN = _load_or_create_token()


def _is_browser_request(request: Request) -> bool:
    # The native Swift client never sets these; a browser always does on a
    # cross-origin fetch/form-POST. Reject them outright (belt-and-suspenders
    # for CSRF — the Bearer check already blocks browsers, which can't set an
    # Authorization header cross-origin without a preflight we don't satisfy).
    if request.headers.get("origin"):
        return True
    sfs = request.headers.get("sec-fetch-site")
    if sfs and sfs not in ("same-origin", "none"):
        return True
    return False


app = FastAPI(title="Yap TTS", docs_url=None, redoc_url=None)


@app.middleware("http")
async def auth_guard(request: Request, call_next):
    # Reject browser-originated requests FIRST — before the /verify exemption —
    # so a website can't even fingerprint the local backend with a cross-origin
    # probe to /verify. The native Swift client sets no Origin/Sec-Fetch-Site.
    if _is_browser_request(request):
        return JSONResponse({"detail": "cross-origin requests are not allowed"}, status_code=403)
    # /verify self-authenticates (it returns an HMAC over a caller nonce and
    # leaks nothing), so the app can probe an unknown listener without first
    # handing it the token.
    if request.url.path == "/verify":
        return await call_next(request)
    if AUTH_TOKEN is not None:
        header = request.headers.get("authorization", "")
        prefix = "Bearer "
        presented = header[len(prefix):] if header.startswith(prefix) else ""
        # Compare as bytes: compare_digest raises ValueError on non-ASCII str
        # (Starlette decodes the header latin-1), which would 500 instead of a
        # clean 401 if a client sent non-ASCII in Authorization.
        if not presented or not hmac.compare_digest(presented.encode(), AUTH_TOKEN.encode()):
            return JSONResponse({"detail": "unauthorized"}, status_code=401)
    return await call_next(request)


@app.get("/verify")
def verify(nonce: str = Query("")):
    """Prove this is a genuine Yap backend without revealing the token: return
    HMAC-SHA256(token, nonce). A process that can't read the 0600 token file
    (i.e. a different user / an impostor) can't produce a matching proof."""
    # Cap the nonce: /verify is auth-exempt, so bound the HMAC input so a local
    # process (or a browser GET) can't DoS via an enormous nonce. A real nonce
    # is ~32 bytes base64.
    if AUTH_TOKEN is None or not nonce or len(nonce) > 128:
        raise HTTPException(400, "verification unavailable")
    proof = hmac.new(AUTH_TOKEN.encode(), nonce.encode(), hashlib.sha256).hexdigest()
    return {"proof": proof}


@app.get("/health")
def health():
    return {
        "status": "ok",
        "model_loaded": engine.kokoro is not None,
        "files_present": engine.files_present(),
        "models_dir": str(engine.models_dir),
        "error": engine.error,
        "sample_rate": SAMPLE_RATE,
        "provider_mode": engine.provider_mode,
        "active_providers": engine.active_providers,
        "available_providers": engine.available_providers(),
        "engines": engines_status(),
    }


def engines_status() -> dict:
    return {
        "kokoro": {"name": "kokoro", "label": "Kokoro", "installed": engine.files_present(),
                   "loaded": engine.kokoro is not None},
        "pocket": pk_engine.status(),
    }


@app.get("/engines")
def engines():
    return engines_status()


@app.post("/engines/{name}/unload")
def unload_engine(name: str):
    """Free a resident engine's model to reclaim memory. The app offloads the
    inactive engine on switch (only the active engine need stay warm). No-op if
    already unloaded; the next read lazily reloads. Unknown name -> 404."""
    if name == "kokoro":
        return {"unloaded": engine.unload(), "loaded": engine.kokoro is not None}
    if name == "pocket":
        return {"unloaded": pk_engine.unload(), "loaded": pk_engine.model is not None}
    raise HTTPException(404, f"unknown engine {name!r}")


def pocket_install_command(target: Path) -> list[str]:
    """pip command that installs the committed Pocket lock into `target`."""
    lock = Path(__file__).parent / "requirements-pocket.txt"
    return [sys.executable, "-I", "-m", "pip", "install", "--isolated",
            "--disable-pip-version-check", "--no-cache-dir",
            "--require-hashes", "--only-binary=:all:",
            "--upgrade", "--target", str(target), "-r", str(lock)]


@app.post("/engines/pocket/install")
def install_pocket():
    """Install the Pocket TTS deps into app-support hd-packages (not the bundle).
    Streams pip output so the app can show progress. ~1 GB (torch), one time."""
    import subprocess
    from pocket_engine import hd_packages_dir
    target = hd_packages_dir()
    target.mkdir(parents=True, exist_ok=True)
    # One install from the hash lock: Pocket (torch + numpy>=2) AND Kokoro, resolved
    # together so one process serves both engines. Nothing is resolved on the
    # user's Mac, and a file whose bytes differ from the lock is refused.
    steps = [pocket_install_command(target)]

    def gen() -> Iterator[bytes]:
        yield f"installing Pocket engine into {target}\n".encode()
        try:
            import importlib.util
            if importlib.util.find_spec("pip") is None:
                subprocess.run([sys.executable, "-m", "ensurepip", "--upgrade"],
                               capture_output=True)
        except Exception:  # noqa: BLE001
            pass
        rc = 0
        for cmd in steps:
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, bufsize=1)
            try:
                assert proc.stdout is not None
                for line in proc.stdout:
                    yield line.encode()
                proc.wait()
                rc = proc.returncode
            finally:
                # If the client disconnects, GeneratorExit fires at the yield;
                # don't leave an orphaned pip running in the background.
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except Exception:  # noqa: BLE001
                        proc.kill()
            if rc != 0:
                break
        # Cloning weights ride along with the deps the user is already downloading.
        # Failure here is NOT fatal: the catalog voices are the product for most
        # people, so a flaky network costs cloning, not the whole engine.
        if rc == 0:
            yield b"\n[cloning] fetching voice-cloning weights\n"
            # Iterate rather than collect: a buffered callback only flushed once the
            # 209 MB finished, so the dialog sat silent for the whole download and
            # read as a hang.
            gen = ensure_cloning_weights_stream()
            while True:
                try:
                    yield f"[cloning] {next(gen)}\n".encode()
                except StopIteration:
                    break
            if not cloning_weights_ready():
                yield b"[cloning] unavailable for now; catalog voices still work, retry later\n"

        ok = rc == 0 and pk_engine.available()
        yield f"\n[{'done' if ok else 'failed'}] exit={rc} installed={pk_engine.available()} cloning={cloning_weights_ready()}\n".encode()
        yield b"\n[note] restart the engine to activate Pocket (the app does this for you).\n"

    return StreamingResponse(gen(), media_type="text/plain")


@app.post("/engines/pocket/cloning/install")
def install_cloning_weights():
    """Fetch the voice-cloning weights on their own.

    Separate from /engines/pocket/install so cloning can be added later by someone
    who already installed Pocket (and so a failed fetch during that install is
    retryable without redoing the 1 GB of deps). Streams real byte progress as the
    download runs, not a flush at the end. The caller must restart the engine afterwards: Pocket resolves its
    config once at load."""
    def gen() -> Iterator[bytes]:
        if cloning_weights_ready():
            yield b"cloning weights already installed\n"
            return
        gen = ensure_cloning_weights_stream()
        while True:
            try:
                yield f"{next(gen)}\n".encode()
            except StopIteration:
                break
        yield f"\n[{'done' if cloning_weights_ready() else 'failed'}] cloning={cloning_weights_ready()}\n".encode()

    return StreamingResponse(gen(), media_type="text/plain")


@app.get("/voices")
def voices(engine_name: str = Query("kokoro", alias="engine")):
    if engine_name == "pocket":
        items = []
        # Built-in catalog speakers — always available, no account. Pocket uses
        # short lang codes (en/fr/de/…) not in LANG_LABEL's en-us/fr-fr keys, so
        # map them to display names here.
        pocket_lang = {"en": "English", "fr": "French", "de": "German",
                       "es": "Spanish", "it": "Italian", "pt": "Portuguese"}
        for name, lang in pk_engine.voices():
            items.append({"id": name, "lang": lang,
                          "lang_label": pocket_lang.get(lang, lang),
                          "gender": "catalog", "section": "Pocket Voices"})
        # Cloned reference clips — usable only when the cloning weights are loaded.
        # Listed either way so the user sees their clones; the UI can disable them
        # when cloning is off.
        #
        # List only what synthesis can actually resolve. This glob and
        # hd_voice_path used to disagree about the id grammar, so a clip named
        # "My Sam.wav" was offered in the picker and then refused by /synthesize
        # with a 400 for a voice the user could plainly see. The app no longer
        # mints such ids, but clips written by older builds are still on disk;
        # one guard for both answers is what keeps the two from drifting again.
        for p in sorted(hd_voices_dir().glob("*.wav")):
            if hd_voice_path(p.stem) is None:
                continue
            items.append({"id": p.stem, "lang": "any", "lang_label": "Cloned",
                          "gender": "ref", "section": "✨ Cloned",
                          "needs_cloning": True})
        return {"voices": items, "count": len(items),
                "cloning": pk_engine.has_cloning,
                "cloning_installed": cloning_weights_ready()}
    items = []
    for v in engine.voices():
        lang = lang_for_voice(v)
        gender = "female" if v[1] == "f" else "male"
        items.append({
            "id": v,
            "lang": lang,
            "lang_label": LANG_LABEL.get(lang, lang),
            "gender": gender,
        })
    return {"voices": items, "count": len(items)}


@app.get("/models")
def models():
    return {
        "models_dir": str(engine.models_dir),
        "model_file": {"name": engine.model_path.name, "present": engine.model_path.exists(),
                       "bytes": engine.model_path.stat().st_size if engine.model_path.exists() else 0},
        "voices_file": {"name": engine.voices_path.name, "present": engine.voices_path.exists(),
                        "bytes": engine.voices_path.stat().st_size if engine.voices_path.exists() else 0},
    }


def _segment_synth(req: SynthReq, times: Optional[list] = None):
    """Return a `synth(text) -> ndarray` bound to the requested engine. Kokoro adds the
    word times of each text to `times`; Pocket has none to give."""
    if req.engine == "pocket":
        if not pk_engine.load():
            raise HTTPException(503, pk_engine.error or "Pocket engine not available")
        # Resolve voice id. A user's explicit clone wins over a same-named catalog
        # voice when cloning is usable; otherwise fall back to the catalog (so a
        # clone named like a catalog voice still speaks when cloning is off),
        # and only 403 when a clone is the sole match but cloning isn't loaded.
        ref = hd_voice_path(req.voice)
        if ref is not None and pk_engine.has_cloning:
            target = str(ref)
        elif req.voice in CATALOG_NAMES:
            target = req.voice
        elif ref is not None:
            # Name the remedy the app actually has. This used to tell the user to
            # add a Hugging Face token and accept Kyutai's terms, a flow that no
            # longer exists (the weights come from our own CC-BY-4.0 mirror).
            raise HTTPException(403, "voice cloning is not installed. Enable it in "
                                "Settings ▸ Voices ▸ Clone a voice")
        else:
            raise HTTPException(400, f"voice '{req.voice}' not found")
        # A clone is a path, so it finds no level and plays as its recording does.
        loudness = voice_levels.POCKET.get(target)
        return lambda text: voice_levels.level(pk_engine.synth(text, target, req.speed), loudness, req.pitch)
    # default: Kokoro
    if engine.kokoro is None:
        engine.load()
    if engine.kokoro is None:
        raise HTTPException(503, engine.error or "engine not loaded")
    loudness = voice_levels.KOKORO.get(req.voice)
    return lambda text: voice_levels.level(
        engine.synth(text, req.voice, req.speed, req.lang, *([times] if times is not None else [])), loudness, req.pitch)


@app.post("/engines/pocket/warm")
def warm_pocket(voice: str = Query("")):
    """Pre-load the Pocket model + a voice so the first read is fast. Called when
    the user switches to the Pocket engine."""
    if not pk_engine.available():
        raise HTTPException(503, "Pocket engine not installed")
    # A catalog name warms directly; otherwise resolve a cloned reference clip.
    target = voice if voice in CATALOG_NAMES else (
        str(hd_voice_path(voice)) if voice and hd_voice_path(voice) else "")
    ok = pk_engine.warm(target)
    return {"warm": ok, "loaded": pk_engine.model is not None,
            "cloning": pk_engine.has_cloning, "voice": voice}


# SHA-256 of each CMU ARCTIC clip we fetch, keyed "<spk>_<n>". festvox.org
# serves no HTTPS (port 443 refused), so the clips come over plain HTTP — a MITM
# could otherwise swap the voice-conditioning reference and poison all HD synth
# for that persona. Pinning the digest makes the transport untrusted: a swapped
# file fails the check and is discarded. These are immutable canonical research
# files; bump only if the speaker set changes.
STARTER_SHA256 = {
    "slt_0001": "7862eb2cccb56875910f6bf46f9b8d26dac36e7672829aabe3956b0837ae122e",
    "slt_0002": "d09c9367d7e756cb5f6854d4e8a279e6e6e543fafeb4d04b32757c639f7f38d3",
    "slt_0003": "0b32e00846e132826f46d7e5cabb2d8b370a5dc654bac0447cb63285f81cc413",
    "slt_0004": "2a653cf74346ff24690f8a2abcff5091b81463f277b0062c851031a293f25167",
    "slt_0005": "f93c823f955875d2389ae0f731a95128afb1ee096df7614e063e8b4b5695801d",
    "clb_0001": "c8d628cd73028ebd30741da8d49bcc18a28c67bb9d0dca2c94b72a13e2ac1545",
    "clb_0002": "032ffd806fdae5b3173ee944479f064d5662ed042d6ffdb24c0091311d1c04be",
    "clb_0003": "224c1376c65a65720b75a51bb1df12ded17b306b828c3133fc01d0a8875e8507",
    "clb_0004": "61a48dcd39039227645b9d9eae7c2fd37a2ca54b4ab78c5dafb04a8eb026ee4c",
    "clb_0005": "9ee3ec38d5096b65ad4e90f9ac81f5ea7015a5e5cf46560c30de1940f42a1004",
    "bdl_0001": "2594562568c97203d6c3c2c2ff87b9a7c62389100a014934ab0ad39d15af0384",
    "bdl_0002": "88b2c3f29f696637ec34f8a031964920d7e187a903ba88fd720d3cb1b0d50c2a",
    "bdl_0003": "6bf2ec5e40a8a01a690d7aa5d1aa3a1489baae614850c7a716bf00092b005028",
    "bdl_0004": "9014c7af0c450ffab8a64f211559ed6eb61d1eb6c8a8288cca40325e64f702e7",
    "bdl_0005": "b654e28a68b0f49d40f715744f99f4bba338b1f66e61b58e428588e886d8fa1f",
    "rms_0001": "728ae021d1f21042abe3cde8c9c100fd2ade82a5a5db56ae412b9c7d99355aa9",
    "rms_0002": "a8067145cf402d06b0e97600a137aa3bb0079b857acd0962b2dccfb442dc6d5f",
    "rms_0003": "c99fc0cd44894394e3c5f206928e5271e02162f55eca89e913a3e8baf94f15f3",
    "rms_0004": "5b038c0b4acf5b5193e97274ac547f03ee399c2bd65cc08a29df80f263fedfa3",
    "rms_0005": "3b6d28a4eb6b0feb56fb0f4f6eaca1e714d69119a824918c716620912ce011ea",
    "jmk_0001": "71b1eceea11f82a9b1b0d1658753e572ec5f4dab524ff60ddfc25b6452131686",
    "jmk_0002": "0350a354c40ac035186d773f3e47ec23c3321b40c53848ee4b076f6dd28aa32d",
    "jmk_0003": "e59e893cbe96481cd645755512392447dc3f55d5e2afc052bf4a2a9884d6445d",
    "jmk_0004": "7f118f87a68d8e7592df7791cffa1e8e4a414c615a0ac557a7b5570eb0732f63",
    "jmk_0005": "a2b444edcf99bf19fde11306086bffb5c9e220b2a5d8e77c0615d09a7a7dbfdc",
    "awb_0001": "d1ebf15b59fb1887bb0282bbff508c1db28a706b98cfa8a683a85a98fe2b7567",
    "awb_0002": "26d811548f811128ebe3e969fe0fa74f91c5fad9097e2057f16ffbe4af0e0105",
    "awb_0003": "ad01ac37983ff61b251115e0461a36cd7af014f432084313a2c00205443c3d70",
    "awb_0004": "896c6fb751391a4e25117acb57f17436f44ec71932d2c9af69556c4adb1caa40",
    "awb_0005": "e525cf1c4e98b15b5e9aa191897534aed9e69163d67f6b14de86179db08b6b85",
    "ksp_0001": "1f7c300199340733daf09fb440c64517047124c2703048a3c6b965a39e17553a",
    "ksp_0002": "2ff5029c6f4ded953b9bb964935913f639e8d6b021fc7c7428d15e605dcab06d",
    "ksp_0003": "0af26fb7e5488ee9536b0e0ae0c56be9f8a598e190faf5c1088d3a6697719708",
    "ksp_0004": "64af85ce3acf67081178bf9c54bad4dd500743343b1cd7787369347d36c8676b",
    "ksp_0005": "dbaf077726b438247124a1da8a93159fb314f1980c14463307bf49297a380fea",
}

# (voice id, cmu speaker, description) and the five clips concatenated per voice.
# Module-level so the integrity check and the fetch loop share one source of
# truth — and so the guard below can prove every requested clip has a pin.
STARTER_VOICES = [
    ("Aria", "slt", "US female"), ("Clara", "clb", "US female"),
    ("Ben", "bdl", "US male"), ("Cole", "rms", "US male"),
    ("Jake", "jmk", "Canadian male"), ("Angus", "awb", "Scottish male"),
    ("Ravi", "ksp", "Indian male"),
]
STARTER_CLIP_IDS = ("0001", "0002", "0003", "0004", "0005")  # zero-padded, matches key format
# Reachability guard: every clip the fetch loop will request must have a pinned
# digest, else `.get()` returns None and a genuine clip is silently rejected.
assert all(
    f"{spk}_{n}" in STARTER_SHA256
    for _, spk, _ in STARTER_VOICES
    for n in STARTER_CLIP_IDS
), "STARTER_SHA256 is missing a pin for a clip the fetch loop requests"


@app.post("/voices/hd/starters")
def fetch_starter_voices():
    """Download a few clean, openly-licensed reference voices (CMU ARCTIC,
    free to use) into hd-voices. Streams progress. Uses stdlib only."""
    import hashlib
    import urllib.request
    base = "http://festvox.org/cmu_arctic/cmu_arctic"
    voices = STARTER_VOICES
    voices_dir = hd_voices_dir()   # the directory; per-voice files are voices_dir/<id>.wav

    def concat_wavs(paths: list[Path], out: Path) -> None:
        frames = b""
        params = None
        for p in paths:
            with wave.open(str(p), "rb") as w:
                params = params or w.getparams()
                frames += w.readframes(w.getnframes())
        with wave.open(str(out), "wb") as w:
            w.setnchannels(params.nchannels); w.setsampwidth(params.sampwidth)
            w.setframerate(params.framerate); w.writeframes(frames)

    def gen() -> Iterator[bytes]:
        import shutil
        import tempfile
        for vid, spk, desc in voices:
            out = voices_dir / f"{vid}.wav"
            if out.exists():
                yield f"skip {vid} (exists)\n".encode(); continue
            yield f"fetching {vid} ({desc})...\n".encode()
            tmp = None
            clips = []
            try:
                # Temp dir on the SAME filesystem as the destination (inside
                # voices_dir, a real directory) so the final shutil.move is an
                # atomic rename, not a cross-device copy+delete. Inside the try so
                # an mkdtemp failure yields a clean "failed" line, not a 500.
                tmp = Path(tempfile.mkdtemp(dir=voices_dir))
                for n in STARTER_CLIP_IDS:
                    url = f"{base}/cmu_us_{spk}_arctic/wav/arctic_a{n}.wav"
                    cp = tmp / f"{n}.wav"
                    # urlopen(timeout=) — urlretrieve has no timeout, so a stalled
                    # connection would hang the worker thread indefinitely.
                    # Bounded read: over plain HTTP a MITM could stream unbounded
                    # bytes and exhaust the disk. Clips are <200 KB; cap well above.
                    with urllib.request.urlopen(url, timeout=30) as r, open(cp, "wb") as f:
                        cap, got = 8 * 1024 * 1024, 0
                        while chunk := r.read(64 * 1024):
                            got += len(chunk)
                            if got > cap:
                                raise ValueError(f"clip exceeds {cap} byte cap (truncated/hostile?)")
                            f.write(chunk)
                    # Integrity gate over untrusted HTTP: reject a swapped clip
                    # before it becomes a voice reference.
                    digest = hashlib.sha256(cp.read_bytes()).hexdigest()
                    expected = STARTER_SHA256.get(f"{spk}_{n}")
                    if digest != expected:
                        raise ValueError(
                            f"checksum mismatch for {spk} a{n} "
                            f"(got {digest[:12]}…, expected {str(expected)[:12]}…)"
                        )
                    clips.append(cp)
                # Concat into tmp, then atomically move into place. A failure in
                # concat_wavs or a client disconnect (GeneratorExit) mid-write
                # must not leave a partial file at `out` — the exists() check
                # above would otherwise treat it as a finished install forever.
                tmp_out = tmp / "concat.wav"
                concat_wavs(clips, tmp_out)
                shutil.move(str(tmp_out), str(out))
                yield f"  installed {vid}\n".encode()
            except Exception as e:  # noqa: BLE001
                yield f"  failed {vid}: {e}\n".encode()
            finally:
                if tmp is not None:
                    shutil.rmtree(tmp, ignore_errors=True)
        yield b"[done]\n"

    return StreamingResponse(gen(), media_type="text/plain")


# Terminates a complete PCM stream. HTTP/1.1 gives a streaming body no way to
# retract its 200 once the first byte is out, and aborting is NOT detectable on
# the wire: uvicorn finishes the chunked body with a clean `0\r\n\r\n` even when
# the generator raises (verified with a raw socket), so the client reads a
# truncated read as a finished one. An in-band footer is the only signal that
# survives — present means every segment was synthesized, absent means the read
# died partway and the client must surface it as failed.
#
# The client is told to expect it via the `X-Stream-Footer` response header, so a
# newer app talking to an older sidecar (BackendManager reuses a running backend)
# just skips the check instead of failing every read.
STREAM_FOOTER = b"YEND"


def mark(text: str, samples: int, silence: int, times: Optional[list]) -> bytes:
    """What the next `samples` + `silence` samples of a marked stream are: `M`, a
    little-endian uint32 length, and JSON. `times` is [start, end] in seconds for each
    whitespace-separated word of `text`, or null when the engine cannot tell."""
    body = json.dumps({"text": text, "samples": samples, "silence": silence, "times": times}).encode()
    return b"M" + len(body).to_bytes(4, "little") + body


def _prepared_key(req: SynthReq, text: str) -> tuple:
    """Everything that changes how `text` sounds. A clone's own file is in it, because it
    can be recorded again under the same name."""
    clip = hd_voice_path(req.voice) if req.engine == "pocket" else None
    return (req.engine, req.voice, clip and (clip.stat().st_mtime, pk_engine.has_cloning),
            req.lang, req.speed, req.pitch, text)


@app.post("/prepare")
def prepare(req: SynthReq):
    """Make the speech of a text that will probably be read soon, and keep it in memory
    (prepared.py). Answers with a line for each sentence, its length in seconds. Hanging
    up, or any read, ends it after the sentence it is at."""
    segments = segment_text(req.text)
    if not segments:
        raise HTTPException(400, "no speakable text")
    times: list = []
    do_synth = _segment_synth(req, times)

    def one(i: int) -> Sentence:
        samples = do_synth(segments[i][0])
        return Sentence(np.frombuffer(pcm16(samples), dtype=np.int16), times[-1] if times else None)

    def gen() -> Iterator[bytes]:
        try:
            for made in prepared.make([_prepared_key(req, text) for text, _ in segments], one):
                yield b"%.2f\n" % (len(made.pcm) / SAMPLE_RATE)
        except Exception as e:  # noqa: BLE001  the read will make it, and say what is wrong
            log.error("preparing speech failed: %s", type(e).__name__)
            yield b"failed\n"

    return StreamingResponse(gen(), media_type="text/plain")


@app.post("/synthesize")
def synthesize(req: SynthReq, format: str = Query("pcm")):
    if not req.text.strip():
        raise HTTPException(400, "empty text")

    segments = segment_text(req.text)
    if not segments:
        raise HTTPException(400, "no speakable text")
    prepared.halt()   # somebody waits for this one
    if req.quick_start and format != "wav":
        segments = quick_segments(segments, lambda text: prepared.get(_prepared_key(req, text)) is not None)
    times: list = []
    synth = _segment_synth(req, times) if req.marks else _segment_synth(req)

    def do_synth(text: str) -> np.ndarray:
        found = prepared.get(_prepared_key(req, text)) if format != "wav" else None
        if found is None:
            return synth(text)
        if req.marks:
            times.append(found.times)
        return found.pcm

    # Couple pauses to speed: faster speech -> proportionally shorter gaps, so
    # cadence stays natural at any speed. pause_scale is the user's multiplier.
    scale = max(0.0, req.pause_scale) / max(0.25, req.speed)

    def silence(seconds: float) -> np.ndarray:
        n = int(SAMPLE_RATE * seconds * scale)
        return np.zeros(n, dtype=np.float32) if n > 0 else np.zeros(0, dtype=np.float32)

    if format == "wav":
        parts: list[np.ndarray] = []
        for text, gap in segments:
            parts.append(do_synth(text))
            if gap > 0:
                parts.append(silence(gap))
        joined = np.concatenate(parts) if parts else np.zeros(0, np.float32)
        data = wav_bytes(joined)
        return Response(content=data, media_type="audio/wav",
                        headers={"Content-Disposition": "attachment; filename=yap.wav"})

    # Synthesize the first segment BEFORE the response starts. Once a body is
    # streaming the status code is already sent and cannot be taken back, so this
    # is the only point where a synthesis failure can still be reported properly.
    # It also catches the common case by construction: a failure here is almost
    # always systemic (model unloaded, unknown voice, cloning unavailable), which
    # used to produce a 200 with an empty body that the app read as a finished
    # read.
    try:
        first = do_synth(segments[0][0])
    except HTTPException:
        raise
    except Exception as e:  # noqa: BLE001
        log.error("synth segment 0 failed: %s", e)
        raise HTTPException(500, f"synthesis failed: {e}") from e

    def gen() -> Iterator[bytes]:
        samples = first
        for i, (text, gap) in enumerate(segments):
            if i > 0:
                try:
                    samples = do_synth(text)
                except Exception as e:  # noqa: BLE001
                    # Abort instead of skipping. Skipping spoke a document with
                    # holes in it and still finished as a clean 200, so the app
                    # announced a successful read. Returning here withholds the
                    # footer, which is what tells the client the read failed.
                    log.error("synth segment %d failed, aborting stream: %s", i, e)
                    return
            rest = silence(gap) if gap > 0 else silence(0)
            if req.marks:
                yield mark(text, len(samples), len(rest), times[-1] if times else None)
            yield pcm16(samples)
            if gap > 0:
                yield pcm16(rest)
        yield STREAM_FOOTER

    return StreamingResponse(gen(), media_type="application/octet-stream",
                             headers={**({"X-Marks": "1"} if req.marks else {}),
                                      "X-Sample-Rate": str(SAMPLE_RATE),
                                      "X-Chunks": str(len(segments)),
                                      "X-Engine": req.engine,
                                      "X-Stream-Footer": STREAM_FOOTER.decode()})


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8766)
    default_models = os.environ.get("YAP_MODELS_DIR") or os.environ.get("PARLEY_MODELS_DIR") or str(
        Path.home() / "Library/Application Support/Yap/models")
    p.add_argument("--models-dir", default=default_models)
    p.add_argument("--provider", default=os.environ.get("YAP_PROVIDER") or os.environ.get("PARLEY_PROVIDER", "auto"),
                   help="auto | cpu | coreml")
    p.add_argument("--no-preload", action="store_true")
    args = p.parse_args()

    global engine
    mdir = Path(args.models_dir).expanduser()
    mdir.mkdir(parents=True, exist_ok=True)
    engine = Engine(mdir, provider_mode=args.provider)
    if not args.no_preload:
        engine.load()

    import uvicorn
    log.info("serving on http://%s:%d (models: %s)", args.host, args.port, mdir)
    # KEEP_ALIVE, not a default: /synthesize is read at PLAYBACK rate.
    #
    # The app deliberately stalls its read while more than ~10s of audio is
    # queued ahead of the listener (AudioPlayer.gate), so a response the server
    # finished writing is still draining out of the socket buffer for as long as
    # it takes to *hear* it. uvicorn's 5s default starts its idle timer the
    # moment the body is written and then closes the connection out from under
    # that drain: the client gets NSURLErrorNetworkConnectionLost and loses
    # every byte still in flight — measured at 7.5s of speech on a 124.7s read,
    # i.e. the voice stops a few sentences before the end, with no error the
    # listener ever sees. Long reads only; short ones finish draining inside the
    # 5s window, which is why this survived until reads got backpressured.
    # Regression probe: `Yap --tailtest <file>`.
    uvicorn.run(app, host=args.host, port=args.port, log_level="warning",
                timeout_keep_alive=KEEP_ALIVE)


if __name__ == "__main__":
    sys.exit(main())
