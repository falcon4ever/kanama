#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  cat <<'EOF'
usage: scripts/ios_visual_smoke.sh [options]

Creates a temporary pure-Godot visual scene, installs Kanama's experimental iOS
addon artifacts, exports an iOS Xcode project, builds it for a physical iOS
device or an explicitly selected simulator, installs it, and launches it.

Options:
  --godot BIN                  Godot editor binary. Defaults to KANAMA_GODOT_BIN
                               or /Applications/Godot.app/Contents/MacOS/Godot.
  --device UDID                Physical iOS device identifier/UDID when
                               --physical-device is active; simulator UDID when
                               --simulator is active.
  --physical-device            Treat --device as a physical iOS device
                               identifier/UDID and install with devicectl.
                               This is also selected by KANAMA_IOS_DEVICE.
  --simulator                  Treat --device as a simulator UDID. Defaults to
                               the first booted simulator when no device is set.
  --development-team TEAM      Xcode development team for physical-device
                               signing. Defaults to KANAMA_IOS_DEVELOPMENT_TEAM
                               or KANAMA_IOS_TEAM.
  --allow-provisioning-updates Allow xcodebuild to create/update signing
                               assets for physical-device builds.
  --xcode-developer-dir DIR    Xcode Developer dir. Defaults to DEVELOPER_DIR or
                               /Applications/Xcode.app/Contents/Developer.
  --godot-simulator-lib PATH   Optional arm64 iphonesimulator libgodot.a used
                               to patch the exported Xcode project.
  --kanama-probe               Add a normal Label to the kanama_ios_probe
                               group. The iOS runtime's main-loop callback
                               updates it from Kotlin/Native via ptrcall.
  --kanama-script-probe        Attach a .kt script resource to a normal Label.
                               The iOS runtime creates a ScriptInstance and
                               updates the Label from Kotlin/Native _ready.
  --kanama-user-script-probe   Compile kotlin-src/IosSmokeScript.kt into the
                               iOS Kotlin/Native runtime, attach it to a Label,
                               and update the Label from the project script.
  --godot-fps-probe            Add a pure-Godot GDScript FPS label.
  --kanama-bunnymark-probe     Compile the Bunnymark V1 sprite Kanama script
                               into the iOS Kotlin/Native runtime and run a
                               small add/process/finish smoke scene.
  --bunnymark-demo-dir DIR     Bunnymark demo checkout. Defaults to
                               ../kanama-demos/Bunnymark relative to this repo.
  --kanama-match3-probe        Compile a small Match3 asset/script probe into
                               the iOS Kotlin/Native runtime.
  --match3-demo-dir DIR        Match3 demo checkout. Defaults to
                               ../kanama-demos/Starter-Kit-Match3.
--kanama-platformer3d-probe  Compile a small Kenney 3D platformer asset/script
                                probe into the iOS Kotlin/Native runtime.
  --platformer-demo-dir DIR    3D platformer demo checkout. Defaults to
                                ../kanama-demos/Starter-Kit-3D-Platformer.
  --kanama-dodge-probe         Compile a small Dodge-the-Creeps 2D script probe
                                into the iOS Kotlin/Native runtime.
  --dodge-demo-dir DIR         Dodge-the-Creeps demo checkout. Defaults to
                                ../kanama-demos/godot-demo-2d-dodge-the-creeps.
  --kanama-squash-probe        Compile a small Squash-the-Creeps 3D script probe
                                into the iOS Kotlin/Native runtime.
  --squash-demo-dir DIR        Squash-the-Creeps demo checkout. Defaults to
                                ../kanama-demos/godot-demo-3d-squash-the-creeps.
  --kanama-fps-probe           Compile a small FPS 3D script probe into the
                                iOS Kotlin/Native runtime.
  --fps-demo-dir DIR           FPS demo checkout. Defaults to
                                ../kanama-demos/Starter-Kit-FPS.
  --kanama-racing-probe        Compile a small Racing 3D script probe into the
                                iOS Kotlin/Native runtime.
  --racing-demo-dir DIR        Racing demo checkout. Defaults to
                                ../kanama-demos/Starter-Kit-Racing.
  --kanama-character-probe     Compile a small character-controller 3D script
                                probe into the iOS Kotlin/Native runtime.
  --character-demo-dir DIR     Character-controller demo checkout. Defaults to
                                ../kanama-demos/godot-4-3d-character-controller-tutorial.
  --kanama-thirdperson-probe   Compile a small third-person-controller 3D script
                                probe into the iOS Kotlin/Native runtime.
  --thirdperson-demo-dir DIR  Third-person demo checkout. Defaults to
                                ../kanama-demos/godot-4-3d-third-person-controller.
  --godot-project-baseline DIR Copy and export an existing Godot project without
                               installing Kanama. Injects only an FPS overlay.
  --work-dir DIR               Smoke workspace. Defaults to a new /tmp dir.
  --build-only                 Build the app artifact but do not install or
                               launch it. Physical builds use a generic iOS
                               destination, so the device may be disconnected.
  --keep-running               Leave the launched simulator app running.
                               Physical-device runs are always left running.
  --help, -h                   Show this help.

Physical-device runs are the default validation path for the iOS spike. The
simulator path remains available for link/debug checks, but it is not a
performance gate.
EOF
}

# The runtime self-tests' verdict (tasks 118, 129 A, 138 item 24), on every Kanama launch: no FAIL line and no
# summary with a failed count, any phase (the frame-1 and API exercise lines carry a parenthesised phase); and all
# four summaries PRESENT with 0 failed: the C ptrcall matrix, the scene-init ObjectCalls summary, the frame-1 one and
# the generated API exercise's (ApiExerciseSelfTest.kt, run after the frame-1 rows). The
# self-tests are compiled only into a -PkanamaIosSelfTest=true build, which this script makes; a console
# without them means the build lost the flag or the app never reached its first frame, and fails.
# `--check-selftest-log LOG` runs only this check on a saved console log (its red runs need no device).
# It uses grep -E, not rg: CI runs those red runs on Linux, which has no ripgrep (and the whole script
# stays on the portable vocabulary, scripts/check_script_portability.py).
selftest_verdict() {
  if grep -Eq 'SELFTEST( \([^)]*\))? FAIL:|SELFTEST( MATRIX| \([^)]*\))?: [0-9]+ passed, [1-9][0-9]* failed' "$@"; then
    echo "[ios_visual_smoke] runtime self-test reported failures:" >&2
    # justified: printing the evidence; the return 1 on the next line is the verdict.
    grep -E 'SELFTEST( \([^)]*\))? FAIL:|SELFTEST( MATRIX| \([^)]*\))?: [0-9]+ passed, [0-9]+ failed' "$@" >&2 || true
    return 1
  fi
  local summary
  for summary in 'PTRCALL SELFTEST MATRIX: [0-9]+ passed, 0 failed' \
                 'OBJECTCALLS SELFTEST: [0-9]+ passed, 0 failed' \
                 'OBJECTCALLS SELFTEST \(frame 1\): [0-9]+ passed, 0 failed' \
                 'OBJECTCALLS SELFTEST \(api exercise\): [0-9]+ passed, 0 failed'; do
    if ! grep -Eq "$summary" "$@"; then
      echo "[ios_visual_smoke] runtime self-test summary missing: /$summary/ (the self-test did not run or did not finish; a build without -PkanamaIosSelfTest=true has none)" >&2
      return 1
    fi
  done
  echo "[ios_visual_smoke] runtime self-tests (ptrcall matrix + ObjectCalls scene init + frame 1 + API exercise) all passed"
}

if [[ "${1:-}" == "--check-selftest-log" ]]; then
  if [[ ! -f "${2:-}" ]]; then
    echo "usage: scripts/ios_visual_smoke.sh --check-selftest-log CONSOLE_LOG" >&2
    exit 2
  fi
  selftest_verdict "$2" && exit 0
  exit 1
fi

# Task 118: the artifact this gate launches must be the one it built. The export preset writes the expected
# bundle id, but a stale preset or a changed template would build a different id, and `launch <id>` would then
# start whatever older build sits under it (the iOS launch mismatch of task 115). Read the id out of the built
# .app itself before installing it. python3 plistlib reads the .app's Info.plist (binary or XML), so the check
# needs no PlistBuddy and has an off-device red run (`--check-built-bundle-id`, task 138 item 10).
assert_built_bundle_id() {
  local app="$1" expected="$2" actual
  actual="$(python3 -c 'import plistlib, sys
with open(sys.argv[1], "rb") as handle:
    print(plistlib.load(handle)["CFBundleIdentifier"])' "$app/Info.plist" 2>&1 | tail -n 1)" || {
    echo "[ios_visual_smoke] cannot read CFBundleIdentifier from $app/Info.plist: $actual" >&2
    return 1
  }
  if [[ "$actual" != "$expected" ]]; then
    echo "[ios_visual_smoke] the built app's bundle id is '$actual' but this run launches '$expected'; refusing to install a different app than the one it would launch." >&2
    return 1
  fi
  echo "[ios_visual_smoke] built app bundle id verified: $actual"
}

# `--check-built-bundle-id APP BUNDLE_ID` runs only that check on a built (or fake) .app; its red runs need no device.
if [[ "${1:-}" == "--check-built-bundle-id" ]]; then
  if [[ ! -d "${2:-}" || -z "${3:-}" ]]; then
    echo "usage: scripts/ios_visual_smoke.sh --check-built-bundle-id APP_DIR EXPECTED_BUNDLE_ID" >&2
    exit 2
  fi
  assert_built_bundle_id "$2" "$3" && exit 0
  exit 1
fi

# A launch iOS refused, read from devicectl's launch output. The untrusted-developer refusal says, in devicectl's
# words, "Unable to launch <id> because it has an invalid code signature, inadequate entitlements or its profile has
# not been explicitly trusted by the user" (BSErrorCodeDescription = Security). With a free Apple account iOS drops
# the trust whenever the last app that developer signed leaves the phone, and nothing on the Mac can restore it:
# say what to tap. A locked phone says "the device was not, or could not be, unlocked". Prints the reason and
# returns 1 on a refusal, returns 0 otherwise (grep -s: a log not written yet is no refusal).
launch_refusal_verdict() {
  local reason
  if grep -Eqs 'has not been explicitly trusted|invalid code signature, inadequate entitlements' "$@"; then
    echo "[ios_visual_smoke] iOS refused the launch, most likely because the phone does not trust the developer that signed this app (devicectl gives the same reason for a bad signature). On the phone open Settings > General > VPN & Device Management, tap the Apple Development entry under Developer App and Trust it, then re-run. (A free Apple account loses this trust whenever its last app leaves the phone.)" >&2
    return 1
  fi
  if grep -Eqs 'could not be, unlocked' "$@"; then
    echo "[ios_visual_smoke] iOS refused the launch: the device is locked. Unlock it and keep it awake (Settings > Display & Brightness > Auto-Lock: Never), then re-run." >&2
    return 1
  fi
  if grep -Eqs 'The application failed to launch|BSErrorCodeDescription = RequestDenied' "$@"; then
    # justified: the reason line only decorates the message; the return 1 below is the verdict.
    reason="$(grep -Ehos 'Unable to launch[^(]*' "$@" | head -n 1 || true)"
    echo "[ios_visual_smoke] iOS refused the launch: ${reason:-see the launch log}" >&2
    return 1
  fi
  return 0
}

# Waits for the scene-init self-test line while the device's console stream (PID, `devicectl ... --console`) runs,
# bounded by TIMEOUT seconds, and ends early when the launch is refused (returns 3, the reason printed) or the stream
# ends before that line (returns 2: the app exited or never started). Returns 0 when the line is in, 1 on a timeout;
# leaves the seconds spent in `waited`. A refused launch used to wait out the whole timeout and then report "no Kanama
# iOS loader log captured", which says nothing about the phone (4.8 beta 2 rehearsal).
wait_for_device_launch() {
  local pid="$1" timeout="$2"
  shift 2
  waited=0
  while :; do
    launch_refusal_verdict "$@" || return 3
    if grep -Eqs 'OBJECTCALLS SELFTEST:' "$@"; then
      return 0
    fi
    if ! kill -0 "$pid" >/dev/null 2>&1; then  # justified: a liveness probe; the stream ending is handled here
      launch_refusal_verdict "$@" || return 3
      return 2
    fi
    if [[ "$waited" -ge "$timeout" ]]; then
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

# `--check-launch-wait CONSOLE_LOG` replays a saved launch output as the device's console stream would deliver it (a
# process that writes it and stays open, as `devicectl --console` does for a running app) and applies the same wait
# and refusal verdict as a device run; its red runs need no device. Exit 0 when scene-init is reached, 1 otherwise.
if [[ "${1:-}" == "--check-launch-wait" ]]; then
  if [[ ! -f "${2:-}" ]]; then
    echo "usage: scripts/ios_visual_smoke.sh --check-launch-wait CONSOLE_LOG" >&2
    exit 2
  fi
  replay_dir="$(mktemp -d "${TMPDIR:-/tmp}/kanama_ios_launch_wait.XXXXXX")"
  { cat "$2"; exec sleep 300; } >"$replay_dir/stdout.log" &
  replay_pid="$!"
  wait_status=0
  wait_for_device_launch "$replay_pid" "${KANAMA_IOS_LAUNCH_TIMEOUT:-120}" "$replay_dir/stdout.log" || wait_status=$?
  # justified: stopping the replay stream this mode started; it may already have exited.
  kill "$replay_pid" >/dev/null 2>&1 || true
  # justified: reaping the replay stream; its status is not the verdict.
  wait "$replay_pid" >/dev/null 2>&1 || true
  rm -rf "$replay_dir"
  case "$wait_status" in
    0) echo "[ios_visual_smoke] launch wait: scene-init reached after ${waited}s"; exit 0 ;;
    2) echo "[ios_visual_smoke] launch wait: the console stream ended after ${waited}s before scene-init" >&2 ;;
    3) echo "[ios_visual_smoke] launch wait: refused after ${waited}s" >&2 ;;
    *) echo "[ios_visual_smoke] launch wait: no scene-init line within ${waited}s" >&2 ;;
  esac
  exit 1
fi

# portability: device-only below -- everything past this line drives a Mac, Xcode and a simulator or an
# iPhone (xcrun, xcodebuild); CI never gets here (its only modes, --check-selftest-log and
# --check-built-bundle-id, exited above). scripts/check_script_portability.py holds the lines above this one to the portable vocabulary.

godot_bin="${KANAMA_GODOT_BIN:-/Applications/Godot.app/Contents/MacOS/Godot}"
xcode_developer_dir="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
device_udid="${KANAMA_IOS_DEVICE:-${KANAMA_IOS_SIMULATOR_UDID:-}}"
physical_device=0
if [[ -n "${KANAMA_IOS_DEVICE:-}" ]]; then
  physical_device=1
