# Releasing

A release is a signed tag `vX.Y.Z` on a commit of `main`.
The `release` workflow runs on the tag and builds the static binaries for x86_64 and aarch64, tests each on its own architecture, checks the version line against the tag, and publishes the binaries with `SHA256SUMS`, software bills of materials and build provenance attestations.

`cog bump` does the mechanical part.
`cog.toml` runs `tools/release-prepare` before the bump commit, which builds `CHANGELOG.md` from `changelog.d/` with towncrier and sets the version wherever a program prints it or a download names it; the script's header lists the files.

## Steps

1. Branch from `main`: `git switch -c chore/release-X.Y.Z origin/main`.
2. Edit the previous-release prose in a commit of its own.
   The paragraph in `docs/orgmode/howto/install.org` records what the previous release lacks.
   The list in `docs/orgmode/reference/cli.org` records the options added since that release.
3. `cog bump --minor` (or `--patch`, `--major`, `--version X.Y.Z`).
   It runs the hook, commits `chore(version): X.Y.Z` and creates the tag on that commit.
   The hook runs `zig build` in this tree and then `zig-out/bin/eb-local __site release-prepare`.
   `zig` has to be on `PATH`.
   A missing `zig` stops the hook with status 127, and a failed `zig build` stops the hook with the build status.
   `cog bump --minor --dry-run` prints the version only.
4. Push the branch, open the pull request, and merge it with a merge commit once its checks pass, so the tagged commit is on `main`.
5. Push the tag: `git push origin vX.Y.Z`.
   To sign a tag cog left unsigned: `git tag -s -f vX.Y.Z -m "eb-local X.Y.Z" vX.Y.Z^{}` before pushing.
6. Check the release: two binaries, `SHA256SUMS`, the `.cdx.json` files, and `gh attestation verify FILE --repo stackhands/eb-local`.

A failed workflow publishes no release.
A tag on a commit outside the history of `main` fails in the `guard` job before anything is built.
Fix the cause, delete the tag locally and on the remote, and tag again.

## What protects a release

The ancestry check at the start of the `release` workflow stops a tag pushed on the wrong commit by mistake.
A person with write access can tag a commit carrying its own edited `release.yml`, and the workflow that runs is the one in the tagged commit, so that copy can drop the check.
Repository settings cover that case:

- a tag ruleset on `v*` that restricts who creates, moves or deletes release tags.
- the `release` environment, which the job holding `contents: write`, `id-token: write` and `attestations: write` runs in.
  The environment has a required reviewer and a deployment rule that admits `v*` tags only, so no workflow copy reaches those permissions without a second person approving the run.

The publish job waits for an approval of its `release` deployment; approve it after checking the run is for the tag just pushed.
