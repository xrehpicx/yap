#!/bin/bash
# Fabricated examples only by default. With permission to process saved local
# Ambient audio, opt in explicitly, e.g.
# MAKIMA_REPLAY_AMBIENT=1 MAKIMA_REPLAY_HOURS=12 MAKIMA_REPLAY_WALL_SECONDS=480 scripts/eval-makima.sh
# Audio limits are 1–48 hours and 30–1800 wall seconds (defaults 8 and 900).
# The corpus can change between runs. Count only the reported decoded seconds.
set -euo pipefail
cd "$(dirname "$0")/.."

# Build before granting the test access to the opt-in flag. Package resolution
# and compilation never run in the process handling private samples.
MAKIMA_REPLAY_AMBIENT=0 nice -n 14 swift test --package-path native -j 2 \
    --disable-automatic-resolution --filter MakimaMatcherTests

tests=yap_helper_tests.MakimaSemanticEvaluationTests
if [[ "${MAKIMA_REPLAY_AMBIENT:-}" == 1 ]]; then
    tests+=,yap_helper_tests.MakimaReplayTests/testSavedAmbient
fi
profile='(version 1) (allow default) (deny network*)
(deny file-write* (subpath (param "YAP_SUPPORT")) (subpath (param "YAP_CONFIG"))
                  (subpath (param "YAP_LOGS")) (subpath (param "ASR")) (subpath (param "TTS")))'

# Fail closed if sandboxing is unavailable. Only pass count lines through,
# including when AVFoundation or the model fails to open a private file.
OS_ACTIVITY_MODE=disable MAKIMA_PROBE_EMBEDDING=1 nice -n 14 /usr/bin/sandbox-exec \
    -D "YAP_SUPPORT=$HOME/Library/Application Support/yap" -D "YAP_CONFIG=$HOME/.config/yap" \
    -D "YAP_LOGS=$HOME/Library/Logs/yap" -D "ASR=$HOME/Library/Application Support/FluidAudio" \
    -D "TTS=$HOME/.cache/fluidaudio" -p "$profile" "$(xcrun --find xctest)" \
    -XCTest "$tests" native/.build/debug/yap-helperPackageTests.xctest 2>&1 |
    awk '/^MAKIMA_(REPLAY|THRESHOLD|EMBEDDING) / { print; fflush() }
         /^MAKIMA_THRESHOLD / { sweep=1 }
         /^MAKIMA_REPLAY final / { replay=1 }
         END {
             if (!sweep || (ENVIRON["MAKIMA_REPLAY_AMBIENT"] == "1" && !replay)) {
                 print "Incomplete evaluation. Check the sandbox, local model cache and eligible recordings." > "/dev/stderr"
                 exit 1
             }
         }'
