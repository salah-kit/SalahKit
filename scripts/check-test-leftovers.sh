#!/usr/bin/env bash
# Runs a test command and fails if the tests left files behind that weren't there before:
# preferences, or temporary files with the name the tests give theirs, SomeTests-<UUID>.
#
# Usage: scripts/check-test-leftovers.sh [--simulator <udid>] [--allow <name>] <command> [<argument>...]
#   scripts/check-test-leftovers.sh swift test
#   scripts/check-test-leftovers.sh --simulator <udid> xcodebuild test -destination id=<udid> ...
#     --simulator  the tests run in this simulator: look in our apps' containers there instead
#     --allow      the preferences suite with exactly this name may stay
#
# On a Mac and on Linux, other programs keep their preferences in the same folder. So the check
# fails on names like the ones used here, and only warns about any other new one. In a simulator
# an app has its container to itself, so every new preferences file in our apps' containers counts.
# It knows our apps by the identifiers used here: a run there under your own isn't checked.
#
# On Apple platforms the system writes an app's preferences for it, up to ten seconds after a
# change and even after the process has ended. A file that a test deleted too early is back by
# then, so the check waits before it looks. LEFTOVERS_WAIT sets the seconds, for the check's own
# test (scripts/test-check-test-leftovers.sh).
#
# It compares names only, so it doesn't report a file again that an earlier run left. It doesn't
# look into the containers of sandboxed Mac apps, which a signed run of MenuBar's tests uses, or
# into those of extensions in a simulator, where no test runs.

set -euo pipefail

usage() {
  echo "usage: scripts/check-test-leftovers.sh [--simulator <udid>] [--allow <name>] <command> [<argument>...]" >&2
  exit 2
}

simulator=""
allowed=""
while [[ "${1:-}" == -* ]]; do
  [[ -n "${2:-}" ]] || usage
  case "$1" in
    --simulator) simulator="$2" ;;
    --allow) allowed="$2" ;;
    *) usage ;;
  esac
  shift 2
done
[[ $# -ge 1 ]] || usage

device="${HOME}/Library/Developer/CoreSimulator/Devices/${simulator}/data"
if [[ -n "${simulator}" && ! -d "${device}" ]]; then
  echo "error: there's no simulator ${simulator}" >&2
  exit 2
fi

# Names like the ones that the tests and the example apps use: with a UUID, with "test" in it, as
# the processes that run tests have too, or with an identifier used here.
ours='[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|[Tt][Ee][Ss][Tt]'
ours+='|[Ss][Aa][Ll][Aa][Hh]|com\.omarkhaled\.|com\.example\.'

# Whether a name is Apple's. The tool that runs tests without an app is left out: what it stores
# under its name is what those tests stored.
is_apple() {
  case "$1" in
    com.apple.dt.xctest.tool) return 1 ;;
    com.apple.* | group.com.apple.* | systemgroup.com.apple.* | .GlobalPreferences*) return 0 ;;
    *) return 1 ;;
  esac
}

# Prints the preference files in a folder, each after its kind, `ours` or `other`, and a label.
# Left out are Apple's and the one that may stay. With `own`, the folder is in the container of
# one of our apps or App Groups: every file in it is ours, and the one named `own`, which is the
# app's or the group's storage, is left out. -H follows the folder itself if it's a symbolic link.
preferences() {
  local folder="$1" label="$2" own="${3:-}" file name kind
  [[ -d "${folder}" ]] || return 0
  { find -H "${folder}" -maxdepth 1 -name '*.plist' 2>/dev/null || true; } | while IFS= read -r file; do
    name="${file##*/}"
    name="${name%.plist}"
    if is_apple "${name}" || [[ "${name}" == "${own}" || "${name}" == "${allowed}" ]]; then
      continue
    fi
    kind=other
    if [[ -n "${own}" || "${name}" =~ ${ours} ]]; then kind=ours; fi
    echo "${kind} ${label}${name}.plist"
  done
}

# Prints a temporary folder's entries that are named as the tests name theirs, each after its kind
# and a label. The system and the build tools leave others there.
temporary() {
  local folder="$1" label="$2" file
  [[ -d "${folder}" ]] || return 0
  { find -H "${folder}" -mindepth 1 -maxdepth 1 -name '*Tests-[0-9A-F]*-*-*-*-*' 2>/dev/null || true; } \
    | while IFS= read -r file; do
      echo "ours ${label}${file##*/}"
    done
}

# Prints everything that a test run could have left. An app in a simulator goes by its identifier:
# installed again, it gets a container with another path.
leftovers() {
  local container identifier
  if [[ -n "${simulator}" ]]; then
    for container in "${device}"/Containers/Data/Application/* \
      "${device}"/Containers/Shared/AppGroup/*; do
      identifier="$(plutil -extract MCMMetadataIdentifier raw -o - \
        "${container}/.com.apple.mobile_container_manager.metadata.plist" 2>/dev/null)" || continue
      if is_apple "${identifier}" || [[ ! "${identifier}" =~ ${ours} ]]; then continue; fi
      preferences "${container}/Library/Preferences" \
        "the simulator's ${identifier}: Library/Preferences/" "${identifier}"
      temporary "${container}/tmp" "the simulator's ${identifier}: tmp/"
    done
  elif [[ "$(uname)" == Darwin ]]; then
    preferences "${HOME}/Library/Preferences" "${HOME}/Library/Preferences/"
    temporary "$(getconf DARWIN_USER_TEMP_DIR)" "$(getconf DARWIN_USER_TEMP_DIR)"
  else
    preferences "${XDG_CONFIG_HOME:-${HOME}/.config}" "${XDG_CONFIG_HOME:-${HOME}/.config}/"
    temporary "${TMPDIR:-/tmp}" "${TMPDIR:-/tmp}/"
  fi
}

# Prints a warning or an error, as an annotation in a GitHub workflow.
annotate() {
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    echo "::$1::$2"
  else
    echo "$1: $2" >&2
  fi
}

before="$(leftovers | LC_ALL=C sort -u)"

status=0
"$@" || status=$?

sleep "${LEFTOVERS_WAIT:-15}"
after="$(leftovers | LC_ALL=C sort -u)"
new="$(LC_ALL=C comm -13 <(echo "${before}") <(echo "${after}"))"
left="$(sed -n 's/^ours //p' <<<"${new}")"
other="$(sed -n 's/^other //p' <<<"${new}")"

if [[ -n "${other}" ]]; then
  annotate warning "New preferences files, probably another program's: ${other//$'\n'/, }"
fi
if [[ -z "${left}" ]]; then
  echo "Found no preferences or temporary files that the tests left behind."
  exit "${status}"
fi

echo "The test run left these files behind:" >&2
while IFS= read -r file; do echo "  ${file}" >&2; done <<<"${left}"
annotate error "Tests left files behind. CONTRIBUTING.md (Build and test) says where a test keeps its files."
[[ ${status} -ne 0 ]] || status=1
exit "${status}"
