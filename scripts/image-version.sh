#!/bin/sh
# Prints the release version from mix.exs, or validates a release tag against it.
# Usage: scripts/image-version.sh [TAG]
# MIX_FILE defaults to $MIX_FILE or the repository's mix.exs.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd)
mix_file=${MIX_FILE:-"$repo_root/mix.exs"}
tag=""

if [ "$#" -gt 1 ]; then
  echo "usage: $0 [TAG]" >&2
  exit 2
fi
if [ "$#" -ge 1 ]; then
  tag=$1
fi

if [ ! -r "$mix_file" ]; then
  echo "image-version: cannot read mix file: $mix_file" >&2
  exit 1
fi

version=$(awk -F'"' '/^[[:space:]]*version:[[:space:]]*"/ { print $2; exit }' "$mix_file")
if [ -z "$version" ]; then
  echo "image-version: no version found in $mix_file" >&2
  exit 1
fi

if [ -z "$tag" ]; then
  printf '%s\n' "$version"
  exit 0
fi

if ! printf '%s\n' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "image-version: malformed tag '$tag' (expected vX.Y.Z)" >&2
  exit 1
fi

if [ "${tag#v}" != "$version" ]; then
  echo "image-version: tag $tag does not match mix.exs version $version" >&2
  exit 1
fi

printf '%s\n' "$version"
