#!/usr/bin/env bash
# How well does dictation hear, and how fast does the text land? Real recorded
# speech with known text (LibriSpeech dev-clean-2: public-domain LibriVox readings,
# CC BY 4.0) through the app's real capture queues and decode path. Opens no
# microphone and touches no running Yap.
#
#   bash scripts/dictation_measure.sh              # words: every kind, ~2 min
#   bash scripts/dictation_measure.sh --delay      # delay: two at a time in real time, ~1 min
#   bash scripts/dictation_measure.sh --delay --busy 4   # the same on a busy Mac
#   bash scripts/dictation_measure.sh --sweep      # phrases the model skips, over ~1,900 cuts; --sweep 7 is faster
#   ... --verbose          what was said and what came back, where they differ
#   ... --kinds quiet,pauses   only these (list: DictationMeasure.kinds)
#   ... --cut-start 170    lose the first 170 ms, as a mic that opens late does
set -euo pipefail
cd "$(dirname "$0")/.."

CACHE="$HOME/Library/Caches/Yap-measure"
SPEECH="$CACHE/LibriSpeech"
SHA=176ec501490eced2d6c1f89f4f0ddc7dfe799e649e5322f8ba49fe3ff50c8012
if [ ! -d "$SPEECH/dev-clean-2" ]; then
  mkdir -p "$CACHE"
  part="$(mktemp -d "$CACHE/part.XXXXXX")"
  curl -fL --progress-bar -o "$part/speech.tgz" https://www.openslr.org/resources/31/dev-clean-2.tar.gz
  echo "$SHA  $part/speech.tgz" | shasum -a 256 -c - >/dev/null
  tar xzf "$part/speech.tgz" -C "$part"
  mv "$part/LibriSpeech" "$SPEECH"
  # The archive stays in the cache folder: small, and a cleaner clears it.
fi

args=()
for a in "$@"; do
  if [ "$a" = --delay ]; then args+=(--kinds delay,delaylong --workers 2); else args+=("$a"); fi
done
(cd app && swift build --disable-keychain -c release >&2)
YAP="$(cd app && swift build -c release --show-bin-path)/Yap"
if [ "${1:-}" = --sweep ]; then
  export YAP SPEECH
  n="${2:-4}"   # processes at once; each loads the model
  out="$(for ((i = 0; i < n; i++)); do echo "$i/$n"; done | xargs -P "$n" -I{} sh -c '"$YAP" --dictsweep "$SPEECH" {} 2>/dev/null')"
  echo "$out"
  echo "$out" | grep " repairs " | tr / ' ' | awk '{for(i=1;i<=NF;i++){
    if($i=="model"){a+=$(i+2)+$(i+4)} if($i=="repaired"){c+=$(i+2)+$(i+5);n+=$(i+3)+$(i+6)}
    if($i=="repairs")r+=$(i+1); if($i=="worse")w+=$(i+1)}}
    END{print NR" sessions, "n" decodes: phrase skipped by the model "a", left after repair "c"; repairs "r", made worse "w}'
  exit
fi
exec "$YAP" --dictmeasure "$SPEECH" ${args[@]+"${args[@]}"}
