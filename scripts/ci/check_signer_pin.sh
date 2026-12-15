#!/usr/bin/env bash
#
# Compare the designated requirement of a built Dot.app with the one the remote
# installer installs by.
#
# The release workflow signs the app with Dot's certificate and publishes it.
# scripts/install-remote.sh refuses any app whose designated requirement is not
# the one it pins, so a release signed with a different certificate (a rotated
# identity, or an ad-hoc build) is refused on every Mac that installs it, after
# it has already shipped. This is the same comparison, run in the workflow
# before the artifact is packaged: the app's whole designated requirement,
# identifier included, has to be the requirement pinned in the installer.
#
# Usage: scripts/ci/check_signer_pin.sh <path-to-Dot.app>
#        scripts/ci/check_signer_pin.sh --self-test
#
# The pin is read from scripts/install-remote.sh. DOT_PIN_SOURCE names another
# file to read it from, so a test can run this against a doctored copy of the
# installer without touching the real one.
#
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
PIN_SOURCE="${DOT_PIN_SOURCE:-$REPO_ROOT/scripts/install-remote.sh}"

# Reads what a pin source pins: the requirement the installer checks and the
# certificate leaf hash named in it.
#
# Prints two lines: the pinned requirement, and the lowercased leaf hash. Fails
# when the source does not carry exactly one certificate leaf pin or does not
# set EXPECTED_REQUIREMENT once. Zero pins would compare against nothing and
# two would make it a guess which one shipped; no expectation would leave
# nothing to compare the app's requirement with.
#
# $1 is the file to read.
read_pin() {
  local source="$1" pins count expected expected_count
  pins="$(grep -Eo 'H"[0-9a-fA-F]{40}"' "$source" || true)"
  count="$(printf '%s\n' "$pins" | grep -c . || true)"
  if [ "$count" -ne 1 ]; then
    printf 'error: expected exactly one certificate leaf pin in %s, found %s\n' "$source" "$count" >&2
    return 1
  fi
  expected="$(sed -n "s/^EXPECTED_REQUIREMENT='\(.*\)'\$/\1/p" "$source")"
  expected_count="$(printf '%s\n' "$expected" | grep -c . || true)"
  if [ "$expected_count" -ne 1 ]; then
    printf 'error: expected exactly one EXPECTED_REQUIREMENT in %s, found %s\n' \
      "$source" "$expected_count" >&2
    return 1
  fi
  printf '%s\n%s\n' "$expected" "$(printf '%s' "$pins" | sed -E 's/^H"(.*)"$/\1/' | tr 'A-F' 'a-f')"
}

# The designated requirement an app carries, as codesign prints it.
#
# This is the reading scripts/install-remote.sh does: `codesign -d -r-` writes
# the line to stderr, and older versions of codesign prefix it with a comment
# marker. A failing codesign is reported with its own output rather than read
# as an app with no requirement.
#
# $1 is the app to read.
read_requirement() {
  local app="$1" output
  if ! output="$(codesign -d -r- "$app" 2>&1)"; then
    printf '%s\n' "$output" >&2
    printf 'error: codesign could not read the designated requirement of %s\n' "$app" >&2
    return 1
  fi
  printf '%s\n' "$output" | sed -n 's/^#* *designated => //p' | head -1
}

# Refuses an app whose designated requirement is not exactly the pinned one.
#
# The comparison is the one scripts/install-remote.sh makes: the whole
# requirement line, identifier included, against EXPECTED_REQUIREMENT. A
# requirement that adds another acceptable signer, such as
# `identifier "com.anandlo.dot" and certificate leaf = H"other" or certificate
# leaf = H"pin"`, names the pinned leaf and still is not the pinned
# requirement: the installer refuses it, so this does too.
#
# $1 is the requirement the app carries, $2 the pinned requirement, $3 the name
# of the app in the message. Returns 1 with both requirements on stderr when
# they differ.
compare_requirement() {
  local actual="$1" expected="$2" name="$3"
  if [ "$actual" != "$expected" ]; then
    printf "error: %s is not signed by the pinned requirement. Expected '%s', found '%s'.\n" \
      "$name" "$expected" "${actual:-no designated requirement}" >&2
    return 1
  fi
}

# The number of self-test cases that have passed.
self_test_cases=0

