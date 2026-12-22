#!/bin/bash
# Pre-release video QA of Yap for iPhone, on an iOS Simulator. `--help` says how to use it,
# scripts/README_IOS_VIDEO_QA.md what it checks, scripts/test_ios_video_qa.sh tests it.
#
# Two rules everything here keeps:
#   - Every simctl call passes `guard_simctl`, an allowlist. Nothing is ever erased, and only
#     a simulator this very run created can be shut down or deleted.
#   - Yap runs in a home folder of this run's own, on made-up data. What a Yap already on the
#     simulator holds is neither recorded nor changed.
set -euo pipefail

BUNDLE_ID="com.yap-dictate.ios"
DEFAULT_SIMULATOR="Yap QA iPhone 16 Pro"
# Other people's work is on this one: it is not even a target.
UNTOUCHABLE_UDID="0C0F9F75-FD01-4F5F-8450-82DAFED03071"   # iPhone 18 Pro
# May be a target. Never erased, shut down or deleted.
PROTECTED_UDIDS=("$UNTOUCHABLE_UDID" "A3B91195-4BD0-4D11-8817-9CA05AA27E6B")
DISPOSABLE_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"
# Made up, and the same every run: the paired Mac in the seeded data.
QA_MAC_ID="51A00000-0000-4000-8000-000000000001"
PYTHON="/usr/bin/python3"
SIMCTL_TIMEOUT=120

# id | what it shows | the link that leads there. The first is the launch itself. Each page
# has to look different from the one before it, which is how a link that went nowhere shows.
# Not yap://settings/mac-sync: it lists the real Macs on this network, by name.
CHECKPOINTS=(
  "cold-launch|Cold launch, on the Meetings tab|"
  "ambient-deck|Ambient deck, with a paired Mac|yap://ambient"
  "ambient-timeline|Ambient timeline, scrolled to its newest photo|yap://ambient?section=visuals"
  "vibes|Vibes tab|yap://vibes"
  "settings|Settings tab|yap://settings"
  "keyboard-settings|Keyboard settings|yap://settings/keyboard"
  "keyboard-preview|Keyboard preview|yap://settings/keyboard-sandbox"
  "meetings|Back to the Meetings tab|yap://meetings"
)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
UDID="" OUT="" DERIVED="" DURATION=30
SKIP_BUILD=0 DRY_RUN=0 DISPOSABLE=0 REPLACE_RUNNING=0
CREATED_UDID="" WORK="" APP_PID="" RECORDER_PID="" MAC_PID="" MAC_PORT="" OUT_CLAIMED=0 STARTED_LOCAL=""
VIDEO="" DEVICE_STATE="" DEVICE_RUNTIME="" DEVICE_TYPE=""

