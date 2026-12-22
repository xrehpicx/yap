#!/bin/bash
# Tests scripts/ios_video_qa.sh in a few seconds, with no simulator and no build: `xcrun` is
# a stand-in that writes down what it was asked.
#
#   scripts/test_ios_video_qa.sh
#
# What it cannot test is the measuring of real frames (`measure`) and Yap itself: only a run
# of the script shows those.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT="$HERE/ios_video_qa.sh"
BOX="$(mktemp -d "${TMPDIR:-/tmp}/yap-ios-video-qa-test.XXXXXX")"
BOX="$(cd "$BOX" && pwd -P)"
trap 'rm -rf "$BOX"' EXIT
# Yap's crash reports are looked for under the home folder.
export HOME="$BOX/home" CALLS="$BOX/calls" TMPDIR="$BOX/tmp"
mkdir -p "$HOME/Library/Logs/DiagnosticReports" "$BOX/bin" "$TMPDIR"

IPHONE_18_PRO=0C0F9F75-FD01-4F5F-8450-82DAFED03071
QA_IPHONE=A3B91195-4BD0-4D11-8817-9CA05AA27E6B
OTHER=11111111-2222-4333-8444-555555555555
CREATED=99999999-2222-4333-8444-555555555555
export IPHONE_18_PRO QA_IPHONE OTHER CREATED

cat > "$BOX/bin/xcrun" <<'STUB'
#!/bin/bash
echo "$*" >> "$CALLS"
[[ "$1" == simctl ]] || exit 0
shift
case "$1" in
  list)
    printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-3":['
    printf '{"udid":"%s","name":"iPhone 18 Pro","state":"Booted","isAvailable":true},' "$IPHONE_18_PRO"
    printf '{"udid":"%s","name":"Spare","state":"Shutdown","isAvailable":true},' "$OTHER"
    printf '{"udid":"%s","name":"Yap Video QA","state":"Shutdown","isAvailable":true},' "$CREATED"
    printf '{"udid":"%s","name":"Yap QA iPhone 16 Pro","state":"Booted","isAvailable":true,' "$QA_IPHONE"
    printf '"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"}]}}\n' ;;
  create) echo "$CREATED" ;;
  launch)
    echo 4242 > "$BOX_PIDS"
    for store in "$TMPDIR"/yap-ios-video-qa-work.*/home/Library/Application\ Support/YapSharedFallback; do
      [[ ! -d "$store" ]] || { /bin/sleep 0.02; echo x > "$store/yap-ios.log"; }
    done
    echo "com.yap-dictate.ios: 4242" ;;
  terminate) : > "$BOX_PIDS" ;;
  openurl) if [[ -n "${CRASH_AT:-}" && "$3" == "$CRASH_AT" ]]; then : > "$BOX_PIDS"; fi ;;
  io)
    [[ "$3" == recordVideo ]] || { for last; do :; done; echo png > "$last"; exit 0; }
    for last; do :; done
    trap 'echo movie > "$last"; echo "SIGINT $$" >> "$CALLS"; exit 0' INT
    trap 'echo "SIGTERM $$" >> "$CALLS"; exit 1' TERM
    echo "Recording started" >&2
    while :; do /bin/sleep 0.05; done ;;
esac
exit 0
STUB
# Stands in for a build: the app is there already.
printf '#!/bin/bash\nexit 0\n' > "$BOX/bin/xcodebuild"
chmod +x "$BOX/bin/xcrun" "$BOX/bin/xcodebuild"
export PATH="$BOX/bin:$PATH" BOX_PIDS="$BOX/pids"
: > "$BOX_PIDS"
: > "$CALLS"

# shellcheck source=scripts/ios_video_qa.sh
source "$SCRIPT"
set +e

passed=0 failed=0
ok() { passed=$((passed + 1)); }
bad() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || printf '      %s\n' "$2"; }
# is <name> <got> <wanted>
is() { if [[ "$2" == "$3" ]]; then ok; else bad "$1" "got '$2', wanted '$3'"; fi; }
# exits <name> <status> <text in the output> <command...>, in a subshell of its own
exits() {
  local name="$1" wanted="$2" text="$3" said status
  shift 3
  said="$( ("$@") 2>&1 )"
  status=$?
  if [[ $status -eq $wanted && "$said" == *"$text"* ]]; then ok; else bad "$name" "exit $status: $said"; fi
}

