#!/usr/bin/env bash
# Tests scripts/check-test-leftovers.sh: it passes when a command leaves nothing behind, fails on
# the kinds of names that tests and the example apps use, and only warns about another program's
# file. Most cases run in a made-up home folder, with a stand-in for getconf that names a made-up
# temporary folder. On a Mac, the last one leaves a real preferences suite, as a test does that
# deletes its file too early.
#
# Usage: scripts/test-check-test-leftovers.sh

set -euo pipefail

cd "$(dirname "$0")/.."

check="${PWD}/scripts/check-test-leftovers.sh"
work="$(mktemp -d)"
suite=""

# Removes what the cases made. The real suite's file only stays away once the system has written
# it, which `defaults` has it do at once.
clean_up() {
  rm -rf "${work}"
  if [[ -n "${suite}" ]]; then
    defaults delete "${suite}" >/dev/null 2>&1 || true
    rm -f "${file}"
  fi
}
trap clean_up EXIT

mkdir -p "${work}/bin"
cat >"${work}/bin/getconf" <<'GETCONF'
#!/usr/bin/env bash
echo "${FAKE_TEMPORARY}/"
GETCONF
chmod +x "${work}/bin/getconf"

uuid=01234567-89AB-CDEF-0123-456789ABCDEF
cases=0
failures=0

# Makes a new case: a home folder that already has an old leftover, and an empty temporary folder.
new_case() {
  cases=$((cases + 1))
  home="${work}/case-${cases}/home"
  temporary="${work}/case-${cases}/tmp"
  if [[ "$(uname)" == Darwin ]]; then
    preferences="${home}/Library/Preferences"
  else
    preferences="${home}/.config"
  fi
  mkdir -p "${preferences}" "${temporary}"
  : >"${preferences}/SomeTests.old.plist"
}

# Makes a container in the case's simulator, as an app or an App Group has, and prints its path.
container() {
  local folder="${home}/Library/Developer/CoreSimulator/Devices/SIMULATOR/data/Containers/$1"
  local metadata="${folder}/.com.apple.mobile_container_manager.metadata.plist"
  mkdir -p "${folder}/Library/Preferences" "${folder}/tmp"
  plutil -create xml1 "${metadata}"
  plutil -insert MCMMetadataIdentifier -string "$2" "${metadata}"
  echo "${folder}"
}

# Checks an exit status and that the output has a text.
report() {
  local name="$1" expected="$2" mentions="$3" status="$4" output="$5"
  if [[ "${status}" -eq "${expected}" && "${output}" == *"${mentions}"* ]]; then
    echo "ok: ${name}"
  else
    echo "FAILED: ${name}: expected exit ${expected} with \"${mentions}\"; the check exited ${status} and printed:" >&2
    echo "${output}" >&2
    failures=$((failures + 1))
  fi
}

# Runs the check on a command, which finds the case's folders in PREFERENCES and TEMPORARY.
# `expected` is the exit status, `mentions` what the output must have.
expect() {
  local name="$1" expected="$2" mentions="$3" output status=0
  shift 3
  output="$(HOME="${home}" XDG_CONFIG_HOME="" TMPDIR="${temporary}" FAKE_TEMPORARY="${temporary}" \
    PATH="${work}/bin:${PATH}" PREFERENCES="${preferences}" TEMPORARY="${temporary}" \
    LEFTOVERS_WAIT=0.5 "${check}" "$@" 2>&1)" || status=$?
  report "${name}" "${expected}" "${mentions}" "${status}" "${output}"
}

# The real thing, run beside the other cases because it waits as long as a real check: the system
# writes the emptied suite's file again after the run. It takes a process that uses UserDefaults
# itself, and that deletes the file at once, before the system can have written it.
if [[ "$(uname)" == Darwin ]]; then
  suite="com.omarkhaled.salah.tests.leftover-check.$(uuidgen)"
  file="${HOME}/Library/Preferences/${suite}.plist"
  # The $ is JavaScript's, not a shell variable's.
  # shellcheck disable=SC2016
  "${check}" bash -c 'osascript -l JavaScript -e "$@" || exit 9' - 'function run([suite, file]) {
    ObjC.import("Foundation")
    const defaults = $.NSUserDefaults.alloc.initWithSuiteName(suite)
    defaults.setObjectForKey($("value"), $("key"))
    defaults.removePersistentDomainForName(suite)
    if (!$.NSFileManager.defaultManager.removeItemAtPathError(file, null)) throw Error("not deleted")
  }' "${suite}" "${file}" >"${work}/real" 2>&1 &
  real=$!
fi

new_case
expect "a run that leaves nothing, beside a leftover that was there" 0 "Found no preferences" true

new_case
expect "a failed run keeps its exit status" 7 "Found no preferences" bash -c 'exit 7'

# Every kind of name that counts as a test's or an example app's.
for name in "settings.${uuid}" "settings.$(tr '[:upper:]' '[:lower:]' <<<"${uuid}")" SomeTests.new \
  MYTESTSUITE xctest com.apple.dt.xctest.tool swiftpm-testing-helper salah.settings \
  SalahWidgets com.omarkhaled.settings group.com.omarkhaled.settings \
  io.github.salah-kit.settings com.example.App group.com.example.prayers; do
  new_case
  expect "a suite named ${name}" 1 "${name}.plist" \
    bash -c ': >"${PREFERENCES}/$1.plist"' - "${name}"
done

