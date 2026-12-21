#!/usr/bin/env sh
set -eu

# Ephemeral state lives under /tmp/bedrock on the single /tmp mount so the
# image root filesystem can stay read-only.
mkdir -p /tmp/bedrock/tmp /tmp/bedrock/home

exec /app/bin/soniox_openai_bridge start "$@"
