#!/usr/bin/env bash
# The dependency gate, run before every merge: every committed lockfile checked
# against the OSV vulnerability database (npm, Python, Rust, Go, Swift and more),
# plus the OpenSSF malicious-package list. Under a second.
# Exit 0 clean, non-zero on a known vulnerability or on a scan that could not run.
# A finding is fixed first; one that cannot reach us goes in osv-scanner.toml with
# its reason and an expiry. A manifest that declares dependencies with no lockfile
# for them fails too: commit one (npm install writes it; uv lock for Python),
# because an unlocked project is invisible to the scan. A repo of scripts and prose,
# with no manifest that declares anything, has nothing to lock and passes.
# A repo whose lockfile lists zero packages is clean:
# osv-scanner exits 128 "No package sources found" there, so that one outcome is
# accepted, but only when the scanner reported reading a lockfile ("Scanned <file>
# and found 0 packages").
#
# The lockfiles come from git (tracked, plus new files git does not ignore), never
# from osv-scanner's own recursive walk. The walk applies every .gitignore from the
# filesystem root down, across repo boundaries, so a repo nested in a folder whose
# .gitignore lists it (the Adjutant workspace) scanned nothing at all. Asking git
# also keeps build output and node_modules out of the scan.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v osv-scanner >/dev/null || { echo "osv-scanner not installed: brew install osv-scanner" >&2; exit 1; }

# Lockfile and manifest names osv-scanner 2.x reads. A name missing here is a
# lockfile the gate never sees, so add it the day a repo needs it.
lock_re='(^|/)(package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lock|deno\.lock|requirements[^/]*\.txt|Pipfile\.lock|poetry\.lock|pdm\.lock|uv\.lock|pylock\.toml|Cargo\.lock|go\.mod|Gemfile\.lock|gems\.locked|composer\.lock|Package\.resolved|Podfile\.lock|pubspec\.lock|mix\.lock|conan\.lock|renv\.lock|gradle\.lockfile|buildscript-gradle\.lockfile|pom\.xml|packages\.lock\.json|packages\.config|cabal\.project\.freeze|stack\.yaml\.lock)$'
# Two calls: --recurse-submodules (a submodule's dependencies ship with this repo)
# cannot be combined with --others. A submodule that is not checked out lists nothing.
# NUL-separated (-z), so git never quotes a path: a quoted one would not match the
# names below and its lockfile would drop out of the scan in silence. The list goes
# through a temp file because $(...) cannot hold a NUL.
# The list is this script's own scratch: deleted, never trashed, and only the exact
# path mktemp returned (it runs in CI too, where ~/.agents/bin/scratch-drop is absent).
listing="$(mktemp)"; trap '[ -n "$listing" ] && [ -f "$listing" ] && rm -f -- "$listing"' EXIT
{ git ls-files -z --cached --recurse-submodules && git ls-files -z --others --exclude-standard; } >"$listing" \
  || { echo "audit-deps: could not list files from git; a scan we could not take is never a pass" >&2; exit 1; }
