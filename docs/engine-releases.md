# Engine releases

startdgx pins the engine (`ENGINE_REPO`, `ENGINE_TAG` in `bin/startdgx`) to a tag on the bmaltais fork of omarchy-local-ai.

## Fork branch

- Keep the DGX OS support (PR #15) and the remote-machines changes as separate commits, so each can be dropped or sent upstream on its own.
- Merge omacom `master` (remote `origin`) into the branch; don't rebase.
- After each merge, run `tests/engine-test.sh` and `./omarchy-local-ai validate .`.
  Never test the engine by invoking it against a real machine from an agent
  session; the owner verifies Update on the Spark after the pin lands.

## Releasing

1. Run `scripts/release-engine vX.Y.Z-dgx.N [fork-path]`. It checks the tag format, a clean tree, that upstream's newest release (the highest `vX.Y.Z` tag on `origin`, fetched first) is merged, though master's unreleased work past it need not be, that the tag names the upstream release HEAD contains (the highest upstream `vX.Y.Z` tag reachable: `v0.6.4-dgx.1` for a branch holding `v0.6.4`), and that `tests/engine-test.sh` passes, then creates the tag locally and prints its commit. It never pushes.
2. Push the tag with the command it prints (`git push fork <tag>`).
3. Bump `ENGINE_TAG` in `bin/startdgx` and commit.
