#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# dependency-ages.bash - Refuse a Cargo.lock that names a crate published too
# recently, or one that has been withdrawn.
#
#   dependency-ages.bash <Cargo.lock> [<Cargo.lock> ...]
#
# Nothing younger than MIN_AGE_DAYS may be used. A release that new has not
# had time for a bad one to be noticed and withdrawn. Every registry package
# in each lock file is looked up in the crates.io index, which records when
# each release was published and whether it has been withdrawn. Only that
# record is fetched: no crate is downloaded and nothing is run.
#
# A crate listed in the exceptions file, as name@version, is allowed whatever
# its age. A withdrawn release is never allowed.
#
# Prints one line for each package refused, and exits 1 if there are any.
# The full list, with every package's publish time, is left in the work
# folder as ages.tsv.
#
# Inputs (environment variables):
#   MIN_AGE_DAYS     - Youngest release allowed, in days (default: 14)
#   EXCEPTIONS_FILE  - name@version entries allowed regardless (default:
#                      src/deps/age-exceptions.txt)
#   OUTPUT_SUB_PATH  - Build output directory (default: kaptain-out)
#   OFFENDERS_ONLY   - If true, print only name@version of what is too young,
#                      for update-locks.bash to act on (default: false)
#
# Required tools: curl, jq, awk, sort.
#
set -euo pipefail

MIN_AGE_DAYS="${MIN_AGE_DAYS:-14}"
EXCEPTIONS_FILE="${EXCEPTIONS_FILE:-src/deps/age-exceptions.txt}"
OUTPUT_SUB_PATH="${OUTPUT_SUB_PATH:-kaptain-out}"
OFFENDERS_ONLY="${OFFENDERS_ONLY:-false}"

if [[ $# -eq 0 ]]; then
  echo "Usage: dependency-ages.bash <Cargo.lock> [<Cargo.lock> ...]" >&2
  exit 2
fi

work_dir="${OUTPUT_SUB_PATH}/dependency-ages"
index_dir="${work_dir}/index"
mkdir -p "${index_dir}"

# The moment before which a release must have been published. BSD date and
# GNU date spell "so many days ago" differently.
cutoff=$(date -u -v-"${MIN_AGE_DAYS}"d '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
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

exceptions=" "
if [[ -f "${EXCEPTIONS_FILE}" ]]; then
  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line//[[:space:]]/}"
    [[ -n "${line}" ]] && exceptions="${exceptions}${line} "
  done < "${EXCEPTIONS_FILE}"
fi

# name<TAB>version of every package that comes from the registry
packages="${work_dir}/packages.tsv"
: > "${packages}"
for lock_file in "$@"; do
  if [[ ! -f "${lock_file}" ]]; then
    echo "No such lock file: ${lock_file}" >&2
    exit 2
  fi
  awk '
    /^\[\[package\]\]/ { name = ""; version = "" }
    /^name = /    { gsub(/"/, "", $3); name = $3 }
    /^version = / { gsub(/"/, "", $3); version = $3 }
    /^source = /  { if ($0 ~ /registry/) printf "%s\t%s\n", name, version }
  ' "${lock_file}" >> "${packages}"
done
LC_ALL=C sort -u "${packages}" -o "${packages}"

ages="${work_dir}/ages.tsv"
: > "${ages}"
while IFS=$'\t' read -r name version; do
  [[ -z "${name}" ]] && continue
  lower=$(printf '%s' "${name}" | tr '[:upper:]' '[:lower:]')
  index_file="${index_dir}/${lower}"
  if [[ ! -s "${index_file}" ]]; then
    if ! curl -sSf -m 30 -H 'User-Agent: kaptain-dependency-age-check' \
      "https://index.crates.io/$(index_path "${lower}")" > "${index_file}"; then
      echo "Could not read the index entry for ${name}" >&2
      exit 2
    fi
  fi
  record=$(jq -r --arg v "${version}" \
    'select(.vers == $v) | "\(.pubtime // "unrecorded")\t\(.yanked)"' "${index_file}" | head -1)
  if [[ -z "${record}" ]]; then
    verdict="not-in-index"
    published="unknown"
  else
    published="${record%%$'\t'*}"
    withdrawn="${record#*$'\t'}"
    verdict="ok"
    # A release from before the index recorded publish times is old enough.
    if [[ "${published}" != "unrecorded" && "${published}" > "${cutoff}" ]]; then
      if [[ "${exceptions}" == *" ${name}@${version} "* ]]; then
        verdict="young-allowed"
      else
        verdict="too-young"
      fi
    fi
    if [[ "${withdrawn}" == "true" ]]; then
      verdict="withdrawn"
    fi
  fi
  printf '%s\t%s\t%s\t%s\n' "${published}" "${name}" "${version}" "${verdict}" >> "${ages}"
done < "${packages}"
LC_ALL=C sort "${ages}" -o "${ages}"

if [[ "${OFFENDERS_ONLY}" == "true" ]]; then
  awk -F '\t' '$4 == "too-young" { print $2 "@" $3 }' "${ages}"
  exit 0
fi

total=$(wc -l < "${ages}" | tr -d ' ')
refused=$(awk -F '\t' '$4 == "too-young" || $4 == "withdrawn" || $4 == "not-in-index"' "${ages}" | wc -l | tr -d ' ')
allowed=$(awk -F '\t' '$4 == "young-allowed"' "${ages}" | wc -l | tr -d ' ')

echo "Dependency ages: ${total} packages, none may be published after ${cutoff}"
awk -F '\t' '$4 == "young-allowed" { printf "  allowed by exception: %s %s, published %s\n", $2, $3, $1 }' "${ages}"
awk -F '\t' '
  $4 == "too-young"    { printf "  TOO YOUNG: %s %s, published %s\n", $2, $3, $1 }
  $4 == "withdrawn"    { printf "  WITHDRAWN: %s %s\n", $2, $3 }
  $4 == "not-in-index" { printf "  NOT IN THE INDEX: %s %s\n", $2, $3 }
' "${ages}"

if [[ "${refused}" -gt 0 ]]; then
  echo "${refused} refused. See ${ages}" >&2
  exit 1
fi
echo "  all old enough (${allowed} by exception)"
