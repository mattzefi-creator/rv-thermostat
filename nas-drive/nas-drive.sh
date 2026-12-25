#!/bin/bash
# nas-drive: make a NAS share show up as a drive on a Mac, with a local cache
# so it stays usable over a slow or distant connection. See README.md.
set -euo pipefail

RCLONE_VERSION=v1.76.1
SHA_ARM64=f8a11796fca19cf93e8f2ea9975c63ce976b48975af3f3ccf734441479eac292
SHA_AMD64=e87e6578a46f1f4fc6c47f06cc998b738c6ef4499ead8409f1a85fef63386213

APP="$HOME/.nas-drive"
SETTINGS="$APP/settings"
REMOTE_CONF="$APP/rclone.conf" # encrypted; its key is in the Keychain
CACHE="$APP/cache"
RCLONE="$APP/rclone"
LABEL="local.nas-drive"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
VOLUME_PLIST="/Library/LaunchDaemons/$LABEL.volume.plist"
DOMAIN="gui/$(id -u)"
KEY_COMMAND="security find-generic-password -a nas-drive -s nas-drive -w"

say() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

ask() { # ask VARIABLE "Question" "default"
  local reply
  read -r -p "$2${3:+ [$3]}: " reply || die "Setup canceled."
  printf -v "$1" '%s' "${reply:-$3}"
}

# True if dotted version $1 is at least $2.
at_least() {
  local a1 a2 b1 b2 rest
  IFS=. read -r a1 a2 rest <<< "$1.0"
  IFS=. read -r b1 b2 rest <<< "$2.0"
  [ "$a1" -gt "$b1" ] || { [ "$a1" -eq "$b1" ] && [ "$a2" -ge "$b2" ]; }
}

load_settings() {
  [ -f "$SETTINGS" ] || die "Not set up yet. Run: bash nas-drive.sh install"
  # shellcheck source=/dev/null
  . "$SETTINGS"
}

is_mounted() { case "$(mount)" in *" on $MOUNT "*) ;; *) return 1 ;; esac; }
is_loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
is_running() { kill -0 "$(cat "$APP/pid" 2>/dev/null)" 2>/dev/null; }
reachable() { nc -z -w 8 "$NAS_HOST" 445 >/dev/null 2>&1; }
force_unmount() { umount -f "$MOUNT" 2>/dev/null || diskutil unmount force "$MOUNT"; }

# Finder leaves a hidden .DS_Store in the empty folder if it is opened while the
# drive is off, and rclone refuses to mount over a folder that isn't empty.
clear_folder() { if ! is_mounted; then rm -f "$MOUNT/.DS_Store"; fi; }

# Files saved to the drive but not yet on the NAS. Read from rclone's cache
# records rather than from rclone, so it is right even when nothing is running.
pending_uploads() {
  { grep -rlE '"Dirty": *true' "$CACHE/vfsMeta" 2>/dev/null || true; } | wc -l | tr -d ' '
}

remote() { "$RCLONE" --config "$REMOTE_CONF" --password-command "$KEY_COMMAND" --ask-password=false "$@"; }

get_rclone() {
  local arch sha name tmp
  if [ -x "$RCLONE" ] && [ "$("$RCLONE" version 2>/dev/null | sed -n 1p)" = "rclone $RCLONE_VERSION" ]; then return; fi
  case "$(uname -m)" in
    arm64) arch=arm64 sha=$SHA_ARM64 ;;
    *) arch=amd64 sha=$SHA_AMD64 ;;
  esac
  name="rclone-$RCLONE_VERSION-osx-$arch"
  tmp=$(mktemp -d)
  say "Downloading rclone..."
  curl -fL --progress-bar -o "$tmp/rclone.zip" \
    "https://github.com/rclone/rclone/releases/download/$RCLONE_VERSION/$name.zip" || die "Download failed."
  [ "$(shasum -a 256 "$tmp/rclone.zip" | cut -d' ' -f1)" = "$sha" ] || die "The download was damaged or altered."
  unzip -q "$tmp/rclone.zip" -d "$tmp"
  mv -f "$tmp/$name/rclone" "$RCLONE"
  rm -rf "$tmp"
}

