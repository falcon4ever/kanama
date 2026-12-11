#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: scripts/package_install_smoke.sh [options] /path/to/kanama-package.zip [/path/to/godot]
       scripts/package_install_smoke.sh [options] /path/to/godot /path/to/kanama-package.zip

Unzips a packaged Kanama desktop kit or store addon into a temporary project,
builds the starter Kotlin script without a sibling Kanama source checkout, and
optionally launches Godot: the starter must run, and a pack export must hold
nothing from the Gradle build directory. With --android it also exports the
project for Android from the package alone and checks the APK; with --ios
(on a Mac) it exports an Xcode project and builds it for the device SDK; with
--web it exports the project for the Web and plays it in headless Chrome.

Options:
  --desktop-kit                  Require a desktop-kit zip.
  --store-addon                  Require a store-addon zip.
  --android                      After the desktop checks, run the documented
                                 Android commands (buildAndroidScripts, then a
                                 headless Godot export) and check the APK holds
                                 the scripts, their registrars, the runtime and
                                 libkanama_bootstrap.so, and nothing from build/.
                                 Needs the Godot binary, Godot's Android export
                                 templates, an Android SDK (ANDROID_HOME or
                                 Godot's editor setting) and the editor's Java
                                 SDK Path set for Godot's Android build. No device.
  --ios                          After the desktop checks (and --android), run
                                 the documented iOS commands (buildIosScripts,
                                 then a headless Godot export of an Xcode
                                 project) and build that project with xcodebuild
                                 for the device SDK, unsigned. Needs a Mac with
                                 Xcode, the Godot binary and Godot's iOS export
                                 templates. No device.
  --ios-without-scripts          --ios for a project with no Kotlin script: the
                                 starter script leaves kotlin-src/ and its scene
                                 before buildIosScripts.
  --web                          After the desktop checks (and --android, --ios),
                                 run the documented Web command (exportWeb, which
                                 compiles the scripts against the packaged Web
                                 runtime and runs Godot's headless Web export),
                                 then serve build/web-export and play it in
                                 headless Chrome with web_export_smoke.sh's
                                 `starter` driver: the script becomes ready, runs
                                 its _process and greet() returns "Hello from
                                 Kanama, web". Needs the Godot binary, Godot's Web
                                 export templates, Node.js and Chrome.
  --web-template ZIP             The web_nothreads_release.zip exportWeb passes as
                                 -PkanamaWebTemplateRelease (default: Godot's
                                 export templates folder).
  --require-all-store-platforms  Require all store-addon desktop native libs
                                 and the iOS runtime.
  --setup-ps1                    Set a store addon up with setup-kanama-project.ps1
                                 (Windows PowerShell, -ProjectDir) instead of the
                                 .sh script. Either way the setup runs twice, and
                                 the second run must add and change nothing.
  --work-dir DIR                 Existing empty or non-existing workspace dir.
  --keep-work-dir                Do not delete a generated temporary workspace.
  --help, -h                     Show this help.
EOF
}

work_dir=""
keep_work_dir=0
zip_path=""
godot_bin=""
package_kind="auto"
require_all_store_platforms=0
setup_ps1=0
android_export=0
ios_export=0
ios_without_scripts=0
web_export=0
web_template=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --desktop-kit)
      package_kind="desktop-kit"
      shift
      ;;
    --store-addon)
      package_kind="store-addon"
      shift
      ;;
    --android)
      android_export=1
      shift
      ;;
    --ios)
      ios_export=1
      shift
      ;;
    --ios-without-scripts)
      ios_export=1
      ios_without_scripts=1
      shift
      ;;
    --web)
      web_export=1
      shift
      ;;
    --web-template)
      web_template="${2:-}"
      shift 2
      ;;
    --setup-ps1)
      setup_ps1=1
      shift
      ;;
    --require-all-store-platforms)
      require_all_store_platforms=1
      shift
      ;;
    --work-dir)
      work_dir="${2:-}"
      shift 2
      ;;
    --keep-work-dir)
      keep_work_dir=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --*)
      echo "[package_install_smoke] unknown option: $1" >&2
      usage
      exit 2
      ;;
    *)
      if [[ "$1" == *.zip && -z "$zip_path" ]]; then
        zip_path="$1"
      elif [[ -z "$godot_bin" ]]; then
        godot_bin="$1"
      elif [[ -z "$zip_path" ]]; then
        zip_path="$1"
      else
        echo "[package_install_smoke] unexpected extra argument: $1" >&2
        usage
        exit 2
      fi
      shift
      ;;
  esac
done

if [[ -z "$zip_path" ]]; then
  echo "[package_install_smoke] missing package zip" >&2
  usage
  exit 2
fi
if [[ ! -f "$zip_path" ]]; then
  echo "[package_install_smoke] package zip does not exist: $zip_path" >&2
  exit 2
fi
if [[ -n "$godot_bin" && ! -x "$godot_bin" ]]; then
  echo "[package_install_smoke] Godot binary is not executable: $godot_bin" >&2
  exit 2
fi
if [[ "$android_export" -eq 1 && -z "$godot_bin" ]]; then
  echo "[package_install_smoke] --android needs the Godot binary: the APK is a real Godot export" >&2
  exit 2