fi
development_team="${KANAMA_IOS_DEVELOPMENT_TEAM:-${KANAMA_IOS_TEAM:-}}"
allow_provisioning_updates=0
godot_simulator_lib="${KANAMA_IOS_GODOT_SIMULATOR_LIB:-}"
work_dir=""
keep_running=0
build_only=0
kanama_probe=0
kanama_script_probe=0
kanama_user_script_probe=0
godot_fps_probe=0
kanama_bunnymark_probe=0
kanama_match3_probe=0
kanama_platformer3d_probe=0
kanama_dodge_probe=0
kanama_squash_probe=0
kanama_fps_probe=0
kanama_racing_probe=0
kanama_character_probe=0
kanama_thirdperson_probe=0
bunnymark_demo_dir="$ROOT_DIR/../kanama-demos/Bunnymark"
match3_demo_dir="$ROOT_DIR/../kanama-demos/Starter-Kit-Match3"
platformer_demo_dir="$ROOT_DIR/../kanama-demos/Starter-Kit-3D-Platformer"
dodge_demo_dir="$ROOT_DIR/../kanama-demos/godot-demo-2d-dodge-the-creeps"
squash_demo_dir="$ROOT_DIR/../kanama-demos/godot-demo-3d-squash-the-creeps"
fps_demo_dir="$ROOT_DIR/../kanama-demos/Starter-Kit-FPS"
racing_demo_dir="$ROOT_DIR/../kanama-demos/Starter-Kit-Racing"
character_demo_dir="$ROOT_DIR/../kanama-demos/godot-4-3d-character-controller-tutorial"
thirdperson_demo_dir="$ROOT_DIR/../kanama-demos/godot-4-3d-third-person-controller"
godot_project_baseline_dir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --godot)
      godot_bin="${2:-}"
      shift 2
      ;;
    --device)
      device_udid="${2:-}"
      shift 2
      ;;
    --physical-device)
      physical_device=1
      shift
      ;;
    --simulator)
      physical_device=0
      shift
      ;;
    --development-team)
      development_team="${2:-}"
      shift 2
      ;;
    --allow-provisioning-updates)
      allow_provisioning_updates=1
      shift
      ;;
    --xcode-developer-dir)
      xcode_developer_dir="${2:-}"
      shift 2
      ;;
    --godot-simulator-lib)
      godot_simulator_lib="${2:-}"
      shift 2
      ;;
    --kanama-probe)
      kanama_probe=1
      shift
      ;;
    --kanama-script-probe)
      kanama_script_probe=1
      shift
      ;;
    --kanama-user-script-probe)
      kanama_user_script_probe=1
      shift
      ;;
    --godot-fps-probe)
      godot_fps_probe=1
      shift
      ;;
    --kanama-bunnymark-probe)
      kanama_bunnymark_probe=1
      shift
      ;;
    --bunnymark-demo-dir)
      bunnymark_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-match3-probe)
      kanama_match3_probe=1
      shift
      ;;
    --match3-demo-dir)
      match3_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-platformer3d-probe)
      kanama_platformer3d_probe=1
      shift
      ;;
    --platformer-demo-dir)
      platformer_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-dodge-probe)
      kanama_dodge_probe=1
      shift
      ;;
    --dodge-demo-dir)
      dodge_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-squash-probe)
      kanama_squash_probe=1
      shift
      ;;
    --squash-demo-dir)
      squash_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-fps-probe)
      kanama_fps_probe=1
      shift
      ;;
    --fps-demo-dir)
      fps_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-racing-probe)
      kanama_racing_probe=1
      shift
      ;;
    --racing-demo-dir)
      racing_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-character-probe)
      kanama_character_probe=1
      shift
      ;;
    --character-demo-dir)
      character_demo_dir="${2:-}"
      shift 2
      ;;
    --kanama-thirdperson-probe)
      kanama_thirdperson_probe=1
      shift
      ;;
    --thirdperson-demo-dir)
      thirdperson_demo_dir="${2:-}"
      shift 2
      ;;
    --godot-project-baseline)
      godot_project_baseline_dir="${2:-}"
      shift 2
      ;;
    --work-dir)
      work_dir="${2:-}"
      shift 2
      ;;
    --build-only)
      build_only=1
      shift
      ;;
    --keep-running)
      keep_running=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --*)
      echo "[ios_visual_smoke] unknown option: $1" >&2
      usage
      exit 2
      ;;
    *)
      echo "[ios_visual_smoke] unexpected argument: $1" >&2
      usage
      exit 2
      ;;
  esac
done

probe_count=$((kanama_probe + kanama_script_probe + kanama_user_script_probe + godot_fps_probe + kanama_bunnymark_probe + kanama_match3_probe + kanama_platformer3d_probe + kanama_dodge_probe + kanama_squash_probe + kanama_fps_probe + kanama_racing_probe + kanama_character_probe + kanama_thirdperson_probe))
if [[ "$probe_count" -gt 1 ]]; then
  echo "[ios_visual_smoke] Kanama probe modes are mutually exclusive" >&2
  exit 2
fi
if [[ -n "$godot_project_baseline_dir" && "$probe_count" -gt 0 ]]; then
  echo "[ios_visual_smoke] --godot-project-baseline cannot be combined with probe modes" >&2
  exit 2
fi

if [[ ! -x "$godot_bin" ]]; then
  echo "[ios_visual_smoke] Godot binary is not executable: $godot_bin" >&2
  exit 2
fi
if [[ ! -d "$xcode_developer_dir" ]]; then
  echo "[ios_visual_smoke] Xcode Developer dir does not exist: $xcode_developer_dir" >&2
  exit 2
fi
if [[ -n "$godot_simulator_lib" && ! -f "$godot_simulator_lib" ]]; then
  echo "[ios_visual_smoke] Godot simulator lib does not exist: $godot_simulator_lib" >&2
  exit 2
fi
if [[ "$kanama_bunnymark_probe" -eq 1 && ! -d "$bunnymark_demo_dir" ]]; then
  echo "[ios_visual_smoke] Bunnymark demo dir does not exist: $bunnymark_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_match3_probe" -eq 1 && ! -d "$match3_demo_dir" ]]; then
  echo "[ios_visual_smoke] Match3 demo dir does not exist: $match3_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_platformer3d_probe" -eq 1 && ! -d "$platformer_demo_dir" ]]; then
  echo "[ios_visual_smoke] 3D platformer demo dir does not exist: $platformer_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_dodge_probe" -eq 1 && ! -d "$dodge_demo_dir" ]]; then
  echo "[ios_visual_smoke] Dodge demo dir does not exist: $dodge_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_squash_probe" -eq 1 && ! -d "$squash_demo_dir" ]]; then
  echo "[ios_visual_smoke] Squash demo dir does not exist: $squash_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_fps_probe" -eq 1 && ! -d "$fps_demo_dir" ]]; then
  echo "[ios_visual_smoke] FPS demo dir does not exist: $fps_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_racing_probe" -eq 1 && ! -d "$racing_demo_dir" ]]; then
  echo "[ios_visual_smoke] Racing demo dir does not exist: $racing_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_character_probe" -eq 1 && ! -d "$character_demo_dir" ]]; then
  echo "[ios_visual_smoke] Character-controller demo dir does not exist: $character_demo_dir" >&2
  exit 2
fi
if [[ "$kanama_thirdperson_probe" -eq 1 && ! -d "$thirdperson_demo_dir" ]]; then
  echo "[ios_visual_smoke] Third-person demo dir does not exist: $thirdperson_demo_dir" >&2
  exit 2
fi
if [[ -n "$godot_project_baseline_dir" && ! -f "$godot_project_baseline_dir/project.godot" ]]; then
  echo "[ios_visual_smoke] Godot baseline project.godot does not exist: $godot_project_baseline_dir/project.godot" >&2
  exit 2
fi

if [[ "$physical_device" -eq 1 && -z "$device_udid" && "$build_only" -eq 0 ]]; then
  echo "[ios_visual_smoke] pass --device with a physical iOS device identifier or UDID" >&2
  echo "[ios_visual_smoke] available devices:" >&2
  # justified: diagnostics before the exit 2 on the next line.
  DEVELOPER_DIR="$xcode_developer_dir" xcrun devicectl list devices >&2 || true
  exit 2
fi
if [[ "$physical_device" -eq 1 && -z "$development_team" ]]; then
  echo "[ios_visual_smoke] physical-device export requires --development-team TEAM, KANAMA_IOS_DEVELOPMENT_TEAM, or KANAMA_IOS_TEAM" >&2
  echo "[ios_visual_smoke] find the Team ID in Xcode Settings > Accounts after signing in" >&2
  exit 2
fi

if [[ "$physical_device" -eq 0 && -z "$device_udid" ]]; then
  device_udid="$(
    DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl list devices booted |
      sed -nE 's/.*\(([A-F0-9-]{36})\) \(Booted\).*/\1/p' |
      head -n 1
  )"
fi
if [[ -z "$device_udid" ]]; then
  if [[ "$physical_device" -eq 1 && "$build_only" -eq 1 ]]; then
    device_udid="build-only"
  elif [[ "$physical_device" -eq 1 ]]; then
    echo "[ios_visual_smoke] no physical iOS device set; pass --device or set KANAMA_IOS_DEVICE" >&2
  else
    echo "[ios_visual_smoke] no booted iOS simulator found; boot one, pass --device, or use --physical-device" >&2
  fi
  exit 2
fi

if [[ -z "$work_dir" ]]; then
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/kanama_ios_visual_smoke.XXXXXX")"
else
  mkdir -p "$work_dir"
fi

project_dir="$work_dir/project"
export_dir="$work_dir/export"
derived_dir="$work_dir/derived"
app_name="KanamaIosVisualSmoke"
bundle_id="net.multigesture.kanama.iosvisualsmoke"
# --kanama-script-probe's proof that the runtime bound res://kanama_ios_probe.kt to its built-in probe and ran its
# _ready (KanamaIosRuntime logs it after a successful call). This used to wait for "script instance ready", a line no
# runtime version ever printed, so the mode failed every launch on the simulator and the device alike.
script_probe_ready_pattern='built-in probe method call handle=[0-9]+ path=res://kanama_ios_probe\.kt method=_ready'


# Poll the launch logs for PATTERN (grep -E) until it appears or TIMEOUT seconds pass; leaves the seconds spent in
# `waited` and returns 1 on a timeout. The launch waits below use it instead of a fixed sleep (task 138 item 16: the
# simulator `--kanama-script-probe` run closed its 3 s window before its ready line streamed and failed a healthy
# app). A timeout is not itself the verdict: the assertions after the capture window decide pass/fail.
wait_for_log_line() {
  local pattern="$1" timeout="$2"
  waited=0
  while [[ "$waited" -lt "$timeout" ]]; do
    # justified: a poll loop; the logs may not exist yet. A timeout returns 1 below.
    if grep -Eq "$pattern" "$stderr_log" "$stdout_log" 2>/dev/null; then
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  return 1
}
screenshot_path="$work_dir/kanama-ios-visual-smoke.png"
stdout_log="$work_dir/launch.stdout.log"
stderr_log="$work_dir/launch.stderr.log"
launch_pid_file="$work_dir/launch.pid"

rm -rf "$project_dir" "$export_dir" "$derived_dir"
mkdir -p "$project_dir" "$export_dir" "$derived_dir"

ensure_project_setting() {
  local section="$1"
  local key="$2"
  local value="$3"
  local project_file="$project_dir/project.godot"

  if grep -qF "$key=" "$project_file"; then
    return
  fi

  local tmp_file="$project_file.tmp"
  awk -v section="[$section]" -v line="$key=$value" '
    $0 == section {
      print
      print line
      inserted = 1
      next
    }
    { print }
    END {
      if (!inserted) {
        print ""
        print section
        print line
      }
    }
  ' "$project_file" >"$tmp_file"
  mv "$tmp_file" "$project_file"
}

echo "[ios_visual_smoke] repo: $ROOT_DIR"
echo "[ios_visual_smoke] work dir: $work_dir"
if [[ "$physical_device" -eq 1 ]]; then
  if [[ "$build_only" -eq 1 ]]; then
    echo "[ios_visual_smoke] physical build only (no device required)"
  else
    echo "[ios_visual_smoke] physical device: $device_udid"
  fi
  if [[ -z "$development_team" ]]; then
    echo "[ios_visual_smoke] warning: no development team set; physical-device signing may fail" >&2
  fi
else
  echo "[ios_visual_smoke] simulator: $device_udid"
