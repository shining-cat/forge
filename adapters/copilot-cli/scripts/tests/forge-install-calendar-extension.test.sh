#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ADAPTER="$(cd "$SCRIPT_DIR/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -f "$TMP/preview" "$TMP/settings"; find "$TMP" -depth -delete' EXIT
export HOME="$TMP/home" COPILOT_HOME="$TMP/copilot"
mkdir -p "$HOME" "$COPILOT_HOME" "$TMP/vault"
conf="$COPILOT_HOME/forge.conf"
extension=extensions/forge-calendar/extension.mjs
printf 'VAULT_PATH=%s\nCALENDAR_PROVIDER=m365\nCUSTOM_SETTING=preserved\n' "$TMP/vault" > "$conf"
printf '{"extensions":{"enabled":false},"statusLine":{"type":"command","command":"custom"}}\n' \
  > "$COPILOT_HOME/settings.json"
cp "$COPILOT_HOME/settings.json" "$TMP/settings"

install() { bash "$ADAPTER/install.sh" --vault-path "$TMP/vault" "$@"; }
assert_absent() {
  if grep -qE "$1" "$2"; then
    printf 'Unexpected match for %s in %s\n' "$1" "$2" >&2
    exit 1
  fi
}

install --dry-run > "$TMP/preview"
assert_absent 'forge-calendar/extension|CALENDAR_NATIVE_HISTORY_ALLOWED' "$TMP/preview"
install --with-m365-calendar-extension --dry-run > "$TMP/preview"
grep -Fq "$COPILOT_HOME/$extension" "$TMP/preview"
grep -Fq 'would set CALENDAR_NATIVE_HISTORY_ALLOWED=true' "$TMP/preview"
test ! -e "$COPILOT_HOME/$extension"
assert_absent '^CALENDAR_NATIVE_HISTORY_ALLOWED=' "$conf"

install >/dev/null
test ! -e "$COPILOT_HOME/$extension"
assert_absent '^CALENDAR_NATIVE_HISTORY_ALLOWED=' "$conf"
install --with-m365-calendar-extension >/dev/null
cmp "$ADAPTER/$extension" "$COPILOT_HOME/$extension"
test ! -e "$COPILOT_HOME/extensions/forge-calendar/extension.test.mjs"
grep -qx 'CALENDAR_NATIVE_HISTORY_ALLOWED=true' "$conf"
grep -qx 'CALENDAR_PROVIDER=m365' "$conf"
grep -qx 'CUSTOM_SETTING=preserved' "$conf"
cmp "$TMP/settings" "$COPILOT_HOME/settings.json"
echo "M365 calendar extension installer tests passed"