# --- Options
exits "help" 0 "Usage:" "$SCRIPT" --help
exits "unknown option" 2 "unknown option" parse_args --erase
exits "option without a value" 2 "needs a value" parse_args --udid
exits "option for a value" 2 "needs a value" parse_args --output-dir --dry-run
exits "UDID that is a name" 2 "not a simulator's UDID" parse_args --udid booted
exits "UDID and disposable" 2 "do not go together" parse_args --udid "$OTHER" --disposable
exits "iPhone 18 Pro as target" 2 "protected" parse_args --udid "$IPHONE_18_PRO"
exits "iPhone 18 Pro in lower case" 2 "protected" parse_args --udid "$(printf %s "$IPHONE_18_PRO" | tr A-F a-f)"
exits "skip-build alone" 2 "needs --derived-data" parse_args --skip-build
for bad_duration in 0 9 301 abc 1.5 -5; do
  exits "duration $bad_duration" 2 "--duration" parse_args --duration "$bad_duration"
done
is "duration with a leading zero" "$(parse_args --duration 010 && echo "$DURATION")" 10

# --- What simctl may be asked
for protected in "$IPHONE_18_PRO" "$QA_IPHONE" "$(printf %s "$QA_IPHONE" | tr A-F a-f)"; do
  for verb in erase delete shutdown; do
    # Even as the target, and even if the script believed it had made it.
    exits "$verb $protected" 2 "refused" eval "UDID=$protected CREATED_UDID=$protected; guard_simctl $verb $protected"
  done
done
exits "erase its own" 2 "refused" eval "UDID=$CREATED CREATED_UDID=$CREATED; guard_simctl erase $CREATED"
exits "delete its own" 0 "" eval "CREATED_UDID=$CREATED; guard_simctl delete $CREATED"
exits "delete one it did not make" 2 "did not create" eval "UDID=$OTHER; guard_simctl delete $OTHER"
exits "delete two" 2 "did not create" eval "CREATED_UDID=$CREATED; guard_simctl delete $CREATED $OTHER"
for word in all unavailable booted ""; do
  exits "delete '$word'" 2 "refused" eval "CREATED_UDID=$CREATED; guard_simctl delete $word"
done
exits "install on booted" 2 "not the target" eval "UDID=$QA_IPHONE; guard_simctl install booted"
exits "install on another" 2 "not the target" eval "UDID=$QA_IPHONE; guard_simctl install $OTHER"
exits "install on iPhone 18 Pro" 2 "protected" eval "UDID=$IPHONE_18_PRO; guard_simctl install $IPHONE_18_PRO"
exits "install on the target" 0 "" eval "UDID=$QA_IPHONE; guard_simctl install $QA_IPHONE"
exits "uninstall" 2 "refused" eval "UDID=$OTHER; guard_simctl uninstall $OTHER"
exits "create unasked" 2 "without --disposable" guard_simctl create x
is "nothing refused got as far as simctl" "$(cat "$CALLS")" ""

code="$(grep -vE '^[[:space:]]*#' "$SCRIPT")"
is "no pkill, killall or erase" "$(grep -cE '(^|[^a-z_])(pkill|killall)|simctl erase|sim erase' <<< "$code")" 0
is "simctl is run in two places, both guarded" "$(grep -c 'xcrun simctl' <<< "$code")" 2
is "the one rm -rf" "$(grep 'rm -rf' <<< "$code" | sed 's/^ *//')" \
  "case \"\$WORK\" in */yap-ios-video-qa-work.??????) rm -rf \"\$WORK\" ;; esac"

exits "a command that hangs is stopped" 124 "" bounded 0.1 /bin/sleep 5
exits "a command's own status is kept" 7 "" bounded 5 /bin/bash -c "exit 7"