# Every manifest that declares dependencies needs a lockfile of its OWN ecosystem in
# its folder or one above it (a workspace keeps one lockfile at its root). Checked per
# manifest, because one lockfile anywhere let a second ecosystem's unlocked manifest
# through unseen (a package-lock.json beside a pyproject.toml). A manifest that
# declares nothing (a package.json of scripts, a pyproject.toml of tool settings, a
# Package.swift with no packages) has nothing to lock. go.mod is its own lockfile.
manifest_re='(^|/)(package\.json|deno\.jsonc?|pyproject\.toml|Pipfile|setup\.py|Cargo\.toml|Gemfile|gems\.rb|composer\.json|Package\.swift|Podfile|pubspec\.yaml|mix\.exs)$'
manifest_eco() {  # a manifest -> its ecosystem, or nothing when it declares no dependencies
  case "${1##*/}" in
    # A key followed by `{` with anything but `}` after it, or by a line end (a multi-line object).
    package.json) grep -qE '"(dependencies|devDependencies|optionalDependencies|peerDependencies)"[[:space:]]*:[[:space:]]*\{[[:space:]]*([^}[:space:]]|$)' "$1" && echo npm ;;
    deno.json|deno.jsonc) grep -qE '"imports"[[:space:]]*:' "$1" && echo deno ;;
    pyproject.toml) grep -qE '^[[:space:]]*(dependencies[[:space:]]*=[[:space:]]*\[[[:space:]]*([^][:space:]]|$)|\[tool\.poetry(\.group\.[^]]+)?\.dependencies\]|\[project\.optional-dependencies\]|\[dependency-groups\])' "$1" && echo py ;;
    setup.py) grep -q 'install_requires' "$1" && echo py ;;
    Pipfile) echo py ;;
    Cargo.toml) echo rust ;;
    Gemfile|gems.rb) echo ruby ;;
    composer.json) echo php ;;
    Package.swift) grep -q '\.package(' "$1" && echo swift ;;
    Podfile) echo pods ;;
    pubspec.yaml) echo dart ;;
    mix.exs) echo elixir ;;
  esac
  return 0   # a grep that found nothing is an answer ("declares none"), not an error under set -e
}
lock_ecos() {  # a lockfile name -> the ecosystems it locks
  case "$1" in
    package-lock.json|npm-shrinkwrap.json|yarn.lock|pnpm-lock.yaml|bun.lock) echo npm ;;
    deno.lock) echo deno ;;   # never npm: a package.json beside it needs its own lockfile
    requirements*.txt|Pipfile.lock|poetry.lock|pdm.lock|uv.lock|pylock.toml) echo py ;;
    Cargo.lock) echo rust ;;
    Gemfile.lock|gems.locked) echo ruby ;;
    composer.lock) echo php ;;
    Package.resolved) echo swift ;;
    Podfile.lock) echo pods ;;
    pubspec.lock) echo dart ;;
    mix.lock) echo elixir ;;
  esac
}
dir_of() { if [[ "$1" == */* ]]; then printf '%s' "${1%/*}"; else printf '.'; fi; }
# "<ecosystem>:<folder>" for every lockfile, between unit separators (no path holds one).
args=(); manifests=(); locked=$'\x1f'
while IFS= read -r -d '' f; do
  [[ -f "$f" ]] || continue   # a tracked file deleted in the tree
  if [[ "$f" =~ $lock_re ]]; then
    args+=(-L "./$f")
    for e in $(lock_ecos "${f##*/}"); do locked+="$e:$(dir_of "$f")"$'\x1f'; done
  fi
  [[ "$f" =~ $manifest_re ]] && manifests+=("$f")
done <"$listing"
unlocked=()
for m in ${manifests[@]+"${manifests[@]}"}; do
  e="$(manifest_eco "$m")"; [[ -n "$e" ]] || continue
  d="$(dir_of "$m")"
  while :; do
    [[ "$locked" == *$'\x1f'"$e:$d"$'\x1f'* ]] && continue 2
    [[ "$d" == . ]] && break
    d="$(dir_of "$d")"
  done
  unlocked+=("$m")
done
if (( ${#unlocked[@]} )); then
  echo "audit-deps: dependencies declared with no lockfile beside or above them; commit one so the scan can see them:" >&2
  printf '  %s\n' "${unlocked[@]}" >&2
  exit 1
fi
if (( ${#args[@]} == 0 )); then
  echo "audit-deps: no lockfile, and no dependency manifest declares anything: nothing to scan, clean"
  exit 0
fi

rc=0
out="$(osv-scanner scan source --config osv-scanner.toml "${args[@]}" 2>&1)" || rc=$?
printf '%s\n' "$out"
if [ "$rc" -eq 128 ] && grep -q 'No package sources found' <<<"$out" \
  && grep -qE '^Scanned .* and found 0 packages' <<<"$out"; then
  echo "audit-deps: lockfile present with 0 packages, nothing to scan: clean"
  exit 0
fi
exit "$rc"
