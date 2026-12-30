"""Speech made before it is asked for, held in memory for a short while.

On a busy Mac speech is made slower than it is heard. A program that knows what will
probably be read next can have it made while nothing plays (`POST /prepare`), and the
read then takes each sentence from here. By sentence, so a read that begins in the
middle, or comes before all of it is made, still finds what there is.

Nothing here reaches the disk or a log.
"""
from __future__ import annotations

import threading
import time
from collections import OrderedDict
from typing import Callable, Hashable, Iterator, NamedTuple, Optional

import numpy as np


class Sentence(NamedTuple):
    pcm: np.ndarray          # int16, as it is sent
    times: Optional[list]    # of its words, when the engine can tell


class PreparationCapacityExceeded(Exception):
    """The requested preparation is larger than the in-memory cache."""


class Prepared:
    LIMIT = 8 * 1024 * 1024  # bytes: just under three minutes of speech
    KEEP = 15 * 60.0         # seconds

    def __init__(self, limit: int = LIMIT, keep: float = KEEP, clock: Callable[[], float] = time.monotonic):
        self._limit, self._keep, self._clock = limit, keep, clock
        # Never held while speech is being made: a read must be able to stop that.
        self._cond = threading.Condition()
        self._items: OrderedDict[Hashable, tuple[Sentence, float]] = OrderedDict()   # oldest first
        self._making: Optional[Hashable] = None
        self._turn = 0
        self._timer: Optional[threading.Timer] = None

    def halt(self) -> None:
        """A read begins: whatever is being prepared ends with the sentence it is at."""
        with self._cond:
            self._turn += 1
            self._cond.notify_all()

    def get(self, key: Hashable) -> Optional[Sentence]:
        """The sentence, or None. When it is just being made, it is waited for: making it
        a second time would take longer."""
        with self._cond:
            while self._making == key:
                self._cond.wait()
            self._forget()
            if key not in self._items:
                return None
            self._items.move_to_end(key)
            return self._items[key][0]

    def make(self, keys: list, synth: Callable[[int], Sentence]) -> Iterator[Sentence]:
        """Make what is not here yet, one after another, and give each as it is ready.
        Ends early when something else begins, or when one text would fill all of it."""
        with self._cond:
            self._turn += 1
            mine = self._turn
            self._cond.notify_all()
        used = 0
        for i, key in enumerate(keys):
            with self._cond:
                while self._making is not None and self._turn == mine:
                    self._cond.wait()
                if self._turn != mine:
                    return
                self._forget()
                found = self._items.get(key)
                if found is None:
                    self._making = key
            made = found[0] if found else None
            if made is None:
                try:
                    made = synth(i)
                finally:
                    with self._cond:
                        self._making = None
                        if made is not None and used + made.pcm.nbytes <= self._limit:
                            self._items[key] = (made, self._clock())
                            self._trim()
                        self._cond.notify_all()
            used += made.pcm.nbytes
            if used > self._limit:
                raise PreparationCapacityExceeded
            with self._cond:
                if key in self._items:
                    self._items.move_to_end(key)   # this text's own are the last to go
            yield made

    @property
    def bytes(self) -> int:
        with self._cond:
            return self._size()

    # Below: with the lock held.

    def _size(self) -> int:
        return sum(s.pcm.nbytes for s, _ in self._items.values())

    def _trim(self) -> None:
        while self._size() > self._limit:
            self._items.popitem(last=False)
        self._later()

    def _forget(self) -> None:
        old = self._clock() - self._keep
        for key in [k for k, (_, at) in self._items.items() if at <= old]:
            del self._items[key]

    def _later(self) -> None:
        """The memory is given back even when nobody asks again."""
        if self._timer is not None or not self._items:
            return
        self._timer = threading.Timer(self._keep / 3, self._sweep)
        self._timer.daemon = True
        self._timer.start()

    def _sweep(self) -> None:
        with self._cond:
            self._timer = None
            self._forget()
            self._later()
