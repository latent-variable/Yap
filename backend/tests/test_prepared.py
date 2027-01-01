"""Speech made ahead: what is kept, for how long, and that a read never waits for it
longer than one sentence. No model: the engine is a stand-in."""
import threading

import numpy as np
import pytest

import server
from prepared import Prepared, Sentence


def sentence(n=100, fill=1):
    return Sentence(np.full(n, fill, dtype=np.int16), None)


def test_what_was_made_is_found_and_made_once():
    p, made = Prepared(), []

    def synth(i):
        made.append(i)
        return sentence(fill=i + 1)

    assert len(list(p.make(["a", "b"], synth))) == 2
    assert p.get("b").pcm[0] == 2 and p.get("c") is None
    assert len(list(p.make(["a", "b", "c"], synth))) == 3
    assert made == [0, 1, 2]


def test_it_goes_after_a_while_also_when_nobody_asks():
    now = [0.0]
    p = Prepared(keep=10, clock=lambda: now[0])
    list(p.make(["a"], lambda i: sentence()))
    p._timer.cancel()
    now[0] = 9
    assert p.get("a") is not None
    now[0] = 10
    p._sweep()
    assert p.bytes == 0 and p._timer is None


def test_each_goes_when_its_own_time_is_up():
    now = [0.0]
    p = Prepared(keep=10, clock=lambda: now[0])
    list(p.make(["a"], lambda i: sentence()))
    now[0] = 1
    list(p.make(["b"], lambda i: sentence()))
    p.get("a")   # found last, and still the older one
    p._timer.cancel()
    assert p._timer.interval == 10
    now[0] = 10
    p._sweep()
    p._timer.cancel()
    assert list(p._items) == ["b"] and p._timer.interval == 1
    now[0] = 11
    p._sweep()
    assert p.bytes == 0 and p._timer is None


def test_the_oldest_goes_when_it_is_full():
    p = Prepared(limit=600)
    list(p.make(["a", "b"], lambda i: sentence()))
    list(p.make(["c", "d"], lambda i: sentence()))
    assert p.bytes == 600
    assert p.get("a") is None and all(p.get(k) for k in "bcd")


def test_a_long_text_keeps_its_beginning_and_stops():
    p, made = Prepared(limit=600), []
    list(p.make(list("abcdefgh"), lambda i: made.append(i) or sentence()))
    assert all(p.get(k) for k in "abc") and p.get("d") is None
    assert made == [0, 1, 2, 3]


def test_a_read_ends_it_after_the_sentence_it_is_at():
    p, made = Prepared(), []

    def synth(i):
        made.append(i)
        p.halt()   # he presses while the first is being made
        return sentence()

    list(p.make(["a", "b", "c"], synth))
    assert made == [0] and p.get("a") is not None


def test_a_read_waits_for_its_own_sentence_and_for_no_other():
    p, go, begun = Prepared(), threading.Event(), threading.Event()

    def synth(i):
        begun.set()
        assert go.wait(5)
        return sentence(fill=7)

    maker = threading.Thread(target=lambda: list(p.make(["a", "b"], synth)))
    maker.start()
    assert begun.wait(5)
    p.halt()
    assert p.get("b") is None, "it does not wait for a sentence nobody is making"
    got = []
    reader = threading.Thread(target=lambda: got.append(p.get("a")))
    reader.start()
    go.set()
    reader.join(5)
    maker.join(5)
    assert got[0].pcm[0] == 7


def test_a_sentence_that_fails_leaves_nobody_waiting():
    p = Prepared()

    def synth(i):
        raise RuntimeError("no")

    with pytest.raises(RuntimeError):
        list(p.make(["a"], synth))
    assert p.get("a") is None and p.bytes == 0


# ── through the endpoints ───────────────────────────────────────────────────

@pytest.fixture
def made(monkeypatch):
    """The texts the stand-in engine was asked for."""
    texts = []

    def bound(req, times=None):
        def synth(text):
            texts.append(text)
            if times is not None:
                times.append([[0.0, 0.1]])
            return np.linspace(-0.5, 0.5, 240 * len(text), dtype=np.float32)
        return synth

    monkeypatch.setattr(server, "_segment_synth", bound)
    monkeypatch.setattr(server, "prepared", Prepared())
    return texts


async def _body(response):
    return b"".join([part async for part in response.body_iterator])


def body(response):
    import asyncio
    return asyncio.run(_body(response))


TEXT = "The first one. The second one. The third one."