# Runs compare_requirement on a requirement it has to refuse.
#
# $1 names the case, $2 is the requirement the app carries, $3 the pinned one.
self_test_refuses() {
  local name="$1" actual="$2" expected="$3"
  if compare_requirement "$actual" "$expected" "the app" 2>/dev/null; then
    printf 'error: self-test: %s was accepted\n' "$name" >&2
    return 1
  fi
  self_test_cases=$((self_test_cases + 1))
}

# Runs read_pin on a source it has to refuse.
#
# $1 names the case, $2 is the pin source.
self_test_refuses_pin() {
  local name="$1" source="$2"
  if read_pin "$source" >/dev/null 2>&1; then
    printf 'error: self-test: %s was accepted\n' "$name" >&2
    return 1
  fi
  self_test_cases=$((self_test_cases + 1))
}

# Exercises the comparison and the pin reading with canned inputs, so a change
# in how a requirement is printed cannot quietly weaken the check. Exits 0 when
# every case behaves and 1 with the failing case named otherwise.
self_test() {
  local pin='8270a54cad8a33857bec32a208005af5480d26ad'
  local other='0000000000000000000000000000000000000000'
  local expected="identifier \"com.anandlo.dot\" and certificate leaf = H\"$pin\""
  local dir

  if ! compare_requirement "$expected" "$expected" "the app" 2>/dev/null; then
    printf 'error: self-test: the pinned requirement was refused\n' >&2
    return 1
  fi
  self_test_cases=$((self_test_cases + 1))

  self_test_refuses "a compound requirement that also names the pinned leaf" \
    "identifier \"com.anandlo.dot\" and certificate leaf = H\"$other\" or certificate leaf = H\"$pin\"" \
    "$expected" || return 1
  self_test_refuses "a requirement naming another identifier" \
    "identifier \"com.example.dot\" and certificate leaf = H\"$pin\"" \
    "$expected" || return 1
  self_test_refuses "a requirement with no certificate leaf" \
    "cdhash H\"$other\"" \
    "$expected" || return 1
  self_test_refuses "a requirement pinned to another certificate" \
    "identifier \"com.anandlo.dot\" and certificate leaf = H\"$other\"" \
    "$expected" || return 1
  self_test_refuses "an empty requirement" "" "$expected" || return 1

  dir="$(mktemp -d)"
  printf "EXPECTED_REQUIREMENT='%s'\n" "$expected" > "$dir/one.sh"
  printf "EXPECTED_REQUIREMENT='identifier \"com.anandlo.dot\"'\n" > "$dir/zero.sh"
  printf "EXPECTED_REQUIREMENT='%s'\n# an earlier pin H\"%s\"\n" "$expected" "$other" > "$dir/two.sh"

  if ! read_pin "$dir/one.sh" >/dev/null 2>&1; then
    printf 'error: self-test: a source pinning one certificate was refused\n' >&2
    rm -r "$dir"
    return 1
  fi
  self_test_cases=$((self_test_cases + 1))
  self_test_refuses_pin "a pin source with no pin" "$dir/zero.sh" || { rm -r "$dir"; return 1; }
  self_test_refuses_pin "a pin source with two pins" "$dir/two.sh" || { rm -r "$dir"; return 1; }
  rm -r "$dir"
  printf 'self-test: %s cases passed\n' "$self_test_cases"
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit 0
fi

APP="${1:-}"
if [ -z "$APP" ]; then
  printf 'usage: %s <path-to-Dot.app>\n' "$0" >&2
  exit 2
fi
if [ ! -d "$APP" ]; then
  printf 'error: %s is not an application bundle\n' "$APP" >&2
  exit 2
fi
if [ ! -f "$PIN_SOURCE" ]; then
  printf 'error: the pin source %s is not a file\n' "$PIN_SOURCE" >&2
  exit 2
fi

pin="$(read_pin "$PIN_SOURCE")"
expected="$(printf '%s\n' "$pin" | sed -n '1p')"
pinned="$(printf '%s\n' "$pin" | sed -n '2p')"

requirement="$(read_requirement "$APP")"
printf 'designated requirement: %s\n' "${requirement:-none}"

compare_requirement "$requirement" "$expected" "$APP"
printf 'designated requirement matches the pin in %s (certificate leaf %s)\n' "$PIN_SOURCE" "$pinned"