new_case
expect "another program's first file" 0 "another program's: ${preferences}/com.vendor.Updater.plist" \
  bash -c ': >"${PREFERENCES}/com.vendor.Updater.plist"'

new_case
expect "another program's file beside a test's" 1 "com.vendor.Updater.plist" \
  bash -c ': >"${PREFERENCES}/com.vendor.Updater.plist"; : >"${PREFERENCES}/SomeTests.new.plist"'

new_case
GITHUB_ACTIONS=true expect "a warning in a GitHub workflow" 0 "::warning::New preferences" \
  bash -c ': >"${PREFERENCES}/com.vendor.Updater.plist"'

new_case
GITHUB_ACTIONS=true expect "an error in a GitHub workflow" 1 "::error::Tests left files behind" \
  bash -c ': >"${PREFERENCES}/SomeTests.new.plist"'

new_case
expect "a failed run that leaves a suite names it and keeps its exit status" 7 \
  "SomeTests.new.plist" bash -c ': >"${PREFERENCES}/SomeTests.new.plist"; exit 7'

new_case
expect "a suite that is written again after the run" 1 "SomeTests.late.plist" \
  bash -c '(sleep 0.2; : >"${PREFERENCES}/SomeTests.late.plist") >/dev/null 2>&1 &'

new_case
expect "the one suite that may stay" 0 "Found no preferences" --allow group.com.example.App \
  bash -c ': >"${PREFERENCES}/group.com.example.App.plist"'

new_case
expect "a suite whose name only starts like the one that may stay" 1 "group.com.example.App.2" \
  --allow group.com.example.App bash -c ': >"${PREFERENCES}/group.com.example.App.2.plist"'

new_case
expect "a temporary folder named after a test" 1 "SomeTests-${uuid}" \
  bash -c 'mkdir "${TEMPORARY}/SomeTests-$1"' - "${uuid}"

new_case
expect "files of the system and the build tools" 0 "Found no preferences" \
  bash -c ': >"${PREFERENCES}/com.apple.Safari.WebApp.$1.plist"
    : >"${PREFERENCES}/group.com.apple.tips.$1.plist"
    : >"${PREFERENCES}/systemgroup.com.apple.icons.$1.plist"
    mkdir "${TEMPORARY}/TemporaryDirectory.a1" "${TEMPORARY}/$1" \
      "${TEMPORARY}/com.example.AppUITests.xctrunner"' - "${uuid}"

new_case
mv "${preferences}" "${preferences}.elsewhere"
ln -s "${preferences}.elsewhere" "${preferences}"
expect "a suite in a preferences folder that is a symbolic link" 1 "SomeTests.new.plist" \
  bash -c ': >"${PREFERENCES}/SomeTests.new.plist"'

new_case
expect "no command" 2 "usage:"

new_case
expect "an empty simulator" 2 "usage:" --simulator "" true

if [[ "$(uname)" == Darwin ]]; then
  new_case
  app="$(container Data/Application/A com.example.App)"
  group="$(container Shared/AppGroup/B group.com.example.App)"
  expect "an app's own storage in a simulator" 0 "Found no preferences" \
    --simulator SIMULATOR bash -c ': >"$1/Library/Preferences/com.example.App.plist"
      : >"$2/Library/Preferences/group.com.example.App.plist"' - "${app}" "${group}"

  # No name makes a suite another program's there.
  for name in test.1 settings; do
    new_case
    app="$(container Data/Application/A com.example.App)"
    expect "a suite named ${name} in a simulator's app" 1 \
      "com.example.App: Library/Preferences/${name}.plist" \
      --simulator SIMULATOR bash -c ': >"$1/Library/Preferences/$2.plist"' - "${app}" "${name}"

    new_case
    group="$(container Shared/AppGroup/B group.com.example.App)"
    expect "a suite named ${name} in a simulator's App Group" 1 \
      "group.com.example.App: Library/Preferences/${name}.plist" \
      --simulator SIMULATOR bash -c ': >"$1/Library/Preferences/$2.plist"' - "${group}" "${name}"
  done

  for identifier in com.apple.test.App group.is.workflow.my.app; do
    new_case
    app="$(container Data/Application/A "${identifier}")"
    expect "a suite in ${identifier}, one of the simulator's own" 0 "Found no preferences" \
      --simulator SIMULATOR bash -c ': >"$1/Library/Preferences/SomeTests.new.plist"' - "${app}"
  done

  new_case
  app="$(container Data/Application/A com.example.App)"
  expect "a temporary folder in a simulator's app" 1 "com.example.App: tmp/SomeTests-${uuid}" \
    --simulator SIMULATOR bash -c 'mkdir "$1/tmp/SomeTests-$2"' - "${app}" "${uuid}"

  new_case
  app="$(container Data/Application/A com.example.App)"
  : >"${app}/Library/Preferences/test.old.plist"
  expect "an app installed again keeps its old leftovers" 0 "Found no preferences" \
    --simulator SIMULATOR mv "${app}" "${app%/A}/C"

  new_case
  expect "a simulator that isn't there" 2 "no simulator" --simulator NONE true

  cases=$((cases + 1))
  status=0
  wait "${real}" || status=$?
  report "a real suite whose file is deleted too early" 1 "${suite}.plist" "${status}" \
    "$(cat "${work}/real")"
fi

if [[ ${failures} -ne 0 ]]; then
  echo "${failures} of ${cases} cases failed." >&2
  exit 1
fi
echo "All ${cases} cases passed."
