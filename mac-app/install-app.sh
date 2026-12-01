#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
APP_NAME="AIClockBridge"
SOURCE_APP="$SCRIPT_DIR/dist/$APP_NAME.app"
DESTINATION_DIR="${INSTALL_DIR:-$HOME/Applications}"
DESTINATION_APP="$DESTINATION_DIR/$APP_NAME.app"
LABEL="local.AIClockBridge"
DOMAIN="gui/$(id -u)"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"

"$SCRIPT_DIR/build-app.sh" >/dev/null
mkdir -p "$DESTINATION_DIR"
stage=$(mktemp -d "$DESTINATION_DIR/.$APP_NAME.XXXXXXXX")
candidate="$stage/$APP_NAME.app"
previous="$stage/previous.app"

cleanup() {
  if [[ -d "$previous" && ! -e "$DESTINATION_APP" ]]; then
    mv "$previous" "$DESTINATION_APP" || return
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
/usr/bin/ditto "$SOURCE_APP" "$candidate"
/usr/bin/codesign --verify --deep --strict "$candidate"

launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
rm -f "$PLIST_PATH"
while IFS= read -r pid; do
  if [[ "$(ps -ww -p "$pid" -o comm=)" == "$DESTINATION_APP/Contents/MacOS/$APP_NAME" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
done < <(pgrep -x "$APP_NAME" || true)

if [[ -e "$DESTINATION_APP" ]]; then
  mv "$DESTINATION_APP" "$previous"
fi
mv "$candidate" "$DESTINATION_APP"

print "$DESTINATION_APP"