usage() {
  cat <<'EOF'
Usage: scripts/ios_video_qa.sh [options]

Builds Yap for the iOS Simulator, launches it on made-up data, records a tour of its main
pages, and checks the result: no crashes, no blank pages, every page reached, clean exit.

Options:
  --udid <UDID>         Simulator to use. Default: the one named "Yap QA iPhone 16 Pro".
  --disposable          Create a simulator for this run and delete it afterwards.
  --output-dir <DIR>    Where the results go: a new or empty folder, outside any git
                        checkout. Default: a new folder in $TMPDIR.
  --derived-data <DIR>  Keep the build here, for a later --skip-build.
                        Default: a temporary folder, deleted at the end.
  --skip-build          Use the app already in --derived-data. It passes only if this
                        script built it from the current commit.
  --duration <SEC>      Seconds spread over the tour, 10 to 300. Default: 30. The recording
                        runs somewhat longer: opening pages takes time too.
  --replace-running     Go ahead when Yap is already running on the simulator. That Yap is
                        quit. Without this the run is refused.
  --dry-run             Check the options and print the plan. Changes nothing.
  --help                Show this.

Results, in the output folder:
  qa_report.json  qa_summary.md  yap-ios-qa.mp4  screenshots/*.png  keyframes/*.png

Exit status:
  0  passed    1  a check failed (see the report)    2  refused: options or safety
  3  could not run, so there is no report: treat it as not passed

Yap on the simulator is replaced by this build; its data is left alone. The simulator is
left booted. "iPhone 18 Pro" (0C0F9F75-…) is never used. Nothing is ever erased.
EOF
}

say() { printf '==> %s\n' "$*"; }
refuse() { printf 'ios_video_qa: refused: %s\n' "$*" >&2; exit 2; }
fail() { printf 'ios_video_qa: %s\n' "$*" >&2; exit 3; }

# MARK: - Safety

upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

is_protected() {
  local udid protected
  udid="$(upper "$1")"
  for protected in "${PROTECTED_UDIDS[@]}"; do
    [[ "$udid" == "$protected" ]] && return 0
  done
  return 1
}

# Exits unless `simctl "$@"` is something this script may do. "booted", "all" and names are
# refused along with every simulator but the target.
guard_simctl() {
  local verb="${1:-}" device="${2:-}"
  case "$verb" in
    list) return 0 ;;
    create)
      (( DISPOSABLE )) || refuse "simctl create without --disposable"
      return 0 ;;
    shutdown|delete)
      is_protected "$device" && refuse "simctl $verb on the protected simulator $device"
      [[ $# -eq 2 && -n "$CREATED_UDID" && "$device" == "$CREATED_UDID" ]] \
        || refuse "simctl $verb on a simulator this run did not create: ${device:-none named}"
      return 0 ;;
    boot|bootstatus|install|launch|terminate|openurl|io|spawn) ;;
    *) refuse "simctl ${verb:-with no command} is not something this script does" ;;
  esac
  [[ "$(upper "$device")" != "$UNTOUCHABLE_UDID" ]] || refuse "the protected iPhone 18 Pro is not to be touched"
  [[ -n "$UDID" && "$device" == "$UDID" ]] || refuse "simctl $verb on ${device:-no simulator}, which is not the target"
}

# Runs a command for at most $1 seconds; 124 when it had to be stopped.
bounded() {
  "$PYTHON" -I -c '
import subprocess, sys
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
' "$@"
}

sim() {
  guard_simctl "$@"
  bounded "$SIMCTL_TIMEOUT" xcrun simctl "$@"
}

# Prints the real path of a folder that may be written to, or refuses. $1 is the option.
safe_path() {
  local option="$1" path="$2" home current part allowed=0
  local -a parts
  [[ -n "$path" ]] || refuse "$option is empty"
  [[ "$path" != *[[:cntrl:]]* ]] || refuse "$option has a control character in it"
  case "/$path/" in */../*) refuse "$option may not contain '..': $path" ;; esac
  [[ "$path" == /* ]] || path="$(pwd -P)/$path"
  # macOS's own links, spelled out, so that every other link can be refused.
  case "$path/" in /tmp/*|/var/*) path="/private$path" ;; esac

  home="$(cd "$HOME" && pwd -P)"
  current=""
  IFS=/ read -r -a parts <<< "$path"
  for part in "${parts[@]}"; do
    [[ -z "$part" || "$part" == . ]] && continue
    # Compared as files, not as text: the disk does not tell upper case from lower.
    if [[ -n "$current" ]]; then
      if [[ "$current" -ef "$home" || "$current" -ef /private/tmp || "$current" -ef /private/var/folders || "$current" == /Volumes ]]; then
        allowed=1
      fi
    fi
    current="$current/$part"
    [[ ! -L "$current" ]] || refuse "$option goes through a symbolic link: $current"
    [[ ! -e "$current" || -d "$current" ]] || refuse "$option goes through something that is not a folder: $current"
    [[ ! -e "$current/.git" ]] || refuse "$option is inside a git checkout: $current"
    [[ ! "$current" -ef "$home/Library" ]] || refuse "$option is inside ~/Library"
  done
  [[ ! "$current" -ef "$home" ]] || refuse "$option is your home folder itself"
  (( allowed )) || refuse "$option has to be a folder in your home folder, /tmp, \$TMPDIR or /Volumes: $path"
  printf '%s\n' "$current"
}

# Makes the output folder this run's: new, or empty and the user's own.
claim_output() {
  local again
  mkdir -p "$(dirname "$OUT")"
  if ! mkdir "$OUT" 2>/dev/null; then
    [[ -d "$OUT" && ! -L "$OUT" && -O "$OUT" ]] || refuse "--output-dir cannot be used: $OUT"
    [[ -z "$(ls -A "$OUT")" ]] || refuse "--output-dir is not empty, and nothing is overwritten: $OUT"
  fi
  again="$(safe_path --output-dir "$OUT")" || exit 2
  [[ "$again" == "$OUT" ]] || refuse "--output-dir changed while it was being made"
  OUT_CLAIMED=1
  mkdir "$OUT/screenshots" "$OUT/keyframes"
}

# MARK: - Options

parse_args() {
  while (( $# )); do
    case "$1" in
      --udid|--output-dir|--derived-data|--duration)
        [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || refuse "$1 needs a value"
        case "$1" in
          --udid) UDID="$2" ;;
          --output-dir) OUT="$2" ;;
          --derived-data) DERIVED="$2" ;;
          --duration) DURATION="$2" ;;
        esac
        shift 2 ;;
      --skip-build) SKIP_BUILD=1; shift ;;
      --disposable) DISPOSABLE=1; shift ;;
      --replace-running) REPLACE_RUNNING=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --help|-h) usage; exit 0 ;;
      *) refuse "unknown option: $1 (see --help)" ;;
    esac
  done

  [[ "$DURATION" =~ ^[0-9]{1,3}$ ]] || refuse "--duration has to be whole seconds: $DURATION"
  DURATION=$((10#$DURATION))
  (( DURATION >= 10 && DURATION <= 300 )) || refuse "--duration has to be from 10 to 300"
  if [[ -n "$UDID" ]]; then
    (( ! DISPOSABLE )) || refuse "--udid and --disposable do not go together"
    UDID="$(upper "$UDID")"
    [[ "$UDID" =~ ^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$ ]] || refuse "--udid is not a simulator's UDID: $UDID"
    [[ "$UDID" != "$UNTOUCHABLE_UDID" ]] || refuse "the protected iPhone 18 Pro is not to be touched"
  fi
  (( ! SKIP_BUILD )) || [[ -n "$DERIVED" ]] || refuse "--skip-build needs --derived-data"
  if [[ -n "$OUT" ]]; then
    OUT="$(safe_path --output-dir "$OUT")" || exit 2
    [[ ! -d "$OUT" || -z "$(ls -A "$OUT")" ]] || refuse "--output-dir is not empty, and nothing is overwritten: $OUT"
  fi
  if [[ -n "$DERIVED" ]]; then
    DERIVED="$(safe_path --derived-data "$DERIVED")" || exit 2
    case "$OUT/" in "$DERIVED"/*) refuse "--output-dir is inside --derived-data" ;; esac
    if [[ -n "$OUT" ]]; then
      case "$DERIVED/" in "$OUT"/*) refuse "--derived-data is inside --output-dir" ;; esac
    fi
  fi
}

# MARK: - The simulator

# Finds the target and what it is. Reads only.
find_simulator() {
  local found
  found="$(sim list devices --json | "$PYTHON" -I -c '
import json, sys
udid, name = sys.argv[1:]
found = [
    (d["udid"].upper(), d["state"], runtime.rsplit(".", 1)[-1], d.get("deviceTypeIdentifier", "").rsplit(".", 1)[-1])
    for runtime, devices in json.load(sys.stdin)["devices"].items()
    for d in devices
    if d.get("isAvailable", True) and (d["udid"].upper() == udid if udid else d["name"] == name)
]
if len(found) == 1:
    print("|".join(found[0]))
else:
    sys.exit("%d simulators match %s" % (len(found), udid or name))
' "$UDID" "$DEFAULT_SIMULATOR")" \
    || fail "no simulator to use. Name one with --udid, or let this run make its own with --disposable."
  IFS='|' read -r UDID DEVICE_STATE DEVICE_RUNTIME DEVICE_TYPE <<< "$found"
  [[ "$UDID" != "$UNTOUCHABLE_UDID" ]] || refuse "the protected iPhone 18 Pro is not to be touched"
}

create_simulator() {
  local created
  created="$(sim create "Yap Video QA $$" "$DISPOSABLE_TYPE")" || fail "could not create a simulator"
  created="$(upper "$created")"
  [[ "$created" =~ ^[0-9A-F-]{36}$ ]] && ! is_protected "$created" || fail "simctl create answered: $created"
  CREATED_UDID="$created"
  UDID="$created"
  find_simulator
}

# The processes of Yap itself on the target, one pid a line. `-ww`: in a terminal ps cuts
# lines to its width, and these paths are long.
yap_pids() {
  ps -axwwo pid=,command= | awk -v device="/Devices/$UDID/" \
    'index($0, device) && index($0, "/Yap.app/Yap") && !index($0, "/PlugIns/") && !index($0, "/Extensions/") { print $1 }'
}

# `make` makes sure the lock file $2 is there, `take` locks it through the shell's descriptor 9.
# The file's name can be guessed, so what is there already is never written to, and a symbolic
# link anywhere on the way is refused. Exits 75 when another run has the lock.
lock_file() {
  "$PYTHON" -I - "$1" "$2" <<'PY'
import fcntl, os, stat, sys

step, path = sys.argv[1:]
NO_LINKS = 0x20000000    # O_NOFOLLOW_ANY, which this Python has no name for: no link in any part


def lock_file():
    # Not a plain O_CREAT: on APFS that can fail when two runs make the file at once.
    for _ in range(100):
        try:
            return os.open(path, os.O_RDONLY | os.O_NONBLOCK | NO_LINKS)
        except FileNotFoundError:
            pass
        try:
            return os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | NO_LINKS, 0o600)
        except (FileExistsError, FileNotFoundError):
            pass
    sys.exit("the lock file cannot be made")


try:
    found = os.fstat(lock_file())
    if not stat.S_ISREG(found.st_mode) or found.st_uid != os.getuid():
        sys.exit("the lock file is not a file of yours")
    if step == "take":
        if not os.path.samestat(found, os.fstat(9)):
            sys.exit("the lock file was swapped")
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(75)
except OSError as error:
    sys.exit("the lock file: %s" % error.strerror)
PY
}

# One run at a time on a simulator. The lock goes when this process does.
lock_simulator() {
  local status=0 lock="${TMPDIR:-/tmp}/yap-ios-video-qa-$UDID.lock"
  # macOS's own links, spelled out, so that every other link can be refused.
  case "$lock" in /tmp/*|/var/*) lock="/private$lock" ;; esac
  lock_file make "$lock" || refuse "no safe lock file at $lock"
  # For reading: opened this way, no file is ever made or emptied.
  exec 9< "$lock"
  lock_file take "$lock" || status=$?
  (( status != 75 )) || refuse "another video QA run is using this simulator"
  (( ! status )) || refuse "no safe lock file at $lock"
  if [[ -n "$(yap_pids)" ]] && (( ! REPLACE_RUNNING )); then
    refuse "Yap is running on $UDID, maybe for someone else. Quit it, or pass --replace-running."
  fi
}

prepare_simulator() {
  if [[ "$DEVICE_STATE" != Booted ]]; then
    say "Booting $UDID"
    sim boot "$UDID" || fail "the simulator does not boot"
  fi
  SIMCTL_TIMEOUT=600 sim bootstatus "$UDID" -b > /dev/null || fail "the simulator did not finish booting"
  # What answering "Open in Yap?" once with Open saves. Unanswered, it covers every page.
  sim spawn "$UDID" defaults write com.apple.launchservices.schemeapproval \
    "com.apple.CoreSimulator.CoreSimulatorBridge-->yap" "$BUNDLE_ID" || fail "could not allow yap:// links"
}

# MARK: - The build

# Whether ios/ is exactly the commit's, with no new files. Not when git cannot tell.
ios_tree_is_clean() {
  local changes
  changes="$(git -C "$ROOT" status --porcelain --untracked-files=normal -- ios)" && [[ -z "$changes" ]]
}

# What vouches for the app $2: the commit $1 it was built from, and a digest of its files, so
# that a later build by hand in the same folder is not taken for this one.
app_stamp() {
  printf '%s ' "$1"
  (cd "$2" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -d' ' -f1)
}

APP_IS_HEAD=0
build_app() {
  local head stamp was_clean=0 log="$WORK/build.log"
  local app="$DERIVED/Build/Products/Debug-iphonesimulator/Yap.app"
  head="$(git -C "$ROOT" rev-parse HEAD)"
  stamp="$DERIVED/yap-video-qa-built-from"
  fact head_sha "$head"
  if (( SKIP_BUILD )); then
    say "Using the app in $DERIVED"
  else
    ! grep -q -- '-solver-scope-threshold' "$ROOT/ios/Yap.xcodeproj/project.pbxproj" \
      || fail "the project raises -solver-scope-threshold: a release does not build that way"
    say "Building Yap at ${head:0:12} (a few minutes)"
    mkdir -p "$DERIVED"
    rm -f "$stamp"
    if ios_tree_is_clean; then was_clean=1; fi
    if ! env -u XCODE_XCCONFIG_FILE -u OTHER_SWIFT_FLAGS xcodebuild \
      -project "$ROOT/ios/Yap.xcodeproj" -scheme Yap -configuration Debug \
      -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath "$DERIVED" \
      CODE_SIGNING_ALLOWED=NO -quiet build > "$log" 2>&1 9>&-; then
      grep -E 'error:|BUILD FAILED' "$log" | head -20 >&2 || tail -20 "$log" >&2
      fail "the build failed"
    fi
    # Stamped only when what was built is exactly the commit, before and after.
    if (( was_clean )) && [[ -d "$app" && "$(git -C "$ROOT" rev-parse HEAD)" == "$head" ]] && ios_tree_is_clean; then
      app_stamp "$head" "$app" > "$stamp"
    fi
  fi
  [[ -d "$app" ]] || fail "there is no Yap.app in $DERIVED"
  [[ "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" == "$BUNDLE_ID" ]] || fail "that Yap.app is not Yap"
  if [[ -f "$stamp" && "$(cat "$stamp")" == "$(app_stamp "$head" "$app")" ]] && ios_tree_is_clean; then APP_IS_HEAD=1; fi
  fact app_is_head "$APP_IS_HEAD"
  fact build_skipped "$SKIP_BUILD"
  fact app_version "$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")"
  fact app_build "$(plutil -extract CFBundleVersion raw "$app/Info.plist")"
  sim install "$UDID" "$app" || fail "Yap could not be installed"
}

# MARK: - Yap, on made-up data

# Fills $1, a home folder, with a store for Yap. Everything in it is invented. $2 is the
# port the stand-in for the paired Mac answers on.
seed_home() {
  local store="$1/Library/Application Support/YapSharedFallback"
  mkdir -p "$store/visual-moments" "$1/Documents" "$1/tmp" "$1/Library/Caches" "$1/Library/Preferences"
  "$PYTHON" -I - "$store" "$2" "$QA_MAC_ID" <<'PY'
import json, struct, sys, time, zlib
from datetime import datetime, timezone

store, port, mac_id = sys.argv[1], int(sys.argv[2]), sys.argv[3]
now = time.time()
midnight = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
# All of it today, however early it is: the Ambient tab opens on today.
span = min(3 * 3600, now - midnight)


def iso(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def ident(n):
    return "51A00000-0000-4000-8000-%012d" % n


def save(key, value):
    with open("%s/yap.shared.%s.v1.json" % (store, key), "w") as f:
        json.dump(value, f, indent=1, sort_keys=True)


lines = [
    ("You", "Let's walk through the sample launch checklist."),
    ("Speaker 2", "The placeholder screens are ready to review."),
    ("You", "Good. The demo garden needs watering on Tuesday."),
    ("Speaker 2", "I will bring the blue folder and the test cards."),
    ("You", "Remember the paper boats for the sample picnic."),
    ("Speaker 2", "The example train leaves from platform nine."),
    ("You", "We can compare the two mock layouts after lunch."),
    ("Speaker 2", "Then the pretend budget is settled at forty marbles."),
    ("You", "Write down the three things we agreed on."),
    ("Speaker 2", "That is everything on the sample list."),
]
meeting = ident(100)
turns = []
for i, (speaker, text) in enumerate(lines):
    turn = {
        "id": ident(200 + i), "speaker": speaker, "text": text, "soundTags": [],
        "timestamp": iso(now - span * (len(lines) - i) / (len(lines) + 1)),
        "source": "meeting" if i < 4 else "ambient",
    }
    if i < 4:
        turn["sessionId"] = meeting
    turns.append(turn)

save("onboarding", {"hasCompletedOnboarding": True, "completedAt": now, "skippedForExistingUser": False,
                    "skippedByUser": True, "acknowledgedVersion": 1000})
save("settings", {"autoStartAmbientOnLaunch": False, "privacyLockEnabled": False,
                  "mirrorMacLiveActivity": False})
save("turns", turns)
save("meetings", [{
    "id": meeting, "title": "Sample Planning Meeting", "isActive": False, "notes": "",
    "startedAt": turns[0]["timestamp"], "endedAt": turns[4]["timestamp"], "participants": ["You", "Speaker 2"],
}])
save("history", [{
    "id": ident(300 + i), "rawText": text, "formattedText": text, "durationSeconds": 4,
    "createdAt": iso(now - span * (i + 1) / 5), "engineUsed": "parakeet_local", "source": "app",
} for i, text in enumerate(["This is a sample dictation.", "Another made-up note for the video."])])
save("bookmarks", [])
save("vibes", {})
photo = "51a00000-0000-4000-8000-000000000400"
taken = now - span / (2 * (len(lines) + 1))
save("visualMoments", [{
    "id": photo.upper(), "uploadId": photo.upper(), "kind": "ambientPhoto", "imageFilename": photo + ".jpg",
    "capturedAt": iso(taken), "dateKey": datetime.fromtimestamp(taken).strftime("%Y-%m-%d"),
    "caption": "Sample photo", "useAsDayCover": False,
}])
endpoint = {"kind": "host", "name": "127.0.0.1", "port": port}
save("syncState", {
    "deviceId": ident(500), "isPaired": True, "macName": "QA Mac", "endpoint": endpoint,
    "lastWorkingEndpoint": endpoint, "lastServerTime": 0, "deletedDictationIds": [],
    "pairedMacs": [{
        "id": mac_id, "macName": "QA Mac", "lastHost": "127.0.0.1", "port": port, "pairedAt": now,
        "isPrimarySync": True, "computeEnabled": False, "lastWorkingEndpoint": endpoint, "lastServerTime": 0,
    }],
})
save("computePreference", {})

# The photo: a plain gradient with a disc on it, as a PNG for sips to turn into a JPEG.
w, h = 300, 400
rows = bytearray()
for y in range(h):
    rows.append(0)
    for x in range(w):
        disc = (x - 150) ** 2 + (y - 165) ** 2 < 75 ** 2
        rows += bytes((250, 190, 90) if disc else (40 + y // 4, 90 + x // 5, 160))


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


with open("%s/visual-moments/%s.png" % (store, photo), "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(rows), 1)) + chunk(b"IEND", b""))
PY
  local png
  for png in "$store"/visual-moments/*.png; do
    sips -s format jpeg "$png" --out "${png%.png}.jpg" > /dev/null
    rm "$png"
  done
}

# Stands in for the paired Mac, on this Mac's loopback only: it says it is listening.
start_mac() {
  local waited=0
  "$PYTHON" -I - "$WORK/mac.port" "$QA_MAC_ID" > /dev/null 9>&- <<'PY' &
import http.server, json, os, sys, time

started = time.time() - 600


class Mac(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/v1/remote/status"):
            self.answer(200, {
                "macId": sys.argv[2], "macName": "QA Mac", "mode": "ambient", "isPaused": False,
                "startedAt": started, "markCount": 2, "vaultLocked": False,
                "recentLine": "This sentence was made up for the video.",
                "catchUpBullets": [], "updatedAt": time.time(),
            })
        else:
            self.answer(404, {"error": "not found"})

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.answer(404, {"error": "not found"})

    def answer(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Mac)
with open(sys.argv[1] + ".new", "w") as f:
    f.write(str(server.server_port))
os.rename(sys.argv[1] + ".new", sys.argv[1])
server.serve_forever()
PY
  MAC_PID=$!
  until [[ -s "$WORK/mac.port" ]]; do
    (( ++waited <= 150 )) || fail "the stand-in for the paired Mac did not start"
    sleep 0.2
  done
  MAC_PORT="$(cat "$WORK/mac.port")"
}

# The simulator gives an app its home folder, over anything passed to `simctl launch`. This
# library, loaded before Foundation, gives it the run's own. The app itself is as it was built.
build_home_switch() {
  cat > "$WORK/home.c" <<'C'
#include <stdlib.h>
__attribute__((constructor)) static void use_run_home(void) {
    const char *home = getenv("YAP_VIDEO_QA_HOME");
    if (home) setenv("CFFIXED_USER_HOME", home, 1);
}
C
  xcrun --sdk iphonesimulator clang -dynamiclib -target "$(uname -m)-apple-ios17.0-simulator" \
    "$WORK/home.c" -o "$WORK/home.dylib" || fail "the home folder switch does not compile"
}

# Starts Yap in the run's own home folder and sets APP_PID.
launch_app() {
  local answer
  answer="$(SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$WORK/home.dylib" SIMCTL_CHILD_YAP_VIDEO_QA_HOME="$WORK/home" \
    sim launch "$UDID" "$BUNDLE_ID" \
    "-yap.sync.simulatorToken.com.yap-dictate.ios.mac-sync.pairing-token.$QA_MAC_ID" qa-token \
    "-yap.sync.simulatorToken.com.yap-dictate.ios.mac-sync" qa-token)" || return 1
  APP_PID="${answer##*: }"
  [[ "$APP_PID" =~ ^[0-9]+$ ]]
}

# MARK: - Recording

now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }

is_our_recorder() {
  local command
  command="$(ps -ww -p "$1" -o command= 2>/dev/null)" || return 1
  [[ "$command" == *recordVideo* && "$command" == *"$VIDEO"* ]]
}

start_recording() {
  local waited=0
  guard_simctl io "$UDID"
  # A shell starts its background jobs deaf to SIGINT, which is how this one is stopped, so
  # that is undone first. Everything after it is an exec: $! stays the recorder's own pid.
  "$PYTHON" -I -c '
import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])
' xcrun simctl io "$UDID" recordVideo --codec=h264 "$VIDEO" > /dev/null 2> "$WORK/recorder.log" 9>&- &
  RECORDER_PID=$!
  until grep -q "Recording started" "$WORK/recorder.log"; do
    kill -0 "$RECORDER_PID" 2>/dev/null || fail "recording did not start: $(tail -1 "$WORK/recorder.log")"
    (( ++waited <= 600 )) || fail "recording did not start within a minute"
    sleep 0.1
  done
}

# Asks that one process to finish, and waits for it to close the movie.
stop_recording() {
  local pid="$RECORDER_PID" waited=0 status=0
  [[ -n "$pid" ]] || return 0
  RECORDER_PID=""
  if is_our_recorder "$pid"; then kill -INT "$pid" 2>/dev/null || true; fi
  while is_our_recorder "$pid"; do
    if (( ++waited > 300 )); then
      kill -TERM "$pid" 2>/dev/null || true
      break
    fi
    sleep 0.2
  done
  wait "$pid" 2>/dev/null || status=$?
  return "$status"
}

# Whether the only Yap on the simulator is the one this run started. A link opened after a
# crash would start another, on the data that is really there.
app_is_ours() { [[ -n "$APP_PID" && "$(yap_pids)" == "$APP_PID" ]]; }

discard_capture() {
  stop_recording || true
  rm -f "$VIDEO" "$OUT"/screenshots/*.png
  fail "Yap was running on the simulator's own data, not this run's. The recording was deleted."
}

run_tour() {
  local began entry id title link pause shot offset index=0
  pause="$(awk -v d="$DURATION" -v n="${#CHECKPOINTS[@]}" 'BEGIN { printf "%.2f", d / n }')"
  start_recording
  began="$(now_ms)"
  say "Recording"
  if ! launch_app; then
    fact stopped_at cold-launch
    return 0
  fi
  for entry in "${CHECKPOINTS[@]}"; do
    IFS='|' read -r id title link <<< "$entry"
    index=$((index + 1))
    if ! app_is_ours; then
      [[ -z "$(yap_pids)" ]] || discard_capture
      fact stopped_at "$id"
      return 0
    fi
    if [[ -n "$link" ]] && ! sim openurl "$UDID" "$link"; then
      fact stopped_at "$id"
      return 0
    fi
    sleep "$pause"
    if ! app_is_ours; then
      [[ -z "$(yap_pids)" ]] || discard_capture
      fact stopped_at "$id"
      return 0
    fi
    shot="$(printf 'screenshots/%02d-%s.png' "$index" "$id")"
    offset=$(( $(now_ms) - began ))
    if ! sim io "$UDID" screenshot --type=png "$OUT/$shot" 2> /dev/null; then
      fact stopped_at "$id"
      return 0
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$title" "$link" "$offset" "$shot" >> "$WORK/checkpoints.tsv"
    printf '    %5.1fs  %s\n' "$(awk -v ms="$offset" 'BEGIN { print ms / 1000 }')" "$title"
  done
  sleep 1
}

# MARK: - Looking at the result

# Measures the movie and the screenshots, and takes a frame out of the movie for each
# checkpoint. AVFoundation comes with macOS and Swift with Xcode, which built the app.
measure() {
  cat > "$WORK/measure.swift" <<'SWIFT'
import AVFoundation
import ImageIO

// measure.swift <out> <checkpoints.tsv>
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let rows = ((try? String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)) ?? "")
    .split(separator: "\n").map { $0.components(separatedBy: "\t") }

/// The page without the status bar and the tab bar, which a blank page still has.
struct Page {
    static let width = 120, height = 260
    var pixels: [UInt8]

    init?(_ image: CGImage) {
        var all = [UInt8](repeating: 0, count: Self.width * Self.height)
        let drawn = all.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: Self.width, height: Self.height, bitsPerComponent: 8,
                bytesPerRow: Self.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: Self.width, height: Self.height))
            return true
        }
        guard drawn else { return nil }
        pixels = Array(all[(Self.height * 8 / 100 * Self.width)..<(Self.height * 88 / 100 * Self.width)])
    }

    var mean: Double { pixels.reduce(0) { $0 + Double($1) } / Double(pixels.count) }
    var deviation: Double {
        let mean = mean
        return (pixels.reduce(0) { $0 + pow(Double($1) - mean, 2) } / Double(pixels.count)).squareRoot()
    }
    /// How much of the page is not its commonest shade.
    var content: Double {
        var counts = [Int](repeating: 0, count: 256)
        for pixel in pixels { counts[Int(pixel)] += 1 }
        let common = counts.indices.max { counts[$0] < counts[$1] }!
        return Double(pixels.filter { abs(Int($0) - common) > 10 }.count) / Double(pixels.count)
    }
    func changed(from other: Page) -> Double {
        Double(zip(pixels, other.pixels).filter { abs(Int($0) - Int($1)) > 10 }.count) / Double(pixels.count)
    }
    var facts: [String: Any] { ["mean_luma": mean, "luma_deviation": deviation, "content_fraction": content] }
}

func image(at url: URL) -> CGImage? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
}

func save(_ image: CGImage, to url: URL) -> Bool {
    guard let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(file, image, nil)
    return CGImageDestinationFinalize(file)
}

var report: [String: Any] = [:]
let asset = AVURLAsset(url: out.appendingPathComponent("yap-ios-qa.mp4"))
var duration = 0.0
if let track = try? await asset.loadTracks(withMediaType: .video).first,
   let length = try? await asset.load(.duration), length.seconds.isFinite,
   let (size, formats) = try? await track.load(.naturalSize, .formatDescriptions) {
    duration = length.seconds
    let codec = formats.first.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
    report["video"] = [
        "duration_s": duration, "width": Int(size.width), "height": Int(size.height),
        "codec": codec == kCMVideoCodecType_H264 ? "h264" : String(format: "0x%08x", codec),
    ]
}
let frames = AVAssetImageGenerator(asset: asset)
frames.appliesPreferredTrackTransform = true
frames.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
frames.requestedTimeToleranceAfter = .zero

var checkpoints: [[String: Any]] = []
var previous: Page?
for row in rows where row.count == 5 {
    var facts: [String: Any] = ["id": row[0]]
    if let page = image(at: out.appendingPathComponent(row[4])).flatMap(Page.init) {
        facts["screenshot"] = page.facts
        if let previous { facts["changed_fraction"] = page.changed(from: previous) }
        previous = page
    }
    let wanted = min((Double(row[3]) ?? 0) / 1000, max(0, duration - 0.1))
    let name = "keyframes/" + (row[4] as NSString).lastPathComponent
    if duration > 0,
       let (frame, time) = try? await frames.image(at: CMTime(seconds: wanted, preferredTimescale: 600)),
       let page = Page(frame), save(frame, to: out.appendingPathComponent(name)) {
        facts["keyframe"] = page.facts.merging(["path": name, "time_s": time.seconds]) { $1 }
    }
    checkpoints.append(facts)
}
report["checkpoints"] = checkpoints
print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
SWIFT
  bounded 300 xcrun swift "$WORK/measure.swift" "$OUT" "$WORK/checkpoints.tsv" > "$WORK/measured.json" 2> "$WORK/measure.log" \
    || fail "the recording could not be measured: $(tail -1 "$WORK/measure.log")"
}

CRASH_REPORTS="$HOME/Library/Logs/DiagnosticReports"

# After Yap went away by itself: macOS writes its report some seconds later, 15 on a busy Mac.
# A report from another simulator is not the one waited for.
await_crash_report() {
  local waited=0
  until [[ -n "$(find "$CRASH_REPORTS" -maxdepth 1 -name 'Yap*.ips' -newer "$WORK/before-launch" \
    -exec grep -qi "$UDID" {} \; -print -quit 2>/dev/null)" ]]; do
    (( ++waited <= 45 )) || return 0
    sleep 1
  done
}

# How many errors and faults Yap logged. The messages stay out: they can say anything.
count_log() {
  sim spawn "$UDID" log show --start "$STARTED_LOCAL" --style ndjson \
    --predicate 'processImagePath ENDSWITH "/Yap.app/Yap" AND (messageType == error OR messageType == fault)' \
    > "$WORK/log.ndjson" 2> /dev/null || return 0
  fact log_errors "$(grep -c '"messageType":"Error"' "$WORK/log.ndjson" || true)"
  fact log_faults "$(grep -c '"messageType":"Fault"' "$WORK/log.ndjson" || true)"
}

# Writes qa_report.json and qa_summary.md from what the run noted. Exits 1 if a check failed.
# $1 the output folder, $2 the run's notes, $3 the folder macOS keeps crash reports in.
write_report() {
  local expected
  expected="$(printf '%s\n' "${CHECKPOINTS[@]}")"
  "$PYTHON" -I - "$1" "$2" "$3" "$expected" <<'PY'
import glob, hashlib, json, os, re, sys, time

out, work, crash_dir, expected = sys.argv[1:]
expected = [line.split("|") for line in expected.splitlines()]
BLANK = 0.005    # less of the page than this is anything but one shade
SAME = 0.01      # less of the page than this changed

facts = {}
with open(work + "/facts.tsv") as f:
    for line in f:
        key, _, value = line.rstrip("\n").partition("\t")
        facts[key] = value
with open(work + "/measured.json") as f:
    measured = json.load(f)
rows = []
if os.path.exists(work + "/checkpoints.tsv"):
    with open(work + "/checkpoints.tsv") as f:
        rows = [line.rstrip("\n").split("\t") for line in f]
udid, started = facts["udid"], float(facts["started_epoch"])


# Only these words get from a crash report into this one. The rest of it can say anything.
PROCESSES = {"Yap", "YapKeyboard", "YapLiveActivity", "YapLockedCameraCapture"}
EXCEPTIONS = {"EXC_CRASH", "EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_BREAKPOINT",
              "EXC_GUARD", "EXC_RESOURCE", "EXC_SOFTWARE"}
SIGNALS = {"SIGABRT", "SIGSEGV", "SIGBUS", "SIGILL", "SIGTRAP", "SIGFPE", "SIGKILL", "SIGTERM", "SIGSYS"}


def known(value, words):
    return value if isinstance(value, str) and value in words else "UNKNOWN"


def simulators(body):
    """The simulators a crash report names in the fields that say where the process ran."""
    images = body.get("usedImages")
    places = [body.get("procPath"), body.get("coalitionName")]
    places += [i.get("path") for i in images if isinstance(i, dict)] if isinstance(images, list) else []
    return {udid.upper() for place in places if isinstance(place, str)
            for udid in re.findall(r"(?:SimDevice\.|/Devices/)([0-9A-Fa-f-]{36})(?![0-9A-Fa-f-])", place)}


def yap_crashes():
    """Crash reports of Yap and its extensions since the run began that name this simulator.
    One that cannot be read, or names no simulator, may be anyone's: it is not counted."""
    found = []
    for path in sorted(glob.glob(crash_dir + "/*.ips")):
        try:
            if os.path.getmtime(path) < started:
                continue
            with open(path, errors="replace") as f:
                head, _, body = f.read().partition("\n")
            head, body = json.loads(head), json.loads(body)
        except (OSError, ValueError):
            continue
        if not isinstance(head, dict) or not isinstance(body, dict) or udid.upper() not in simulators(body):
            continue
        process = str(body.get("procName") or head.get("app_name") or "")
        if not (process.startswith("Yap") or str(head.get("bundleID", "")).startswith("com.yap-dictate.ios")):
            continue
        exception = body.get("exception")
        exception = exception if isinstance(exception, dict) else {}
        found.append({
            "process": known(process, PROCESSES),
            "exception": known(exception.get("type"), EXCEPTIONS),
            "signal": known(exception.get("signal"), SIGNALS),
        })
    return found


def rounded(page):
    return {k: round(v, 4) if isinstance(v, float) else v for k, v in page.items()} if page else None


by_id = {c["id"]: c for c in measured.get("checkpoints", [])}
checkpoints, blank, unread, same = [], [], [], []
for i, (ident, title, link, offset, shot) in enumerate(rows):
    seen = by_id.get(ident, {})
    pages = {"screenshot": seen.get("screenshot"), "keyframe": seen.get("keyframe")}
    for kind, page in pages.items():
        if not page:
            unread.append("%s %s" % (ident, kind))
        elif page["content_fraction"] < BLANK:
            blank.append("%s %s" % (ident, kind))
    changed = seen.get("changed_fraction")
    if i and (changed is None or changed < SAME):
        same.append(ident)
    checkpoints.append({
        "id": ident, "title": title, "link": link or None, "offset_s": round(int(offset) / 1000, 2),
        "screenshot": shot, "keyframe": (pages["keyframe"] or {}).get("path"),
        "screenshot_measured": rounded(pages["screenshot"]), "keyframe_measured": rounded(pages["keyframe"]),
        "changed_fraction": None if changed is None else round(changed, 4),
    })

video = measured.get("video")
video_path = "yap-ios-qa.mp4"
if video:
    digest = hashlib.sha256()
    with open(os.path.join(out, video_path), "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    video = dict(video, path=video_path, duration_s=round(video["duration_s"], 2), sha256=digest.hexdigest(),
                 bytes=os.path.getsize(os.path.join(out, video_path)))
crashes = yap_crashes()
last = checkpoints[-1]["offset_s"] if checkpoints else 0
missing = [e[0] for e in expected if e[0] not in {c["id"] for c in checkpoints}]


def listed(problems, fine):
    return ", ".join(problems) if problems else fine


checks = [
    ("app_is_head", facts.get("app_is_head") == "1", "The app was built by this script from head_sha, with ios/ unchanged"),
    ("video_finalized", facts.get("recorder_status") == "0" and bool(video), "The recorder closed the movie and it opens"),
    ("video_is_h264", bool(video) and video["codec"] == "h264", video["codec"] if video else "no movie"),
    # The recorder writes a frame when the screen changes, so the end can be a little short.
    ("video_covers_tour", bool(video) and last > 0 and video["duration_s"] >= last * 0.8,
     "%.1f s of movie, last page at %.1f s" % (video["duration_s"] if video else 0, last)),
    ("every_page_reached", not missing, "Not reached: " + ", ".join(missing) if missing else "%d pages" % len(expected)),
    ("no_blank_frames", bool(checkpoints) and not blank and not unread,
     listed(["blank: " + b for b in blank] + ["unreadable: " + u for u in unread], "none")),
    ("pages_change", bool(checkpoints) and not same,
     "Looks like the page before it: " + ", ".join(same) if same else "every page differs from the one before"),
    ("zero_crashes", not crashes, "%d crash reports" % len(crashes)),
    ("clean_exit", facts.get("clean_exit") == "1", "Yap ran to the end as one process and quit when asked"),
]
passed = all(ok for _, ok, _ in checks)


def number(key):
    return int(facts[key]) if facts.get(key, "").isdigit() else None


report = {
    "schema_version": 1,
    "status": "pass" if passed else "fail",
    "git": {"head_sha": facts["head_sha"]},
    "build": {"app_is_head": facts.get("app_is_head") == "1", "skipped": facts.get("build_skipped") == "1",
              "configuration": "Debug", "version": facts.get("app_version"), "build": facts.get("app_build")},
    "simulator": {"udid": udid, "runtime": facts["runtime"], "device_type": facts["device_type"],
                  "disposable": facts["disposable"] == "1"},
    "run": {"started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(started)),
            "finished_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "requested_duration_s": int(facts["duration"]), "stopped_at": facts.get("stopped_at")},
    "video": video,
    "checkpoints": checkpoints,
    "blank_frames": {"passed": bool(checkpoints) and not blank and not unread, "checked": 2 * len(checkpoints),
                     "blank": blank, "unreadable": unread, "threshold": BLANK},
    "crashes": {"count": len(crashes), "reports": crashes},
    "logs": {"errors": number("log_errors"), "faults": number("log_faults")},
    "checks": [{"name": n, "passed": ok, "detail": d} for n, ok, d in checks],
}
with open(out + "/qa_report.json", "w") as f:
    json.dump(report, f, indent=2)
    f.write("\n")

md = [
    "# Yap iOS video QA: %s" % ("PASS" if passed else "FAIL"), "",
    "- Commit: `%s`" % report["git"]["head_sha"],
    "- App: %s (%s), Debug" % (report["build"]["version"], report["build"]["build"]),
    "- Simulator: `%s`, %s, %s" % (udid, facts["device_type"], facts["runtime"]),
    "- Video: %s" % ("[%s](%s), %.1f s" % (video_path, video_path, video["duration_s"]) if video else "none"),
    "- Crashes: %d" % len(crashes),
    "- Logged by Yap: %s errors, %s faults (for information)" % tuple(
        "?" if report["logs"][k] is None else report["logs"][k] for k in ("errors", "faults")),
    "", "| Check | Result | Detail |", "| --- | --- | --- |",
]
md += ["| %s | %s | %s |" % (n, "pass" if ok else "**FAIL**", d) for n, ok, d in checks]
md += ["", "| Time | Page | Screenshot | Frame of the video |", "| --- | --- | --- | --- |"]
md += ["| %.1f s | %s | [png](%s) | %s |" % (
    c["offset_s"], c["title"], c["screenshot"], "[png](%s)" % c["keyframe"] if c["keyframe"] else "none") for c in checkpoints]
with open(out + "/qa_summary.md", "w") as f:
    f.write("\n".join(md) + "\n")
sys.exit(0 if passed else 1)
PY
}

# MARK: - The run

fact() { printf '%s\t%s\n' "$1" "$2" >> "$WORK/facts.tsv"; }

cleanup() {
  local status=$?
  trap - EXIT
  trap '' INT TERM
  set +e
  stop_recording
  # In subshells: the guard exits when it refuses, and the rest still has to be tidied.
  if [[ -n "$APP_PID" ]]; then (sim terminate "$UDID" "$BUNDLE_ID") > /dev/null 2>&1; fi
  if [[ -n "$MAC_PID" ]]; then kill "$MAC_PID" 2>/dev/null; wait "$MAC_PID" 2>/dev/null; fi
  if [[ -n "$CREATED_UDID" ]]; then
    (sim shutdown "$CREATED_UDID") > /dev/null 2>&1
    (sim delete "$CREATED_UDID") || printf 'ios_video_qa: left behind: simulator %s\n' "$CREATED_UDID" >&2
  fi
  case "$WORK" in */yap-ios-video-qa-work.??????) rm -rf "$WORK" ;; esac
  # Nothing was put in it: leave no empty folders.
  if (( OUT_CLAIMED )); then rmdir "$OUT/screenshots" "$OUT/keyframes" "$OUT" 2>/dev/null; fi
  exit "$status"
}

