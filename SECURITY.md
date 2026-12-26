# Security: Known Vulnerabilities in soniox-openai-bridge

This image packages the soniox-openai-bridge Elixir release onto Chainguard's
Wolfi base. It runs as a non-root user (UID 65532) with a read-only root
filesystem, and base image and dependency updates are managed by Renovate. It
is scanned with [Grype](https://github.com/anchore/grype) (severity cutoff
`high`) on every image workflow run: pull requests, master pushes, release
tags and the nightly schedule. Release and nightly images are published only
after the scan passes, because publishing promotes the already-scanned
candidate image (see [docs/releasing.md](./docs/releasing.md)).

## TL;DR
All `High`/`Critical` findings reported by Grype should be reviewed. Findings
in the Elixir application or its dependencies should normally be fixed by
updating the dependency and rebuilding the release. A finding may be
intentionally **accepted** and listed in `.grype.yaml` only when it cannot be
patched here yet (for example, no patched build has been published). The Wolfi
base is normally clean at `High`/`Critical`; a base finding with no patched
package build may be accepted temporarily (see below).

## Why a finding might be accepted
- No patched build of the affected package on `wolfi-base` has been published
  yet; the finding is accepted temporarily and re-checked when the base image
  is refreshed.
- The affected upstream Elixir dependency has no fixed release available yet,
  and applying a fix here would mean forking the dependency.
- The container runs as a non-root user (UID 65532) under a read-only root
  filesystem, which reduces exploitability.

## Accepted findings (High)
> This section is **auto-generated** from [`.grype.yaml`](./.grype.yaml) by
> `scripts/gen-security-md.py`. To change what is accepted, edit `.grype.yaml`
> (the single source of truth); CI fails when this file is stale. Do not edit
> the list below by hand.

_Generated from `.grype.yaml`: 1 accepted vulnerability ID(s). Edit `.grype.yaml`, not this file._

| Vulnerability ID | Reason |
| --- | --- |
| `CVE-2026-146837` | glibc 2.44-r38 on wolfi-base is affected and no patched Wolfi package is available yet; accepted temporarily, review by 2027-03-22 |


## How this is enforced
- A curated, app-scoped `.grype.yaml` ignore list (see above) suppresses
  specific vulnerability IDs during scanning, each with a `reason` and a review
  date. This keeps the build green for the accepted set while still **failing
  the build on any NEW `high`/`critical` finding** (e.g. in the Wolfi base or a
  newly introduced dependency).
- CI runs `python3 scripts/gen-security-md.py . --check` and fails when
  `SECURITY.md` differs from the generated output.
- Grype prints suppressed findings (with the reason) in the CI scan log.

## Re-evaluating
When Renovate refreshes the Wolfi base or the upstream ships a release with
patched dependencies, remove the resolved entries from `.grype.yaml`, regenerate
`SECURITY.md` with `python3 scripts/gen-security-md.py .`, and re-scan.
