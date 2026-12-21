# syntax=docker/dockerfile:1
# Hardened, rootless packaging of the Soniox OpenAI bridge onto Wolfi.
# Designed to run under a read-only root filesystem with all capabilities dropped.
# The image workflow supplies VERSION from mix.exs via docker-bake.hcl.

FROM cgr.dev/chainguard/wolfi-base:latest AS builder

ENV MIX_ENV=prod \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PATH=/opt/elixir/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

RUN apk add --no-cache \
    erlang-28 \
    erlang-28-dev \
    build-base \
    curl \
    git \
    unzip

# renovate: datasource=github-releases depName=elixir-lang/elixir
ARG ELIXIR_SHA256=8fd7b5705b756c0e1ec71f9e8281b4b75801b9564f0205b5035319e8505ad2b4
RUN curl -fsSL -o /tmp/elixir.zip "https://github.com/elixir-lang/elixir/releases/download/v1.19.4/elixir-otp-28.zip" \
    && echo "${ELIXIR_SHA256}  /tmp/elixir.zip" | sha256sum -c -
RUN mkdir -p /opt/elixir \
    && unzip -q /tmp/elixir.zip -d /opt/elixir \
    && rm -f /tmp/elixir.zip \
    && elixir --version

WORKDIR /build

COPY mix.exs mix.lock ./
RUN mix local.hex --force --if-missing \
    && mix local.rebar --force --if-missing \
    && mix deps.get --only prod

COPY . .
RUN mix compile --warnings-as-errors \
    && mix release

FROM cgr.dev/chainguard/wolfi-base:latest AS final

ARG VERSION
ARG TARGETARCH

# Runtime defaults: all ephemeral writes go under the single /tmp mount.
ENV RELEASE_TMP=/tmp/bedrock/tmp \
    RELEASE_DISTRIBUTION=none \
    HOME=/tmp/bedrock/home \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    ERL_CRASH_DUMP=/tmp/bedrock/erl_crash.dump

LABEL org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.source="https://github.com/TomGrozev/soniox-openai-bridge" \
      org.opencontainers.image.documentation="https://github.com/tomgrozev/soniox-openai-bridge/blob/master/SECURITY.md"

# Runtime deps from Wolfi: tini for PID 1, libstdc++/ncurses for ERTS,
# busybox-full for `wget` (container self-checks) and libatomic for arm64 ERTS.
# Wolfi's default busybox omits the wget applet, so replace it with the full build.
RUN apk del --force-broken-world busybox \
    && apk add --no-cache \
        tini \
        libstdc++ \
        ncurses \
        busybox-full \
    && if [ "${TARGETARCH}" = "arm64" ]; then apk add --no-cache libatomic; fi

COPY --chown=65532:65532 --from=builder /build/_build/prod/rel/soniox_openai_bridge /app
COPY --chown=65532:65532 entrypoint.sh /app/entrypoint.sh
RUN chmod 0755 /app/entrypoint.sh

WORKDIR /app

USER 65532:65532
ENTRYPOINT ["/usr/bin/tini", "--", "/app/entrypoint.sh"]