print_plan() {
  local entry id title link
  echo "Dry run. Nothing is built, booted, installed or written."
  echo "  Commit:       $(git -C "$ROOT" rev-parse HEAD)"
  if (( DISPOSABLE )); then
    echo "  Simulator:    a new iPhone 16 Pro, deleted afterwards"
  else
    echo "  Simulator:    $UDID ($DEVICE_TYPE, $DEVICE_RUNTIME, $DEVICE_STATE)"
    if is_protected "$UDID"; then echo "                protected: never erased, shut down or deleted"; fi
  fi
  if (( SKIP_BUILD )); then
    echo "  App:          already in $DERIVED"
  else
    echo "  Build in:     ${DERIVED:-a temporary folder}"
  fi
  echo "  Results in:   ${OUT:-a new folder in ${TMPDIR:-/tmp}}"
  echo "  Tour:         ${#CHECKPOINTS[@]} pages in about $DURATION s"
  for entry in "${CHECKPOINTS[@]}"; do
    IFS='|' read -r id title link <<< "$entry"
    printf '    %-18s %s\n' "$id" "${link:-(launch)}"
  done
}

main() {
  parse_args "$@"
  (( ! SKIP_BUILD )) || ios_tree_is_clean \
    || refuse "ios/ has uncommitted or new files, so the app already built may not be this code. Commit them, or leave out --skip-build."
  (( DISPOSABLE )) || find_simulator
  if (( DRY_RUN )); then
    print_plan
    return 0
  fi

  umask 077
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/yap-ios-video-qa-work.XXXXXX")"
  WORK="$(cd "$WORK" && pwd -P)"
  if [[ -z "$OUT" ]]; then
    OUT="$(mktemp -d "${TMPDIR:-/tmp}/yap-ios-video-qa.XXXXXX")"
    OUT_CLAIMED=1
    OUT="$(safe_path --output-dir "$OUT")" || exit 2
  fi
  (( ! DISPOSABLE )) || create_simulator
  lock_simulator
  claim_output
  [[ -n "$DERIVED" ]] || DERIVED="$WORK/derived-data"
  VIDEO="$OUT/yap-ios-qa.mp4"
  : > "$WORK/checkpoints.tsv"
  fact udid "$UDID"
  fact runtime "$DEVICE_RUNTIME"
  fact device_type "$DEVICE_TYPE"
  fact disposable "$DISPOSABLE"
  fact duration "$DURATION"

  prepare_simulator
  STARTED_LOCAL="$(date '+%Y-%m-%d %H:%M:%S')"
  fact started_epoch "$(date +%s)"
  build_app

  start_mac
  seed_home "$WORK/home" "$MAC_PORT"
  build_home_switch
  # Once before the camera rolls, to see that Yap keeps to the home folder it was given: a
  # build signed for the App Group would open the data that is really on this simulator.
  local waited=0 marker="$WORK/home/Library/Application Support/YapSharedFallback"
  touch "$WORK/before-launch"
  # Only with --replace-running: see lock_simulator.
  if [[ -n "$(yap_pids)" ]]; then sim terminate "$UDID" "$BUNDLE_ID" > /dev/null || true; fi
  launch_app || fail "Yap does not launch"
  until [[ -n "$(find "$marker" -type f -newer "$WORK/before-launch" -print -quit)" ]]; do
    (( ++waited <= 60 )) || fail "Yap did not use this run's data, so nothing was recorded"
    sleep 0.5
  done
  sim terminate "$UDID" "$BUNDLE_ID" > /dev/null || true
  APP_PID=""

  run_tour
  local clean=0 recorder=0
  if app_is_ours && sim terminate "$UDID" "$BUNDLE_ID" > /dev/null; then clean=1; fi
  stop_recording || recorder=$?
  APP_PID=""
  fact clean_exit "$clean"
  fact recorder_status "$recorder"

  say "Checking the recording"
  sleep 3
  (( clean )) || await_crash_report
  count_log
  measure
  local status=0
  write_report "$OUT" "$WORK" "$CRASH_REPORTS" || status=$?
  [[ -s "$OUT/qa_report.json" && -s "$OUT/qa_summary.md" ]] || fail "the report could not be written"
  if (( status )); then say "FAILED"; else say "PASSED"; fi
  echo "    $OUT/qa_summary.md"
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
