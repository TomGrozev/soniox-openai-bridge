# Releasing

## Version source

The version lives in `mix.exs` (`version: "0.1.0"` today).
`scripts/image-version.sh` prints it, and validates a tag argument: a release
tag must match `vX.Y.Z` exactly and strip to the `mix.exs` version, or the
script (and with it the workflow's version job) fails. This is what keeps
release tags and image versions in lockstep.

## Pipeline shape

The image workflow (`.github/workflows/image.yml`) has three jobs:

1. **version**: resolves the version and commit-addressed `sha-<short7>`,
   decides whether the run publishes (`release` for a `v*` tag, `nightly`
   for the schedule, otherwise no), and for a tag run validates the tag
   against `mix.exs`. It also resolves the image reference used for the
   smoke test and scan.
2. **build-scan**: runs hadolint and builds the image once with
   `docker buildx bake`:
   - on publish runs, target `image-all` (amd64 and arm64) is pushed with the
     candidate tag `ghcr.io/tomgrozev/soniox-openai-bridge:sha-<short7>`;
   - otherwise target `image-local` (amd64) is loaded locally, tagged
     `soniox-openai-bridge:<version>`, and never pushed.

   It then smoke-tests the resolved image under a read-only root filesystem
   with `/tmp` as tmpfs (pulling the linux/amd64 candidate first on publish
   runs) and scans that image with Grype (`.grype.yaml`, severity cutoff
   `high`, fail build). The Grype report is always uploaded as an artifact.
3. **publish** (publish runs only): logs in to GHCR and promotes the already
   scanned `sha-<short7>` candidate with `docker buildx imagetools create`
   (for example to `<version>`, `<major.minor>` and `latest`, or to
   `nightly`). It never builds or pushes new image layers, and creates the
   GitHub Release on release runs only.

## Triggers and what they publish

| Run | Publishes | Extra |
| --- | --- | --- |
| Pull request touching image-relevant paths | nothing | build, smoke test, Grype, hadolint. |
| Push to `master` | nothing | same checks as a PR. |
| `workflow_dispatch` on a branch | nothing | same checks as a PR. |
| `workflow_dispatch` on a tag `vX.Y.Z` | release tags | same as a release tag push. |
| Push of tag `vX.Y.Z` | `0.1.0`, `0.1`, `latest`, plus the `sha-<short7>` candidate | tag must equal the `mix.exs` version; creates a GitHub Release after promotion. |
| Nightly schedule (`17 2 * * *` UTC) | `nightly`, plus the `sha-<short7>` candidate | never `latest`, never a GitHub Release. |

Path filters apply to PR and master pushes only; tag pushes and the schedule
run regardless of what changed. Publishing requires the run to be a schedule
or a `v*` tag ref; nothing else publishes, in particular `master` never
publishes and never moves `latest`.

## Image tags

| Tag | Meaning |
| --- | --- |
| `sha-<short7>` | Commit-addressed candidate built, pushed and scanned in the same publish run; kept as provenance (a rerun on the same commit overwrites it). |
| `0.1.0`, `0.1` | Promoted from the candidate after the gate for release tag `v0.1.0`. |
| `latest` | Promoted from the candidate for release tags only. |
| `nightly` | Promoted from the candidate for nightly runs only. |

The GitHub Release for a release tag is created in the publish job with
`gh release create --generate-notes` after the image is promoted, and is
idempotent: re-running the job does not fail if the release already exists.

## Security scans

Grype runs in the build-scan job for every workflow run, against the exact
image that would be published, failing at `high`. Accepted findings are
curated in `.grype.yaml` and documented in
[SECURITY.md](../SECURITY.md).

## Manual release checklist

1. Update `version` in `mix.exs` and land it on `master`.
2. Tag `v<version>` exactly matching it and push the tag.
3. Watch the workflow: version validation, build-scan, then publish.
4. Confirm the version tags and `latest` on
   `ghcr.io/tomgrozev/soniox-openai-bridge` point at the new image, and that
   the GitHub Release exists.
