#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# test-docker-image.bash - postDockerTests hook: check each built image does
# what it is for.
#
# For the image of the platform this machine runs natively, each dependency
# set under src/deps is built the way the agent and the api will be built:
# its folder mounted read-only at /work, and no network at all. Then:
#
#   - the build succeeds, so every crate it needs is in the image
#   - cargo compiles nothing but the package itself, which shows it took the
#     dependencies' compiled output from the image and did not build them
#     again
#   - cargo does compile the package itself, from source dated long before
#     the image was built
#
# The second is the point of the image. If it ever fails, the image still
# works but saves no time, and nothing else would say so.
#
# The third is what keeps the image from being dangerous. Cargo judges a
# package up to date by the times on its files. An image that held output
# for the package itself would have cargo take any project whose source is
# older than the image as already built, and hand back the stand-in's empty
# program in place of the real one. A fresh checkout hides that, because its
# files are dated when it was made, so the test dates them old on purpose.
#
# Nothing is run in the other platform's image: it would run under
# emulation, where the compilers crash. Its files are listed instead, from a
# container that is made and never started, to check the sources, the cargo
# configuration and the marker are in it.
#
# Inputs (environment variables):
#   DOCKER_IMAGE_FULL_URI - The image built, without its platform suffix
#   DOCKER_PLATFORM       - The platforms built, comma separated
#   IMAGE_BUILD_COMMAND   - podman or docker (default: docker)
#   OUTPUT_SUB_PATH       - Build output directory (default: kaptain-out)
#
set -euo pipefail

DOCKER_IMAGE_FULL_URI="${DOCKER_IMAGE_FULL_URI:?DOCKER_IMAGE_FULL_URI is required}"
DOCKER_PLATFORM="${DOCKER_PLATFORM:?DOCKER_PLATFORM is required}"
IMAGE_BUILD_COMMAND="${IMAGE_BUILD_COMMAND:-docker}"
OUTPUT_SUB_PATH="${OUTPUT_SUB_PATH:-kaptain-out}"

case "$(uname -m)" in
  x86_64|amd64) native_platform="linux/amd64" ;;
  aarch64|arm64) native_platform="linux/arm64" ;;
  *) native_platform="" ;;
esac

fail() {
  echo "FAILED: $1" >&2
  exit 1
}

# Check an image that cannot be run here, by what is in it
require_contents_without_running() {
  local test_image="$1"
  local platform_suffix="$2"
  local inspect_dir
  local container
  local wanted

  inspect_dir="$(pwd)/${OUTPUT_SUB_PATH}/docker-test/${platform_suffix}-inspect"
  mkdir -p "${inspect_dir}"

  container=$("${IMAGE_BUILD_COMMAND}" create "${test_image}")
  if ! "${IMAGE_BUILD_COMMAND}" export "${container}" | tar -tf - > "${inspect_dir}/files.txt"; then
    "${IMAGE_BUILD_COMMAND}" rm "${container}" > /dev/null
    fail "could not list the files in ${test_image}"
  fi
  "${IMAGE_BUILD_COMMAND}" rm "${container}" > /dev/null

  for wanted in \
    '^usr/local/cargo/config.toml$' \
    '^vendor/[^/]*/Cargo.toml$' \
    '^deps/[^/]*/Cargo.lock$' \
    '^target/.prebuilt-for$'; do
    if ! grep -q -- "${wanted}" "${inspect_dir}/files.txt"; then
      fail "${test_image} has no file matching ${wanted}"
    fi
  done
  echo "  the sources, the cargo configuration and the lock files are in it"
}

IFS=',' read -ra platforms <<< "${DOCKER_PLATFORM}"
for platform in "${platforms[@]}"; do
  platform_suffix="${platform//\//-}"
  if [[ "${DOCKER_PLATFORM}" == *,* ]]; then
    test_image="${DOCKER_IMAGE_FULL_URI}-${platform_suffix}"
  else
    test_image="${DOCKER_IMAGE_FULL_URI}"
  fi
  echo "Testing image: ${test_image}"

  if [[ "${platform}" != "${native_platform}" ]]; then
    require_contents_without_running "${test_image}" "${platform_suffix}"
    echo "  not this machine's own platform: checked without running anything in it"
    continue
  fi

  prebuilt_for=$("${IMAGE_BUILD_COMMAND}" run --rm --network none "${test_image}" cat /target/.prebuilt-for)
  if [[ "${prebuilt_for}" == "none" ]]; then
    fail "${test_image} is this machine's own platform and holds no compiled output"
  fi
  echo "  holds output compiled on ${prebuilt_for}"

  for manifest in src/deps/*/Cargo.toml; do
    [[ -f "${manifest}" ]] || continue
    set_dir="$(dirname "${manifest}")"
    package=$(awk -F '"' '/^name = / { print $2; exit }' "${manifest}")
    work_dir="$(pwd)/${OUTPUT_SUB_PATH}/docker-test/${platform_suffix}/${package}"
    mkdir -p "${work_dir}/out"

    # A copy of the source with every file dated long before the image, as a
    # project is that has not been touched since the image was built
    old_source="${work_dir}/source"
    mkdir -p "${old_source}"
    cp -R "${set_dir}/." "${old_source}/"
    find "${old_source}" -exec touch -t 200001010000 {} +

    # As the agent and the api are built: source read-only, and no network
    if ! "${IMAGE_BUILD_COMMAND}" run --rm --network none \
      -v "${old_source}:/work:ro" \
      -v "${work_dir}/out:/out" \
      "${test_image}" build-musl-binaries "${package}" > "${work_dir}/build.log" 2>&1; then
      cat "${work_dir}/build.log" >&2
      fail "${package} did not build offline in ${test_image}"
    fi

    # Every crate cargo says it compiled. The package itself must be there,
    # and nothing else.
    compiled=$(awk '$1 == "Compiling" { print $2 }' "${work_dir}/build.log" | LC_ALL=C sort -u)
    if ! grep -q -x -- "${package}" <<< "${compiled}"; then
      cat "${work_dir}/build.log" >&2
      fail "${package}: cargo took it as already built, so ${test_image} holds output for the package itself and would hand back the stand-in"
    fi
    others=$(grep -v -x -- "${package}" <<< "${compiled}" || true)
    if [[ -n "${others}" ]]; then
      echo "Compiled again, though the image should hold them:" >&2
      echo "${others}" >&2
      fail "${package}: cargo did not use the compiled output in ${test_image}"
    fi
    for platform_dir in linux-amd64 linux-arm64; do
      if [[ ! -f "${work_dir}/out/${platform_dir}/${package}" ]]; then
        fail "${package}: no binary for ${platform_dir}"
      fi
    done
    echo "  ${package}: builds offline for both architectures from old-dated source, compiling itself and nothing else"
  done

  echo "Image tests passed for ${platform}"
done
