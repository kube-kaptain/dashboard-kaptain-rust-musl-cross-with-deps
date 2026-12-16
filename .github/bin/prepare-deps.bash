#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# prepare-deps.bash - preDockerPrepare hook: fetch and compile the
# dependencies before the image build, and put the results in each
# platform's Docker build context for the Dockerfile to copy in.
#
#   1. Checks that every release the lock files name is old enough to use.
#      This comes first, and goes by the registry's record alone, so nothing
#      too young is ever downloaded.
#   2. Runs the builder image the Dockerfile is built on, natively, on this
#      machine. Inside it src/bin/prepare-deps-in-builder.bash fetches the
#      source of every dependency and compiles each dependency set.
#   3. Puts the sources in both platforms' contexts. They are the same for
#      either.
#   4. Puts the compiled output in the context of this machine's own platform
#      only. What a compile leaves behind is partly for the machine doing the
#      compiling, so it is no use to the other platform's image, and making
#      it for that one would mean compiling under emulation. That image gets
#      an archive holding only a marker, and compiles when it is first used.
#
# Inputs (environment variables):
#   IMAGE_BUILD_COMMAND                 - podman or docker
#   OUTPUT_SUB_PATH                     - Build output directory (default: kaptain-out)
#   DOCKER_CONTEXT_SUB_PATH_LINUX_AMD64 - amd64 Docker build context
#   DOCKER_CONTEXT_SUB_PATH_LINUX_ARM64 - arm64 Docker build context
#
set -euo pipefail

IMAGE_BUILD_COMMAND="${IMAGE_BUILD_COMMAND:?IMAGE_BUILD_COMMAND is required}"
OUTPUT_SUB_PATH="${OUTPUT_SUB_PATH:-kaptain-out}"
DOCKER_CONTEXT_SUB_PATH_LINUX_AMD64="${DOCKER_CONTEXT_SUB_PATH_LINUX_AMD64:-${OUTPUT_SUB_PATH}/docker-linux-amd64/substituted}"
DOCKER_CONTEXT_SUB_PATH_LINUX_ARM64="${DOCKER_CONTEXT_SUB_PATH_LINUX_ARM64:-${OUTPUT_SUB_PATH}/docker-linux-arm64/substituted}"

DOCKERFILE="src/docker/Dockerfile"

case "$(uname -m)" in
  x86_64|amd64) native_platform="linux-amd64" ;;
  aarch64|arm64) native_platform="linux-arm64" ;;
  *)
    echo "No builder image for a $(uname -m) machine" >&2
    exit 1
    ;;
esac

# The builder this image is built on: the last FROM in the Dockerfile
base_image=$(awk '/^FROM / { image = $2 } END { print image }' "${DOCKERFILE}")

lock_files=()
for manifest in src/deps/*/Cargo.toml; do
  [[ -f "${manifest}" ]] || continue
  lock_file="$(dirname "${manifest}")/Cargo.lock"
  if [[ ! -f "${lock_file}" ]]; then
    echo "No lock file at ${lock_file}: run src/bin/update-locks.bash" >&2
    exit 1
  fi
  lock_files+=("${lock_file}")
done

echo "=== Prepare Deps ==="
echo "Builder: ${base_image}"
echo "Dependency sets: ${lock_files[*]}"
echo "Compiled for: ${native_platform}"
echo "===================="

OUTPUT_SUB_PATH="${OUTPUT_SUB_PATH}" src/bin/dependency-ages.bash "${lock_files[@]}"

work_dir="${OUTPUT_SUB_PATH}/prepare-deps"
mkdir -p "${work_dir}/out" "${work_dir}/marker"

"${IMAGE_BUILD_COMMAND}" run --rm \
  -v "$(pwd)/src/deps:/deps-src:ro" \
  -v "$(pwd)/src/docker/cargo-config.toml:/cargo-config.toml:ro" \
  -v "$(pwd)/src/bin/prepare-deps-in-builder.bash:/prepare-deps-in-builder.bash:ro" \
  -v "$(pwd)/${work_dir}/out:/out" \
  "${base_image}" bash /prepare-deps-in-builder.bash

# What the other platform's image gets in place of compiled output
echo "none" > "${work_dir}/marker/.prebuilt-for"
tar -C "${work_dir}/marker" -cf "${work_dir}/target-marker-only.tar" .

for pairing in "linux-amd64 ${DOCKER_CONTEXT_SUB_PATH_LINUX_AMD64}" "linux-arm64 ${DOCKER_CONTEXT_SUB_PATH_LINUX_ARM64}"; do
  platform="${pairing%% *}"
  context_dir="${pairing#* }"
  mkdir -p "${context_dir}/deps"
  cp "${work_dir}/out/vendor.tar" "${context_dir}/vendor.tar"
  for manifest in src/deps/*/Cargo.toml; do
    set_name="$(basename "$(dirname "${manifest}")")"
    mkdir -p "${context_dir}/deps/${set_name}"
    cp "${manifest}" "$(dirname "${manifest}")/Cargo.lock" "${context_dir}/deps/${set_name}/"
  done
  if [[ "${platform}" == "${native_platform}" ]]; then
    cp "${work_dir}/out/target.tar" "${context_dir}/target.tar"
    echo "${platform}: sources and compiled output"
  else
    cp "${work_dir}/target-marker-only.tar" "${context_dir}/target.tar"
    echo "${platform}: sources only"
  fi
done

echo "Prepare deps complete"