check_disk_support() {
  local v
  local need=15.4
  if [ "$WRITABLE" = no ]; then need=26.4; fi # view-only disks need a newer macOS
  v=$(sw_vers -productVersion)
  at_least "$v" "$need" || die "This needs macOS $need or later (this is $v). Update macOS, or choose network."
  v=$(defaults read /Library/Filesystems/macfuse.fs/Contents/Info CFBundleShortVersionString 2>/dev/null) || v=0
  at_least "$v" 5.5 || die "Disk style needs macFUSE 5.5 or later. Get it from https://macfuse.io, then run this again."
}

plist() { # plist LABEL "extra keys" ARGUMENT...
  local label=$1 extra=$2 arg
  shift 2
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>RunAtLoad</key><true/>
  $extra
  <key>ProgramArguments</key>
  <array>
XML
  for arg in "$@"; do printf '    <string>%s</string>\n' "$arg"; done
  printf '  </array>\n</dict>\n</plist>\n'
}

# macOS only allows user-space disks directly under /Volumes, where ordinary
# users can't create folders, and removes the folder on eject. This small
# system job does one thing: put the empty folder back when it is missing.
install_volume_job() {
  local tmp
  tmp=$(mktemp)
  plist "$LABEL.volume" "<key>WatchPaths</key><array><string>/Volumes</string></array>" \
    /bin/sh -c "[ -e \"\$1\" ] || install -d -o \"\$2\" \"\$1\"" sh "$MOUNT" "$(id -un)" > "$tmp"
  say "Your Mac password is needed once, to create the drive's folder in /Volumes."
  sudo launchctl bootout "system/$LABEL.volume" 2>/dev/null || true
  sudo install -m 644 -o root -g wheel "$tmp" "$VOLUME_PLIST"
  sudo launchctl bootstrap system "$VOLUME_PLIST"
  rm -f "$tmp"
}

remove_volume_job() {
  [ -e "$VOLUME_PLIST" ] || return 0
  sudo launchctl bootout "system/$LABEL.volume" 2>/dev/null || true
  sudo rm -f "$VOLUME_PLIST"
}

