#!/usr/bin/env bash
#
# Compare the signer of a built Dot.app with the certificate the remote
# installer installs by.
#
# The release workflow signs the app with Dot's certificate and publishes it.
# scripts/install-remote.sh refuses any app whose designated requirement is not
# the one it pins, so a release signed with a different certificate (a rotated
# identity, or an ad-hoc build) is refused on every Mac that installs it, after
# it has already shipped. This is the same comparison, run in the workflow
# before the artifact is packaged: the 40-hex certificate leaf hash in the
# built app's designated requirement has to be the hash pinned in the installer.
#
# Usage: scripts/ci/check_signer_pin.sh <path-to-Dot.app>
#
# The pin is read from scripts/install-remote.sh. DOT_PIN_SOURCE names another
# file to read it from, so a test can run this against a doctored copy of the
# installer without touching the real one.
#
set -euo pipefail

APP="${1:-}"
if [ -z "$APP" ]; then
  printf 'usage: %s <path-to-Dot.app>\n' "$0" >&2
  exit 2
fi
if [ ! -d "$APP" ]; then
  printf 'error: %s is not an application bundle\n' "$APP" >&2
  exit 2
fi

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
PIN_SOURCE="${DOT_PIN_SOURCE:-$REPO_ROOT/scripts/install-remote.sh}"
if [ ! -f "$PIN_SOURCE" ]; then
  printf 'error: the pin source %s is not a file\n' "$PIN_SOURCE" >&2
  exit 2
fi

# The installer pins one certificate leaf hash. Zero pins would compare against
# nothing and two would make it a guess which one shipped, so either is a
# failure of this check rather than of the app.
pins="$(grep -Eo 'H"[0-9a-fA-F]{40}"' "$PIN_SOURCE" || true)"
count="$(printf '%s\n' "$pins" | grep -c . || true)"
if [ "$count" -ne 1 ]; then
  printf 'error: expected exactly one certificate leaf pin in %s, found %s\n' \
    "$PIN_SOURCE" "$count" >&2
  exit 1
fi
pinned="$(printf '%s' "$pins" | sed -E 's/^H"(.*)"$/\1/' | tr 'A-F' 'a-f')"

# The requirement the app carries, read the way the installer reads it: codesign
# writes the line to stderr and older versions prefix it with a comment marker.
requirement="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^#* *designated => //p' | head -1)"
printf 'designated requirement: %s\n' "${requirement:-none}"

actual="$(printf '%s' "$requirement" \
  | sed -nE 's/.*certificate leaf = H"([0-9a-fA-F]{40})".*/\1/p' \
  | head -1 | tr 'A-F' 'a-f')"
if [ -z "$actual" ]; then
  printf 'error: %s carries no certificate-leaf requirement, so no release certificate signed it: %s\n' \
    "$APP" "${requirement:-no designated requirement}" >&2
  exit 1
fi
if [ "$actual" != "$pinned" ]; then
  printf 'error: %s is signed with certificate leaf %s but %s pins %s\n' \
    "$APP" "$actual" "$PIN_SOURCE" "$pinned" >&2
  exit 1
fi
printf 'certificate leaf %s matches the pin in %s\n' "$actual" "$PIN_SOURCE"
