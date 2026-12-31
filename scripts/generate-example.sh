#!/usr/bin/env bash
# Generates an example's Xcode project from its project.yml, with the XcodeGen release CI uses.
#
# Usage: scripts/generate-example.sh [--check] <example>   e.g. scripts/generate-example.sh MenuBar
#   --check  also fail if that leaves the example with changes to commit, as CI does
#
# Another XcodeGen release can generate a different project from the same spec, so the version is
# pinned with its checksum: a new release must not fail a change that touched no example
# (STANDARD.md, CI). To move to one, change both, generate every example and commit the result.
# The release is downloaded once, to .build/xcodegen.

set -euo pipefail

version=2.46.0
checksum=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806

check=false
if [[ "${1:-}" == --check ]]; then
  check=true
  shift
fi
if [[ $# -ne 1 ]]; then
  echo "usage: scripts/generate-example.sh [--check] <example>" >&2
  exit 2
fi
example="$1"

cd "$(dirname "$0")/.."

if [[ ! -f "Examples/${example}/project.yml" ]]; then
  echo "error: Examples/${example} has no project.yml" >&2
  exit 2
fi
# XcodeGen writes the clone's folder name into the project (see each project.yml).
if [[ "$(basename "$(pwd -P)")" != SalahKit ]]; then
  echo "error: generate from a clone whose folder is named SalahKit, not $(basename "$(pwd -P)")" >&2
  exit 2
fi

release="${PWD}/.build/xcodegen/${version}"
if [[ ! -d "${release}" ]]; then
  mkdir -p .build/xcodegen
  download="$(mktemp -d .build/xcodegen/download.XXXXXX)"
  trap 'rm -rf "${download}"' EXIT
  curl -fsSL --retry 3 -o "${download}/xcodegen.zip" \
    "https://github.com/yonaskolb/XcodeGen/releases/download/${version}/xcodegen.zip"
  echo "${checksum}  ${download}/xcodegen.zip" | shasum -a 256 -c - >&2
  unzip -q "${download}/xcodegen.zip" -d "${download}/release"
  mv "${download}/release" "${release}"
fi

(cd "Examples/${example}" && "${release}/xcodegen/bin/xcodegen" --quiet)

if [[ "${check}" == true ]]; then
  # `git status` also catches generated files that were never committed.
  changes="$(git status --porcelain -- "Examples/${example}")"
  if [[ -n "${changes}" ]]; then
    echo "${changes}"
    git diff -- "Examples/${example}"
    message="Examples/${example} isn't committed as generated. Run scripts/generate-example.sh ${example} and commit the result."
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
      echo "::error::${message}"
    else
      echo "error: ${message}" >&2
    fi
    exit 1
  fi
fi