fi
if [[ "$ios_export" -eq 1 && -z "$godot_bin" ]]; then
  echo "[package_install_smoke] --ios needs the Godot binary: the Xcode project is a real Godot export" >&2
  exit 2
fi
if [[ "$web_export" -eq 1 && -z "$godot_bin" ]]; then
  echo "[package_install_smoke] --web needs the Godot binary: the Web export is a real Godot export" >&2
  exit 2
fi
if [[ "$web_export" -eq 1 ]] && ! command -v node >/dev/null 2>&1; then
  echo "[package_install_smoke] --web needs Node.js on PATH: the browser driver runs on it" >&2
  exit 2
fi
if [[ -n "$web_template" && ! -f "$web_template" ]]; then
  echo "[package_install_smoke] --web-template does not exist: $web_template" >&2
  exit 2
fi
if [[ "$ios_export" -eq 1 && "$(uname -s)" != "Darwin" ]]; then
  echo "[package_install_smoke] --ios needs a Mac with Xcode" >&2
  exit 2
fi

if [[ "$setup_ps1" -eq 1 ]]; then
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *)
      echo "[package_install_smoke] --setup-ps1 runs Windows PowerShell under Git-Bash; it needs a Windows host" >&2
      exit 2
      ;;
  esac
fi

created_work_dir=0
if [[ -z "$work_dir" ]]; then
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/kanama_package_install.XXXXXX")"
  created_work_dir=1
else
  mkdir -p "$work_dir"
fi

own_gradle_home=0
cleanup() {
  if [[ "$own_gradle_home" -eq 1 ]]; then
    # The Gradle daemons this run started (the Android inner build's and Godot's Android Gradle build's) run
    # from its own GRADLE_USER_HOME, and nothing else does.
    # justified: no daemon left is the normal case, and pkill then exits 1.
    pkill -f "$GRADLE_USER_HOME/" 2>/dev/null || true
  fi
  if [[ "$created_work_dir" -eq 1 && "$keep_work_dir" != "1" ]]; then
    rm -rf "$work_dir" 2>/dev/null || true  # justified: scratch-dir cleanup after the verdict
  fi
}
trap cleanup EXIT

project_dir="$work_dir/project"
log_file="$work_dir/godot.log"
import_log_file="$work_dir/godot.import.log"
if [[ -z "${GRADLE_USER_HOME:-}" ]]; then
  # A fresh Gradle home: every Kanama artifact must come from the package's addons/kanama/maven.
  GRADLE_USER_HOME="$work_dir/gradle-home"
  own_gradle_home=1
fi
export GRADLE_USER_HOME
mkdir -p "$project_dir" "$GRADLE_USER_HOME"

echo "[package_install_smoke] workspace: $work_dir"
unzip -q "$zip_path" -d "$project_dir"

case "$(uname -s)" in
  Darwin)
    if command -v xattr >/dev/null 2>&1; then
      # justified: clearing quarantine is best effort; a quarantined binary that cannot load fails the Godot launch below.
      xattr -dr com.apple.quarantine "$project_dir" 2>/dev/null || true
    fi
    ;;
esac

check_file() {
  local path="$1"
  if [[ ! -f "$project_dir/$path" ]]; then
    echo "[package_install_smoke] missing packaged file: $path" >&2
    exit 1
  fi
}

write_smoke_project_files() {
  cat >"$project_dir/project.godot" <<'EOF'
; Engine configuration file.
; It's best edited using the editor UI and not directly.

config_version=5

[application]

config/name="Kanama Store Addon Smoke"
run/main_scene="res://main.tscn"
config/icon="res://icon.svg"
config/features=PackedStringArray("4.7")

[editor_plugins]

enabled=PackedStringArray("res://addons/kanama_tools/plugin.cfg")

[kanama]

tools/kotlin_sources_dir="res://kotlin-src"
tools/auto_build_debounce_ms=800
tools/reload_scene_after_sync=true
EOF

  # A Godot project has an app icon (the new-project wizard writes icon.svg); an iOS export stops without one.
  cat >"$project_dir/icon.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" width="128" height="128"><rect width="128" height="128" fill="#478cbf"/></svg>
EOF

  cat >"$project_dir/main.tscn" <<'EOF'
[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="res://kotlin-src/HelloScript.kt" id="1"]

[node name="Main" type="Node2D"]
script = ExtResource("1")

[node name="Status" type="Label" parent="."]
offset_left = -160.0
offset_top = -32.0
offset_right = 160.0
offset_bottom = 32.0
text = "Build Kanama scripts, then press Play."
horizontal_alignment = 1
vertical_alignment = 1
EOF
}

host_platform_classifier() {
  local os
  local arch
  case "$(uname -s)" in
    Darwin) os="macos" ;;
    Linux) os="linux" ;;
    MINGW*|MSYS*|CYGWIN*) os="windows" ;;
    *)
      echo "[package_install_smoke] unsupported host OS: $(uname -s)" >&2
      exit 2
      ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch="arm64" ;;
    x86_64|amd64) arch="x64" ;;
    *)
      echo "[package_install_smoke] unsupported host architecture: $(uname -m)" >&2
      exit 2
      ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

