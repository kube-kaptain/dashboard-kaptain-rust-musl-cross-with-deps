#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# prepare-deps-in-builder.bash - Runs inside the builder image, started by
# .github/bin/prepare-deps.bash. Fetches the source of every dependency and
# compiles each dependency set, then leaves both as archives in /out.
#
# Mounted in by the caller:
#   /deps-src           - src/deps: a folder for each dependency set (read-only)
#   /cargo-config.toml  - the cargo configuration the image will carry
#   /out                - where the archives go
#
# Leaves in /out:
#   vendor.tar  - the source of every crate the lock files name
#   target.tar  - what cargo built from them, as its target folder
#
# The order matters. The sources are fetched first, with the network, and
# checked against the checksums in the lock files. Only then is the image's
# cargo configuration put in place, which takes cargo off the network and
# points it at those sources. Everything is compiled under that
# configuration, exactly as a later build in the finished image will be, so
# that cargo there recognises the output as its own and does not build it
# again.
#
set -euo pipefail

VENDOR_DIR="/vendor"
WORK_DIR="/work"
TARGET_DIR="${CARGO_TARGET_DIR:-/target}"

cp -R /deps-src /deps

manifests=()
for manifest in /deps/*/Cargo.toml; do
  [[ -f "${manifest}" ]] || continue
  manifests+=("${manifest}")
done
if [[ ${#manifests[@]} -eq 0 ]]; then
  echo "No dependency sets found under /deps-src" >&2
  exit 1
fi

echo "=== Fetching the source of every dependency ==="
sync_args=()
for manifest in "${manifests[@]:1}"; do
  sync_args+=(--sync "${manifest}")
done
cargo vendor --locked --versioned-dirs \
  --manifest-path "${manifests[0]}" "${sync_args[@]+"${sync_args[@]}"}" \
  "${VENDOR_DIR}" > /dev/null
echo "Fetched $(find "${VENDOR_DIR}" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ') crates"

# Off the network and onto the fetched sources, from here on
cp /cargo-config.toml "${CARGO_HOME}/config.toml"

mkdir -p /tmp/binaries
for manifest in "${manifests[@]}"; do
  set_dir="$(dirname "${manifest}")"
  package=$(awk -F '"' '/^name = / { print $2; exit }' "${manifest}")
  echo "=== Compiling the dependencies of ${package} ==="
  # Built at the path a real project is mounted at
  find "${WORK_DIR}" -mindepth 1 -delete
  cp -R "${set_dir}/." "${WORK_DIR}/"
  OUTPUT_DIR=/tmp/binaries build-musl-binaries "${package}"
done

echo "=== Archiving ==="
tar -C "${VENDOR_DIR}" -cf /out/vendor.tar .
uname -m > "${TARGET_DIR}/.prebuilt-for"
tar -C "${TARGET_DIR}" -cf /out/target.tar .
ls -l /out