# --- Where results may go
mkdir -p "$BOX/real" "$BOX/full" "$BOX/repo/.git" "$HOME/Library/Caches"
touch "$BOX/full/keep" "$BOX/file"
ln -s "$BOX/real" "$BOX/link"
ln -s "$BOX/nowhere" "$BOX/dangling"
refuses() { exits "path: $1" 2 "$3" safe_path --output-dir "$2"; }
refuses "empty" "" "is empty"
refuses "dot-dot" "$BOX/real/../x" "'..'"
refuses "dot-dot at the end" "$BOX/real/.." "'..'"
refuses "a link" "$BOX/link" "symbolic link"
refuses "under a link" "$BOX/link/new/deep" "symbolic link"
refuses "a dangling link" "$BOX/dangling" "symbolic link"
refuses "a file" "$BOX/file" "not a folder"
refuses "a git checkout" "$BOX/repo/out" "git checkout"
refuses "this repository" "$HERE/out" ""
refuses "the root" / "has to be a folder in"
refuses "/tmp itself" /tmp "has to be a folder in"
refuses "/etc" /etc/yap ""
refuses "the system" /System/yap "has to be a folder in"
refuses "home itself" "$HOME" "home folder itself"
refuses "Library" "$HOME/Library/Caches/yap" "Library"
refuses "a new line" "$BOX/a"$'\n'"b" "control character"
is "path: a new folder" "$(safe_path --output-dir "$BOX/new/./deep/")" "$BOX/new/deep"
is "path: /tmp is /private/tmp" "$(safe_path --output-dir /tmp/yap-qa-none)" "/private/tmp/yap-qa-none"
is "path: a relative one" "$(cd "$BOX/real" && safe_path --output-dir sub)" "$BOX/real/sub"
exits "output folder with something in it" 2 "not empty" parse_args --output-dir "$BOX/full"
exits "results inside the build" 2 "inside --derived-data" parse_args --derived-data "$BOX/dd" --output-dir "$BOX/dd/out"
exits "build inside the results" 2 "inside --output-dir" parse_args --derived-data "$BOX/o/dd" --output-dir "$BOX/o"

# --- Dry run
: > "$CALLS"
exits "dry run" 0 "Nothing is built" "$SCRIPT" --dry-run --output-dir "$BOX/dry"
is "dry run only lists simulators" "$(cat "$CALLS")" "simctl list devices --json"
is "dry run writes nothing" "$(ls -d "$BOX/dry" "$TMPDIR"/* 2>/dev/null)" ""
exits "dry run finds the default" 0 "$QA_IPHONE" main --dry-run
exits "dry run on an unknown simulator" 3 "no simulator to use" main --dry-run --udid 00000000-2222-4333-8444-555555555555

# --- Whole runs, with the parts that need a simulator or Xcode stood in for
# In a checkout of the test's own, so that what is being edited in ios/ does not matter here.
mkdir -p "$BOX/checkout/ios/Yap.xcodeproj"
touch "$BOX/checkout/ios/Yap.xcodeproj/project.pbxproj"
echo "let one = 1" > "$BOX/checkout/ios/App.swift"
(cd "$BOX/checkout" && git init -q && git add . && git -c user.name=t -c user.email=t@example.com commit -qm one)
cp -R "$BOX/checkout" "$BOX/checkout-edited"
echo "let one = 2" > "$BOX/checkout-edited/ios/App.swift"
cp -R "$BOX/checkout" "$BOX/checkout-added"
echo "let two = 2" > "$BOX/checkout-added/ios/New.swift"
head_sha="$(git -C "$BOX/checkout" rev-parse HEAD)"
app="$BOX/dd/Build/Products/Debug-iphonesimulator/Yap.app"
mkdir -p "$app"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.yap-dictate.ios</string>
<key>CFBundleShortVersionString</key><string>1.2.3</string><key>CFBundleVersion</key><string>4</string></dict></plist>
PLIST
echo code > "$app/Yap"
app_stamp "$head_sha" "$app" > "$BOX/dd/yap-video-qa-built-from"