native_library_for_platform() {
  case "$1" in
    windows-*) printf 'kanama_bootstrap.dll\n' ;;
    macos-*) printf 'libkanama_bootstrap.dylib\n' ;;
    *) printf 'libkanama_bootstrap.so\n' ;;
  esac
}

require_native_library() {
  local classifier="$1"
  local library_name
  library_name="$(native_library_for_platform "$classifier")"
  check_file "addons/kanama/bin/$classifier/$library_name"
}

if [[ -f "$project_dir/project.godot" && -f "$project_dir/build.gradle.kts" ]]; then
  detected_kind="desktop-kit"
elif [[ -f "$project_dir/addons/kanama/templates/release-kit/build.gradle.kts" ]]; then
  detected_kind="store-addon"
else
  echo "[package_install_smoke] could not detect package kind for: $zip_path" >&2
  exit 1
fi

if [[ "$package_kind" != "auto" && "$package_kind" != "$detected_kind" ]]; then
  echo "[package_install_smoke] expected $package_kind package, detected $detected_kind" >&2
  exit 1
fi

if [[ "$detected_kind" == "store-addon" ]]; then
  nested_project="$(find "$project_dir/addons" -name project.godot -print -quit)"
  if [[ -n "$nested_project" ]]; then
    echo "[package_install_smoke] store addon contains nested Godot project file: ${nested_project#$project_dir/}" >&2
    exit 1
  fi

  write_smoke_project_files
  # An existing project's own settings.gradle.kts: the setup puts the Kanama pluginManagement block in front of
  # it (the build below only resolves the Kanama Gradle plugin if it does) and keeps its lines.
  # It starts with an import, which may only precede pluginManagement: the block goes after it.
  printf '%s\n' "// the project's own settings" 'import java.util.Locale' '' 'rootProject.name = "existing".lowercase(Locale.ROOT)' \
    >"$project_dir/settings.gradle.kts"
  # run_store_setup <log>: the addon's setup script on the project, as the docs (.sh) or the Kanama Tools
  # menu item on Windows (.ps1 with -ProjectDir) run it.
  run_store_setup() {
    if [[ "$setup_ps1" -eq 1 ]]; then
      # Windows only (the option's check above): Git-Bash's cygpath hands PowerShell Windows paths.
      powershell.exe -NoProfile -NonInteractive -InputFormat None -ExecutionPolicy Bypass -File "$(cygpath -w "$project_dir/addons/kanama/setup-kanama-project.ps1")" \
        -ProjectDir "$(cygpath -w "$project_dir")" >"$1" 2>&1
    else
      (cd "$project_dir" && sh addons/kanama/setup-kanama-project.sh) >"$1" 2>&1
    fi
  }
  # The project's files outside addons/ and .godot/, one path per line.
  project_files() {
    (cd "$project_dir" && find . \( -path ./addons -o -path ./.godot \) -prune -o -type f -print | LC_ALL=C sort)
  }
  setup_log="$work_dir/setup.log"
  if ! run_store_setup "$setup_log"; then
    cat "$setup_log" >&2
    echo "[package_install_smoke] the store addon's setup script failed" >&2
    exit 1
  fi
  cat "$setup_log"
  import_line="$(grep -n '^import java.util.Locale' "$project_dir/settings.gradle.kts" | cut -d: -f1)"
  block_line="$(grep -n '^pluginManagement {' "$project_dir/settings.gradle.kts" | cut -d: -f1)"
  if ! grep -Fq "[kanama] merged settings.gradle.kts" "$setup_log" || [[ -z "$import_line" || -z "$block_line" ]] ||
    [[ "$import_line" -ge "$block_line" ]] ||
    ! tail -n 1 "$project_dir/settings.gradle.kts" | grep -E '^rootProject.name = "existing".lowercase\(Locale.ROOT\)' >/dev/null; then
    echo "[package_install_smoke] the setup did not put the Kanama pluginManagement block after the import of the project's settings.gradle.kts" >&2
    exit 1
  fi
  # A second run must add nothing (no wrote/created/registered line) and change no file: the files are copied
  # aside first and compared byte for byte after.
  setup_snapshot="$work_dir/setup_snapshot"
  files_before="$(project_files)"
  while IFS= read -r file; do
    mkdir -p "$setup_snapshot/$(dirname "$file")"
    cp -p "$project_dir/$file" "$setup_snapshot/$file"
  done <<<"$files_before"
  if ! run_store_setup "$setup_log.second"; then
    cat "$setup_log.second" >&2
    echo "[package_install_smoke] the second run of the store addon's setup script failed" >&2
    exit 1
  fi
  if grep -E '^\[kanama\] (wrote|created|registered) ' "$setup_log.second" >&2; then
    echo "[package_install_smoke] the second run of the store addon's setup script added the files above" >&2
    exit 1
  fi
  if [[ "$(project_files)" != "$files_before" ]]; then
    echo "[package_install_smoke] the second run of the store addon's setup script added or removed project files" >&2
    exit 1
  fi
  while IFS= read -r file; do
    if ! cmp -s "$project_dir/$file" "$setup_snapshot/$file"; then
      echo "[package_install_smoke] the second run of the store addon's setup script changed $file" >&2
      exit 1
    fi
  done <<<"$files_before"

  require_native_library "$(host_platform_classifier)"
  if [[ "$require_all_store_platforms" -eq 1 ]]; then
    require_native_library "macos-arm64"
    require_native_library "linux-x64"
    require_native_library "linux-arm64"
    require_native_library "windows-x64"
    # The iOS runtime, which the macOS kit job builds.
    store_version="$(tr -d '[:space:]' <"$project_dir/addons/kanama/kanama.version")"
    check_file "addons/kanama/maven/net/multigesture/kanama/kanama-iosarm64/$store_version/kanama-iosarm64-$store_version.klib"
    check_file "addons/kanama/maven/net/multigesture/kanama/kanama-ios-shim/$store_version/kanama-ios-shim-$store_version.zip"
  fi
