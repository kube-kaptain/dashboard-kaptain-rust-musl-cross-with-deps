#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# update-locks.bash - Write the Cargo.lock of every dependency set under
# src/deps, choosing the newest releases that are old enough to use.
#
#   src/bin/update-locks.bash
#
# Run it from the repository root, by hand, when a Cargo.toml under src/deps
# changes or when the dependencies are to be brought up to date. It is not
# part of the build: the build only checks the locks it finds.
#
# For each dependency set it:
#
#   1. Has cargo resolve the lock, refusing any release published after a
#      cutoff. Cargo runs inside the builder image this image is built on, so
#      nothing is needed on this machine but a container runtime.
#   2. Checks the result with dependency-ages.bash, which goes by the same
#      record of publish times, and steps back any release it finds too young
#      to the newest older one that is compatible.
#
# Step 2 exists for the exceptions. Where a crate is allowed although it is
# young, the cutoff in step 1 has to be late enough to let it in, and that
# lets in whatever else was published in the meantime. Step 2 puts those back.
#
# Resolving a lock reads the registry's index. It downloads no crate and runs
# no code from one.
#
# Inputs (environment variables):
#   MIN_AGE_DAYS         - Youngest release allowed, in days (default: 14)
#   EXCEPTIONS_FILE      - name@version entries allowed regardless (default:
#                          src/deps/age-exceptions.txt)
#   IMAGE_BUILD_COMMAND  - podman or docker (default: whichever is found)
#   OUTPUT_SUB_PATH      - Work folder (default: kaptain-out)
#
# Required tools: a container runtime, curl, jq, awk.
#
set -euo pipefail

MIN_AGE_DAYS="${MIN_AGE_DAYS:-14}"
EXCEPTIONS_FILE="${EXCEPTIONS_FILE:-src/deps/age-exceptions.txt}"
OUTPUT_SUB_PATH="${OUTPUT_SUB_PATH:-kaptain-out}"
export MIN_AGE_DAYS EXCEPTIONS_FILE OUTPUT_SUB_PATH

if [[ -z "${IMAGE_BUILD_COMMAND:-}" ]]; then
  if command -v podman > /dev/null 2>&1; then
    IMAGE_BUILD_COMMAND="podman"
  else
    IMAGE_BUILD_COMMAND="docker"
  fi
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCKERFILE="src/docker/Dockerfile"
MAX_ROUNDS=8

if [[ ! -f "${DOCKERFILE}" ]]; then
  echo "Run this from the repository root: ${DOCKERFILE} is not here" >&2
  exit 1
fi

# The builder this image is built on: the last FROM in the Dockerfile
base_image=$(awk '/^FROM / { image = $2 } END { print image }' "${DOCKERFILE}")

index_dir="${OUTPUT_SUB_PATH}/dependency-ages/index"
mkdir -p "${index_dir}"

strict_cutoff=$(date -u -v-"${MIN_AGE_DAYS}"d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
  || date -u -d "${MIN_AGE_DAYS} days ago" '+%Y-%m-%dT%H:%M:%SZ')

# Where the sparse index keeps a crate, by the length of its name
index_path() {
  local name="$1"
  case ${#name} in
    1) echo "1/${name}" ;;
    2) echo "2/${name}" ;;
    3) echo "3/${name:0:1}/${name}" ;;
    *) echo "${name:0:2}/${name:2:2}/${name}" ;;
  esac
}

# The index entry of a crate, fetched once and kept in the work folder
index_file_for() {
  local lower
  lower=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  local file="${index_dir}/${lower}"
  if [[ ! -s "${file}" ]]; then
    curl -sSf -m 30 -H 'User-Agent: kaptain-dependency-age-check' \
      "https://index.crates.io/$(index_path "${lower}")" > "${file}"
  fi
  echo "${file}"
}