@pytest.mark.parametrize("marks", [True, False])
def test_a_prepared_read_is_the_same_to_the_last_byte_and_makes_nothing(made, marks):
    req = dict(text=TEXT, voice="af_heart", marks=marks)
    plain = body(server.synthesize(server.SynthReq(**req), format="pcm"))
    made.clear()
    lines = body(server.prepare(server.SynthReq(text=TEXT, voice="af_heart"))).split()
    assert len(lines) == len(made) == 3
    made.clear()
    assert body(server.synthesize(server.SynthReq(**req), format="pcm")) == plain
    assert made == []


def test_a_failure_is_told_and_what_was_made_before_it_stays(made, monkeypatch):
    def bound(req, times=None):
        def synth(text):
            if "second" in text:
                raise RuntimeError("no")
            return np.zeros(240, dtype=np.float32)
        return synth

    monkeypatch.setattr(server, "_segment_synth", bound)
    assert body(server.prepare(server.SynthReq(text=TEXT, voice="af_heart"))) == b"0.01\nfailed\n"
    assert server.prepared.bytes == 480


def test_a_read_that_begins_later_uses_the_rest(made):
    body(server.prepare(server.SynthReq(text=TEXT, voice="af_heart")))
    made.clear()
    body(server.synthesize(server.SynthReq(text="one. The second one. The third one.", voice="af_heart"), format="pcm"))
    assert made == ["one."]


@pytest.mark.parametrize("other", [{"voice": "am_puck"}, {"pitch": -1.0}, {"lang": "en-gb"}, {"speed": 1.5}])
def test_another_voice_is_another_sound(made, other):
    body(server.prepare(server.SynthReq(text=TEXT, voice="af_heart")))
    made.clear()
    body(server.synthesize(server.SynthReq(**{"text": TEXT, "voice": "af_heart", **other}), format="pcm"))
    assert len(made) == 3


def test_an_export_is_made_afresh(made):
    body(server.prepare(server.SynthReq(text=TEXT, voice="af_heart")))
    made.clear()
    assert server.synthesize(server.SynthReq(text=TEXT, voice="af_heart"), format="wav").body[:4] == b"RIFF"
    assert len(made) == 3


# ── a quick start ───────────────────────────────────────────────────────────

LONG = ("When the last of the boats had come back to the harbour, "
        "the lamps along the pier were lit one after another for the night.")


def read(made, text, **more):
    made.clear()
    body(server.synthesize(server.SynthReq(text=text, voice="af_heart", **more), format="pcm"))
    return list(made)


def test_a_long_first_sentence_is_cut_only_when_asked(made):
    assert read(made, LONG) == [LONG]
    assert read(made, LONG + " Then all was quiet.", quick_start=True) == [
        "When the last of the boats had come back to the harbour,",
        "the lamps along the pier were lit one after another for the night.",
        "Then all was quiet."]


def test_a_sentence_already_made_is_left_whole(made):
    body(server.prepare(server.SynthReq(text=LONG, voice="af_heart")))
    assert read(made, LONG, quick_start=True) == []


PADDING = " and then the long quiet evening went on for a while longer than anyone had expected"


@pytest.mark.parametrize("sentence", [
    "Short, so it stays whole.",
    "This sentence has no mark at all where it could be cut and so it goes on" + PADDING,
    "Too early, this mark is far too close to the beginning to be of use" + PADDING,
    "The full count of everything on the shelves that morning came to 1,000" + PADDING,
    "They met on a day that everyone there remembers well, May 3, 2024" + PADDING,
    "Bring the usual things for a day out, such as maps, water, etc.," + PADDING,
    'She stood up and said to the room, "If you are ready, we can begin' + PADDING + '."',
    "She stood up and said to the room, “If you are ready, we can begin" + PADDING + ".”",
    "She stood up and said to the room, 'If you are ready, we can begin" + PADDING + ".'",
    "if you are all quite ready now, we can begin\u201d she said" + PADDING,
])
def test_where_it_is_never_cut(sentence):
    end = server.quick_cut(sentence)
    assert end is None or sentence[:end] in (
        "She stood up and said to the room,",
        "They met on a day that everyone there remembers well,",
        "Bring the usual things for a day out, such as maps, water,")


@pytest.mark.parametrize("first", [
    "The shop is open every day of the week, except on Mondays;",
    "There is one thing left to do before we can all go home:",
    "It's the keeper's job to see that the gate is shut at dusk,",
])
def test_where_it_is_cut(first):
    assert server.quick_cut(first + PADDING) == len(first)
