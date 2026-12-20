# Building an Elixir release image to the Bedrock rules

Ticket: [#5](https://github.com/TomGrozev/soniox-openai-bridge/issues/5).
Facts only; design choices are left to the grilling tickets.

## Bedrock requirements that apply

From the bedrock-containers [README](https://github.com/TomGrozev/bedrock-containers/blob/master/README.md),
[CONTRIBUTING](https://github.com/TomGrozev/bedrock-containers/blob/master/CONTRIBUTING.md), and
[build workflow](https://github.com/TomGrozev/bedrock-containers/blob/master/.github/workflows/build.yml):

- Final stage starts from `cgr.dev/chainguard/wolfi-base:latest` (Renovate-managed; `DL3007` is ignored in
  [.hadolint.yaml](https://github.com/TomGrozev/bedrock-containers/blob/master/.hadolint.yaml)), installs runtime deps with
  `apk add --no-cache`.
- `USER 65532:65532` at the end of the final stage; files copied with `--chown=65532:65532`.
- Read-only root filesystem: every ephemeral write goes under a single `/tmp` emptyDir; persistent paths get their own
  mount. The template uses `/tmp/bedrock/<subdir>` with entrypoint `mkdir -p` and baked symlinks.
- `/usr/bin/tini --` as PID 1 (`ENTRYPOINT ["/usr/bin/tini", "--", "/app/entrypoint.sh"]`).
- Multi-arch `linux/amd64` + `linux/arm64` via Buildx bake (`docker-bake.hcl` exposes `image-local` for CI scan and
  `image-all` for publish). The Dockerfile takes `ARG VERSION` from the bake file (no default in the Dockerfile).
- CI builds amd64 and runs Hadolint + Grype (`anchore/scan-action@v7`, `grype-version: v0.114.0`, `severity-cutoff: high`);
  push builds fail on HIGH/CRITICAL. Accepted vulns live in `apps/<app>/.grype.yaml`; `SECURITY.md` is generated from it
  by `scripts/gen-security-md.py` and CI fails if out of sync.

Relevant app build patterns: [`apps/r3/Dockerfile`](https://github.com/TomGrozev/bedrock-containers/blob/master/apps/r3/Dockerfile)
and the Bedrock [template Dockerfile](https://github.com/TomGrozev/bedrock-containers/blob/master/templates/app/Dockerfile).
The app's `mix.exs` requires `elixir: "~> 1.19"`, and `.tool-versions` pins `erlang 28.2` / `elixir 1.19.4-otp-28`.

## Wolfi packages and Elixir source

Wolfi package versions below are from the current x86_64/aarch64
[`APKINDEX`](https://packages.wolfi.dev/os/x86_64/APKINDEX.tar.gz) and
[`wolfi-base:latest`](https://cgr.dev/chainguard/wolfi-base) layers inspected on 2026-12-20.

| Need | Wolfi package / version | Notes |
|---|---|---|
| Erlang/OTP 28 | `erlang-28` `28.5.0.10-r0` | Provides `erl`, `erlc`, `escript`, `epmd`; ERTS under `/usr/lib/erlang`, emulator `/usr/lib/erlang/erts-16.4.0.9/bin/beam.smp`. |
| Erlang headers/NIF toolchain | `erlang-28-dev` `28.5.0.10-r0` | Needed if a dependency compiles C/NIF code in the builder. |
| Elixir 1.19 | No current Wolfi package | Wolfi only has `erl26-elixir-1.17` `1.17.3-r3` (provides `elixir=1.17.3-r3`, requires `erlang-26`), too old for `~> 1.19`. |
| Official Elixir build | `elixir-otp-28.zip` from Elixir `v1.19.4` | `https://github.com/elixir-lang/elixir/releases/download/v1.19.4/elixir-otp-28.zip`; 8,248,263 bytes; sha256 `8fd7b5705b756c0e1ec71f9e8281b4b75801b9564f0205b5035319e8505ad2b4`. Zip has no ELF binaries; `bin/elixir` locates `erl` from `PATH`, and `bin/mix` runs `#!/usr/bin/env elixir`. |
| Builder tooling | `build-base` `1-r11` (`gcc` 16.2.0-r5, `make` 4.4.1-r16), `git` 2.56.1-r4, `curl` 8.24.0-r0 | Only builder-stage concerns unless a dependency compiles at runtime (it should not). |

`elixir-otp-28.zip` is architecture-independent, so the same download works for `amd64` and `arm64`; the matching
target-architecture `erlang-28` APK is supplied by Wolfi.

The bridge currently declares only dev/test deps (`credo`, `mix_audit`, both `runtime: false`); a production release has
no Hex runtime dependencies. Installing `hex`/`rebar` in the builder is only needed once a real runtime dependency is
added (`mix local.hex --force --if-missing`, `mix local.rebar --force`).

## Runtime shared libraries for ERTS

`mix release` defaults to `include_erts: true`
([Mix.Release docs](https://github.com/elixir-lang/elixir/blob/v1.19.4/lib/mix/lib/mix/tasks/release.ex)), so the
release bundles the Erlang runtime and the final stage does not need the `erlang-28` package. It does need the
shared-library closure of the copied ERTS ELF files.

The `erlang-28` APK and its ERTS `NEEDED` entries (both architectures inspected):

- `/usr/bin/{erl,erlc,escript,epmd}`, `/usr/lib/erlang/erts-16.4.0.9/bin/beam.smp` and `lib/*/ebin`.
- Common needed libraries: glibc (`libc.so.6`, `libm.so.6`, `ld-linux-*.so.*`), `libgcc_s.so.1`, `libz.so.1`,
  `libcrypto.so.4` (crypto NIF), `libstdc++.so.6` (`beam.smp`), `libtinfo.so.6` (`beam.smp`).
- `aarch64` additionally needs `libatomic.so.1` (`beam.smp`).

`wolfi-base:latest` (layers inspected) already contains glibc 2.44-r38, `glibc-2.44-locale-posix` (C.utf8 locale),
`libgcc` 16.2.0-r5, `zlib` 1.4-r1, `openssl-4.0-libcrypto`/`libssl` 4.0.4-r6 (with `libcrypto.so.4`),
`ca-certificates-bundle` 20261118-r0, busybox 1.38.0-r4, and `/etc/ssl` certs. It does **not** contain
`libstdc++.so.6`, `libtinfo.so.6`, `libatomic.so.1`, or tini.

Packages to add in the final stage:

- `tini` `0.19.0-r27` (`/usr/bin/tini`).
- `libstdc++` `16.2.0-r5` (`usr/lib/libstdc++.so.6`).
- `ncurses` `6.6.20261212-r0` (`usr/lib/libtinfo.so.6`).
- On `arm64` only: `libatomic` `16.2.0-r5` (`libatomic.so.1`); `erlang-28`'s aarch64 closure requires it.

The `r3` Dockerfile checks the loader closure at build time by running `LD_TRACE_LOADED_OBJECTS=1` (Wolfi glibc has no
`ldd`) and failing on `not found`; the same check can cover `bin/elixir`/`beam.smp` if desired.

## Building the release

- Mix release artifacts (`bin/`, `lib/`, `releases/`, `erts-*/`) are produced with `MIX_ENV=prod mix release`; default
  `include_erts: true` bundles ERTS, so copying the release directory into the final Wolfi stage is sufficient.
- The release layout includes `releases/COOKIE`, `releases/<vsn>/env.sh`, `vm.args`, `start.boot`, `sys.config`,
  `runtime.exs` when `config/runtime.exs` exists, and `tmp/`
  ([release layout docs](https://github.com/elixir-lang/elixir/blob/v1.19.4/lib/mix/lib/mix/tasks/release.ex)).
- The generated release script (`release.init.ex` `cli_text`, Elixir v1.19.4) computes `RELEASE_ROOT` from the script
  path, sources `releases/<vsn>/env.sh`, and resolves:

  ```sh
  RELEASE_COOKIE="${RELEASE_COOKIE:-"$(cat "$RELEASE_ROOT/releases/COOKIE")"}"
  RELEASE_MODE="${RELEASE_MODE:-"embedded"}"
  RELEASE_NODE="${RELEASE_NODE:-"$RELEASE_NAME"}"
  RELEASE_TMP="${RELEASE_TMP:-"$RELEASE_ROOT/tmp"}"
  RELEASE_DISTRIBUTION="${RELEASE_DISTRIBUTION:-"sname"}"
  ```

  Source:
  [`release.init.ex`](https://github.com/elixir-lang/elixir/blob/v1.19.4/lib/mix/lib/mix/tasks/release.init.ex).
- `start` runs `exec releases/<vsn>/elixir --cookie "$RELEASE_COOKIE" $(release_distribution "$RELEASE_NODE") --erl ...`
  with `--no-halt`; `daemon` instead uses `run_erl`/`--pipe-to`, which detaches from PID 1 supervision and is not what
  Bedrock's tini pattern expects.

## Read-only root filesystem behavior

1. **`RELEASE_TMP` and `runtime.exs`.** The release script defaults `RELEASE_TMP` to `$RELEASE_ROOT/tmp`. When
   `config/runtime.exs` was present at build time, `sys.config` contains `RUNTIME_CONFIG=true`; `export_release_sys_config`
   then does `mkdir -p "$RELEASE_TMP"` and writes
   `$RELEASE_TMP/$RELEASE_NAME-$RELEASE_VSN-<date>-<rand>.runtime.config`, exiting 1 if that fails. On a read-only root
   filesystem either set `RELEASE_TMP` to a writable path under the single `/tmp` mount (e.g. `/tmp/bedrock/tmp`, created
   by the entrypoint) or avoid `config/runtime.exs`. `mix release`'s own layout includes a `tmp/` directory, but it
   remains on the read-only image unless redirected/mounted.
2. **Cookie.** `mix release` writes a random cookie to `releases/COOKIE` at build time if `:cookie` is not set (or
   writes the configured cookie via `Mix.Generator.create_file`). At runtime the release script reads that file unless
   `RELEASE_COOKIE` is set, and always passes `--cookie "$RELEASE_COOKIE"` to `elixir`, which maps to `-setcookie`.
   It does not write the cookie at runtime, so a read-only image only needs the file to be readable by uid 65532 (or set
   `RELEASE_COOKIE` in the environment and skip the file read). Because the cookie is passed on the command line,
   `$HOME/.erlang.cookie` is not needed for release start.
3. **Distribution and epmd.** `RELEASE_DISTRIBUTION` defaults to `sname`. `release_distribution` emits `--sname NAME` or
   `--name NAME` for `sname`/`name`, and emits nothing for `none`. OTP starts `epmd` only when the node is distributed:
   `erlexec.c` calls `start_epmd_daemon()` when `isdistributed && start_epmd` (default `-start_epmd true`), running
   `"$bindir/epmd" -daemon`. Setting `RELEASE_DISTRIBUTION=none` removes the node name flag and therefore avoids
   spawning epmd entirely; `-start_epmd false` is the OTP option to suppress spawn when distribution is wanted and an
   external epmd is used. `epmd` listens on port 4369 by default and all interfaces unless `ERL_EPMD_ADDRESS` /
   `-address` restricts it; `ERL_EPMD_PORT` changes the port.
   `rpc`, `remote`, and `restart` in the release script depend on a distributed node; with `none` they have no node
   address to target (and `remote`/`rpc` are meant for a running distributed system).
4. **Signals / graceful shutdown.** OTP on Unix handles `SIGTERM` by sending a `stop` message to `init`, equivalent to
   `init:stop/0` (since OTP 19.3); `SIGUSR1` forces a crash dump; no other signals are handled
   ([`erl_cmd.md`](https://github.com/erlang/otp/blob/OTP-28.2/erts/doc/references/erl_cmd.md)). With `tini` as PID 1 and
   the release started via `exec` in the foreground, `SIGTERM` is forwarded to the BEAM process. Do not use the release
   `daemon` command in the container.
5. **Crash dumps.** `ERL_CRASH_DUMP` names the crash dump file; unset it defaults to `erl_crash.dump` in the emulator's
   current directory. Writing a crash dump needs a writable filesystem, so on a read-only root fs put it under the `/tmp`
   mount or set `ERL_CRASH_DUMP_SECONDS=0`, which makes the runtime not attempt to write a crash dump
   ([`erl_cmd.md`](https://github.com/erlang/otp/blob/OTP-28.2/erts/doc/references/erl_cmd.md),
   [`crash_dump.md`](https://github.com/erlang/otp/blob/OTP-28.2/erts/doc/guides/crash_dump.md)).
6. **Locale / filename encoding.** On Linux, ERTS initializes filename encoding in
   `erts_init_sys_common_misc()` ([`erl_sys_common_misc.c`](https://github.com/erlang/otp/blob/OTP-28.2/erts/emulator/sys/common/erl_sys_common_misc.c)):
   it calls `setlocale(LC_CTYPE, "")` and checks `nl_langinfo(CODESET) == "UTF-8"`, defaulting to `latin1` otherwise.
   `wolfi-base` ships `/usr/lib/locale/C.utf8` and `/etc/profile.d/locale.sh` (which exports `LANG=C.UTF-8` only for
   login shells). A container `exec`/entrypoint does not source profile scripts, so the image/entrypoint must set
   `LANG=C.UTF-8` (or `LC_ALL=C.UTF-8`) explicitly for UTF-8 filename translation. Elixir's launcher does not add
   `+fnu`; OTP only derives it from the locale environment on non-Linux defaults.
7. **HOME.** The release script reads `releases/COOKIE` from `RELEASE_ROOT` and passes the cookie explicitly, so no
   home-directory cookie write is required for `start`. OTP still looks for optional `.erlang` startup files via the
   home directory (`init:get_argument(home)` / `filename:basedir`); a read-only or writable `HOME` does not affect
   normal release start as long as no code writes there. Bedrock's `r3` pattern sets `HOME=/tmp/bedrock/home` under the
   single `/tmp` mount and creates it in the entrypoint.

## Entrypoint, user and paths

Bedrock's template entrypoint (`set -eu`, create `/tmp/bedrock/<subdir>`, `exec <app> "$@"`) maps naturally to:

```sh
#!/usr/bin/env sh
set -eu
mkdir -p /tmp/bedrock/tmp
exec /app/bin/<release> start "$@"
```

with `ENTRYPOINT ["/usr/bin/tini", "--", "/app/entrypoint.sh"]`. The `exec` keeps the BEAM as tini's direct child so
`SIGTERM` is delivered. If `runtime.exs` is used, `RELEASE_TMP=/tmp/bedrock/tmp` (and optionally
`ERL_CRASH_DUMP=/tmp/bedrock/erl_crash.dump` or `ERL_CRASH_DUMP_SECONDS=0`) must be exported for the release process;
`RELEASE_DISTRIBUTION=none` avoids epmd and the default distribution cookie path still reads `releases/COOKIE` (or use
`RELEASE_COOKIE`). All release files must be readable/executable by uid/gid `65532` (`COPY --chown=65532:65532`, keep
`bin/` executable); the built-in `/tmp` directory in the release is not writable when the image root is read-only.

## Multi-arch

- The final image stays based on the multi-arch `wolfi-base:latest`; `erlang-28`, `erlang-28-dev`, and all runtime APKs
  exist for `x86_64` and `aarch64`.
- Docker Buildx bake builds `linux/amd64` and `linux/arm64`; the Elixir release zip is the same for both, while the
  builder must run on the target architecture (or use QEMU) so `erlang-28`/ERTS matches the target.
- Install `libatomic` only for `arm64`; `libstdc++`, `ncurses`, `tini` apply to both. A build-time loader trace catches
  missing arch-specific libraries before publishing.

## Grype findings to expect

Local scan performed on 2026-12-20 with `grype` 0.116.0 and DB schema v6.1.11 built 2026-12-19, on a synthesized final
rootfs (`wolfi-base:latest` layers + `tini` 0.19.0-r27 + `libstdc++` 16.2.0-r5 + `ncurses` 6.6.20261212-r0):

| Package | Installed | Vulnerability | Severity | EPSS / Risk |
|---|---|---|---|---|
| `glibc-2.44` | `2.44-r38` | `CVE-2026-146837` | High | 0.4% (31st) / 0.3 |
| `glibc-2.44` | `2.44-r38` | `CVE-2026-145112` | Low | 0.4% (34th) / 0.1 |

No other vulnerability matches were reported. CI's Grype gate fails on HIGH/CRITICAL, so `CVE-2026-146837` on the
current Wolfi base will need either an upstream Wolfi glibc fix or an explicit acceptance in `apps/<app>/.grype.yaml`
with a `reason` (and the corresponding generated `SECURITY.md`). CI pins `grype-version: v0.114.0`; the local result
uses 0.116.0, so the exact advisory set can differ, but the HIGH glibc match is the finding to plan for. The older
`CVE-2026-84243` acceptance in bedrock-containers `apps/r3/.grype.yaml` was for glibc 2.44-r13 and was not reported by
this DB against 2.44-r38.

## Primary sources

- Bedrock conventions: <https://github.com/TomGrozev/bedrock-containers/blob/master/README.md>,
  <https://github.com/TomGrozev/bedrock-containers/blob/master/CONTRIBUTING.md>,
  <https://github.com/TomGrozev/bedrock-containers/blob/master/apps/r3/Dockerfile>,
  <https://github.com/TomGrozev/bedrock-containers/blob/master/templates/app/Dockerfile>,
  <https://github.com/TomGrozev/bedrock-containers/blob/master/.github/workflows/build.yml>,
  <https://github.com/TomGrozev/bedrock-containers/blob/master/.hadolint.yaml>.
- Wolfi package index: <https://packages.wolfi.dev/os/x86_64/APKINDEX.tar.gz> and
  <https://packages.wolfi.dev/os/aarch64/APKINDEX.tar.gz>; base image <https://cgr.dev/chainguard/wolfi-base>.
- Elixir v1.19.4 release: <https://github.com/elixir-lang/elixir/releases/tag/v1.19.4>
  (`elixir-otp-28.zip` and its `.sha256sum`).
- Elixir release script and Mix.Release docs: <https://github.com/elixir-lang/elixir/blob/v1.19.4/lib/mix/lib/mix/tasks/release.init.ex>,
  <https://github.com/elixir-lang/elixir/blob/v1.19.4/lib/mix/lib/mix/tasks/release.ex>.
- Erlang/OTP 28.2 docs/source: <https://github.com/erlang/otp/blob/OTP-28.2/erts/doc/references/erl_cmd.md>,
  <https://github.com/erlang/otp/blob/OTP-28.2/erts/doc/references/epmd_cmd.md>,
  <https://github.com/erlang/otp/blob/OTP-28.2/erts/doc/guides/crash_dump.md>,
  <https://github.com/erlang/otp/blob/OTP-28.2/erts/emulator/sys/common/erl_sys_common_misc.c>,
  <https://github.com/erlang/otp/blob/OTP-28.2/erts/etc/common/erlexec.c>.
- Repository `mix.exs` (`elixir: "~> 1.19"`) and `.tool-versions`.