# run <name> <options...>: a run in a box of its own, so that several can go at once.
run() {
  local name="$1"
  shift
  ROOT="${IN:-$BOX/checkout}"
  export TMPDIR="$BOX/$name.tmp" CALLS="$BOX/$name.calls" BOX_PIDS="$BOX/$name.pids"
  mkdir -p "$TMPDIR"
  : > "$CALLS"
  echo "${RUNNING:-}" > "$BOX_PIDS"
  yap_pids() { grep . "$BOX_PIDS"; }
  bounded() { shift; "$@"; }   # Tested by itself; a Python for every simctl call is slow.
  now_ms() { echo x >> "$BOX/$name.clock"; echo "$(grep -c x "$BOX/$name.clock")000"; }
  sips() { local last; for last; do :; done; echo jpeg > "$last"; }
  # The tour's pauses are skipped, the short waits are not.
  sleep() { case "$1" in 0.*) command sleep "$1" ;; esac; }
  measure() {
    "$PYTHON" -I - "$WORK/checkpoints.tsv" "${BLANK_AT:-}" "${SAME_AT:-}" > "$WORK/measured.json" <<'PY'
import json, sys
rows = [line.rstrip("\n").split("\t") for line in open(sys.argv[1])]
page = lambda i: {"mean_luma": 90.0, "luma_deviation": 40.0, "content_fraction": 0.0 if i == sys.argv[2] else 0.4}
print(json.dumps({
    "video": {"duration_s": 99.0, "width": 1206, "height": 2622, "codec": "h264"},
    "checkpoints": [{"id": r[0], "screenshot": page(r[0]), "changed_fraction": 0.0 if r[0] == sys.argv[3] else 0.5,
                     "keyframe": dict(page(r[0]), path="keyframes/" + r[4].split("/")[1], time_s=1.0)} for r in rows]}))
PY
  }
  set -e
  main --skip-build --output-dir "$BOX/$name" "$@"
}
start() { ( run "$@" ) > "$BOX/$1.said" 2>&1 & eval "job_$1=$!"; }
ended() { # ended <run> <status> <text it said>
  local job="job_$1" status
  wait "${!job}"
  status=$?
  if [[ $status -eq $2 && "$(cat "$BOX/$1.said")" == *"$3"* ]]; then ok; else bad "run: $1" "exit $status: $(cat "$BOX/$1.said")"; fi
}
report() { "$PYTHON" -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$BOX/$1/qa_report.json" "$2" 2>&1; }
failing() { report "$1" '",".join(c["name"] for c in r["checks"] if not c["passed"])'; }

cp -R "$BOX/dd" "$BOX/old"
echo 0000 > "$BOX/old/yap-video-qa-built-from"
mkdir "$BOX/locked.tmp"
exec 8> "$BOX/locked.tmp/yap-ios-video-qa-$OTHER.lock"
lockf -s -t 0 8
cp -R "$BOX/dd" "$BOX/rebuilt"
echo "other code" > "$BOX/rebuilt/Build/Products/Debug-iphonesimulator/Yap.app/Yap"
mkdir "$BOX/planted.tmp"
echo precious > "$BOX/victim"
ln -s "$BOX/victim" "$BOX/planted.tmp/yap-ios-video-qa-$OTHER.lock"

start good --derived-data "$BOX/dd" --udid "$OTHER"
CRASH_AT="yap://vibes" start crashed --derived-data "$BOX/dd" --udid "$OTHER"
BLANK_AT=settings SAME_AT=vibes start wrong --derived-data "$BOX/old" --disposable
RUNNING=777 start busy --derived-data "$BOX/dd" --udid "$QA_IPHONE"
start locked --derived-data "$BOX/dd" --udid "$OTHER"
start planted --derived-data "$BOX/dd" --udid "$OTHER"
IN="$BOX/checkout-edited" start edited --derived-data "$BOX/dd" --udid "$OTHER"
IN="$BOX/checkout-added" start added --derived-data "$BOX/dd" --udid "$OTHER"

ended good 0 PASSED
is "report: keys" "$(report good '" ".join(sorted(r))')" \
  "blank_frames build checkpoints checks crashes git logs run schema_version simulator status video"
is "report: values" "$(report good '(r["schema_version"], r["status"], r["git"]["head_sha"], r["simulator"]["udid"], r["simulator"]["runtime"], r["crashes"]["count"], r["blank_frames"]["passed"], r["video"]["path"], r["video"]["duration_s"], len(r["checkpoints"]))')" \
  "(1, 'pass', '$head_sha', '$OTHER', 'iOS-27-3', 0, True, 'yap-ios-qa.mp4', 99.0, ${#CHECKPOINTS[@]})"
is "report: no paths of this Mac" "$(cat "$BOX"/good/qa_* | grep -cE "$BOX|/Users/|$(id -un)")" 0
is "report: the files it names are there" \
  "$(report good 'all(__import__("os").path.exists(sys.argv[1][:-14] + p) for p in [r["video"]["path"]] + [c["screenshot"] for c in r["checkpoints"]])')" True
is "summary" "$(head -1 "$BOX/good/qa_summary.md")" "# Yap iOS video QA: PASS"
is "one SIGINT ends the recording" "$(grep -c SIGINT "$BOX/good.calls") $(grep -c SIGTERM "$BOX/good.calls")" "1 0"
is "nothing shut down, erased or deleted" "$(grep -cE 'simctl (shutdown|erase|delete|uninstall)' "$BOX/good.calls")" 0
is "iPhone 18 Pro never named" "$(cat "$BOX"/*.calls | grep -c "$IPHONE_18_PRO")" 0
is "nothing left in TMPDIR but the lock" "$(cd "$BOX/good.tmp" && echo *)" "yap-ios-video-qa-$OTHER.lock"

ended crashed 1 FAILED
is "a crash fails the run" "$(failing crashed)" "every_page_reached,clean_exit"
is "where it stopped" "$(report crashed 'r["run"]["stopped_at"]')" vibes
is "no page is opened after a crash" "$(grep -c "yap://settings" "$BOX/crashed.calls")" 0

ended wrong 1 FAILED
is "a blank page, an unmoved one and an old app are caught" "$(failing wrong)" "app_is_head,no_blank_frames,pages_change"
is "a disposable simulator is shut down and deleted, and no other" \
  "$(grep -E 'simctl (shutdown|delete)' "$BOX/wrong.calls" | tr '\n' ' ')" "simctl shutdown $CREATED simctl delete $CREATED "

ended busy 2 "--replace-running"
ended locked 2 "another video QA run"
is "a refused run asks nothing of the simulator" "$(cat "$BOX/busy.calls" "$BOX/locked.calls" | sort -u)" "simctl list devices --json"
is "and leaves nothing" "$(ls -d "$BOX/busy" "$BOX/locked" 2>/dev/null)" ""

# A lock file's name can be guessed, so a link may be waiting there.
ended planted 2 "no safe lock file"
is "a link at the lock's path: its file is untouched" "$(cat "$BOX/victim")" precious
lock_in() { (TMPDIR="$1" UDID="$OTHER"; yap_pids() { :; }; lock_simulator); }
mkdir "$BOX/locks"
ln -s "$BOX/not-there" "$BOX/locks/yap-ios-video-qa-$OTHER.lock"
exits "lock: a dangling link" 2 "no safe lock file" lock_in "$BOX/locks"
is "lock: nothing is made through it" "$(ls "$BOX/not-there" 2>/dev/null)" ""
exits "lock: a folder that is a link" 2 "no safe lock file" lock_in "$BOX/link"
is "lock: nothing is made in it" "$(ls "$BOX/real")" ""
rm "$BOX/locks/yap-ios-video-qa-$OTHER.lock"
echo kept > "$BOX/locks/yap-ios-video-qa-$OTHER.lock"
exits "lock: a file already there" 0 "" lock_in "$BOX/locks"
is "lock: it is not emptied" "$(cat "$BOX/locks/yap-ios-video-qa-$OTHER.lock")" kept

lock_twice() { (TMPDIR="$BOX/locks" UDID="$OTHER"; yap_pids() { :; }; lock_simulator; lock_in "$BOX/locks"); }
exits "lock: held for as long as the run" 2 "another video QA run" lock_twice

# --- Which app --skip-build vouches for
ended edited 2 "ios/ has uncommitted"
ended added 2 "ios/ has uncommitted"
vouched() { # vouched <checkout> <build> [0 to build first]: the app_is_head it notes
  (
    ROOT="$1" DERIVED="$2" WORK="$BOX/vouched" UDID="$OTHER" SKIP_BUILD="${3:-1}"
    mkdir -p "$WORK"
    : > "$WORK/facts.tsv"
    build_app > /dev/null
    sed -n 's/^app_is_head.//p' "$WORK/facts.tsv"
  )
}
is "app: built from this commit" "$(vouched "$BOX/checkout" "$BOX/dd")" 1
is "app: ios/ edited since" "$(vouched "$BOX/checkout-edited" "$BOX/dd")" 0
is "app: a new file in ios/ since" "$(vouched "$BOX/checkout-added" "$BOX/dd")" 0
is "app: rebuilt by hand since" "$(vouched "$BOX/checkout" "$BOX/rebuilt")" 0
is "app: built with ios/ edited" "$(vouched "$BOX/checkout-edited" "$BOX/rebuilt" 0)" 0
is "app: and no stamp for it" "$(ls "$BOX/rebuilt")" Build
is "app: built again from the commit" "$(vouched "$BOX/checkout" "$BOX/rebuilt" 0)" 1
is "app: that build, used again" "$(vouched "$BOX/checkout" "$BOX/rebuilt")" 1
is "app: git cannot tell" "$( (ROOT="$BOX/nowhere"; ios_tree_is_clean 2>/dev/null) && echo clean)" ""

# --- Crash reports: Yap's own, on this simulator, since the run began
WORK="$BOX/work"
mkdir -p "$WORK" "$BOX/crash-out"
reports="$HOME/Library/Logs/DiagnosticReports"
crash() { # crash <file> <process> <simulator>
  printf '{"app_name":"%s"}\n{"procName":"%s","coalitionName":"com.apple.CoreSimulator.SimDevice.%s","exception":{"type":"EXC_CRASH","signal":"SIGABRT"}}\n' \
    "$2" "$2" "$3" > "$reports/$1.ips"
}
crash Yap-1 Yap "$OTHER"
crash YapKeyboard-1 YapKeyboard "$OTHER"
crash Yap-elsewhere Yap "$QA_IPHONE"
crash maild-1 maild "$OTHER"
crash Yap-old Yap "$OTHER"
touch -t 202001010000 "$reports/Yap-old.ips"
printf 'cut short' > "$reports/Yap-torn.ips"
printf '{"app_name":"Yap"}\n{"procName":"Yap","procPath":"/Devices/%s/Yap' "$OTHER" > "$reports/Yap-torn-late.ips"
printf '{"app_name":"Yap"}\n["%s"]\n' "$OTHER" > "$reports/Yap-list.ips"
printf '{"app_name":"Yap"}\n{"procName":"Yap","exception":{"type":"EXC_CRASH","signal":"SIGABRT"}}\n' > "$reports/Yap-nowhere.ips"
# Another simulator's, with this one only in its free text.
printf '{"app_name":"Yap"}\n{"procName":"Yap","procPath":"/Devices/%s/Yap","asi":{"x":["/Devices/%s/"]}}\n' \
  "$QA_IPHONE" "$OTHER" > "$reports/Yap-mentions.ips"
# This simulator's, named only by a path and in lower case, with words that must not get out.
printf '{"app_name":"Yap","bundleID":"com.yap-dictate.ios"}\n{"procName":"SECRET_PROCESS","procPath":"/Users/USER/Library/Developer/CoreSimulator/Devices/%s/data/Yap.app/Yap","exception":{"type":"SECRET_USER_DATA","signal":"SECRET_SIGNAL"}}\n' \
  aaaaaaaa-2222-4333-8444-bbbbbbbbbbbb > "$reports/Yap-secret.ips"
printf '{"app_name":"Yap"}\n{"procName":"Yap","coalitionName":"com.apple.CoreSimulator.SimDevice.AAAAAAAA-2222-4333-8444-BBBBBBBBBBBB","exception":{"type":["EXC_CRASH"],"signal":{}}}\n' \
  > "$reports/Yap-shapes.ips"
printf 'head_sha\t%s\nudid\t%s\nstarted_epoch\t%s\nruntime\tr\ndevice_type\tt\ndisposable\t0\nduration\t30\n' \
  "$head_sha" "$OTHER" "$(( $(date +%s) - 60 ))" > "$WORK/facts.tsv"
echo '{}' > "$WORK/measured.json"
write_report "$BOX/crash-out" "$WORK" "$reports"
is "a run with nothing to show fails" "$?" 1
is "only this simulator's crashes are counted" \
  "$(report crash-out '(r["crashes"]["count"], [tuple(c.values()) for c in r["crashes"]["reports"]])')" \
  "(2, [('Yap', 'EXC_CRASH', 'SIGABRT'), ('YapKeyboard', 'EXC_CRASH', 'SIGABRT')])"
sed -i '' "s/$OTHER/AAAAAAAA-2222-4333-8444-BBBBBBBBBBBB/" "$WORK/facts.tsv"
write_report "$BOX/crash-out" "$WORK" "$reports"
is "unknown words become UNKNOWN" "$(report crash-out '[tuple(c.values()) for c in r["crashes"]["reports"]]')" \
  "[('UNKNOWN', 'UNKNOWN', 'UNKNOWN'), ('Yap', 'UNKNOWN', 'UNKNOWN')]"
is "nothing else of a crash report gets out" "$(cat "$BOX"/crash-out/qa_* | grep -c SECRET)" 0

printf '%d passed, %d failed in %d s\n' "$passed" "$failed" "$SECONDS"
(( failed == 0 ))