fi

echo "[package_install_smoke] package kind: $detected_kind"

check_file "project.godot"
check_file "build.gradle.kts"
check_file "settings.gradle.kts"
check_file "gradlew"
check_file "kotlin-src/HelloScript.kt"
check_file "addons/kanama/kanama.jar"
check_file "addons/kanama/kanama.gdextension"
check_file "addons/kanama/kanama-project.gradle.kts"
check_file "addons/kanama/kanama.version"
check_file ".godot/extension_list.cfg"

if ! grep -Fxq "res://addons/kanama/kanama.gdextension" "$project_dir/.godot/extension_list.cfg"; then
  echo "[package_install_smoke] extension_list.cfg does not register Kanama" >&2
  exit 1
fi

if [[ -x "$project_dir/gradlew" ]]; then
  "$project_dir/gradlew" --no-daemon -p "$project_dir" buildScripts
else
  bash "$project_dir/gradlew" --no-daemon -p "$project_dir" buildScripts
fi

check_file "addons/kanama/kanama-scripts.jar"
jar tf "$project_dir/addons/kanama/kanama-scripts.jar" | grep -F "net/multigesture/kanama/generated/KanamaScriptRegistry" >/dev/null
# The version lock (task 143 item 1): buildScripts stamps the jar with the addon's version.
check_file "addons/kanama/kanama-scripts.version"
# Compared as the readers compare them (settings.gradle.kts and the editor plugin trim the line).
addon_version="$(tr -d '[:space:]' <"$project_dir/addons/kanama/kanama.version")"
scripts_version="$(tr -d '[:space:]' <"$project_dir/addons/kanama/kanama-scripts.version")"
if [[ -z "$addon_version" || "$addon_version" != "$scripts_version" ]]; then
  echo "[package_install_smoke] kanama-scripts.version ($scripts_version) does not match kanama.version ($addon_version) after buildScripts" >&2
  exit 1
fi

if [[ -z "$godot_bin" ]]; then
  echo "[package_install_smoke] PASS (Godot launch skipped)"
  exit 0
fi

project_dir_for_godot="$project_dir"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    if command -v cygpath >/dev/null 2>&1; then
      godot_bin="$(cygpath -u "$godot_bin")"
      project_dir_for_godot="$(cygpath -m "$project_dir")"
    fi
    ;;
esac

# run_bounded <seconds> <command...>: the command's exit status, or a failure once the limit passed (the command
# and its children are then stopped). Stock macOS has no `timeout`.
run_bounded() {
  local limit="$1" pid watchdog rc=0
  shift
  "$@" &
  pid=$!
  (
    # justified: a sleep stopped because the command finished is no timeout.
    sleep "$limit" || exit 0
    echo "[package_install_smoke] timed out after ${limit}s: $*" >&2
    # justified: the command may have exited between the sleep and the kill.
    pkill -TERM -P "$pid" 2>/dev/null || true
    # justified: as above.
    kill -TERM "$pid" 2>/dev/null || true
  ) &
  watchdog=$!
  wait "$pid" || rc=$?
  # justified: the watchdog and its sleep only have to be gone; it may already have fired.
  pkill -P "$watchdog" 2>/dev/null || true
  # justified: as above.
  kill "$watchdog" 2>/dev/null || true
  # justified: reaping the watchdog; its status is not the verdict.
  wait "$watchdog" 2>/dev/null || true
  return "$rc"
}

run_bounded 600 "$godot_bin" --headless --editor --quit-after 120 --path "$project_dir_for_godot" >"$import_log_file" 2>&1
run_bounded 600 "$godot_bin" --headless --path "$project_dir_for_godot" --quit --verbose >"$log_file" 2>&1

if ! grep -Fq "[kanama:starter] Hello from Kanama" "$log_file"; then
  echo "[package_install_smoke] starter script did not run" >&2
  echo "[package_install_smoke] log tail:" >&2
  tail -n 120 "$log_file" >&2
  exit 1
fi

# An export carries the project's resources and nothing from the Gradle build directory: without build/.gdignore
# Godot imports KSP's .kt registrars as a second copy of every script class and ships them, and the Android
# inner build's sources with them. A pack export needs no export template. The Android preset is the one
# Export for Android tells the user to make, as Godot saves it.
if [[ ! -f "$project_dir/export_presets.cfg" ]]; then
  cat >"$project_dir/export_presets.cfg" <<'EOF'
