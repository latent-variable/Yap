# Releases, full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

Versioned in `app/Resources/Info.plist` (`CFBundleShortVersionString`).
`make_dmg.sh` reads it for the DMG name. App is ad-hoc signed, not notarized.
Three install paths exist (see README): Homebrew cask, DMG + `xattr -cr`,
build-from-source.

`scripts/release.sh` never writes to `main` of either repo. Two steps:

```bash
scripts/release.sh prepare X.Y.Z [--dry-run]   # branch release/vX.Y.Z in Yap AND the tap
scripts/release.sh publish X.Y.Z [--yes] [--no-install] [--dry-run]
```

- **prepare** creates both branches with `worktree.sh`, bumps the version,
  builds the DMG from the committed tree, bumps the cask (`version` + `sha256`),
  and opens one PR in each repo. Merge the Yap PR with `pr merge --keep-worktree`:
  publish needs its DMG (prepare refuses if `release/vX.Y.Z` already exists).
- **publish** is the separate, owner-gated step. It refuses unless `origin/main`
  carries the version with the exact tree the DMG was built from, the Yap PR is
  merged, the tap PR's cask has the DMG's sha256, and the tap PR passes `pr merge --dry-run` (as `--self-reviewed`, since the tap is outside the reviewer's coverage). Then it tags that verified
  commit, uploads the DMG, and merges the tap PR with `pr merge`. Last, it runs
  `install_local.sh` from the release worktree, so this Mac runs the version it
  just published; a local test build never carries the new number, and the update
  check would otherwise offer the release it just shipped (`--no-install` skips
  it; a failed reinstall only warns). Without `--yes` it only prints
  the plan. If main moved after prepare, rerun prepare.

Refresh an existing release's binary in place:
`gh release upload vX.Y.Z dist/Yap-X.Y.Z.dmg --clobber`. The cask's
`postflight` runs `xattr -cr`, so `brew install --cask latent-variable/tap/yap`
installs with no Gatekeeper prompt; skipping the tap PR leaves brew users on
the old version.