fi
if [[ "$kanama_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: grouped Label Kotlin/Native frame smoke"
elif [[ "$kanama_script_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: attached .kt Kotlin/Native script smoke"
elif [[ "$kanama_user_script_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: compiled kotlin-src Kotlin/Native script smoke"
elif [[ "$godot_fps_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: pure Godot GDScript FPS smoke"
elif [[ "$kanama_bunnymark_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Bunnymark V1 sprite Kotlin/Native script smoke"
elif [[ "$kanama_match3_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Match3 asset Kotlin/Native script smoke"
elif [[ "$kanama_platformer3d_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Kenney 3D platformer asset Kotlin/Native script smoke"
elif [[ "$kanama_dodge_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Dodge-the-Creeps 2D Kotlin/Native script smoke"
elif [[ "$kanama_squash_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Squash-the-Creeps 3D Kotlin/Native script smoke"
elif [[ "$kanama_fps_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: FPS 3D Kotlin/Native script smoke"
elif [[ "$kanama_racing_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Racing 3D Kotlin/Native script smoke"
elif [[ "$kanama_character_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Character-controller 3D Kotlin/Native script smoke"
elif [[ "$kanama_thirdperson_probe" -eq 1 ]]; then
  echo "[ios_visual_smoke] mode: Third-person-controller 3D Kotlin/Native script smoke"
elif [[ -n "$godot_project_baseline_dir" ]]; then
  echo "[ios_visual_smoke] mode: Godot-only project baseline"
else
  echo "[ios_visual_smoke] mode: pure Godot render smoke"
fi

launch_sleep=3
custom_scene_written=0
if [[ -n "$godot_project_baseline_dir" ]]; then
  cp -R "$godot_project_baseline_dir"/. "$project_dir"
  launch_sleep=12
  mkdir -p "$project_dir/scripts"
  cat >"$project_dir/scripts/ios_fps_overlay.gd" <<'EOF'
extends CanvasLayer

var delta_frames := 0
var delta_elapsed := 0.0
var wall_frames := 0
var wall_start_msec := 0
var label: Label

func _ready() -> void:
    layer = 100
    label = Label.new()
    label.name = "IosFpsOverlayLabel"
    label.anchor_left = 0.0
    label.anchor_top = 0.0
    label.anchor_right = 1.0
    label.anchor_bottom = 0.0
    label.offset_left = 24.0
    label.offset_top = 132.0
    label.offset_right = -24.0
    label.offset_bottom = 184.0
    label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
    label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
    label.add_theme_font_size_override("font_size", 24)
    add_child(label)
    wall_start_msec = Time.get_ticks_msec()
    set_process(true)
    _update_status(0, 0, 0)

func _process(delta: float) -> void:
    delta_frames += 1
    delta_elapsed += delta
    wall_frames += 1
    var now := Time.get_ticks_msec()
    var wall_elapsed := now - wall_start_msec
    if wall_elapsed >= 2000:
        var delta_fps := int(round(float(delta_frames) / delta_elapsed))
        var wall_fps := int(round(float(wall_frames) * 1000.0 / float(wall_elapsed)))
        var engine_fps := int(round(Engine.get_frames_per_second()))
        print("[godot][ios][fps] wall=%d delta=%d engine=%d" % [wall_fps, delta_fps, engine_fps])
        _update_status(wall_fps, delta_fps, engine_fps)
        delta_frames = 0
        delta_elapsed = 0.0
        wall_frames = 0
        wall_start_msec = now

func _update_status(wall_fps: int, delta_fps: int, engine_fps: int) -> void:
    label.text = "Wall %d  Delta %d  Engine %d" % [wall_fps, delta_fps, engine_fps]
EOF
  ensure_project_setting autoload IosFpsOverlay '"*res://scripts/ios_fps_overlay.gd"'
else
DEVELOPER_DIR="$xcode_developer_dir" "$ROOT_DIR/gradlew" createStarterProject \
  -PkanamaStarterProjectDir="$project_dir" \
  -PkanamaStarterOverwrite=true
# The smoke rewrites main.tscn below but keeps the starter's kotlin-src/HelloScript.kt: the probe
# modes compile kotlin-src for iOS, so they also build the script a new starter ships with.

cp "$ROOT_DIR/docs/assets/kanama-logo.png" "$project_dir/icon.png"

status_node_type="Label"
status_node_groups=""
status_text="Pure Godot iOS render smoke"
scene_header="[gd_scene format=3]"
script_resource_line=""
main_script_line=""
status_script_line=""
status_extra_props=""
# Extra [ext_resource]/[node] blocks appended to the generated scene (task 46b/47 probes).
probe_extra_resources=""
probe_extra_nodes=""
# Phase 3.4: for the user-script probe, make the scene Controls pass touches through (IGNORE)
# so a screen tap reaches the Viewport's unhandled-input path and fires _unhandled_input on the
# script. Default-STOP Controls would absorb the touch as GUI input before it becomes "unhandled".
probe_mouse_ignore_line=""
if [[ "$kanama_user_script_probe" -eq 1 ]]; then
  probe_mouse_ignore_line="mouse_filter = 2"
fi
if [[ "$kanama_probe" -eq 1 ]]; then
  status_node_groups=' groups=["kanama_ios_probe"]'
  status_text="Waiting for Kanama iOS frame probe"
elif [[ "$kanama_script_probe" -eq 1 ]]; then
  status_text="Waiting for Kanama iOS script probe"
  scene_header='[gd_scene load_steps=2 format=3]'
  script_resource_line='[ext_resource type="Script" path="res://kanama_ios_probe.kt" id="1_probe"]'
  status_script_line='script = ExtResource("1_probe")'
  # On iOS the runtime binds this path (res://kanama_ios_probe.kt) to its BUILT-IN Kotlin/Native probe, which is what
  # this mode tests; no project script is compiled for iOS (see install_ios_addon_args). The export-time editor is a
  # desktop editor, though, and binds a .kt by its basename to a class in the desktop kanama-scripts.jar: before
  # kanama#340 this file was a comment, bound to nothing, and the export guard rightly stopped the export ("Export
  # stopped: ... res://kanama_ios_probe.kt (not in kanama-scripts.jar"). So the file is a real script class too, the
  # project root is the desktop scripts dir (as in the starter project), and the scene converts like any other.
  cat >"$project_dir/kanama_ios_probe.kt" <<'EOF'
// Kanama iOS script smoke resource. On iOS the runtime binds this path to its built-in Kotlin/Native
// probe; this class is the desktop half that the export-time editor binds (by the file's basename).
@file:Suppress("ClassName")

package net.multigesture.kanama.iossmoke

import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Label

@ScriptClass(attachTo = "Label")
class kanama_ios_probe(godotObject: GodotHandle) : KanamaScript<Label>(godotObject, ::Label)
EOF
elif [[ "$kanama_user_script_probe" -eq 1 ]]; then
  status_text="Waiting for Kanama iOS project script"
  scene_header='[gd_scene load_steps=6 format=3]'
  script_resource_line='[ext_resource type="Script" path="res://kotlin-src/IosSmokeScript.kt" id="1_probe"]'
  status_script_line='script = ExtResource("1_probe")'
  # @Export end-to-end checks: the scene stores a NodePath plus task-39 narrow-scalar,
  # enum, and enum-list values so Godot drives every conversion path at instantiation.
  # Task 106: an Object-typed (Resource) @Export stored in the scene — the shape that
  # Match3's tile_scene has. The export-time editor must keep it (it re-packs every scene when it
  # converts text to binary and drops properties the script does not report) and the iOS runtime
  # must hydrate it before _ready. probe_child.tscn is written below.
  status_extra_props=$'view = NodePath("../Background")\nnarrow_float = 1.25\nnarrow_int = 2147483647\nsmoke_mode = 2\nsmoke_modes = [2, 99, null]\nprobe_scene = ExtResource("5_pscene")'
  mkdir -p "$project_dir/kotlin-src"
  printf '%s\n' '[gd_scene format=3]' '' '[node name="ProbeChild" type="Node"]' >"$project_dir/probe_child.tscn"
  cat >"$project_dir/kotlin-src/IosSmokeScript.kt" <<'EOF'
package net.multigesture.kanama.iossmoke

import net.multigesture.kanama.annotations.OnEnterTree
import net.multigesture.kanama.annotations.OnExitTree
import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.OnShortcutInput
import net.multigesture.kanama.annotations.OnUnhandledInput
import net.multigesture.kanama.annotations.OnUnhandledKeyInput
import net.multigesture.kanama.annotations.OverrideVirtual
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.GodotObject
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.annotations.Export
import net.multigesture.kanama.api.AudioStream
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Label
import net.multigesture.kanama.api.ClassDB
import net.multigesture.kanama.api.InputEvent
import net.multigesture.kanama.api.Mathf
import net.multigesture.kanama.api.Node
import net.multigesture.kanama.api.PackedScene
import net.multigesture.kanama.api.RefCounted
import net.multigesture.kanama.types.Basis
import net.multigesture.kanama.types.NodePath
import net.multigesture.kanama.types.Quaternion
import net.multigesture.kanama.types.Vector2
import net.multigesture.kanama.types.Vector2i
import net.multigesture.kanama.types.Vector3

enum class IosSmokeMode { EASY, NORMAL, HARD }

@ScriptClass(attachTo = "Label")
class IosSmokeScript(godotObject: GodotHandle) : KanamaScript<Label>(godotObject, ::Label) {
    @Export
    var view: NodePath = NodePath.EMPTY

    @Export
    var narrowFloat: Float = -1.0f

    @Export
    var narrowInt: Int = -1

    @Export
    var smokeMode: IosSmokeMode = IosSmokeMode.EASY

    @Export
    var smokeModes: List<IosSmokeMode> = emptyList()

    // Value-type @Export read-back coverage. These are set through the engine and read
    // back through Object.get() below, which forces the engine to call the ScriptInstance getter —
    // the exact path MultiplayerSynchronizer uses on the authority peer. Before the getProperty
    // value-type fix these were write-only (read back as nil), silently breaking replication of a
    // Vector2 `motion` / Vector3 `shoot_target`.
    @Export
    var probeMotion: Vector2 = Vector2.ZERO

    @Export
    var probeShootTarget: Vector3 = Vector3.ZERO

    @Export
    var probeName: String = ""

    @Export
    var probeView: NodePath = NodePath.EMPTY

    @Export
    var probeTags: List<String> = emptyList()

    // Task 138 item 27: value-type @Exports. _ready offers each a value of another type: what
    // GDScript converts is converted (a Basis for the Quaternion, a Vector2i for the Vector2), the
    // rest is refused by name and the value stays.
    @Export
    var probeRot: Quaternion = Quaternion.IDENTITY

    @Export
    var probeVec2: Vector2 = Vector2.ZERO

    @Export
    var probeVec3: Vector3 = Vector3.ZERO

    // task 64 iOS mirror — an object-typed export (RESOURCE_TYPE hint). The
    // class_name probe below asserts the engine-visible PropertyInfo carries
    // class_name=AudioStream (not empty) through the new bridge + shim path.
    @Export
    var smokeStream: AudioStream? = null

    // Task 106: scene-stored Resource-typed property (probe_scene = ExtResource(...) in main.tscn).
    // Must be non-null when _ready runs, and instantiable. Match3's tile_scene has this shape.
    @Export
    var probeScene: PackedScene? = null

    // Task 115: an Object-typed @Export set through Object.set and read back through
    // Object.get must answer the same instance (the third-person bullet's `shooter` shape). Before
    // the fix the iOS getProperty skipped object refs, so the engine read nil while desktop
    // returned the node.
    @Export
    var probeShooter: Node? = null

    // Called by scripts/class_name_probe.gd with what GDScript saw in the
    // engine-visible property list; println is the only channel that streams
    // from a device build (Godot print()/printerr() do not).
    fun reportClassName(streamClassName: String, viewEmpty: Boolean) {
        println("[kanama][ios][kn] property class_name smoke_stream=$streamClassName view_empty=$viewEmpty")
    }

    private var processedFrames = 0
    private var sawUnhandledInput = false
    private var sawShortcutInput = false
    private var sawUnhandledKeyInput = false
    private var sawMinSize = false

    // Phase 5.3b: a value-returning @OverrideVirtual on a Control (Label). The engine calls
    // _get_minimum_size during layout; the iOS callVReturning path runs this and marshals the
    // Vector2 back into the engine return slot. ready() reads it back via get_combined_minimum_size
    // to prove the return round-trips through the engine.
    @OverrideVirtual
    fun _get_minimum_size(): Vector2 {
        if (!sawMinSize) {
            sawMinSize = true
            println("[kanama][ios][kn] _get_minimum_size override dispatched -> (123,45)")
        }
        return Vector2(123.0, 45.0)
    }

    // Phase 5.3b: a Bool-returning virtual with a Vector2 arg — self.call CAN decode a bool return,
    // so this proves the value reaches the caller (true only for x>=100, so the two probe calls below
    // returning different values also proves the Vector2 arg was marshalled in correctly).
    @OverrideVirtual
    fun _has_point(at: Vector2): Boolean = at.x >= 100.0

    // Phase 3.4: a tree-lifecycle virtual that arrives via the script-instance notification
    // callback (not the call callback). Fires when the node enters the scene tree at load.
    @OnEnterTree
    fun enterTree() {
        println("[kanama][ios][kn] project script _enter_tree dispatched")
    }

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] project script value-type property view=${view.path}")
        val probeChild = probeScene?.instantiate()
        println(
            "[kanama][ios][kn] task106 resource property probe_scene " +
                "delivered=${probeScene != null} instantiated=${probeChild != null}",
        )
        probeChild?.queueFree()
        val initialPropertyConversions =
            narrowFloat == 1.25f &&
                narrowInt == Int.MAX_VALUE &&
                smokeMode == IosSmokeMode.HARD &&
                smokeModes == listOf(IosSmokeMode.HARD, IosSmokeMode.HARD, IosSmokeMode.EASY)
        println(
            "[kanama][ios][kn] task39 property initial " +
                "float=${narrowFloat == 1.25f} int=${narrowInt == Int.MAX_VALUE} " +
                "enum=${smokeMode == IosSmokeMode.HARD} " +
                "enumList=${smokeModes == listOf(IosSmokeMode.HARD, IosSmokeMode.HARD, IosSmokeMode.EASY)}",
        )
        // Drive the same setters through Object.set after instantiation, then read every property
        // through Object.get so the engine calls the ScriptInstance getter (container returns
        // decode on iOS since task 121, so the enum list is asserted too).
        self.set("narrow_float", 2.5)
        self.set("narrow_int", 7L)
        self.set("smoke_mode", 0L)
        // Null elements are covered by the scene-delivery fixture above. Object.set's generic
        // Variant argument encoder intentionally rejects null, so use an explicit zero ordinal for
        // the live round trip while retaining the negative-ordinal clamp check.
        self.set("smoke_modes", listOf(1L, -4L, 0L))
        val engineFloat = self.get("narrow_float")
        val engineInt = self.get("narrow_int")
        val engineEnum = self.get("smoke_mode")
        // Task 121: the enum list reads back through the engine as an Array of ordinals (the iOS
        // Variant call path now decodes container returns; before it surfaced null).
        val engineEnumList = self.get("smoke_modes")
        val engineScalarReadsOk =
            engineFloat == 2.5 && engineInt == 7L && engineEnum == 0L
        val roundTripPropertyConversions =
            narrowFloat == 2.5f &&
                narrowInt == 7 &&
                smokeMode == IosSmokeMode.EASY &&
                smokeModes == listOf(IosSmokeMode.NORMAL, IosSmokeMode.EASY, IosSmokeMode.EASY)
        println(
            "[kanama][ios][kn] task39 property roundtrip " +
                "float=${narrowFloat == 2.5f} int=${narrowInt == 7} " +
                "enum=${smokeMode == IosSmokeMode.EASY} " +
                "enumList=${smokeModes == listOf(IosSmokeMode.NORMAL, IosSmokeMode.EASY, IosSmokeMode.EASY)}",
        )
        println(
            "[kanama][ios][kn] task39 property engine get " +
                "float=${engineFloat == 2.5} int=${engineInt == 7L} enum=${engineEnum == 0L} " +
                "enumList=${engineEnumList == listOf(1L, 0L, 0L)}",
        )
        // Data @Export get parity: assign the Kotlin fields directly, then read each back
        // through Object.get so the engine calls the ScriptInstance getter — the path
        // MultiplayerSynchronizer uses on the authority peer. Whole-number vector components are exact
        // in float32, so the round trip is bit-exact. Before the getProperty data-type fixes these
        // read back as nil. Object.get decodes Vector2/Vector3/String/NodePath on iOS; the List<String>
        // read decodes the PackedStringArray back on iOS since task 121 and is asserted below. A
        // NodePath reads back as a NodePath, not its String, as on desktop (#364 changed the iOS
        // decode; this probe still expected the String and failed the first device run after it).
        probeMotion = Vector2(3.0, 4.0)
        probeShootTarget = Vector3(5.0, 6.0, 7.0)
        probeName = "kanama"
        probeView = NodePath("../Background")
        probeTags = listOf("alpha", "beta")
        val engineMotion = self.get("probe_motion")
        val engineShootTarget = self.get("probe_shoot_target")
        val engineName = self.get("probe_name")
        val engineView = self.get("probe_view")
        // Task 121: a List<String> @Export reads back through Object.get as the same list
        // (PackedStringArray return decoded on iOS; the third-person `_force_loop` shape).
        val engineTags = self.get("probe_tags")
        // Task 122: a List<String> ARGUMENT through Object.set (the iOS arg encoder used to throw
        // on it), read back through the field and through Object.get.
        self.set("probe_tags", listOf("gamma", "delta"))
        val tagsSetOk = probeTags == listOf("gamma", "delta") && self.get("probe_tags") == listOf("gamma", "delta")
        println(
            "[kanama][ios][kn] datatype property engine get " +
                "vector2=${engineMotion == Vector2(3.0, 4.0)} " +
                "vector3=${engineShootTarget == Vector3(5.0, 6.0, 7.0)} " +
                "string=${engineName == "kanama"} " +
                "nodepath=${engineView == NodePath("../Background")} " +
                "tags=${engineTags == listOf("alpha", "beta")} tagsSet=$tagsSetOk",
        )
        // Task 138 item 27: a Variant of another type offered to a value-type property follows
        // GDScript: Godot's conversions apply (a Basis for a Quaternion, a Vector2i for a Vector2),
        // anything else is a script error that names the property, the expected and the actual type
        // (the same message as desktop), and the property keeps its value; a Quaternion still
        // applies.
        probeRot = Quaternion(0.0, 1.0, 0.0, 0.0)
        self.set("probe_rot", Vector2(1.0, 2.0))
        self.set("probe_rot", 5L)
        val wrongTypeKept = probeRot == Quaternion(0.0, 1.0, 0.0, 0.0)
        self.set("probe_rot", Quaternion(0.0, 0.0, 1.0, 0.0))
        val applied = probeRot == Quaternion(0.0, 0.0, 1.0, 0.0)
        self.set("probe_rot", Basis.IDENTITY)
        val basisConverted = probeRot == Quaternion.IDENTITY
        probeVec2 = Vector2(9.0, 9.0)
        self.set("probe_vec2", Vector2i(3, 4))
        val vector2iConverted = probeVec2 == Vector2(3.0, 4.0)
        probeVec3 = Vector3(9.0, 9.0, 9.0)
        self.set("probe_vec3", Vector2(1.0, 2.0))
        self.set("probe_vec3", null)
        val vec3Kept = probeVec3 == Vector3(9.0, 9.0, 9.0)
        println(
            "[kanama][ios][kn] task138 wrong-typed value-type property set " +
                "kept=$wrongTypeKept applied=$applied basis=$basisConverted " +
                "vector2i=$vector2iConverted vec3Kept=$vec3Kept",
        )
        // Task 115: Object-typed @Export through the engine setter and getter. Object.get
        // must call the ScriptInstance getter and hand back the very node that was set.
        val shooterSource: Node = self.getParent() ?: self
        self.set("probe_shooter", shooterSource)
        val engineShooter = self.get("probe_shooter") as? GodotObject
        println(
            "[kanama][ios][kn] task115 object property engine get " +
                "fieldSet=${probeShooter?.isSameInstance(shooterSource) == true} " +
                "same=${engineShooter?.isSameInstance(shooterSource) == true}",
        )
        val propertyConversionsOk =
            initialPropertyConversions && roundTripPropertyConversions && engineScalarReadsOk
        self.text = if (propertyConversionsOk) {
            "Kanama iOS task 39 PASS"
        } else {
            "Kanama iOS task 39 FAIL"
        }
        // Phase 5.3b proof: call the virtual on self through the engine's Variant call path. Godot
        // routes it to this script instance's _get_minimum_size override (Label's C++ get_minimum_size
        // would otherwise shadow it), exercising callVReturning + the C return-Variant construction.
        // If this prints a Vector2 of (123, 45) the value-returning virtual's result reached the engine.
        val direct = self.call("_get_minimum_size")
        println("[kanama][ios][kn] _get_minimum_size via self.call -> $direct")
        val hp150 = self.call("_has_point", Vector2(150.0, 0.0))
        val hp5 = self.call("_has_point", Vector2(5.0, 0.0))
        println("[kanama][ios][kn] _has_point via self.call: at150=$hp150 at5=$hp5")
        // task 43 device probe: ClassDB.instantiate on a RefCounted class must return a LIVE
        // object. The pre-fix bug destroyed the sole-reference return Variant before decode, so the
        // handle dangled (use-after-free for RefCounted classes). A correct owned decode returns the
        // RefCounted wrapper; get_class() on a live handle round-trips the engine class name, whereas
        // a dead handle would crash or print garbage.
        val instantiated = ClassDB.instantiate("RandomNumberGenerator")
        val instClass = (instantiated as? GodotObject)?.call("get_class")
        println("[kanama][ios][kn] task43 classdb.instantiate RefCounted: nonNull=${instantiated != null} isRefCounted=${instantiated is RefCounted} get_class=$instClass")
        // task 44 device probe: Mathf.roundToInt uses Godot roundi semantics (half away from zero),
        // not Kotlin ties-to-even. Expect 2.5 -> 3, -2.5 -> -3, 2.4 -> 2.
        println("[kanama][ios][kn] task44 Mathf.roundToInt 2.5=${Mathf.roundToInt(2.5)} -2.5=${Mathf.roundToInt(-2.5)} 2.4=${Mathf.roundToInt(2.4)}")
    }

    // Phase 3.3: a Godot-driven arg-bearing virtual proves the generic callV path end to end —
    // Godot calls _process(delta), the C marshals the FLOAT arg into a PT-tagged buffer, the
    // runtime decodes it, and callV invokes process(args[0] as Double).
    @OnProcess
    fun process(delta: Double) {
        processedFrames += 1
        if (processedFrames == 1) {
            println("[kanama][ios][kn] project script _process dispatched argc=1 delta>0=${delta > 0.0}")
        }
    }

    // Phase 3.4: input virtuals arrive via the generic call callback once the C side enables the
    // matching Node processing flag (set_process_{unhandled,shortcut,unhandled_key}_input). A
    // screen touch / key event drives these; each logs once so a tap during the smoke proves
    // dispatch. (No input ⇒ no log, but the binds are still exercised at enter-tree.)
    @OnUnhandledInput
    fun unhandledInput(event: InputEvent) {
        if (!sawUnhandledInput) {
            sawUnhandledInput = true
            println("[kanama][ios][kn] project script _unhandled_input dispatched")
        }
    }

    @OnShortcutInput
    fun shortcutInput(event: InputEvent) {
        if (!sawShortcutInput) {
            sawShortcutInput = true
            println("[kanama][ios][kn] project script _shortcut_input dispatched")
        }
    }

    @OnUnhandledKeyInput
    fun unhandledKeyInput(event: InputEvent) {
        if (!sawUnhandledKeyInput) {
            sawUnhandledKeyInput = true
            println("[kanama][ios][kn] project script _unhandled_key_input dispatched")
        }
    }

    @OnExitTree
    fun exitTree() {
        println("[kanama][ios][kn] project script _exit_tree dispatched")
    }
}
EOF
  cat >"$project_dir/kotlin-src/ProcessDisableProbe.kt" <<'EOF'
package net.multigesture.kanama.iossmoke

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node

// Task 46b — iOS twin of the JVM ProcessDisableSmoke. Disabling processing in _ready must survive the
// script-instance ENTER_TREE/READY notifications. If a notification re-enables it (the iOS host
// lifecycle bug), _process fires and the smoke prints "unexpected process".
@ScriptClass(attachTo = "Node")
class ProcessDisableProbe(godotObject: GodotHandle) : KanamaScript<Node>(godotObject, ::Node) {
    @OnReady
    fun ready() {
        self.setProcess(false)
        println("[kanama][ios][kn] ProcessDisableProbe ready processing=${self.isProcessing()}")
    }

    @OnProcess
    fun process(delta: Double) {
        println("[kanama][ios][kn] ProcessDisableProbe unexpected process delta_nonneg=${delta >= 0.0}")
    }
}
EOF
  cat >"$project_dir/kotlin-src/ReplicationProbe.kt" <<'EOF'
package net.multigesture.kanama.iossmoke

import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.annotations.Export
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.MultiplayerSynchronizer
import net.multigesture.kanama.types.Vector2
import net.multigesture.kanama.types.Vector3

// Task 47 — replication-shaped @Export read. A MultiplayerSynchronizer is the real consumer of
// engine property reads: on the authority peer it serializes by calling Object.get(...) on each
// replicated property. Set the values, then read them back through the engine getter — the exact path
// that returned nil for value types before the getProperty fix (client couldn't move/shoot).
@ScriptClass(attachTo = "MultiplayerSynchronizer")
class ReplicationProbe(godotObject: GodotHandle) :
    KanamaScript<MultiplayerSynchronizer>(godotObject, ::MultiplayerSynchronizer) {
    @Export
    var motion: Vector2 = Vector2.ZERO

    @Export(name = "shoot_target")
    var shootTarget: Vector3 = Vector3.ZERO

    @Export
    var shooting = false

    @OnReady
    fun ready() {
        motion = Vector2(3.0, 4.0)
        shootTarget = Vector3(5.0, 6.0, 7.0)
        shooting = true
        val m = self.get("motion")
        val st = self.get("shoot_target")
        val sh = self.get("shooting")
        println(
            "[kanama][ios][kn] ReplicationProbe engine get " +
                "motion=${m == Vector2(3.0, 4.0)} shoot_target=${st == Vector3(5.0, 6.0, 7.0)} shooting=${sh == true}",
        )
    }
}
EOF
  # task 64 iOS mirror — GDScript-side reader of the engine-visible PropertyInfo:
  # asserts the object-typed export advertises class_name (empty before the shim
  # cached real StringNames) while a value-typed export stays empty.
  mkdir -p "$project_dir/scripts"
  cat >"$project_dir/scripts/class_name_probe.gd" <<'EOF'
extends Node

func _ready() -> void:
	var target := get_node("../Status")
	var stream_class := ""
	var view_class := "unset"
	for p in target.get_property_list():
		if p.name == "smoke_stream":
			stream_class = str(p.get("class_name", ""))
		elif p.name == "view":
			view_class = str(p.get("class_name", ""))
	# Godot-level print()/printerr() never reaches the devicectl console on a
	# device build (only raw C/Kotlin writes stream), so hand the result to the
	# Kotlin script and let it println — the channel every other probe uses.
	target.call("report_class_name", stream_class, view_class == "")
EOF
  probe_extra_resources=$'[ext_resource type="Script" path="res://kotlin-src/ProcessDisableProbe.kt" id="2_pdp"]\n[ext_resource type="Script" path="res://kotlin-src/ReplicationProbe.kt" id="3_rep"]\n[ext_resource type="Script" path="res://scripts/class_name_probe.gd" id="4_cnp"]\n[ext_resource type="PackedScene" path="res://probe_child.tscn" id="5_pscene"]'
  probe_extra_nodes=$'[node name="ProcessDisableProbe" type="Node" parent="."]\nscript = ExtResource("2_pdp")\n\n[node name="ReplicationProbe" type="MultiplayerSynchronizer" parent="."]\nscript = ExtResource("3_rep")\n\n[node name="ClassNameProbe" type="Node" parent="."]\nscript = ExtResource("4_cnp")'
elif [[ "$godot_fps_probe" -eq 1 ]]; then
  status_text="Running pure Godot iOS FPS smoke"
  launch_sleep=12
  custom_scene_written=1
  mkdir -p "$project_dir/scripts"
  cat >"$project_dir/scripts/godot_fps_probe.gd" <<'EOF'
extends Control

var delta_frames := 0
var delta_elapsed := 0.0
var wall_frames := 0
var wall_start_msec := 0
var last_delta_fps := 0
var last_wall_fps := 0
var last_engine_fps := 0

@onready var status: Label = $Status

func _ready() -> void:
    wall_start_msec = Time.get_ticks_msec()
    set_process(true)
    _update_status()

func _process(delta: float) -> void:
    delta_frames += 1
    delta_elapsed += delta
    wall_frames += 1
    var now := Time.get_ticks_msec()
    var wall_elapsed := now - wall_start_msec
    if wall_elapsed >= 2000:
        last_delta_fps = int(round(float(delta_frames) / delta_elapsed))
        last_wall_fps = int(round(float(wall_frames) * 1000.0 / float(wall_elapsed)))
        last_engine_fps = int(round(Engine.get_frames_per_second()))
        delta_frames = 0
        delta_elapsed = 0.0
        wall_frames = 0
        wall_start_msec = now
        _update_status()

func _update_status() -> void:
    status.text = "Wall %d  Delta %d  Engine %d" % [last_wall_fps, last_delta_fps, last_engine_fps]
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="res://scripts/godot_fps_probe.gd" id="1_fps"]

[node name="Main" type="Control"]
layout_mode = 3
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
script = ExtResource("1_fps")

[node name="Background" type="ColorRect" parent="."]
layout_mode = 1
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
color = Color(0.0823529, 0.137255, 0.203922, 1)

[node name="Accent" type="ColorRect" parent="."]
layout_mode = 1
anchors_preset = 10
anchor_right = 1.0
offset_bottom = 160.0
color = Color(0.0196078, 0.658824, 0.619608, 1)

[node name="Status" type="Label" parent="."]
layout_mode = 1
anchors_preset = 8
anchor_left = 0.5
anchor_top = 0.5
anchor_right = 0.5
anchor_bottom = 0.5
offset_left = -260.0
offset_top = -80.0
offset_right = 260.0
offset_bottom = 80.0
theme_override_font_sizes/font_size = 34
text = "Wall 0  Delta 0  Engine 0"
horizontal_alignment = 1
vertical_alignment = 1
EOF
elif [[ "$kanama_bunnymark_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Bunnymark"
  scene_header='[gd_scene load_steps=2 format=3]'
  script_resource_line='[ext_resource type="Script" path="res://main.gd" id="1_main"]'
  main_script_line='script = ExtResource("1_main")'
  launch_sleep=10
  mkdir -p "$project_dir/kotlin-src" "$project_dir/images"
  cp "$bunnymark_demo_dir/images/godot_bunny.png" "$project_dir/images/godot_bunny.png"
  cp "$bunnymark_demo_dir/kotlin-src/BunnymarkSpritesKanama.kt" "$project_dir/kotlin-src/BunnymarkSpritesKanama.kt"
  # Replace the demo's own leading `package …` (the demo source declares
  # `package net.multigesture.kanama.demos.bunnymark`) with the iOS package the generated .tscn
  # and iOS registration expect — do NOT prepend, or two package declarations become a syntax
  # error. The optional group also handles a demo source that carries no package line.
  perl -0pi -e 's/\A(\s*package[^\n]*\n)?/package net.multigesture.kanama.iosbunnymark\n\n/' \
    "$project_dir/kotlin-src/BunnymarkSpritesKanama.kt"
  perl -0pi -e 's/(private var bunnyTexture: Texture2D\? = null\n)/$1    private var frame = 0\n/' \
    "$project_dir/kotlin-src/BunnymarkSpritesKanama.kt"
  perl -0pi -e 's/fun process\(delta: Double\) \{\n/fun process(delta: Double) {\n        frame += 1\n        if (frame == 3) {\n            println("[kanama][ios][kn] bunnymark process frame=3")\n        }\n/' \
    "$project_dir/kotlin-src/BunnymarkSpritesKanama.kt"
  perl -0pi -e 's/\n}\s*\z/\n\n    fun signalAck() {\n        println("[kanama][ios][kn] bunnymark signal ack")\n    }\n}\n/' \
    "$project_dir/kotlin-src/BunnymarkSpritesKanama.kt"
  cat >"$project_dir/main.gd" <<'EOF'
extends Control

var benchmark_node: Node2D
var elapsed := 0.0
var finished := false

func _ready():
    call_deferred("_start_bunnymark")

func _start_bunnymark():
    var script = load("res://kotlin-src/BunnymarkSpritesKanama.kt")
    benchmark_node = Node2D.new()
    benchmark_node.set_script(script)
    benchmark_node.add_user_signal("benchmark_finished", [{"name": "output", "type": TYPE_INT}])
    benchmark_node.connect("benchmark_finished", Callable(self, "_on_benchmark_finished"))
    add_child(benchmark_node)
    await get_tree().process_frame
    benchmark_node.set_process(true)
    for i in range(25):
        benchmark_node.call("add_bunny")
    set_process(true)

func _process(delta):
    if finished:
        return
    elapsed += delta
    if elapsed >= 2.0:
        benchmark_node.call("finish")
        finished = true

func _on_benchmark_finished(output):
    $Status.text = "Bunnymark output: %s" % output
    benchmark_node.call("signal_ack")
    print("bunnymark output: ", output)
EOF
elif [[ "$kanama_match3_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Match3 smoke"
  launch_sleep=12
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src" "$project_dir/scripts" "$project_dir/sprites/backgrounds" "$project_dir/sprites/tiles"
  cp "$match3_demo_dir/sprites/backgrounds/background.png" "$project_dir/sprites/backgrounds/background.png"
  cp "$match3_demo_dir/sprites/tiles/tile-gem.png" "$project_dir/sprites/tiles/tile-gem.png"
  cp "$match3_demo_dir/sprites/tiles/tile-godot.png" "$project_dir/sprites/tiles/tile-godot.png"
  cp "$match3_demo_dir/sprites/tiles/tile-grass.png" "$project_dir/sprites/tiles/tile-grass.png"
  cp "$match3_demo_dir/sprites/tiles/tile-kenney.png" "$project_dir/sprites/tiles/tile-kenney.png"
  cp "$match3_demo_dir/sprites/tiles/tile-spikes.png" "$project_dir/sprites/tiles/tile-spikes.png"
  cat >"$project_dir/kotlin-src/Match3IosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iosmatch3

import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import net.multigesture.kanama.annotations.GodotName
import net.multigesture.kanama.annotations.OnInput
import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.Control
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.InputEvent
import net.multigesture.kanama.api.InputEventMouseButton
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.MouseButton
import net.multigesture.kanama.api.ResourceLoader
import net.multigesture.kanama.api.Sprite2D
import net.multigesture.kanama.binding.runtime.ObjectCalls
import net.multigesture.kanama.types.Vector2

@ScriptClass(attachTo = "Control")
class Match3IosSmoke(godotObject: GodotHandle) : KanamaScript<Control>(godotObject, ::Control) {
    private val width = 8
    private val height = 8
    private val textures = mutableListOf<net.multigesture.kanama.api.Texture2D>()
    private val grid = Array(width) { arrayOfNulls<Tile>(height) }
    private val allTiles = linkedSetOf<Tile>()
    private var frame = 0
    private var fpsFrames = 0
    private var fpsTime = 0.0
    private var startX = 0.0
    private var startY = 0.0
    private var spacing = 72.0
    private var tileScale = 0.32
    private var selectedColumn = -1
    private var selectedRow = -1
    private var touchStartX = 0.0
    private var touchStartY = 0.0
    private var busy = false
    private var moveCount = 0
    private var removedThisMove = 0
    private var cascadesThisMove = 0
    private var phase = Phase.IDLE
    private var phaseTimer = 0.0
    private var pendingSwap: PendingSwap? = null

    private val moveDuration = 0.24
    private val clearDuration = 0.18
    private val settleDuration = 0.26

    @OnReady
    fun ready() {
        val viewport = self.getViewportRect()
        val center = Vector2(viewport.size.x / 2.0, viewport.size.y / 2.0)
        textures += listOf(
            "res://sprites/tiles/tile-gem.png",
            "res://sprites/tiles/tile-godot.png",
            "res://sprites/tiles/tile-grass.png",
            "res://sprites/tiles/tile-kenney.png",
            "res://sprites/tiles/tile-spikes.png",
        ).mapNotNull(ResourceLoader::loadTexture2D)
        if (textures.isEmpty()) {
            println("[kanama][ios][kn] match3 smoke missing textures")
            return
        }

        val shortSide = min(viewport.size.x, viewport.size.y)
        spacing = shortSide / 9.5
        tileScale = spacing / 128.0 * 0.82
        startX = center.x - spacing * 3.5
        startY = center.y - spacing * 3.5
        for (row in 0 until 8) {
            for (column in 0 until 8) {
                spawnAt(column, row)
            }
        }

        println("[kanama][ios][kn] match3 smoke ready tiles=${width * height}")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        fpsFrames += 1
        fpsTime += delta
        updateAnimations(delta)
        updatePhase(delta)
        if (frame == 10 || frame == 60 || frame == 120) {
            println("[kanama][ios][kn] match3 smoke process frame=$frame tiles=${width * height}")
        }
        if (fpsTime >= 2.0) {
            val fps = fpsFrames / fpsTime
            println("[kanama][ios][kn] match3 smoke fps=${fps.toInt()} moves=$moveCount")
            fpsTime = 0.0
            fpsFrames = 0
        }
    }

    @OnInput
    fun input(event: InputEvent) {
        val mouseButton = InputEventMouseButton.from(event) ?: return
        if (mouseButton.getButtonIndex() != MouseButton.LEFT) {
            return
        }
        val position = self.getLocalMousePosition()
        if (mouseButton.isPressed()) {
            touchStart(encodePosition(position))
        } else if (mouseButton.isReleased()) {
            touchEnd(encodePosition(position))
            println("[kanama][ios][kn] match3 smoke input release pos=$position")
        }
    }

    @GodotName("kanama_touch_start")
    fun touchStart(encodedPosition: Double) {
        if (busy || textures.isEmpty()) {
            return
        }
        val position = decodePosition(encodedPosition)
        val gridPosition = screenToGrid(position) ?: return
        clearSelection()
        selectedColumn = gridPosition.first
        selectedRow = gridPosition.second
        touchStartX = position.x
        touchStartY = position.y
        grid[selectedColumn][selectedRow]?.let { animateScale(it, tileScale * 1.12, tileScale * 1.12, 0.08) }
    }

    @GodotName("kanama_touch_end")
    fun touchEnd(encodedPosition: Double) {
        if (busy || selectedColumn < 0 || selectedRow < 0) {
            clearSelection()
            return
        }
        val position = decodePosition(encodedPosition)
        val selectedCenter = gridToScreen(selectedColumn, selectedRow)
        val dx = position.x - selectedCenter.x
        val dy = position.y - selectedCenter.y
        if (abs(dx) < spacing * 0.45 && abs(dy) < spacing * 0.45) {
            clearSelection()
            return
        }

        var targetColumn = selectedColumn
        var targetRow = selectedRow
        if (abs(dx) > abs(dy)) {
            targetColumn += if (dx > 0.0) 1 else -1
        } else {
            targetRow += if (dy > 0.0) 1 else -1
        }

        val sourceColumn = selectedColumn
        val sourceRow = selectedRow
        clearSelection()
        if (!isWithinGrid(targetColumn, targetRow)) {
            return
        }
        handleSwap(sourceColumn, sourceRow, targetColumn, targetRow)
    }

    private fun handleSwap(columnA: Int, rowA: Int, columnB: Int, rowB: Int) {
        if (busy) {
            return
        }
        busy = true
        removedThisMove = 0
        cascadesThisMove = 0
        pendingSwap = PendingSwap(columnA, rowA, columnB, rowB)
        swapTiles(columnA, rowA, columnB, rowB)
        phase = Phase.CHECK_AFTER_SWAP
        phaseTimer = moveDuration
    }

    private fun spawnAt(column: Int, row: Int, fromAbove: Boolean = false) {
        val sprite = Sprite2D.create()
        val type = chooseType(column, row)
        sprite.setTexture(textures[type])
        sprite.scale = Vector2(tileScale, tileScale)
        self.addChild(sprite)
        val tile = Tile(sprite, type, column, row)
        tile.scaleX = tileScale
        tile.scaleY = tileScale
        grid[column][row] = tile
        allTiles += tile
        val target = gridToScreen(column, row)
        if (fromAbove) {
            sprite.position = Vector2(target.x, target.y - spacing * 2.0)
            tile.displayX = target.x
            tile.displayY = target.y - spacing * 2.0
            beginMove(tile, column, row, settleDuration)
        } else {
            moveTile(tile, column, row, animate = false)
        }
    }

    private fun chooseType(column: Int, row: Int): Int {
        val candidates = (0 until textures.size).toMutableList()
        val left = if (column >= 2) grid[column - 1][row]?.type else null
        if (left != null && grid[column - 2][row]?.type == left) {
            candidates.remove(left)
        }
        val up = if (row >= 2) grid[column][row - 1]?.type else null
        if (up != null && grid[column][row - 2]?.type == up) {
            candidates.remove(up)
        }
        return candidates.randomOrNull() ?: 0
    }

    private fun swapTiles(columnA: Int, rowA: Int, columnB: Int, rowB: Int) {
        val tileA = grid[columnA][rowA] ?: return
        val tileB = grid[columnB][rowB] ?: return
        grid[columnA][rowA] = tileB
        grid[columnB][rowB] = tileA
        moveTile(tileA, columnB, rowB, animate = true)
        moveTile(tileB, columnA, rowA, animate = true)
    }

    private fun moveTile(tile: Tile, column: Int, row: Int, animate: Boolean) {
        tile.column = column
        tile.row = row
        if (animate) {
            beginMove(tile, column, row, moveDuration)
        } else {
            val position = gridToScreen(column, row)
            tile.displayX = position.x
            tile.displayY = position.y
            tile.scaleX = tileScale
            tile.scaleY = tileScale
            tile.sprite.position = position
            tile.sprite.scale = Vector2(tileScale, tileScale)
        }
    }

    private fun beginMove(tile: Tile, column: Int, row: Int, duration: Double) {
        val target = gridToScreen(column, row)
        tile.moveStartX = tile.displayX
        tile.moveStartY = tile.displayY
        tile.moveTargetX = target.x
        tile.moveTargetY = target.y
        tile.moveElapsed = 0.0
        tile.moveDuration = duration
        tile.moving = true
        tile.scaleStartX = tileScale * 1.14
        tile.scaleStartY = tileScale * 0.86
        tile.scaleTargetX = tileScale
        tile.scaleTargetY = tileScale
        tile.scaleElapsed = 0.0
        tile.scaleDuration = duration
        tile.scaling = true
        tile.scaleX = tile.scaleStartX
        tile.scaleY = tile.scaleStartY
        tile.sprite.scale = Vector2(tileScale * 1.14, tileScale * 0.86)
    }

    private fun findMatches(): Set<Tile> {
        val matches = linkedSetOf<Tile>()
        for (row in 0 until height) {
            for (column in 0 until width - 2) {
                val a = grid[column][row]
                val b = grid[column + 1][row]
                val c = grid[column + 2][row]
                if (a != null && b != null && c != null && a.type == b.type && a.type == c.type) {
                    matches += a
                    matches += b
                    matches += c
                }
            }
        }
        for (column in 0 until width) {
            for (row in 0 until height - 2) {
                val a = grid[column][row]
                val b = grid[column][row + 1]
                val c = grid[column][row + 2]
                if (a != null && b != null && c != null && a.type == b.type && a.type == c.type) {
                    matches += a
                    matches += b
                    matches += c
                }
            }
        }
        return matches
    }

    private fun clearMatches(matches: Set<Tile>) {
        for (tile in matches) {
            if (grid[tile.column][tile.row] === tile) {
                grid[tile.column][tile.row] = null
            }
            tile.removeWhenScaleDone = true
            animateScale(tile, 0.0, 0.0, clearDuration)
        }
    }

    private fun collapseColumns() {
        for (column in 0 until width) {
            var writeRow = height - 1
            for (readRow in height - 1 downTo 0) {
                val tile = grid[column][readRow] ?: continue
                if (writeRow != readRow) {
                    grid[column][writeRow] = tile
                    grid[column][readRow] = null
                    moveTile(tile, column, writeRow, animate = true)
                }
                writeRow -= 1
            }
            for (row in writeRow downTo 0) {
                grid[column][row] = null
            }
        }
    }

    private fun refillBoard() {
        for (column in 0 until width) {
            for (row in 0 until height) {
                if (grid[column][row] == null) {
                    spawnAt(column, row, fromAbove = true)
                }
            }
        }
    }

    private fun clearSelection() {
        if (isWithinGrid(selectedColumn, selectedRow)) {
            grid[selectedColumn][selectedRow]?.let { animateScale(it, tileScale, tileScale, 0.08) }
        }
        selectedColumn = -1
        selectedRow = -1
    }

    private fun updatePhase(delta: Double) {
        if (phase == Phase.IDLE) {
            return
        }
        phaseTimer = max(0.0, phaseTimer - delta)
        if (phaseTimer > 0.0 || hasActiveAnimations()) {
            return
        }
        when (phase) {
            Phase.CHECK_AFTER_SWAP -> {
                val matches = findMatches()
                if (matches.isEmpty()) {
                    val swap = pendingSwap
                    if (swap != null) {
                        swapTiles(swap.columnA, swap.rowA, swap.columnB, swap.rowB)
                    }
                    phase = Phase.REJECT_SWAP_BACK
                    phaseTimer = moveDuration
                    println("[kanama][ios][kn] match3 smoke rejected swap")
                } else {
                    startClear(matches)
                }
            }
            Phase.REJECT_SWAP_BACK -> {
                pendingSwap = null
                busy = false
                phase = Phase.IDLE
            }
            Phase.AFTER_CLEAR -> {
                collapseColumns()
                refillBoard()
                phase = Phase.AFTER_COLLAPSE_REFILL
                phaseTimer = settleDuration
            }
            Phase.AFTER_COLLAPSE_REFILL -> {
                val matches = findMatches()
                if (matches.isEmpty()) {
                    moveCount += 1
                    busy = false
                    pendingSwap = null
                    phase = Phase.IDLE
                    println("[kanama][ios][kn] match3 smoke swap ok moves=$moveCount removed=$removedThisMove cascades=$cascadesThisMove")
                } else {
                    startClear(matches)
                }
            }
            Phase.IDLE -> Unit
        }
    }

    private fun startClear(matches: Set<Tile>) {
        cascadesThisMove += 1
        removedThisMove += matches.size
        clearMatches(matches)
        phase = Phase.AFTER_CLEAR
        phaseTimer = clearDuration
    }

    private fun updateAnimations(delta: Double) {
        val iterator = allTiles.iterator()
        while (iterator.hasNext()) {
            val tile = iterator.next()
            if (tile.moving) {
                tile.moveElapsed += delta
                val t = (tile.moveElapsed / tile.moveDuration).coerceIn(0.0, 1.0)
                val eased = easeOutBack(t)
                tile.displayX = lerp(tile.moveStartX, tile.moveTargetX, eased)
                tile.displayY = lerp(tile.moveStartY, tile.moveTargetY, eased)
                tile.sprite.position = Vector2(tile.displayX, tile.displayY)
                if (t >= 1.0) {
                    tile.moving = false
                    tile.displayX = tile.moveTargetX
                    tile.displayY = tile.moveTargetY
                    tile.sprite.position = Vector2(tile.displayX, tile.displayY)
                }
            }
            if (tile.scaling) {
                tile.scaleElapsed += delta
                val t = (tile.scaleElapsed / tile.scaleDuration).coerceIn(0.0, 1.0)
                val eased = easeOutBack(t)
                tile.scaleX = lerp(tile.scaleStartX, tile.scaleTargetX, eased)
                tile.scaleY = lerp(tile.scaleStartY, tile.scaleTargetY, eased)
                tile.sprite.scale = Vector2(tile.scaleX, tile.scaleY)
                if (t >= 1.0) {
                    tile.scaling = false
                    tile.scaleX = tile.scaleTargetX
                    tile.scaleY = tile.scaleTargetY
                    tile.sprite.scale = Vector2(tile.scaleX, tile.scaleY)
                }
            }
            if (tile.removeWhenScaleDone && !tile.scaling) {
                tile.sprite.queueFree()
                iterator.remove()
            }
        }
    }

    private fun animateScale(tile: Tile, targetX: Double, targetY: Double, duration: Double) {
        tile.scaleStartX = tile.scaleX
        tile.scaleStartY = tile.scaleY
        tile.scaleTargetX = targetX
        tile.scaleTargetY = targetY
        tile.scaleElapsed = 0.0
        tile.scaleDuration = duration
        tile.scaling = true
    }

    private fun hasActiveAnimations(): Boolean {
        for (tile in allTiles) {
            if (tile.moving || tile.scaling) {
                return true
            }
        }
        return false
    }

    private fun lerp(from: Double, to: Double, t: Double): Double =
        from + (to - from) * t

    private fun easeOutBack(t: Double): Double {
        val c1 = 1.70158
        val c3 = c1 + 1.0
        val p = t - 1.0
        return 1.0 + c3 * p * p * p + c1 * p * p
    }

    private fun decodePosition(encoded: Double): Vector2 {
        val raw = encoded.toLong()
        return Vector2((raw / 10000L).toDouble(), (raw % 10000L).toDouble())
    }

    private fun encodePosition(position: Vector2): Double =
        (position.x.toLong() * 10000L + position.y.toLong()).toDouble()

    private fun screenToGrid(position: Vector2): Pair<Int, Int>? {
        val left = startX - spacing / 2.0
        val top = startY - spacing / 2.0
        val column = floor((position.x - left) / spacing).toInt()
        val row = floor((position.y - top) / spacing).toInt()
        return if (isWithinGrid(column, row)) column to row else null
    }

    private fun gridToScreen(column: Int, row: Int): Vector2 =
        Vector2(startX + column * spacing, startY + row * spacing)

    private fun isWithinGrid(column: Int, row: Int): Boolean =
        column >= 0 && column < width && row >= 0 && row < height

    private class Tile(
        val sprite: Sprite2D,
        val type: Int,
        var column: Int,
        var row: Int,
    ) {
        var displayX = 0.0
        var displayY = 0.0
        var scaleX = 0.0
        var scaleY = 0.0
        var moving = false
        var moveStartX = 0.0
        var moveStartY = 0.0
        var moveTargetX = 0.0
        var moveTargetY = 0.0
        var moveElapsed = 0.0
        var moveDuration = 0.0
        var scaling = false
        var scaleStartX = 0.0
        var scaleStartY = 0.0
        var scaleTargetX = 0.0
        var scaleTargetY = 0.0
        var scaleElapsed = 0.0
        var scaleDuration = 0.0
        var removeWhenScaleDone = false
    }

    private data class PendingSwap(
        val columnA: Int,
        val rowA: Int,
        val columnB: Int,
        val rowB: Int,
    )

    private enum class Phase {
        IDLE,
        CHECK_AFTER_SWAP,
        REJECT_SWAP_BACK,
        AFTER_CLEAR,
        AFTER_COLLAPSE_REFILL,
    }
}
EOF
  cat >"$project_dir/scripts/touch_probe.gd" <<'EOF'
extends Control

var fps_frames := 0
var fps_start_msec := 0
var last_fps := 0
@onready var status: Label = $TouchStatus

func _ready() -> void:
    mouse_filter = Control.MOUSE_FILTER_PASS
    fps_start_msec = Time.get_ticks_msec()
    set_process(true)
    _update_status()

func _process(_delta: float) -> void:
    fps_frames += 1
    var now := Time.get_ticks_msec()
    var elapsed := now - fps_start_msec
    if elapsed >= 2000:
        last_fps = int(round(float(fps_frames) * 1000.0 / float(elapsed)))
        fps_frames = 0
        fps_start_msec = now
        _update_status()

func _update_status() -> void:
    status.text = "Kanama input  FPS %d" % last_fps
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=4 format=3]

[ext_resource type="Script" path="res://kotlin-src/Match3IosSmoke.kt" id="1_match3"]
[ext_resource type="Texture2D" path="res://sprites/backgrounds/background.png" id="2_bg"]
[ext_resource type="Script" path="res://scripts/touch_probe.gd" id="3_touch"]

[node name="Main" type="Control"]
layout_mode = 3
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
script = ExtResource("1_match3")

[node name="Background" type="TextureRect" parent="."]
layout_mode = 1
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
mouse_filter = 2
texture = ExtResource("2_bg")
expand_mode = 1
stretch_mode = 6

[node name="TouchProbe" type="Control" parent="."]
layout_mode = 1
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
mouse_filter = 1
script = ExtResource("3_touch")

[node name="TouchStatus" type="Label" parent="TouchProbe"]
layout_mode = 1
anchors_preset = 3
anchor_left = 1.0
anchor_top = 1.0
anchor_right = 1.0
anchor_bottom = 1.0
offset_left = -260.0
offset_top = -72.0
offset_right = -32.0
offset_bottom = -32.0
theme_override_font_sizes/font_size = 22
text = "Swipe 0  FPS 0"
horizontal_alignment = 1
vertical_alignment = 1
EOF
elif [[ "$kanama_platformer3d_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS 3D platformer smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src" "$project_dir/models/Textures" "$project_dir/scripts"
  cp "$platformer_demo_dir/models/character.glb" "$project_dir/models/character.glb"
  cp "$platformer_demo_dir/models/platform.glb" "$project_dir/models/platform.glb"
  cp "$platformer_demo_dir/models/coin.glb" "$project_dir/models/coin.glb"
  cp "$platformer_demo_dir/models/Textures/colormap.png" "$project_dir/models/Textures/colormap.png"
  cat >"$project_dir/kotlin-src/Platformer3dIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iosplatformer

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node3D

@ScriptClass(attachTo = "Node3D")
class Platformer3dIosSmoke(godotObject: GodotHandle) : KanamaScript<Node3D>(godotObject, ::Node3D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] platformer3d smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] platformer3d smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/scripts/mobile_controls.gd" <<'EOF'
extends CanvasLayer

var touch_count := 0

func _ready() -> void:
    visible = true
    for button in $TouchRoot.find_children("*", "Button", true, false):
        button.button_down.connect(_on_button_down.bind(button.name))
        button.button_up.connect(_on_button_up.bind(button.name))

func _on_button_down(button_name: String) -> void:
    touch_count += 1
    $TouchRoot/TouchStatus.text = "%s %d" % [button_name, touch_count]
    print("[kanama][ios][godot] platformer3d touch button_down name=%s count=%d" % [button_name, touch_count])

func _on_button_up(button_name: String) -> void:
    print("[kanama][ios][godot] platformer3d touch button_up name=%s count=%d" % [button_name, touch_count])
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=5 format=3]

[ext_resource type="Script" path="res://kotlin-src/Platformer3dIosSmoke.kt" id="1_actor"]
[ext_resource type="Script" path="res://scripts/mobile_controls.gd" id="2_mobile"]

[sub_resource type="BoxMesh" id="BoxMesh_platform"]
size = Vector3(4, 0.25, 4)

[sub_resource type="SphereMesh" id="SphereMesh_actor"]
radius = 0.35
height = 0.7

[node name="Main" type="Node3D"]

[node name="Platform" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1.0, 0, 0, 0, 1, 0, -0.15, 0)
mesh = SubResource("BoxMesh_platform")

[node name="Actor" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, -0.75, 0.45, 0)
script = ExtResource("1_actor")

[node name="ActorMesh" type="MeshInstance3D" parent="Actor"]
mesh = SubResource("SphereMesh_actor")

[node name="Camera3D" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2.4, 7.0)
current = true

[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.707107, -0.353553, 0.612372, 0, 0.866025, 0.5, -0.707107, -0.353553, 0.612372, 0, 4, 4)
light_energy = 1.8

[node name="MobileControls" type="CanvasLayer" parent="."]
layer = 10
script = ExtResource("2_mobile")

[node name="TouchRoot" type="Control" parent="MobileControls"]
layout_mode = 3
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
mouse_filter = 2

[node name="MoveButton" type="Button" parent="MobileControls/TouchRoot"]
layout_mode = 1
anchors_preset = 2
anchor_top = 1.0
anchor_bottom = 1.0
offset_left = 40.0
offset_top = -132.0
offset_right = 184.0
offset_bottom = -36.0
text = "Move"

[node name="JumpButton" type="Button" parent="MobileControls/TouchRoot"]
layout_mode = 1
anchors_preset = 3
anchor_left = 1.0
anchor_top = 1.0
anchor_right = 1.0
anchor_bottom = 1.0
offset_left = -184.0
offset_top = -132.0
offset_right = -40.0
offset_bottom = -36.0
text = "Jump"

[node name="TouchStatus" type="Label" parent="MobileControls/TouchRoot"]
layout_mode = 1
anchors_preset = 8
anchor_left = 0.5
anchor_top = 0.5
anchor_right = 0.5
anchor_bottom = 0.5
offset_left = -110.0
offset_top = 352.0
offset_right = 110.0
offset_bottom = 392.0
theme_override_font_sizes/font_size = 22
text = "Touch 0"
horizontal_alignment = 1
vertical_alignment = 1
EOF
elif [[ "$kanama_dodge_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Dodge smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src" "$project_dir/art"
  if [[ -f "$dodge_demo_dir/art/enemyFlyingAlt_1.png" ]]; then
    cp "$dodge_demo_dir/art/enemyFlyingAlt_1.png" "$project_dir/art/enemyFlyingAlt_1.png"
  fi
  cat >"$project_dir/kotlin-src/DodgeIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iosdodge

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node2D

@ScriptClass(attachTo = "Node2D")
class DodgeIosSmoke(godotObject: GodotHandle) : KanamaScript<Node2D>(godotObject, ::Node2D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] dodge smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] dodge smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="res://kotlin-src/DodgeIosSmoke.kt" id="1_actor"]

[node name="Main" type="Node2D"]

[node name="Actor" type="Node2D" parent="."]
position = Vector2(360, 640)
script = ExtResource("1_actor")

[node name="Camera2D" type="Camera2D" parent="."]
EOF
elif [[ "$kanama_squash_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Squash smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src"
  cat >"$project_dir/kotlin-src/SquashIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iossquash

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node3D

@ScriptClass(attachTo = "Node3D")
class SquashIosSmoke(godotObject: GodotHandle) : KanamaScript<Node3D>(godotObject, ::Node3D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] squash smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] squash smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=3 format=3]

[ext_resource type="Script" path="res://kotlin-src/SquashIosSmoke.kt" id="1_actor"]

[sub_resource type="SphereMesh" id="SphereMesh_actor"]
radius = 0.35
height = 0.7

[node name="Main" type="Node3D"]

[node name="Actor" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.45, 0)
script = ExtResource("1_actor")

[node name="ActorMesh" type="MeshInstance3D" parent="Actor"]
mesh = SubResource("SphereMesh_actor")

[node name="Camera3D" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2.4, 7.0)
current = true

[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.707107, -0.353553, 0.612372, 0, 0.866025, 0.5, -0.707107, -0.353553, 0.612372, 0, 4, 4)
light_energy = 1.8
EOF
elif [[ "$kanama_fps_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS FPS smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src"
  cat >"$project_dir/kotlin-src/FpsIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iosfps

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node3D

@ScriptClass(attachTo = "Node3D")
class FpsIosSmoke(godotObject: GodotHandle) : KanamaScript<Node3D>(godotObject, ::Node3D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] fps smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] fps smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=3 format=3]

[ext_resource type="Script" path="res://kotlin-src/FpsIosSmoke.kt" id="1_actor"]

[sub_resource type="SphereMesh" id="SphereMesh_actor"]
radius = 0.35
height = 0.7

[node name="Main" type="Node3D"]

[node name="Actor" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.45, 0)
script = ExtResource("1_actor")

[node name="ActorMesh" type="MeshInstance3D" parent="Actor"]
mesh = SubResource("SphereMesh_actor")

[node name="Camera3D" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2.4, 7.0)
current = true

[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.707107, -0.353553, 0.612372, 0, 0.866025, 0.5, -0.707107, -0.353553, 0.612372, 0, 4, 4)
light_energy = 1.8
EOF
elif [[ "$kanama_racing_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Racing smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src"
  cat >"$project_dir/kotlin-src/RacingIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iosracing

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node3D

@ScriptClass(attachTo = "Node3D")
class RacingIosSmoke(godotObject: GodotHandle) : KanamaScript<Node3D>(godotObject, ::Node3D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] racing smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] racing smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=3 format=3]

[ext_resource type="Script" path="res://kotlin-src/RacingIosSmoke.kt" id="1_actor"]

[sub_resource type="SphereMesh" id="SphereMesh_actor"]
radius = 0.35
height = 0.7

[node name="Main" type="Node3D"]

[node name="Actor" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.45, 0)
script = ExtResource("1_actor")

[node name="ActorMesh" type="MeshInstance3D" parent="Actor"]
mesh = SubResource("SphereMesh_actor")

[node name="Camera3D" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2.4, 7.0)
current = true

[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.707107, -0.353553, 0.612372, 0, 0.866025, 0.5, -0.707107, -0.353553, 0.612372, 0, 4, 4)
light_energy = 1.8
EOF
elif [[ "$kanama_character_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Character-controller smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src"
  cat >"$project_dir/kotlin-src/CharacterIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.ioscharacter

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node3D

@ScriptClass(attachTo = "Node3D")
class CharacterIosSmoke(godotObject: GodotHandle) : KanamaScript<Node3D>(godotObject, ::Node3D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] character smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] character smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=3 format=3]

[ext_resource type="Script" path="res://kotlin-src/CharacterIosSmoke.kt" id="1_actor"]

[sub_resource type="SphereMesh" id="SphereMesh_actor"]
radius = 0.35
height = 0.7

[node name="Main" type="Node3D"]

[node name="Actor" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.45, 0)
script = ExtResource("1_actor")

[node name="ActorMesh" type="MeshInstance3D" parent="Actor"]
mesh = SubResource("SphereMesh_actor")

[node name="Camera3D" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2.4, 7.0)
current = true

[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.707107, -0.353553, 0.612372, 0, 0.866025, 0.5, -0.707107, -0.353553, 0.612372, 0, 4, 4)
light_energy = 1.8
EOF
elif [[ "$kanama_thirdperson_probe" -eq 1 ]]; then
  status_text="Running Kanama iOS Third-person-controller smoke"
  launch_sleep=10
  custom_scene_written=1
  mkdir -p "$project_dir/kotlin-src"
  cat >"$project_dir/kotlin-src/ThirdpersonIosSmoke.kt" <<'EOF'
package net.multigesture.kanama.iosthirdperson

import net.multigesture.kanama.annotations.OnProcess
import net.multigesture.kanama.annotations.OnReady
import net.multigesture.kanama.annotations.ScriptClass
import net.multigesture.kanama.api.GodotHandle
import net.multigesture.kanama.api.KanamaScript
import net.multigesture.kanama.api.Node3D

@ScriptClass(attachTo = "Node3D")
class ThirdpersonIosSmoke(godotObject: GodotHandle) : KanamaScript<Node3D>(godotObject, ::Node3D) {
    private var frame = 0

    @OnReady
    fun ready() {
        println("[kanama][ios][kn] thirdperson smoke ready")
    }

    @OnProcess
    fun process(delta: Double) {
        frame += 1
        if (frame == 3) {
            println("[kanama][ios][kn] thirdperson smoke process frame=3 delta=$delta")
        }
    }
}
EOF
  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=3 format=3]

[ext_resource type="Script" path="res://kotlin-src/ThirdpersonIosSmoke.kt" id="1_actor"]

[sub_resource type="SphereMesh" id="SphereMesh_actor"]
radius = 0.35
height = 0.7

[node name="Main" type="Node3D"]

[node name="Actor" type="Node3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.45, 0)
script = ExtResource("1_actor")

[node name="ActorMesh" type="MeshInstance3D" parent="Actor"]
mesh = SubResource("SphereMesh_actor")

[node name="Camera3D" type="Camera3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2.4, 7.0)
current = true

[node name="Sun" type="DirectionalLight3D" parent="."]
transform = Transform3D(0.707107, -0.353553, 0.612372, 0, 0.866025, 0.5, -0.707107, -0.353553, 0.612372, 0, 4, 4)
light_energy = 1.8
EOF
fi

if [[ "$custom_scene_written" -eq 0 ]]; then
  cat >"$project_dir/main.tscn" <<EOF
$scene_header

$script_resource_line
$probe_extra_resources

[node name="Main" type="Control"]
layout_mode = 3
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
$probe_mouse_ignore_line
$main_script_line

[node name="Background" type="ColorRect" parent="."]
layout_mode = 1
anchors_preset = 15
anchor_right = 1.0
anchor_bottom = 1.0
$probe_mouse_ignore_line
color = Color(0.0823529, 0.137255, 0.203922, 1)

[node name="Accent" type="ColorRect" parent="."]
layout_mode = 1
anchors_preset = 10
anchor_right = 1.0
offset_bottom = 160.0
$probe_mouse_ignore_line
color = Color(0.0196078, 0.658824, 0.619608, 1)

[node name="Status" type="$status_node_type" parent="."$status_node_groups]
layout_mode = 1
anchors_preset = 8
anchor_left = 0.5
anchor_top = 0.5
anchor_right = 0.5
anchor_bottom = 0.5
offset_left = -260.0
offset_top = -80.0
offset_right = 260.0
offset_bottom = 80.0
theme_override_font_sizes/font_size = 34
text = "$status_text"
horizontal_alignment = 1
vertical_alignment = 1
$probe_mouse_ignore_line
$status_script_line
$status_extra_props

$probe_extra_nodes
EOF
fi
fi

ensure_project_setting application run/max_fps 60
ensure_project_setting application run/low_processor_mode false
ensure_project_setting application run/low_processor_mode_sleep_usec 0

if [[ -n "$godot_project_baseline_dir" || "$godot_fps_probe" -eq 1 || "$kanama_match3_probe" -eq 1 || "$kanama_platformer3d_probe" -eq 1 || "$kanama_dodge_probe" -eq 1 || "$kanama_squash_probe" -eq 1 || "$kanama_fps_probe" -eq 1 || "$kanama_racing_probe" -eq 1 || "$kanama_character_probe" -eq 1 || "$kanama_thirdperson_probe" -eq 1 ]]; then
  if ! grep -Eq '^\[display\]' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'

[display]
EOF
  fi
  if ! grep -Eq '^window/size/viewport_width=' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'
window/size/viewport_width=720
EOF
  fi
  if ! grep -Eq '^window/size/viewport_height=' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'
window/size/viewport_height=1280
EOF
  fi
  if ! grep -Eq '^window/stretch/mode=' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'
window/stretch/mode="canvas_items"
EOF
  fi
  if ! grep -Eq '^window/stretch/aspect=' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'
window/stretch/aspect="expand"
EOF
  fi
  if ! grep -Eq '^window/handheld/orientation=' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'
window/handheld/orientation=1
EOF
  fi
  if ! grep -Eq '^window/vsync/vsync_mode=' "$project_dir/project.godot"; then
    cat >>"$project_dir/project.godot" <<'EOF'
window/vsync/vsync_mode=1
EOF
  fi
fi

if ! grep -Eq '^\[rendering\]' "$project_dir/project.godot"; then
  cat >>"$project_dir/project.godot" <<'EOF'

[rendering]
EOF
fi
if ! grep -Eq '^textures/vram_compression/import_etc2_astc=' "$project_dir/project.godot"; then
  cat >>"$project_dir/project.godot" <<'EOF'
textures/vram_compression/import_etc2_astc=true
EOF
fi

if [[ -z "$godot_project_baseline_dir" ]]; then
  install_ios_addon_args=(
    installIosAddon
    "-PkanamaIosProjectDir=$project_dir"
    "-PkanamaXcodeDeveloperDir=$xcode_developer_dir"
    # Task 138 item 24: the runtime self-tests are compiled only into a build that asks for them
    # (users' builds carry none); the verdict below requires their summaries on every launch.
    "-PkanamaIosSelfTest=true"
  )
  if [[ "$physical_device" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosXcframeworkMode=device")
  else
    install_ios_addon_args+=("-PkanamaIosXcframeworkMode=full")
  fi
  if [[ "$kanama_script_probe" -eq 1 ]]; then
    # The desktop scripts jar compiles the project root (kanama_ios_probe.kt, the probe's desktop class) so the
    # export-time editor binds it; the iOS runtime gets NO project scripts (an empty list, which the iOS build would
    # otherwise take from -PkanamaProjectScriptsDir), so on the phone the path stays bound to the built-in probe.
    install_ios_addon_args+=("-PkanamaProjectScriptsDir=$project_dir" "-PkanamaIosProjectScriptsDirs=")
  fi
  if [[ "$kanama_user_script_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
    # Also compile the probe into the DESKTOP scripts jar so the export-time editor knows its
    # @Export names — otherwise scene-stored values (e.g. view: NodePath) are dropped at
    # export and never reach the iOS runtime. Mirrors how a real dual-target script is registered.
    install_ios_addon_args+=("-PkanamaProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_bunnymark_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_match3_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_platformer3d_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_dodge_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_squash_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_fps_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_racing_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_character_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi
  if [[ "$kanama_thirdperson_probe" -eq 1 ]]; then
    install_ios_addon_args+=("-PkanamaIosProjectScriptsDir=$project_dir/kotlin-src")
  fi

  # Registering project scripts for iOS (KSP) but NOT for the desktop scripts jar used to mean the
  # export-time editor didn't know their @Export names, so scene-stored property values
  # (e.g. view: NodePath, Match3's tile_scene) were silently DROPPED from the packed scene and
  # never reached the iOS runtime (task 106; it cost ~3 device cycles once, then a release
  # blocker). Since task 106 `:project-scripts` falls back to -PkanamaIosProjectScriptsDir, so one
  # property registers both targets; the explicit desktop arg above stays as documentation.

  DEVELOPER_DIR="$xcode_developer_dir" "$ROOT_DIR/gradlew" "${install_ios_addon_args[@]}"
fi

cat >"$project_dir/export_presets.cfg" <<EOF
[preset.0]

name="iOS"
platform="iOS"
runnable=false
advanced_options=false
dedicated_server=false
custom_features=""
export_filter="all_resources"
include_filter=""
exclude_filter=""
export_path="$export_dir/$app_name.ipa"
patches=PackedStringArray()
encryption_include_filters=""
encryption_exclude_filters=""
seed=0
encrypt_pck=false
encrypt_directory=false
script_export_mode=2

[preset.0.options]

custom_template/debug=""
custom_template/release=""
architectures/arm64=true
application/app_store_team_id="$development_team"
application/export_method_debug=1
application/code_sign_identity_debug=""
application/code_sign_identity_release=""
application/provisioning_profile_specifier_debug=""
application/provisioning_profile_specifier_release=""
application/export_method_release=0
application/targeted_device_family=2
application/bundle_identifier="$bundle_id"
application/signature=""
application/short_version="0.1"
application/version="1"
application/min_ios_version="15.0"
application/additional_plist_content=""
application/icon_interpolation=4
application/export_project_only=true
application/delete_old_export_files_unconditionally=true
modules/camera=false
entitlements/increased_memory_limit=false
entitlements/game_center=false
entitlements/push_notifications="Disabled"
entitlements/additional=""
capabilities/access_wifi=false
capabilities/performance_gaming_tier=false
capabilities/performance_a12=false
capabilities/additional=PackedStringArray()
shader_baker/enabled=false
user_data/accessible_from_files_app=false
user_data/accessible_from_itunes_sharing=false
privacy/camera_usage_description="Kanama iOS visual smoke does not use the camera."
privacy/microphone_usage_description="Kanama iOS visual smoke does not use the microphone."
privacy/photolibrary_usage_description="Kanama iOS visual smoke does not use the photo library."
privacy/file_timestamp_access_reasons=3
privacy/system_boot_time_access_reasons=1
privacy/disk_space_access_reasons=3
privacy/active_keyboard_access_reasons=0
privacy/user_defaults_access_reasons=0
privacy/tracking_enabled=false
privacy/tracking_domains=PackedStringArray()
EOF

icon_keys=(
  icons/icon_1024x1024
  icons/icon_1024x1024_dark
  icons/icon_1024x1024_tinted
  icons/settings_58x58
  icons/settings_58x58_dark
  icons/settings_58x58_tinted
  icons/settings_87x87
  icons/settings_87x87_dark
  icons/settings_87x87_tinted
  icons/notification_40x40
  icons/notification_40x40_dark
  icons/notification_40x40_tinted
  icons/notification_60x60
  icons/notification_60x60_dark
  icons/notification_60x60_tinted
  icons/notification_76x76
  icons/notification_76x76_dark
  icons/notification_76x76_tinted
  icons/notification_114x114
  icons/notification_114x114_dark
  icons/notification_114x114_tinted
  icons/spotlight_80x80
  icons/spotlight_80x80_dark
  icons/spotlight_80x80_tinted
  icons/spotlight_120x120
  icons/spotlight_120x120_dark
  icons/spotlight_120x120_tinted
  icons/iphone_120x120
  icons/iphone_120x120_dark
  icons/iphone_120x120_tinted
  icons/iphone_180x180
  icons/iphone_180x180_dark
  icons/iphone_180x180_tinted
  icons/ipad_167x167
  icons/ipad_167x167_dark
  icons/ipad_167x167_tinted
  icons/ipad_152x152
  icons/ipad_152x152_dark
  icons/ipad_152x152_tinted
  icons/ios_128x128
  icons/ios_128x128_dark
  icons/ios_128x128_tinted
  icons/ios_192x192
  icons/ios_192x192_dark
  icons/ios_192x192_tinted
  icons/ios_136x136
  icons/ios_136x136_dark
  icons/ios_136x136_tinted
  icons/app_store_1024x1024
  icons/app_store_1024x1024_dark
  icons/app_store_1024x1024_tinted
  icons/ipad_76x76
  icons/spotlight_40x40
)
for key in "${icon_keys[@]}"; do
  printf '%s="res://icon.png"\n' "$key" >>"$project_dir/export_presets.cfg"
done
cat >>"$project_dir/export_presets.cfg" <<'EOF'
storyboard/image_scale_mode=0
storyboard/custom_image@2x=""
storyboard/custom_image@3x=""
storyboard/use_custom_bg_color=false
storyboard/custom_bg_color=Color(0, 0, 0, 1)
EOF

export_log="$work_dir/ios_export.log"
export_status=0
"$godot_bin" --headless --path "$project_dir" --export-debug iOS "$export_dir/$app_name.ipa" 2>&1 | tee "$export_log" || export_status="${PIPESTATUS[0]}"
# The Kanama Tools export guard prints this line, and ends the export, when a .kt script the export
# uses does not bind in the export-time editor (desktop addon missing, or kanama-scripts.jar stale).
if grep -q 'Kanama: Export stopped' "$export_log"; then
  echo "[ios_visual_smoke] the Kanama export guard stopped the export: the export-time editor cannot bind the project's .kt scripts (see the 'Kanama: Export stopped' message above); log: $export_log" >&2
  exit 1
fi
if [[ "$export_status" -ne 0 ]]; then
  echo "[ios_visual_smoke] Godot export failed (exit $export_status); log: $export_log" >&2
  exit 1
fi

# Task 112: the export instantiates and re-packs every scene when it converts text resources to
# binary and keeps only the properties the script instance reports; a project whose desktop
# kanama-scripts.jar does not match its .kt scripts loses every scene-stored @Export value
# silently (task 106). Compare each converted scene with its source before building the app.
# The check quits on its first frame, so Godot's exit-time leak report is the project's own shutdown:
# a leak there (an autoload's playing stream, a Resource a script holds) fails the run too.
scene_check_log="$work_dir/ios_scene_check.log"
scene_check_status=0
"$godot_bin" --headless --path "$project_dir" --script "$ROOT_DIR/scripts/check_exported_scene_properties.gd" -- --require-converted >"$scene_check_log" 2>&1 || scene_check_status=$?
cat "$scene_check_log"
if [[ "$scene_check_status" -ne 0 ]]; then
  echo "[ios_visual_smoke] exported scenes lost script properties (see [check_exported_scenes] lines above)" >&2
  exit 1
fi
if grep -qE 'leaked at exit|still in use at exit' "$scene_check_log"; then
  echo "[ios_visual_smoke] the exported-scene check leaked at exit (above; rerun it with --verbose to name the instances): $scene_check_log" >&2
  exit 1
fi

engine_simulator_lib="$export_dir/$app_name.xcframework/ios-arm64_x86_64-simulator/libgodot.a"
if [[ "$physical_device" -eq 0 && -n "$godot_simulator_lib" ]]; then
  echo "[ios_visual_smoke] patching simulator libgodot.a: $godot_simulator_lib"
  cp "$godot_simulator_lib" "$engine_simulator_lib"
fi

if [[ "$physical_device" -eq 0 ]]; then
  engine_archs="$(DEVELOPER_DIR="$xcode_developer_dir" xcrun lipo -archs "$engine_simulator_lib")"
  echo "[ios_visual_smoke] exported simulator libgodot.a archs: $engine_archs"
  if ! grep -Eq '(^|[[:space:]])arm64($|[[:space:]])' <<<"$engine_archs"; then
    echo "[ios_visual_smoke] exported simulator libgodot.a is missing arm64" >&2
    echo "[ios_visual_smoke] pass --godot-simulator-lib with an arm64 simulator Godot library" >&2
    exit 1
  fi
fi

if [[ "$physical_device" -eq 1 ]]; then
  physical_destination="id=$device_udid"
  if [[ "$build_only" -eq 1 ]]; then
    physical_destination="generic/platform=iOS"
  fi
  xcodebuild_args=(
    -project "$export_dir/$app_name.xcodeproj"
    -scheme "$app_name"
    -configuration Debug
    -sdk iphoneos
    -destination "$physical_destination"
    -derivedDataPath "$derived_dir"
    CODE_SIGNING_ALLOWED=YES
    CODE_SIGN_STYLE=Automatic
  )
  if [[ -n "$development_team" ]]; then
    xcodebuild_args+=(DEVELOPMENT_TEAM="$development_team")
  fi
  if [[ "$allow_provisioning_updates" -eq 1 ]]; then
    xcodebuild_args=(-allowProvisioningUpdates "${xcodebuild_args[@]}")
  fi
  DEVELOPER_DIR="$xcode_developer_dir" xcodebuild "${xcodebuild_args[@]}" build

  app_path="$derived_dir/Build/Products/Debug-iphoneos/$app_name.app"
  if [[ "$build_only" -eq 1 ]]; then
    echo "[ios_visual_smoke] build-only app: $app_path"
    echo "[ios_visual_smoke] PASS"
    exit 0
  fi
  assert_built_bundle_id "$app_path" "$bundle_id" || exit 1
  DEVELOPER_DIR="$xcode_developer_dir" xcrun devicectl device install app \
    --device "$device_udid" \
    "$app_path"
  # `--console` streams the device's stdout/stderr to the host (verified with devicectl on
  # iPhone 15 Pro), but blocks until the app exits — and the smoke scenes do not self-quit. Run
  # it in the background and stop capturing after `launch_sleep`, mirroring the simulator branch
  # rather than depending on `timeout` (absent on a clean macOS host). The app is left running on
  # the device; the loader / script-error / probe assertions below decide pass/fail from the
  # captured log, so a launch that never streamed a `[kanama][ios]` line fails at the loader
  # check, not here.
  DEVELOPER_DIR="$xcode_developer_dir" xcrun devicectl device process launch \
    --device "$device_udid" \
    --terminate-existing \
    --console \
    "$bundle_id" \
    >"$stdout_log" \
    2>"$stderr_log" &
  launch_pid="$!"
  printf '%s\n' "$launch_pid" >"$launch_pid_file"
  # The fixed `launch_sleep` window was tuned on an iPhone 15 Pro; an iPhone 12 (task 100 device
  # run, 2026-09-10) had only reached `initialize: level=1` when it closed, so every scene-init
  # assertion below failed on a healthy app. Wait for the scene-init self-test summary to stream
  # (it prints on every debug build, before the probe lines), bounded by
  # KANAMA_IOS_LAUNCH_TIMEOUT (default 120 s), then keep capturing for `launch_sleep` more so the
  # probe lines that follow it land. A device that never reaches scene-init still fails the loader
  # / ready assertions below, just later.
  # A refused launch (untrusted developer, locked phone) fails here at once with what to do on the phone.
  launch_timeout="${KANAMA_IOS_LAUNCH_TIMEOUT:-120}"
  launch_wait_status=0
  wait_for_device_launch "$launch_pid" "$launch_timeout" "$stderr_log" "$stdout_log" || launch_wait_status=$?
  if [[ "$launch_wait_status" -eq 3 ]]; then
    # justified: stopping our own console stream; devicectl has usually exited already after a refusal.
    kill "$launch_pid" >/dev/null 2>&1 || true
    # justified: reaping our own console stream; the refusal printed above is the verdict.
    wait "$launch_pid" >/dev/null 2>&1 || true
    echo "[ios_visual_smoke] launch output: $stderr_log" >&2
    exit 1
  fi
  # A timeout or an ended stream is not itself the verdict: the loader/self-test assertions after the window decide.
  post_wait=$((launch_sleep + 5))
  case "$launch_wait_status" in
    0) echo "[ios_visual_smoke] scene-init reached after ${waited}s (timeout ${launch_timeout}s); capturing ${post_wait}s more" ;;
    2) echo "[ios_visual_smoke] the console stream ended after ${waited}s before scene-init (the app exited or never started)" >&2 ;;
    *) echo "[ios_visual_smoke] no scene-init line within ${launch_timeout}s; capturing ${post_wait}s more" >&2 ;;
  esac
  if [[ "$launch_wait_status" -ne 2 ]]; then
    sleep "$post_wait"
  fi
  # justified: stopping our own console stream after the capture window; it may already have exited.
  kill "$launch_pid" >/dev/null 2>&1 || true
  # justified: stopping our own console stream after the capture window; it may already have exited.
  wait "$launch_pid" >/dev/null 2>&1 || true
  launch_pid=""
else
  DEVELOPER_DIR="$xcode_developer_dir" xcodebuild \
    -project "$export_dir/$app_name.xcodeproj" \
    -scheme "$app_name" \
    -configuration Debug \
    -sdk iphonesimulator \
    -destination "id=$device_udid" \
    -derivedDataPath "$derived_dir" \
    CODE_SIGNING_ALLOWED=NO \
    build

  app_path="$derived_dir/Build/Products/Debug-iphonesimulator/$app_name.app"
  if [[ "$build_only" -eq 1 ]]; then
    echo "[ios_visual_smoke] build-only app: $app_path"
    echo "[ios_visual_smoke] PASS"
    exit 0
  fi
  assert_built_bundle_id "$app_path" "$bundle_id" || exit 1
  DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl install "$device_udid" "$app_path"

  if [[ -n "$godot_project_baseline_dir" ]]; then
    DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl launch \
      --terminate-running-process \
      "$device_udid" \
      "$bundle_id" \
      >"$stdout_log" \
      2>"$stderr_log"
    launch_pid=""
    : >"$launch_pid_file"
  else
    DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl launch \
      --terminate-running-process \
      --console \
      "$device_udid" \
      "$bundle_id" \
      >"$stdout_log" \
      2>"$stderr_log" &
    launch_pid="$!"
    printf '%s\n' "$launch_pid" >"$launch_pid_file"
  fi

  # Log-driven, like the physical branch: wait for the line the mode's assertion below needs (bounded by
  # KANAMA_IOS_LAUNCH_TIMEOUT, default 60 s), then keep `launch_sleep` for the rest of the lines and the screenshot.
  # Modes without a single expected line keep the fixed window.
  sim_ready_pattern=""
  if [[ "$kanama_probe" -eq 1 ]]; then
    sim_ready_pattern='updated grouped probe label'
  elif [[ "$kanama_script_probe" -eq 1 ]]; then
    sim_ready_pattern="$script_probe_ready_pattern"
  fi
  if [[ -n "$sim_ready_pattern" && -n "$launch_pid" ]]; then
    sim_launch_timeout="${KANAMA_IOS_LAUNCH_TIMEOUT:-60}"
    if wait_for_log_line "$sim_ready_pattern" "$sim_launch_timeout"; then
      echo "[ios_visual_smoke] expected log line /$sim_ready_pattern/ seen after ${waited}s"
    else
      echo "[ios_visual_smoke] expected log line /$sim_ready_pattern/ not seen within ${sim_launch_timeout}s" >&2
    fi
  fi
  sleep "$launch_sleep"
  DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl io "$device_udid" screenshot "$screenshot_path"

  if [[ -n "$launch_pid" ]]; then
    # justified: stopping our own console stream after the capture window; it may already have exited.
    kill "$launch_pid" >/dev/null 2>&1 || true
    # justified: stopping our own console stream after the capture window; it may already have exited.
    wait "$launch_pid" >/dev/null 2>&1 || true
  fi
fi

if [[ "$physical_device" -eq 1 ]]; then
  echo "[ios_visual_smoke] physical app launched; screenshot capture is not automated"
fi

if [[ -n "$godot_project_baseline_dir" ]]; then
  echo "[ios_visual_smoke] Godot-only baseline; no Kanama loader log expected"
elif [[ -f "$stderr_log" ]] && grep -Eq '\[kanama\]\[ios\]' "$stderr_log"; then
  echo "[ios_visual_smoke] Kanama iOS loader log detected in stderr"
elif [[ -f "$stdout_log" ]] && grep -Eq '\[kanama\]\[ios\]' "$stdout_log"; then
  echo "[ios_visual_smoke] Kanama iOS loader log detected in stdout"
elif [[ "$physical_device" -eq 1 ]]; then
  # On hardware a missing loader line means the addon did not run (bad install / signing /
  # bootstrap) — the whole reason to run on a device. Fail rather than report OK on build+install.
  echo "[ios_visual_smoke] no Kanama iOS loader log captured on device — the addon did not run" >&2
  exit 1
else
  echo "[ios_visual_smoke] warning: no Kanama iOS loader log captured from simctl stdout/stderr" >&2
fi

# The user-script probe refuses four wrong-typed values on purpose (task 138 item 27, checked below): those four
# script errors are expected, any other is not.
if grep -Eh 'SCRIPT ERROR|Parse Error|Failed to load script' "$stderr_log" "$stdout_log" \
  | grep -Ev "SCRIPT ERROR: .*Expected Quaternion for property 'probe_rot' but the Variant holds (Vector2|int)$" \
  | grep -Ev "SCRIPT ERROR: .*Expected Vector3 for property 'probe_vec3' but the Variant holds (Vector2|null \(Nil\))$" \
  | grep -E . >/dev/null; then
  echo "[ios_visual_smoke] script error detected in launch logs" >&2
  exit 1
fi

# Task 118: the runtime self-tests' own verdict counts on EVERY Kanama launch, not only under
# --kanama-user-script-probe (where the stricter "both summaries present" check below lives): a FAIL line or a
# summary with a non-zero failed count fails whichever probe the run was started with (the demos' device runner
# once reported exit 0 over `OBJECTCALLS SELFTEST FAIL:` and `2 failed`). The optional parenthesised phase covers
# the frame-1 lines (`OBJECTCALLS SELFTEST (frame 1) FAIL:`, `... (frame 1): 24 passed, 1 failed`), which the
# phase-less patterns let through (task 129 A's first iPhone run printed PASS over one).
if [[ -z "$godot_project_baseline_dir" ]] && ! selftest_verdict "$stderr_log" "$stdout_log"; then
  exit 1
fi

if [[ "$physical_device" -eq 0 && -n "$godot_project_baseline_dir" ]]; then
  echo "[ios_visual_smoke] Godot-only baseline screenshot captured"
fi

if [[ "$kanama_probe" -eq 1 ]]; then
  if grep -Eq 'updated grouped probe label' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] grouped probe label update log detected"
  else
    echo "[ios_visual_smoke] grouped probe label update log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_script_probe" -eq 1 ]]; then
  if grep -Eq "$script_probe_ready_pattern" "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] built-in probe _ready log detected"
  else
    echo "[ios_visual_smoke] built-in probe _ready log missing: no /$script_probe_ready_pattern/ line" >&2
    exit 1
  fi
fi

if [[ "$kanama_user_script_probe" -eq 1 ]]; then
  if grep -Eq 'project script method call.*_ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] project script ready log detected"
  else
    echo "[ios_visual_smoke] project script ready log missing" >&2
    exit 1
  fi
  # Value-type @Export delivery: the scene stores view = NodePath("../Background"); the
  # probe logs the NodePath that arrived. Confirms scene-driven value-type set-property end to end.
  if grep -Eq 'value-type property view=\.\./Background' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] project script value-type NodePath property delivered"
  else
    echo "[ios_visual_smoke] project script value-type NodePath property missing" >&2
    exit 1
  fi
  # Task 106: the scene-stored PackedScene @Export survived the export's text->binary
  # re-pack and reached the script before _ready (Match3's tile_scene shape).
  if grep -Eq 'task106 resource property probe_scene delivered=true instantiated=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] project script Resource-typed (PackedScene) property delivered before _ready"
  else
    echo "[ios_visual_smoke] project script Resource-typed (PackedScene) property missing or null at _ready (task 106)" >&2
    exit 1
  fi
  if grep -Eq 'task39 property initial float=true int=true enum=true enumList=true' "$stderr_log" "$stdout_log" \
    && grep -Eq 'task39 property roundtrip float=true int=true enum=true enumList=true' "$stderr_log" "$stdout_log" \
    && grep -Eq 'task39 property engine get float=true int=true enum=true enumList=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] task 39 narrow/enum property conversions delivered and round-tripped"
  else
    echo "[ios_visual_smoke] task 39 property conversion probe failed" >&2
    exit 1
  fi
  # Task 138 item 27: a Vector2 and an int offered to a Quaternion @Export, and a Vector2 and a nil offered to a
  # Vector3 @Export, are refused by name, like desktop, and the value stays (the property then takes a Quaternion
  # again); a Basis for the Quaternion and a Vector2i for a Vector2 @Export are converted, as GDScript converts them.
  if grep -Eq "Expected Quaternion for property 'probe_rot' but the Variant holds Vector2" "$stderr_log" "$stdout_log" \
    && grep -Eq "Expected Quaternion for property 'probe_rot' but the Variant holds int" "$stderr_log" "$stdout_log" \
    && grep -Eq "Expected Vector3 for property 'probe_vec3' but the Variant holds Vector2" "$stderr_log" "$stdout_log" \
    && grep -Eq "Expected Vector3 for property 'probe_vec3' but the Variant holds null \(Nil\)" "$stderr_log" "$stdout_log" \
    && grep -Eq 'task138 wrong-typed value-type property set kept=true applied=true basis=true vector2i=true vec3Kept=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] wrong-typed value-type property sets converted as GDScript converts, refused by name otherwise"
  else
    echo "[ios_visual_smoke] wrong-typed value-type property set probe failed (task 138 item 27)" >&2
    exit 1
  fi
  # Data @Export get parity: Vector2/Vector3/String/NodePath read back through the engine
  # getter (the path MultiplayerSynchronizer uses on the authority peer). Regression for the
  # write-only data-type getProperty bug that broke iOS multiplayer movement/shooting.
  if grep -Eq 'datatype property engine get vector2=true vector3=true string=true nodepath=true tags=true tagsSet=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] data @Export get parity (Vector2/Vector3/String/NodePath/List<String>, incl. a List<String> set through Object.set) round-tripped"
  else
    echo "[ios_visual_smoke] data @Export get parity probe failed" >&2
    exit 1
  fi
  # Task 115: an Object-typed @Export set through Object.set reads back through Object.get
  # as the same instance (the third-person bullet's `shooter`). Regression for the iOS getProperty
  # object-ref gap that answered nil.
  if grep -Eq 'task115 object property engine get fieldSet=true same=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Object-typed @Export set via Object.set reads back through Object.get (task 115)"
  else
    echo "[ios_visual_smoke] Object-typed @Export engine get probe failed (task 115)" >&2
    exit 1
  fi
  # Phase 3.3: an arg-bearing virtual dispatched through the generic callV path.
  if grep -Eq '_process dispatched argc=1 delta>0=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] project script arg-bearing callV dispatch confirmed"
  else
    echo "[ios_visual_smoke] project script arg-bearing callV dispatch missing" >&2
    exit 1
  fi
  # Task 46b — iOS ProcessDisableSmoke twin: a script that disables processing in _ready must NOT have
  # _process fire afterward (the iOS lifecycle notification must not re-enable it — the host-drives-all
  # bug). Mirrors the JVM runtime_smoke ProcessDisableSmoke check + check_absent.
  if grep -Eq 'ProcessDisableProbe ready processing=false' "$stderr_log" "$stdout_log" \
    && ! grep -Eq 'ProcessDisableProbe unexpected process' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] lifecycle: setProcess(false) in _ready survived notifications (no _process)"
  else
    echo "[ios_visual_smoke] lifecycle probe failed: _process re-enabled after _ready disabled it" >&2
    exit 1
  fi
  # Task 47 — replication-shaped @Export read: a MultiplayerSynchronizer reads its replicated
  # Vector2/Vector3/bool properties back through the engine getter (the authority-peer serialize path).
  if grep -Eq 'ReplicationProbe engine get motion=true shoot_target=true shooting=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] replication: MultiplayerSynchronizer @Export read-back round-tripped"
  else
    echo "[ios_visual_smoke] replication probe failed: value-type @Export read back wrong via engine" >&2
    exit 1
  fi
  # task 64 iOS mirror — PropertyInfo.class_name on object-typed exports: GDScript reads the
  # engine-visible property list and must see class_name=AudioStream on smoke_stream (the new
  # bridge + shim StringName cache) while the value-typed `view` stays empty.
  if grep -Eq 'property class_name smoke_stream=AudioStream view_empty=true' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] object-typed @Export class_name delivered (task 64 iOS mirror)"
  else
    echo "[ios_visual_smoke] class_name probe failed: object-typed export missing PropertyInfo.class_name" >&2
    exit 1
  fi
fi

if [[ "$kanama_bunnymark_probe" -eq 1 ]]; then
  bunnymark_add_calls="$(
    {
      # justified: no match exits 1 and the count is 0; the `-lt 25` check right after is the verdict.
      grep -ahE 'project script method call.*method=add_bunny' "$stderr_log" "$stdout_log" || true
    } | wc -l | tr -d '[:space:]'
  )"
  if [[ "$bunnymark_add_calls" -lt 25 ]]; then
    echo "[ios_visual_smoke] Bunnymark add_bunny call count too low: $bunnymark_add_calls" >&2
    exit 1
  fi
  if ! grep -Eq 'bunnymark process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Bunnymark process log missing" >&2
    exit 1
  fi
  if ! grep -Eq 'project script method call.*method=finish' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Bunnymark finish log missing" >&2
    exit 1
  fi
  if grep -Eq 'bunnymark signal ack' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Bunnymark add/process/finish/signal logs detected"
  else
    echo "[ios_visual_smoke] Bunnymark signal ack log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_match3_probe" -eq 1 ]]; then
  if ! grep -Eq 'match3 smoke ready tiles=64' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Match3 ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'match3 smoke process frame=10' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Match3 ready/process logs detected"
  else
    echo "[ios_visual_smoke] Match3 process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_platformer3d_probe" -eq 1 ]]; then
  if ! grep -Eq 'platformer3d smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] 3D platformer ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'platformer3d smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] 3D platformer ready/process logs detected"
  else
    echo "[ios_visual_smoke] 3D platformer process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_dodge_probe" -eq 1 ]]; then
  if ! grep -Eq 'dodge smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Dodge ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'dodge smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Dodge ready/process logs detected"
  else
    echo "[ios_visual_smoke] Dodge process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_squash_probe" -eq 1 ]]; then
  if ! grep -Eq 'squash smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Squash ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'squash smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Squash ready/process logs detected"
  else
    echo "[ios_visual_smoke] Squash process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_fps_probe" -eq 1 ]]; then
  if ! grep -Eq 'fps smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] FPS ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'fps smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] FPS ready/process logs detected"
  else
    echo "[ios_visual_smoke] FPS process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_racing_probe" -eq 1 ]]; then
  if ! grep -Eq 'racing smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Racing ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'racing smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Racing ready/process logs detected"
  else
    echo "[ios_visual_smoke] Racing process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_character_probe" -eq 1 ]]; then
  if ! grep -Eq 'character smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Character-controller ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'character smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Character-controller ready/process logs detected"
  else
    echo "[ios_visual_smoke] Character-controller process log missing" >&2
    exit 1
  fi
fi

if [[ "$kanama_thirdperson_probe" -eq 1 ]]; then
  if ! grep -Eq 'thirdperson smoke ready' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Third-person ready log missing" >&2
    exit 1
  fi
  if grep -Eq 'thirdperson smoke process frame=3' "$stderr_log" "$stdout_log"; then
    echo "[ios_visual_smoke] Third-person ready/process logs detected"
  else
    echo "[ios_visual_smoke] Third-person process log missing" >&2
    exit 1
  fi
fi

echo "[ios_visual_smoke] app: $app_path"
if [[ "$physical_device" -eq 0 ]]; then
  echo "[ios_visual_smoke] screenshot: $screenshot_path"
fi
echo "[ios_visual_smoke] stdout: $stdout_log"
echo "[ios_visual_smoke] stderr: $stderr_log"

if [[ "$physical_device" -eq 1 ]]; then
  echo "[ios_visual_smoke] physical-device app left running"
elif [[ "$keep_running" -ne 1 ]]; then
  # justified: closing the app after the verdict; it may already have exited.
  DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl terminate "$device_udid" "$bundle_id" >/dev/null 2>&1 || true
else
  DEVELOPER_DIR="$xcode_developer_dir" xcrun simctl launch "$device_udid" "$bundle_id" >/dev/null
fi

echo "[ios_visual_smoke] OK"