[preset.0]

name="Pack"
platform="Linux"
runnable=false
export_filter="all_resources"
export_path=""

[preset.0.options]

[preset.1]

name="Android"
platform="Android"
runnable=true
export_filter="all_resources"
export_path=""

[preset.1.options]

gradle_build/use_gradle_build=true
gradle_build/min_sdk="33"
architectures/arm64-v8a=true
package/unique_name="net.multigesture.kanama.packagesmoke"
package/name="Kanama Package Smoke"
plugins/KanamaAndroid=true

[preset.2]

name="iOS"
platform="iOS"
runnable=false
export_filter="all_resources"
include_filter=""
exclude_filter=""
export_path=""

[preset.2.options]

architectures/arm64=true
application/app_store_team_id="ABCDE12345"
application/bundle_identifier="net.multigesture.kanama.packagesmoke"
application/export_project_only=true
application/min_ios_version="15.0"
EOF
fi

# check_export_contents <zip-or-apk> <resource prefix>: no file from build/, no .kt outside kotlin-src/.
check_export_contents() {
  python3 - "$1" "$2" <<'PY'
import sys
import zipfile

names = zipfile.ZipFile(sys.argv[1]).namelist()
prefix = sys.argv[2]
problems = []
leaked = [n for n in names if n.startswith(prefix + "build/")]
if leaked:
    problems.append(f"the export carries {len(leaked)} file(s) from build/ (is build/.gdignore missing?): {', '.join(leaked[:4])}")
stray = [n for n in names if n.endswith(".kt") and not n.startswith(prefix + "kotlin-src/")]
if stray:
    problems.append(f"the export carries .kt sources outside kotlin-src/: {', '.join(stray[:4])}")
for problem in problems:
    print(f"[package_install_smoke] {sys.argv[1].rsplit('/', 1)[-1]}: {problem}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY
}

pack="$work_dir/kanama-package-smoke.zip"
pack_log="$work_dir/godot.pack.log"
if ! run_bounded 600 "$godot_bin" --headless --path "$project_dir_for_godot" --export-pack Pack "$pack" >"$pack_log" 2>&1 ||
  [[ ! -f "$pack" ]]; then
  tail -n 40 "$pack_log" >&2
  echo "[package_install_smoke] FAIL -- the pack export failed (log: $pack_log)" >&2
  exit 1
fi
if ! check_export_contents "$pack" ""; then
  echo "[package_install_smoke] FAIL -- the exported pack holds files from the Gradle build: $pack" >&2
  exit 1
fi

if [[ "$android_export" -eq 0 && "$ios_export" -eq 0 && "$web_export" -eq 0 ]]; then
  echo "[package_install_smoke] PASS"
  exit 0
fi

# check_scene_properties <label>: the scene check the export pages tell the user to run, as the package ships it.
check_scene_properties() {
  local scene_check_log="$work_dir/$1-scene-check.log"
  check_file "addons/kanama/checks/check_exported_scene_properties.gd"
  if ! run_bounded 600 "$godot_bin" --headless --path "$project_dir_for_godot" \
    --script res://addons/kanama/checks/check_exported_scene_properties.gd -- --require-converted >"$scene_check_log" 2>&1; then
    tail -n 40 "$scene_check_log" >&2
    echo "[package_install_smoke] FAIL -- the exported scenes lost script properties, or the check did not run (log: $scene_check_log)" >&2
    exit 1
  fi
  if grep -qE 'leaked at exit|still in use at exit' "$scene_check_log"; then
    grep -E 'leaked at exit|still in use at exit' "$scene_check_log" >&2
    echo "[package_install_smoke] FAIL -- the scene check leaked at exit (log: $scene_check_log)" >&2
    exit 1
  fi
}

if [[ "$android_export" -eq 1 ]]; then
  # --- Android from the package alone (task 135 item 5): the commands Export for Android documents. ---

  android_log="$work_dir/android.log"
  echo "[package_install_smoke] android: ./gradlew buildAndroidScripts"
  if ! run_bounded 1800 "$project_dir/gradlew" --no-daemon -p "$project_dir" buildAndroidScripts >"$android_log" 2>&1; then
    tail -n 80 "$android_log" >&2
    echo "[package_install_smoke] FAIL -- buildAndroidScripts failed (log: $android_log)" >&2
    exit 1
  fi
  for file in KanamaAndroid.debug.aar KanamaAndroidScripts.debug.aar KanamaAndroid.gdap; do
    check_file "android/plugins/$file"
  done
  if ! grep -q '^android_aar_plugin = true' "$project_dir/addons/kanama/kanama.gdextension"; then
    echo "[package_install_smoke] buildAndroidScripts did not add the Android entries to kanama.gdextension" >&2
    exit 1
  fi

  apk="$work_dir/kanama-package-smoke.apk"
  export_log="$work_dir/android-export.log"
  echo "[package_install_smoke] android: godot --headless --export-debug Android"
  rm -rf "$project_dir/.godot/exported"
  # --install-android-build-template is Project > Install Android Build Template; run headless it only takes
  # effect together with an export.
  export_rc=0
  run_bounded 1800 "$godot_bin" --headless --path "$project_dir_for_godot" --install-android-build-template \
    --export-debug Android "$apk" >"$export_log" 2>&1 || export_rc=$?
  if [[ "$export_rc" -ne 0 || ! -f "$apk" ]]; then
    tail -n 80 "$export_log" >&2
    echo "[package_install_smoke] FAIL -- the Android export failed (exit $export_rc, log: $export_log)" >&2
    exit 1
  fi

  # The APK: the scripts and their registrars (the scripts AAR), the runtime and PanamaPort (the runtime AAR and
  # its remote dependency), the native bootstrap, and nothing from the Gradle build directory.
  if ! python3 - "$apk" <<'PY'
import sys
import zipfile

apk = zipfile.ZipFile(sys.argv[1])
names = apk.namelist()
dex = b"".join(apk.read(n) for n in names if n.startswith("classes") and n.endswith(".dex"))
problems = []
for label, needle in (
    ("the starter script", b"Lcom/example/game/HelloScript;"),
    ("its registrar", b"Lnet/multigesture/kanama/generated/HelloScriptScriptRegistrar;"),
    ("the script registry", b"Lnet/multigesture/kanama/generated/KanamaRegistry;"),
    ("the Kanama runtime", b"Lnet/multigesture/kanama/KanamaBinding;"),
    ("the Android plugin", b"Lnet/multigesture/kanama/android/"),
    ("PanamaPort", b"Lcom/v7878/foreign/MemorySegment;"),
):
    if needle not in dex:
        problems.append(f"no {label} ({needle.decode()}) in the APK's dex")
if "lib/arm64-v8a/libkanama_bootstrap.so" not in names:
    problems.append("no lib/arm64-v8a/libkanama_bootstrap.so")
for problem in problems:
    print(f"[package_install_smoke] APK: {problem}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY
  then
    echo "[package_install_smoke] FAIL -- the exported APK is incomplete: $apk" >&2
    exit 1
  fi
  if ! check_export_contents "$apk" "assets/"; then
    echo "[package_install_smoke] FAIL -- the exported APK holds files from the Gradle build: $apk" >&2
    exit 1
  fi
  check_scene_properties android
  echo "[package_install_smoke] android: buildAndroidScripts and a headless export from the package alone"
fi

# --- iOS from the package alone (task 135 item 5): the commands Export for iOS documents, then the Xcode build a
# user runs, for the device SDK without signing (that proves the link of the scripts against the prebuilt runtime).
if [[ "$ios_export" -eq 1 ]]; then
  if [[ "$ios_without_scripts" -eq 1 ]]; then
    # A project with no @ScriptClass: its iOS build defines no script registry, and the app must still link.
    rm -f "$project_dir"/kotlin-src/*.kt
    python3 - "$project_dir/main.tscn" <<'PY'
import sys
from pathlib import Path

scene = Path(sys.argv[1])
lines = [l for l in scene.read_text().splitlines() if "HelloScript.kt" not in l and l != 'script = ExtResource("1")']
scene.write_text("\n".join(lines).replace("load_steps=2", "load_steps=1") + "\n")
PY
  fi
  ios_log="$work_dir/ios.log"
  echo "[package_install_smoke] ios: ./gradlew buildIosScripts"
  if ! run_bounded 3600 "$project_dir/gradlew" --no-daemon -p "$project_dir" buildIosScripts >"$ios_log" 2>&1; then
    tail -n 80 "$ios_log" >&2
    echo "[package_install_smoke] FAIL -- buildIosScripts failed (log: $ios_log)" >&2
    exit 1
  fi
  for variant in debug release; do
    check_file "addons/kanama/bin/ios/kanama_ios.$variant.xcframework/Info.plist"
    check_file "addons/kanama/bin/ios/kanama_ios.$variant.xcframework/ios-arm64/libkanama_ios.a"
    if ! grep -q "^ios.$variant.arm64 = " "$project_dir/addons/kanama/kanama.gdextension"; then
      echo "[package_install_smoke] buildIosScripts did not add ios.$variant.arm64 to kanama.gdextension" >&2
      exit 1
    fi
  done
  # Godot's iOS export refuses to start without it (a store-addon project starts without it).
  if ! grep -q '^textures/vram_compression/import_etc2_astc=true' "$project_dir/project.godot"; then
    echo "[package_install_smoke] buildIosScripts did not turn on the ETC2/ASTC import in project.godot" >&2
    exit 1
  fi

  # A debug export built in Debug and a release export built in Release: each configuration links its own
  # library, and the app holds the shim's entry, the runtime's, and the project's script registry: the Kotlin
  # one (a strong definition) when the project has scripts, else the shim's weak default of it.
  for variant in debug release; do
    configuration="$(printf '%s' "$variant" | awk '{print toupper(substr($0, 1, 1)) substr($0, 2)}')"
    ios_export_dir="$work_dir/ios-export-$variant"
    export_log="$work_dir/ios-export-$variant.log"
    echo "[package_install_smoke] ios: godot --headless --export-$variant iOS"
    rm -rf "$project_dir/.godot/exported" "$ios_export_dir"
    mkdir -p "$ios_export_dir"
    export_rc=0
    run_bounded 1800 "$godot_bin" --headless --path "$project_dir_for_godot" \
      "--export-$variant" iOS "$ios_export_dir/KanamaSmoke.ipa" >"$export_log" 2>&1 || export_rc=$?
    pbxproj="$ios_export_dir/KanamaSmoke.xcodeproj/project.pbxproj"
    if [[ "$export_rc" -ne 0 || ! -f "$pbxproj" ]]; then
      tail -n 80 "$export_log" >&2
      echo "[package_install_smoke] FAIL -- the iOS $variant export failed (exit $export_rc, log: $export_log)" >&2
      exit 1
    fi
    if ! grep -q "kanama_ios.$variant.xcframework" "$pbxproj"; then
      echo "[package_install_smoke] FAIL -- the exported Xcode project does not link kanama_ios.$variant.xcframework" >&2
      exit 1
    fi
    if [[ "$variant" == "debug" ]]; then
      check_scene_properties ios
    fi

    xcode_log="$work_dir/ios-xcodebuild-$variant.log"
    derived_dir="$work_dir/ios-derived-data-$variant"
    echo "[package_install_smoke] ios: xcodebuild -configuration $configuration -sdk iphoneos CODE_SIGNING_ALLOWED=NO"
    if ! run_bounded 1800 xcodebuild -project "$ios_export_dir/KanamaSmoke.xcodeproj" -scheme KanamaSmoke \
      -configuration "$configuration" -sdk iphoneos -destination generic/platform=iOS -derivedDataPath "$derived_dir" \
      CODE_SIGNING_ALLOWED=NO build >"$xcode_log" 2>&1; then
      tail -n 80 "$xcode_log" >&2
      echo "[package_install_smoke] FAIL -- xcodebuild ($configuration) of the exported project failed (log: $xcode_log)" >&2
      exit 1
    fi
    app_binary="$derived_dir/Build/Products/$configuration-iphoneos/KanamaSmoke.app/KanamaSmoke"
    if [[ ! -f "$app_binary" ]]; then
      echo "[package_install_smoke] FAIL -- xcodebuild ($configuration) wrote no app binary: $app_binary" >&2
      exit 1
    fi
    # `nm -m`: `<address> (<segment,section>) [weak ]external <symbol>` per defined symbol.
    symbols="$work_dir/ios-symbols-$variant.txt"
    xcrun nm -m "$app_binary" >"$symbols"
    for symbol in _kanama_entry _kanama_ios_runtime_entry; do
      if ! grep -Eq " external $symbol\$" "$symbols"; then
        echo "[package_install_smoke] FAIL -- the $configuration app does not define $symbol: $app_binary" >&2
        exit 1
      fi
    done
    register="$(grep -E ' _kanama_ios_project_scripts_register$' "$symbols" || true)"  # justified: no match is reported as `none` on the next lines
    if [[ "$ios_without_scripts" -eq 1 ]]; then
      expected="weak external"
    else
      expected=") external"
    fi
    if [[ "$register" != *"$expected _kanama_ios_project_scripts_register" ]]; then
      echo "[package_install_smoke] FAIL -- the $configuration app's script registry is not the expected one ($expected): ${register:-none}" >&2
      exit 1
    fi
    echo "[package_install_smoke] ios: $variant export and $configuration build: $app_binary"
  done
fi

# --- Web from the package alone (task 135 item 5): the command Export for the Web documents, then the exported page
# played in headless Chrome by the browser smoke's `starter` driver.
if [[ "$web_export" -eq 1 ]]; then
  if [[ "$ios_without_scripts" -eq 1 ]]; then
    echo "[package_install_smoke] --web exports the starter script: it cannot follow --ios-without-scripts" >&2
    exit 2
  fi
  # exportWeb needs no desktop build: Godot exports a staged copy without addons/kanama, its scenes attached to the
  # generated GDScript proxies. So the desktop scripts jar goes, and a property the scene sets must still reach the
  # Kotlin script on the page (the starter driver checks greet()'s answer, which reads that property).
  rm -f "$project_dir/addons/kanama/kanama-scripts.jar" "$project_dir/addons/kanama/kanama-scripts.version"
  web_greeting="Hello from the scene"
  if ! python3 - "$project_dir/main.tscn" "$web_greeting" <<'PY'
import sys
from pathlib import Path

scene = Path(sys.argv[1])
text = scene.read_text()
attach = 'script = ExtResource("1")\n'
if text.count(attach) != 1:
    sys.exit(f"{scene}: no single {attach.strip()} line to set the greeting after")
scene.write_text(text.replace(attach, attach + f'greeting = "{sys.argv[2]}"\n'))
PY
  then
    echo "[package_install_smoke] FAIL -- could not set the starter scene's greeting" >&2
    exit 1
  fi
  # The package's Web files are checked after exportWeb: a missing one must stop exportWeb itself, with its line.
  web_log="$work_dir/web.log"
  web_args=(--no-daemon -p "$project_dir" exportWeb "-PkanamaGodotExecutable=$godot_bin")
  if [[ -n "$web_template" ]]; then
    web_args+=("-PkanamaWebTemplateRelease=$web_template")
  fi
  echo "[package_install_smoke] web: ./gradlew exportWeb"
  web_started=$SECONDS
  if ! run_bounded 3600 "$project_dir/gradlew" "${web_args[@]}" >"$web_log" 2>&1; then
    tail -n 80 "$web_log" >&2
    echo "[package_install_smoke] FAIL -- exportWeb failed (log: $web_log)" >&2
    exit 1
  fi
  echo "[package_install_smoke] web: exportWeb took $((SECONDS - web_started)) s"
  if [[ -e "$project_dir/addons/kanama/kanama-scripts.jar" ]]; then
    echo "[package_install_smoke] FAIL -- exportWeb built the desktop scripts jar: the Web export must not need the desktop build" >&2
    exit 1
  fi
  check_file "addons/kanama/web/kanama-web-bridge.js"
  check_file "addons/kanama/web/shell.html"
  check_file "addons/kanama/web/export_presets.cfg"
  check_file "addons/kanama/web/serve_export.py"
  check_file "addons/kanama/web/.gdignore"
  web_version="$(tr -d '[:space:]' <"$project_dir/addons/kanama/kanama.version")"
  check_file "addons/kanama/maven/net/multigesture/kanama/kanama-web-wasm-js/$web_version/kanama-web-wasm-js-$web_version.klib"
  web_export_dir="$project_dir/build/web-export"
  for file in index.html kanama-web-spike.js kanama-web-bridge.js kanama-web/export-report.json \
    kanama-web/KanamaWebProtocol.generated.json; do
    check_file "build/web-export/$file"
  done
  # The project itself is not staged into: the export copies it, and Godot imports only the copy.
  if [[ -d "$project_dir/kanama-web" ]]; then
    echo "[package_install_smoke] FAIL -- exportWeb wrote kanama-web/ into the project instead of its staged copy" >&2
    exit 1
  fi
  web_result="$work_dir/web-smoke/starter.json"
  echo "[package_install_smoke] web: web_export_smoke.sh --engine chrome --demo starter"
  smoke_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if ! KANAMA_WEB_STARTER_GREETING="$web_greeting" run_bounded 900 bash "$smoke_root/web_export_smoke.sh" --engine chrome \
    --export-dir "$web_export_dir" --demo starter --result "$web_result" --timeout 600 >"$work_dir/web-smoke.log" 2>&1; then
    tail -n 60 "$work_dir/web-smoke.log" >&2
    # The page's own failure line, when it reported one (a protocol mismatch, a runtime that was not started).
    grep -ho 'Kanama Web [^"\]*' "$work_dir/web-smoke/"*.log "$web_result" 2>/dev/null | sort -u | head -n 5 >&2 || true  # justified: diagnostics after the verdict
    echo "[package_install_smoke] FAIL -- the Web export did not run the starter in Chrome (log: $work_dir/web-smoke.log)" >&2
    exit 1
  fi
  if ! python3 - "$web_result" <<'PY'
import json
import sys

checks = json.load(open(sys.argv[1])).get("assertions", {}).get("checks", {})
if checks.get("greetReturnsString") is not True or checks.get("helloScriptReady") is not True:
    print(f"[package_install_smoke] the starter's checks: {checks}", file=sys.stderr)
    sys.exit(1)
PY
  then
    echo "[package_install_smoke] FAIL -- the exported starter did not answer with the scene's greeting, \"$web_greeting, web\" (result: $web_result)" >&2
    exit 1
  fi
  web_bytes="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["totalBytes"])' "$web_export_dir/kanama-web/export-report.json")"
  echo "[package_install_smoke] web: exportWeb and the starter in Chrome from the package alone ($web_bytes bytes served): $web_export_dir"

  # A bridge of another protocol than the processor's (an addon unzipped over another Kanama's) must stop exportWeb
  # before Godot runs, with its line. The export above stays as it was: the check runs before build/web-export is touched.
  web_bridge="$project_dir/addons/kanama/web/kanama-web-bridge.js"
  cp "$web_bridge" "$work_dir/kanama-web-bridge.js.orig"
  sed 's/const KANAMA_WEB_PROTOCOL_VERSION = /const KANAMA_WEB_PROTOCOL_VERSION = 9/' "$work_dir/kanama-web-bridge.js.orig" >"$web_bridge"
  web_mismatch_log="$work_dir/web-mismatch.log"
  echo "[package_install_smoke] web: ./gradlew exportWeb with a bridge of another protocol"
  web_mismatch_status=0
  run_bounded 1800 "$project_dir/gradlew" "${web_args[@]}" >"$web_mismatch_log" 2>&1 || web_mismatch_status=$?
  cp "$work_dir/kanama-web-bridge.js.orig" "$web_bridge"
  if [[ "$web_mismatch_status" -eq 0 ]] || ! grep -q "kanama-web-bridge.js speaks Kanama Web protocol 9" "$web_mismatch_log"; then
    tail -n 40 "$web_mismatch_log" >&2
    echo "[package_install_smoke] FAIL -- exportWeb accepted a bridge of another protocol than the processor's (log: $web_mismatch_log)" >&2
    exit 1
  fi
  echo "[package_install_smoke] web: a bridge of another protocol stops exportWeb, naming it"
fi

echo "[package_install_smoke] PASS"
