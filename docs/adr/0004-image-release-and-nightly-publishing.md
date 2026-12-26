# 0004: Build once, gate with smoke and scan, promote with imagetools

The image workflow builds the container image once per run and never rebuilds
it to publish. Each build produces a tagged candidate (`sha-<short7>` for
workflow builds, `soniox-openai-bridge:<version>` for local ones); there are
no untagged builds. On publish runs the multi-arch candidate is pushed with
its `sha-<short7>` tag, then smoke-tested (boots under a read-only root
filesystem with `/tmp` as tmpfs and answers `/healthz`) and scanned with
Grype against `.grype.yaml` (fail at `high`) before any release or nightly
tag is published. Publishing is a separate job that promotes the
already-built, already-scanned image with `docker buildx imagetools create`,
which copies manifests between tags instead of rebuilding.

Publishing happens only for two kinds of run: a push of a release tag
`vX.Y.Z` and the nightly schedule (`17 2 * * *` UTC). Pushes to `master`,
pull requests, and `workflow_dispatch` on a branch build, smoke-test and scan
locally but never publish. A release tag publishes the version tags `0.1.0`
(major.minor.patch), `0.1` (major.minor) and `latest`; the nightly publishes
only `nightly`, never `latest`, so `latest` always tracks a real release. A
release tag must match the version in `mix.exs`; `scripts/image-version.sh`
fails the workflow otherwise. Release-tag runs also create a GitHub Release
(with `gh release create --generate-notes`, idempotent on rerun) after the
image is promoted. The `sha-<short7>` candidate tag is kept in the registry as
provenance for what was scanned.

## Consequences

- The scanned image is the image promoted: the gate pulls the candidate tag's
  linux/amd64 image (the same multi-arch manifest that is promoted), and
  promotion only re-tags that manifest.
- A candidate `sha-<short7>` tag briefly exists in the registry before its
  scan passes; it is not pointed to by `latest` or any version tag, so the
  accepted-risk exposure is a discoverable but unreferenced tag. Release and
  nightly tags are only promoted after the gate.
- `docker/metadata-action` is dropped from the bake path; `docker-bake.hcl`
  takes explicit `IMAGE`, `TAG` and `VERSION` variables, with a safe `dev`
  default for `TAG` so a bare `docker buildx bake` can never produce an
  untagged image.
- Release tags follow SemVer release promotion (`0.1` follows `0.1.0`), and a
  tag must match `mix.exs`; tags are treated as intentional releases, not a
  per-commit publishing trigger.
