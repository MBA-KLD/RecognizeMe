#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Creates an ephemeral unlocked user keychain for headless CI Keychain CRUD verification
# (e.g., T13 in run_verify_unlock_gate.sh), runs the supplied command, and restores the
# runner's original keychain search list and default keychain on exit.
set -euo pipefail

if [ $# -eq 0 ]; then
    echo "Usage: $0 <command> [args...]" >&2
    exit 2
fi

VERIFY_KC=""
ORIG_KCS=()
ORIG_DEF_KC=""

cleanup_verify_kc() {
    if [ -n "$VERIFY_KC" ]; then
        if [ "${#ORIG_KCS[@]}" -gt 0 ]; then
            security list-keychains -d user -s "${ORIG_KCS[@]}" >/dev/null 2>&1 || true
        fi
        if [ -n "$ORIG_DEF_KC" ] && [ -f "$ORIG_DEF_KC" ]; then
            security default-keychain -d user -s "$ORIG_DEF_KC" >/dev/null 2>&1 || true
        fi
        security delete-keychain "$VERIFY_KC" >/dev/null 2>&1 || true
    fi
}
trap cleanup_verify_kc EXIT

VERIFY_KC="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/recognizeme-verify-$$.keychain-db"
VERIFY_KC_PW="$(openssl rand -hex 24)"
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::add-mask::$VERIFY_KC_PW"
fi
while IFS= read -r kc; do
    kc="${kc#\"}"
    kc="${kc%\"}"
    [ -n "$kc" ] && [ "$kc" != "$VERIFY_KC" ] && ORIG_KCS+=("$kc")
done < <(security list-keychains -d user | sed 's/^[[:space:]]*//')
ORIG_DEF_KC="$(security default-keychain -d user 2>/dev/null | sed 's/^[[:space:]]*//; s/^"//; s/"$//' || true)"
security delete-keychain "$VERIFY_KC" >/dev/null 2>&1 || true
security create-keychain -p "$VERIFY_KC_PW" "$VERIFY_KC"
security set-keychain-settings -lut 3600 "$VERIFY_KC"
security unlock-keychain -p "$VERIFY_KC_PW" "$VERIFY_KC"
security list-keychains -d user -s "$VERIFY_KC" ${ORIG_KCS[@]+"${ORIG_KCS[@]}"}
security default-keychain -s "$VERIFY_KC"

"$@"