# The newest release of a crate that is older than the one locked, compatible
# with it, not withdrawn, and published on or before the strict cutoff.
# Compatible is cargo's own meaning: the same major version, or below 1.0 the
# same minor, or below 0.1 the very same release. Prints nothing if there is
# none.
older_compatible() {
  local name="$1"
  local locked="$2"
  jq -r -s --arg locked "${locked}" --arg cutoff "${strict_cutoff}" '
    def parts: split("+")[0] | split(".") | map(tonumber);
    ($locked | parts) as $l
    | [ .[]
        | select(.yanked | not)
        | select(.vers | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
        | select((.pubtime // "2000-01-01T00:00:00Z") <= $cutoff)
        | select((.vers | parts) as $p
            | if $l[0] > 0 then $p[0] == $l[0]
              elif $l[1] > 0 then ($p[0] == 0 and $p[1] == $l[1])
              else $p == $l end)
        | select((.vers | parts) < $l)
      ]
    | sort_by(.vers | parts) | last | .vers // empty
  ' "$(index_file_for "${name}")"
}

# Run cargo in the builder image, in one dependency set's folder
cargo_in_builder() {
  local dir="$1"
  shift
  "${IMAGE_BUILD_COMMAND}" run --rm -e RUSTC_BOOTSTRAP=1 \
    -v "$(pwd)/${dir}:/work" \
    "${base_image}" cargo "$@"
}

# The cutoff cargo is given: the strict one, or later if an exception needs it
loose_cutoff="${strict_cutoff}"
if [[ -f "${EXCEPTIONS_FILE}" ]]; then
  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line//[[:space:]]/}"
    [[ -z "${line}" ]] && continue
    exception_name="${line%@*}"
    exception_version="${line##*@}"
    published=$(jq -r --arg v "${exception_version}" 'select(.vers == $v) | .pubtime // ""' \
      "$(index_file_for "${exception_name}")" | head -1)
    if [[ -n "${published}" && "${published}" > "${loose_cutoff}" ]]; then
      loose_cutoff="${published}"
    fi
  done < "${EXCEPTIONS_FILE}"
fi

echo "=== Update Locks ==="
echo "Builder: ${base_image}"
echo "Nothing published after: ${strict_cutoff}"
if [[ "${loose_cutoff}" != "${strict_cutoff}" ]]; then
  echo "Cargo's cutoff, to let the exceptions in: ${loose_cutoff}"
fi
echo "===================="

lock_files=()
for manifest in src/deps/*/Cargo.toml; do
  [[ -f "${manifest}" ]] || continue
  dir="$(dirname "${manifest}")"
  lock_file="${dir}/Cargo.lock"
  lock_files+=("${lock_file}")

  echo ""
  echo "--- ${dir}"
  cargo_in_builder "${dir}" generate-lockfile -Zunstable-options --publish-time "${loose_cutoff}"

  round=0
  while true; do
    offenders=$(OFFENDERS_ONLY=true "${SCRIPT_DIR}/dependency-ages.bash" "${lock_file}")
    [[ -z "${offenders}" ]] && break
    round=$((round + 1))
    if [[ ${round} -gt ${MAX_ROUNDS} ]]; then
      echo "Still too young after ${MAX_ROUNDS} rounds of stepping back:" >&2
      echo "${offenders}" >&2
      exit 1
    fi
    while IFS= read -r offender; do
      [[ -z "${offender}" ]] && continue
      name="${offender%@*}"
      version="${offender##*@}"
      older=$(older_compatible "${name}" "${version}")
      if [[ -z "${older}" ]]; then
        echo "${name} ${version} is too young, and there is no older compatible release to step back to." >&2
        echo "Wait until it is ${MIN_AGE_DAYS} days old, or allow it in ${EXCEPTIONS_FILE}." >&2
        exit 1
      fi
      echo "Stepping ${name} back from ${version} to ${older}"
      cargo_in_builder "${dir}" update -p "${name}@${version}" --precise "${older}"
    done <<< "${offenders}"
  done
done

echo ""
"${SCRIPT_DIR}/dependency-ages.bash" "${lock_files[@]}"
