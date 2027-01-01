#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Schuberg Philis
#
# Point README.md at a published stable release, run from the repo root by
# readme.yml once docker.yml has published the tag's image. Rewrites the
# README's image reference and its "latest release" line to the tag and the
# digest the registry returned for it.
#
# Prints the version the README named before, and nothing when it already
# names this tag or a newer one, so a run for an older tag never moves the
# README backwards.
#
# Usage: scripts/update-readme-image.sh <tag> <digest>
#   <tag>     a stable vX.Y.Z tag
#   <digest>  sha256:<64 hex>, the image index digest of that tag

set -euo pipefail

tag=$1
digest=$2
readme=README.md
summary="${GITHUB_STEP_SUMMARY:-/dev/stderr}"
image=ghcr.io/schubergphilis/claude-docker

if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error title=Not a stable tag::${tag} is not a stable vX.Y.Z tag." >&2
  exit 1
fi
if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "::error title=Bad digest::${digest} is not a sha256 digest." >&2
  exit 1
fi

version="${tag#v}"
current="$(sed -nE 's|^The latest release is \*\*v([0-9.]+)\*\*\..*$|\1|p' "${readme}")"
if [[ -z "${current}" ]]; then
  echo "::error title=README not recognised::No 'The latest release is **vX.Y.Z**.' line found in ${readme}." >&2
  exit 1
fi
if [[ "$(printf '%s\n' "${current}" "${version}" | sort -V | tail -n1)" != "${version}" ]]; then
  echo "The README names ${current}, newer than ${version}; leaving it." >> "${summary}"
  exit 0
fi
if [[ "${current}" == "${version}" ]]; then
  echo "The README already names ${version}." >> "${summary}"
  exit 0
fi

# Written to a new file rather than with `sed -i`, whose syntax differs
# between GNU and BSD sed, so the tests also run on macOS.
sed -E \
  -e "s|${image}:v[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}|${image}:${tag}@${digest}|g" \
  -e "s|^The latest release is \*\*v[0-9.]+\*\*\.|The latest release is **${tag}**.|" \
  "${readme}" > "${readme}.new"
mv "${readme}.new" "${readme}"
grep -qF -- "The latest release is **${tag}**." "${readme}"
grep -qF -- "${image}:${tag}@${digest}" "${readme}"

echo "${current}"