cmd_install() {
  local NAS_HOST="" NAS_USER="" NAS_SHARE="" NAME="" STYLE="" CACHE_GB="" MOUNT="" WRITABLE=""
  local old_share="" password obscured key v
  [ "$(uname)" = Darwin ] || die "This only runs on a Mac."
  [ "$(id -u)" -ne 0 ] || die "Run this without sudo."

  # Earlier answers become the defaults.
  if [ -f "$SETTINGS" ]; then load_settings; old_share=$NAS_SHARE; fi

  say "Drive style:"
  say "  disk     looks like an attached drive. Needs macFUSE, whose attached mode is new."
  say "  network  looks like a connected server. Uses only what's built into macOS."
  ask STYLE "Style" "${STYLE:-disk}"
  case "$STYLE" in
    disk)
      ask WRITABLE "Allow saving, changing and deleting files on the NAS (yes or no)" "${WRITABLE:-yes}"
      case "$WRITABLE" in yes|no) ;; *) die "Type yes or no." ;; esac
      check_disk_support
      ;;
    network) WRITABLE=yes ;;
    *) die "Type disk or network." ;;
  esac

  say "Use an address that works from wherever this Mac is, such as the NAS's Tailscale IP."
  ask NAS_HOST "NAS address" "$NAS_HOST"
  NAS_HOST=${NAS_HOST#smb://}; NAS_HOST=${NAS_HOST%%/*}
  case "$NAS_HOST" in
    *quickconnect*) die "QuickConnect addresses don't carry file sharing. Use a Tailscale or other VPN address." ;;
    ''|*[!A-Za-z0-9.:_-]*) die "That isn't a valid address." ;;
  esac
  ask NAS_USER "NAS username" "$NAS_USER"
  [ -n "$NAS_USER" ] || die "A username is required."
  ask NAS_SHARE "Shared folder (blank shows all of them)" "$NAS_SHARE"
  ask NAME "Drive name" "${NAME:-NAS}"
  case "$NAME" in
    [!A-Za-z0-9]*|*[!A-Za-z0-9\ _-]*) die "Use only letters, numbers, spaces, - and _ in the name." ;;
  esac
  ask CACHE_GB "Most disk space to use for cached files, in GB" "${CACHE_GB:-50}"
  case "$CACHE_GB" in *[!0-9]*|0*) die "Enter a whole number of GB." ;; esac

  v=$(pending_uploads)
  if [ "$v" -ne 0 ] && { [ "$NAS_SHARE" != "$old_share" ] || [ "$WRITABLE" = no ]; }; then
    die "$v saved file(s) haven't reached the NAS yet. Start the drive and let them finish first."
  fi

  say "Checking the connection..."
  reachable || die "Can't reach $NAS_HOST. Check the address, that SMB is on in the NAS settings, and that your VPN is connected."

  # Stop the old drive in a subshell, because cmd_stop reloads the old settings.
  if is_loaded; then (cmd_stop); fi
  if [ "$STYLE" = disk ]; then MOUNT="/Volumes/$NAME"; else MOUNT="$HOME/$NAME"; fi
  if is_mounted; then die "Something else is already mounted at $MOUNT. Pick another name."; fi
  clear_folder
  if [ -e "$MOUNT" ]; then
    if [ ! -d "$MOUNT" ] || [ -n "$(ls -A "$MOUNT")" ]; then
      die "$MOUNT already exists and isn't empty. Pick another name."
    fi
  fi

  mkdir -p "$CACHE"
  chmod 700 "$APP"
  get_rclone

  read -r -s -p "NAS password (hidden as you type): " password || die "Setup canceled."
  say ""
  # The login is kept in an encrypted file. The random key that opens it goes
  # to the Keychain over stdin, so neither shows up in the process list.
  obscured=$(printf '%s\n' "$password" | "$RCLONE" obscure -)
  key=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
  printf 'add-generic-password -U -a nas-drive -s nas-drive -w %s\n' "$key" | security -i
  (umask 077; printf '[nasdrive]\ntype = smb\nhost = %s\nuser = %s\npass = %s\n' \
    "$NAS_HOST" "$NAS_USER" "$obscured" > "$REMOTE_CONF")
  remote config encryption set >/dev/null 2>&1 || { rm -f "$REMOTE_CONF"; die "Could not save the login securely."; }
  remote lsf --max-depth 1 --contimeout 20s --retries 1 --low-level-retries 2 "nasdrive:$NAS_SHARE" >/dev/null ||
    die "The NAS answered but refused that login or shared folder (details above)."

  if [ "$0" != "$APP/nas-drive" ]; then cp "$0" "$APP/nas-drive"; fi
  chmod 755 "$APP/nas-drive"
  for v in STYLE WRITABLE NAS_HOST NAS_USER NAS_SHARE NAME MOUNT CACHE_GB; do
    printf '%s=%q\n' "$v" "${!v}"
  done > "$SETTINGS"
  tmutil addexclusion "$CACHE" 2>/dev/null || true

  if [ "$STYLE" = disk ]; then
    install_volume_job
  else
    remove_volume_job
    mkdir -p "$MOUNT"
    # Show it on the desktop, where macOS hides connected servers by default.
    defaults write com.apple.finder ShowMountedServersOnDesktop -bool true
    killall Finder 2>/dev/null || true
  fi

  mkdir -p "$(dirname "$PLIST")"
  # Failures are retried every 30 seconds. A clean exit (ejecting the drive in
  # Finder) is left alone until the next login or "nas-drive start".
  plist "$LABEL" "<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardErrorPath</key><string>$APP/launchd.log</string>" \
    /bin/bash "$APP/nas-drive" run > "$PLIST"

  cmd_start
  say "To manage it later: ~/.nas-drive/nas-drive status"
}

