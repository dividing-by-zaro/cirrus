#!/bin/zsh
# Cirrus backup engine: Kopia's own (Developer ID signed) server running as a launchd agent.
#
#   install-engine.sh prepare    copy the kopia binary, write engine.json + the LaunchAgent plist
#   install-engine.sh start      stop KopiaUI (so two engines don't both back up), load the agent
#   install-engine.sh stop       unload the agent (backups stop until `start`)
#   install-engine.sh status     show whether the agent is loaded and answering
#
# The engine needs Full Disk Access: add ~/Library/Application Support/Cirrus/engine/kopia
# in System Settings → Privacy & Security → Full Disk Access between `prepare` and `start`.
set -euo pipefail

SCRIPTS=${0:A:h}    # (inside a function, zsh's $0 is the function's name)
SRC_KOPIA=${KOPIA_BIN:-/Applications/KopiaUI.app/Contents/Resources/server/kopia}
DIR="$HOME/Library/Application Support/Cirrus"
ENGINE="$DIR/engine/kopia"
# Not ~/Library/Logs: cleaners such as Mole delete that, and launchd can't start the engine
# without its log folder.
LOG_DIR="$DIR/Logs"
LOG="$LOG_DIR/engine.log"
LABEL=app.cirrus.engine
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
KOPIA_CONFIG=${KOPIA_CONFIG:-"$HOME/Library/Application Support/kopia/repository.config"}
PORT=51530
DOMAIN="gui/$(id -u)"

xml() {  # escape a value for the plist (a path may contain & < >)
  local v=${1//&/&amp;}; v=${v//</&lt;}; v=${v//>/&gt;}
  print -r -- "$v"
}

engine_get() {  # curl the engine with its password on stdin, not the command line
  jq -r '"user = \"kopia:\(.password)\""' "$DIR/engine.json" | curl -sf --connect-timeout 2 --max-time 5 -K - "$@" "http://127.0.0.1:$PORT/"
}

prepare() {
  [ -x "$SRC_KOPIA" ] || { echo "kopia binary not found at $SRC_KOPIA (set KOPIA_BIN)"; exit 1; }
  [ -f "$KOPIA_CONFIG" ] || { echo "no Kopia repository config at $KOPIA_CONFIG"; exit 1; }
  mkdir -p "$DIR/engine" "$DIR/Mounts" "$LOG_DIR" "$HOME/Library/LaunchAgents"
  if [ ! "$SRC_KOPIA" -ef "$ENGINE" ]; then
    # Copy beside it and rename, so a running engine keeps its own file instead of being
    # rewritten in place.
    cp -f "$SRC_KOPIA" "$ENGINE.new"
    mv -f "$ENGINE.new" "$ENGINE"
  fi
  codesign --verify --strict "$ENGINE"   # keeps Kopia LLC's signature, so Full Disk Access survives updates

  umask 077
  # Keep an existing password; the new one goes through the environment, not the command line.
  local current='{}'
  [ -f "$DIR/engine.json" ] && current=$(<"$DIR/engine.json")
  NEW_PW=$(openssl rand -hex 24) jq --argjson port $PORT --arg label $LABEL \
      --arg kopia "$ENGINE" --arg log "$LOG" --arg config "$KOPIA_CONFIG" \
      '{port: $port, username: "kopia", password: (.password // env.NEW_PW), label: $label,
        kopiaPath: $kopia, logPath: $log, kopiaConfig: $config}' <<<"$current" > "$DIR/engine.json.new"
  mv -f "$DIR/engine.json.new" "$DIR/engine.json"
  local pw; pw=$(jq -r .password "$DIR/engine.json")

  cat > "$PLIST.new" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml "$ENGINE")</string>
    <string>server</string>
    <string>start</string>
    <string>--ui</string>
    <string>--insecure</string>
    <string>--address=127.0.0.1:$PORT</string>
    <string>$(xml "--config-file=$KOPIA_CONFIG")</string>
    <string>--kopiaui-notifications</string>
    <string>--error-notifications=always</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>KOPIA_SERVER_PASSWORD</key><string>$pw</string>
    <key>KOPIA_CHECK_FOR_UPDATES</key><string>false</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>$(xml "$LOG")</string>
  <key>StandardErrorPath</key><string>$(xml "$LOG")</string>
</dict>
</plist>
EOF
  plutil -lint "$PLIST.new" >/dev/null || { echo "the generated $PLIST.new is not valid; kept the old one"; exit 1; }
  mv -f "$PLIST.new" "$PLIST"
  echo "prepared engine at $ENGINE"
}

start() {
  [ -f "$PLIST" ] || prepare
  mkdir -p "$LOG_DIR"   # cleaners like Mole delete ~/Library/Logs folders
  if pgrep -x KopiaUI >/dev/null; then
    echo "quitting KopiaUI so only one engine runs backups"
    pkill -x KopiaUI || true
    for _ in {1..30}; do pgrep -f "KopiaUI.app/Contents/Resources/server/kopia server" >/dev/null || break; sleep 0.5; done
    pkill -INT -f "KopiaUI.app/Contents/Resources/server/kopia server" 2>/dev/null || true
  fi
  # Keep compression on (cheap storage); needs no AWS sign-in. See scripts/cost-settings.sh.
  "$SCRIPTS/cost-settings.sh" apply --kopia || echo "could not check compression; see scripts/cost-settings.sh"
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  # bootout returns before the job is fully gone, and bootstrap fails (error 5) until it is.
  for i in {1..20}; do
    launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break
    sleep 0.5
  done
  for i in {1..5}; do
    launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null && break
    [ $i = 5 ] && { echo "launchd would not load $PLIST"; exit 1; }
    sleep 1
  done
  for _ in {1..40}; do
    engine_get -o /dev/null && { echo "engine is running on 127.0.0.1:$PORT"; return; }
    sleep 0.5
  done
  echo "engine did not answer yet; see $LOG"
  exit 1
}

stop() {
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null && echo "engine stopped" || echo "engine was not loaded"
}

engine_status() {
  launchctl print "$DOMAIN/$LABEL" 2>/dev/null | grep -E "state =|pid =" | head -2 || echo "not loaded"
  engine_get -o /dev/null -w "http %{http_code}\n" || true
}

case "${1:-}" in
  prepare) prepare ;;
  start) start ;;
  stop) stop ;;
  status) engine_status ;;
  *) echo "usage: $0 prepare|start|stop|status"; exit 2 ;;
esac
