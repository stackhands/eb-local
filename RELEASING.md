# Releasing

The [release guide](https://github.com/stackhands/.github/blob/main/RELEASING.md) has the steps.
`main` takes changes from pull requests only, so a release gets a branch `chore/release-X.Y.Z`.
The release stays a draft until a person publishes it.

Each draft release build records every target in a separate CycloneDX file. The release attests both files against their binaries and includes the shared bill of materials.

## Before the version moves

These passages describe the previous release:

- `docs/orgmode/howto/install.org`: the paragraph that says what the previous release lacks.
- `docs/orgmode/reference/cli.org`: the list of options that came after the previous release.