cmd_run() { # started by launchd
  load_settings
  umask 077
  if is_mounted; then force_unmount; fi # left by a crash
  reachable || die "$(date '+%F %T') $NAS_HOST is unreachable, will retry"
  clear_folder
  echo $$ > "$APP/pid" # exec keeps this process id

  local args
  args=(
    "nasdrive:$NAS_SHARE" "$MOUNT"
    --cache-dir "$CACHE"
    --vfs-cache-mode full
    --vfs-cache-max-size "${CACHE_GB}G"
    --vfs-cache-max-age 8760h
    --vfs-cache-min-free-space 15G
    --vfs-read-chunk-size 16M
    --vfs-read-chunk-streams 4
    --vfs-read-ahead 128M
    --dir-cache-time 10m
    --contimeout 20s
    --log-level INFO --log-file "$APP/nas-drive.log"
    --log-file-max-size 5M --log-file-max-backups 1
    --config "$REMOTE_CONF" --password-command "$KEY_COMMAND" --ask-password=false
  )
  if [ "$WRITABLE" != yes ]; then args+=(--read-only); fi
  if [ "$STYLE" = disk ]; then
    # Always name the user-space backend: macFUSE otherwise uses its kernel
    # extension. "local" is what makes macOS treat it as an attached disk.
    exec "$RCLONE" mount -o backend=fskit -o local --volname "$NAME" "${args[@]}"
  fi
  mkdir -p "$MOUNT"
  # locallocks: rclone's NFS server has no lock service, so lock on this Mac.
  exec "$RCLONE" nfsmount -o locallocks "${args[@]}"
}

cmd_start() {
  load_settings
  if is_mounted && is_running; then say "Already connected at $MOUNT"; return; fi
  local _
  for _ in 1 2 3 4 5; do # launchd needs a moment after a recent stop
    if is_loaded || launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null; then break; fi
    sleep 1
  done
  is_loaded || die "macOS would not start the background job."
  launchctl kickstart "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
  for _ in $(seq 1 45); do
    if is_mounted && is_running; then say "Connected at $MOUNT"; return; fi
    sleep 1
  done
  say "Not connected yet. Recent messages:"
  tail -n 5 "$APP/launchd.log" "$APP/nas-drive.log" 2>/dev/null || true
  if [ "$STYLE" = disk ]; then
    say "If this is the first time, turn on macFUSE in System Settings > General >"
    say "Login Items & Extensions > File System Extensions, then run: ~/.nas-drive/nas-drive start"
    say "Don't approve a kernel extension or lower startup security; this doesn't need either."
  fi
  return 1
}

cmd_stop() {
  load_settings
  local _ n
  n=$(pending_uploads)
  [ "$n" -eq 0 ] || say "$n saved file(s) haven't reached the NAS yet. They're kept, and upload on the next start."
  if is_loaded; then launchctl bootout "$DOMAIN/$LABEL" || true; fi
  for _ in $(seq 1 15); do
    if ! is_mounted && ! is_loaded; then say "Disconnected."; return; fi
    sleep 1
  done
  # rclone is gone but the mount stayed behind.
  if ! is_loaded && force_unmount; then say "Disconnected."; return; fi
  die "The drive is still in use. Close any files open on it and try again."
}

cmd_status() {
  load_settings
  if is_mounted && is_running; then say "Drive:   connected at $MOUNT ($STYLE style)"; else say "Drive:   not connected"; fi
  if reachable; then say "NAS:     reachable"; else say "NAS:     not reachable (check internet or VPN)"; fi
  say "Waiting: $(pending_uploads) file(s) to upload"
  say "Cache:   $(du -sh "$CACHE" 2>/dev/null | cut -f1) used of ${CACHE_GB}G"
}

cmd_refresh() {
  load_settings
  is_mounted && is_running || die "The drive isn't connected."
  launchctl kill SIGHUP "$DOMAIN/$LABEL" # rclone drops its cached folder listings
  say "Folder listings will reload from the NAS."
}

cmd_uninstall() {
  load_settings
  local n
  n=$(pending_uploads)
  if [ "$n" -ne 0 ] && [ "${1:-}" != --force ]; then
    die "$n saved file(s) haven't reached the NAS yet. Start the drive and let them finish, or use --force to discard them."
  fi
  cmd_stop
  remove_volume_job
  if [ "$STYLE" = network ]; then rmdir "$MOUNT" 2>/dev/null || true; fi
  security delete-generic-password -a nas-drive -s nas-drive >/dev/null 2>&1 || true
  rm -f "$PLIST"
  rm -rf "$APP"
  say "Removed. Nothing on the NAS was changed."
}

case "${1:-}" in
  install|run|start|stop|status|refresh) "cmd_$1" ;;
  uninstall) cmd_uninstall "${2:-}" ;;
  *) say "Usage: nas-drive install | start | stop | status | refresh | uninstall" ;;
esac
