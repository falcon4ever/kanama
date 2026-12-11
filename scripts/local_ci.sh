#!/usr/bin/env bash
# `-E` so the ERR trap below is inherited by functions, subshells and command
# substitutions. Without it a failure inside `( ... )` exits non-zero with no banner,
# which is the exact "non-zero exit, no visible error" report this trap exists to fix.
set -Eeuo pipefail

bootstrap_build_dir=""
current_stage=""
# Per-stage wall time (task 99, review R15): nothing recorded how long any gate took, so a
# slowdown had nowhere to show up. `stage` closes the previous stage; the summary prints at
# the end and in the failure banner, and lands in build/local-ci-timings.json.
stage_names=()
stage_secs=()
stage_started=0

cleanup() {
  local status=$?
  if [[ -n "$bootstrap_build_dir" && -d "$bootstrap_build_dir" ]]; then
    rm -rf "$bootstrap_build_dir"
  fi
  # The Web stage's temporary starter project goes too, also when that stage failed.
  if [[ -n "${web_starter_root:-}" && -d "$web_starter_root" ]]; then
    rm -rf "$web_starter_root"
  fi
  # The external-addon-install project is removed when its stage passes; a failed run keeps it to inspect.
  if [[ -n "${install_check_dir:-}" && -d "$install_check_dir" && "$status" -ne 0 ]]; then
    echo "[local_ci] exit $status: the external addon install project is kept in $install_check_dir" >&2
  fi
}

# Failure banner. Stages print their own diagnostics, but a failing smoke dumps ~120 lines
# of Godot verbose log afterwards, which buries the one line that says what broke. This
# always fires last, so the reason for the failure is the final thing on screen.
ci_failed() {
  local exit_code="$1" line="$2" command="$3"
  # `-E` propagates ERR into subshells and command substitutions, so a failure inside one
  # would report twice. Only the top-level shell reports; it still fires, because set -e
  # surfaces the subshell's non-zero status here anyway, and its banner is the informative
  # one (the subshell reports the inner fragment, e.g. just `head -n 1`).
  if (( BASH_SUBSHELL != 0 )); then
    return
  fi
  echo >&2
  echo "========================================================================" >&2
  echo "[local_ci] FAILED (exit $exit_code)" >&2
  echo "  stage:   ${current_stage:-<startup>}" >&2
  echo "  command: $command" >&2
  echo "  at:      scripts/local_ci.sh:$line" >&2
  echo >&2
  echo "  This run did NOT pass. Scroll up for the stage output above -- if the" >&2
  echo "  failing stage was a smoke, its diagnostic is repeated at the end of its" >&2
  echo "  own log dump." >&2
  echo "========================================================================" >&2
  close_stage
  print_timings >&2
  # justified: this runs inside the failure banner; the run is already red and the exit code is the original one.
  write_timings_json FAIL || true
}

# Installed before any real work, including the version probe below: a failure there used to
# exit 1 with nothing on screen, which is the same defect this banner exists to fix.
trap 'ci_failed "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT

# Announce a stage and record it, so the failure banner can name what was running.
stage() {
  close_stage
  current_stage="$1"
  stage_started=$SECONDS
  echo "[local_ci] $1"
}

# Record the elapsed seconds of the stage that is currently open (if any).
close_stage() {
  if [[ -n "$current_stage" ]]; then
    stage_names+=("$current_stage")
    stage_secs+=("$((SECONDS - stage_started))")
    current_stage=""
  fi
}

print_timings() {
  local i total=0
  echo "[local_ci] stage timings (seconds):"
  for i in "${!stage_names[@]}"; do
    printf '  %5ds  %s\n' "${stage_secs[$i]}" "${stage_names[$i]}"
    total=$((total + stage_secs[i]))
  done
  printf '  %5ds  total (stages)\n' "$total"
  printf '  %5ds  total (wall)\n' "$SECONDS"
}

# build/local-ci-timings.json: {"stages": [{"stage", "seconds"}...], "status", ...}. Stage
# names carry Godot binary paths, so python3 (already required by the gates) does the JSON.
write_timings_json() {
  local status="$1" path="$ROOT_DIR/build/local-ci-timings.json" i
  mkdir -p "$ROOT_DIR/build"
  for i in "${!stage_names[@]}"; do
    printf '%s\t%s\n' "${stage_secs[$i]}" "${stage_names[$i]}"
  done | python3 -c '
import datetime, json, sys
path, status, wall = sys.argv[1:4]
stages = []
for line in sys.stdin:
    secs, _, name = line.rstrip("\n").partition("\t")
    stages.append({"stage": name, "seconds": int(secs)})
with open(path, "w") as handle:
    json.dump({
        "schemaVersion": 1,
        "gate": "local_ci",
        "status": status,
        "generatedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "wallSeconds": int(wall),
        "totalStageSeconds": sum(s["seconds"] for s in stages),
        "stages": stages,
    }, handle, indent=2)
    handle.write("\n")
' "$path" "$status" "$SECONDS"
  echo "[local_ci] stage timings written to $path"
}

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/gate_skip.sh
source "$ROOT_DIR/scripts/gate_skip.sh"
HOST_UNAME="$(uname -s)"
kanama_version="$(sed -nE 's/^version = "([^"]+)"/\1/p' "$ROOT_DIR/build.gradle.kts" | head -n 1)"

ensure_gdextension_header() {
  local godot_bin="$1"
  local header_file="$ROOT_DIR/gdextension/gdextension_interface.h"
  local tmp_dir

  if [[ -f "$header_file" ]]; then
    return
  fi

  echo "[local_ci] missing gdextension_interface.h; dumping from: $godot_bin"
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/kanama_gdextension_header.XXXXXX")"
  (
    cd "$tmp_dir"
    "$godot_bin" --headless --log-file "$tmp_dir/godot-gdextension-interface.log" --dump-gdextension-interface
  )
  mkdir -p "$ROOT_DIR/gdextension"
  cp "$tmp_dir/gdextension_interface.h" "$header_file"
  rm -rf "$tmp_dir"
}

usage() {
  cat <<'EOF'
usage: scripts/local_ci.sh [--skip-docs] [--skip-bootstrap] [--skip-web] /path/to/godot [more_godot_binaries...]

Runs local CI-style checks:
  - Gradle build/sync
  - static lint: shellcheck over the gate scripts, ESLint over the Web drivers
  - optional CMake bootstrap build
  - optional mkdocs strict build
  - Web Kotlin/Wasm compile + fail-loud gameplay coverage gate + smoke scaffold
  - runtime smoke for each Godot binary
  - @Tool editor execution smoke for each Godot binary
  - hot-reload smoke for each Godot binary

The heavy in-browser Web export smoke (a real Godot export driven in Chrome/
Firefox/Safari) is a separate gate: scripts/web_export_smoke.sh.

You can also provide one Godot binary with KANAMA_GODOT_BIN.
EOF
}

skip_docs=0
skip_bootstrap=0
skip_web=0
godot_bins=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)
      usage
      exit 0
      ;;
    --skip-docs)
      skip_docs=1
      shift
      ;;
    --skip-bootstrap)
      skip_bootstrap=1
      shift
      ;;
    --skip-web)
      skip_web=1
      shift
      ;;
    --*)
      echo "[local_ci] unknown option: $1" >&2
      usage
      exit 2
      ;;
    *)
      godot_bins+=("$1")
      shift
      ;;
  esac
done

if [[ ${#godot_bins[@]} -eq 0 && -n "${KANAMA_GODOT_BIN:-}" ]]; then
  godot_bins+=("$KANAMA_GODOT_BIN")
fi

if [[ ${#godot_bins[@]} -eq 0 ]]; then
  echo "[local_ci] missing Godot binary" >&2
  usage
  exit 2
fi

case "$HOST_UNAME" in
  MINGW*|MSYS*|CYGWIN*)
    if command -v cygpath >/dev/null 2>&1; then
      for i in "${!godot_bins[@]}"; do
        godot_bins[$i]="$(cygpath -u "${godot_bins[$i]}")"
      done
    fi
    ;;
esac

for godot_bin in "${godot_bins[@]}"; do
  if [[ ! -x "$godot_bin" ]]; then
    echo "[local_ci] Godot binary is not executable: $godot_bin" >&2
    exit 2
  fi
done

echo "[local_ci] repo: $ROOT_DIR"
if [[ -z "$kanama_version" ]]; then
  echo "[local_ci] could not determine Kanama version from build.gradle.kts" >&2
  exit 1
fi
ensure_gdextension_header "${godot_bins[0]}"

# JVM unit tests across all modules. The root runtime is one KMP module since task 104 step 3, so
# its tests are `jvmTest`, not `test`; `gradlew test` reaches neither it nor :kanama-common-api
# (also KMP) -- which is how GodotBackendContractTest (1,100 lines) and the
# checkPlatformBackendContract descriptor check had never run in CI (task 99, review R16). `test`
# stays in the list for the JVM modules (:processor, :annotations, :project-scripts). The iOS
# @Export get/set parity contract (task 46) lives in src/jvmTest with the type tests.
stage "JVM unit tests + kanama-common-api contract"
"$ROOT_DIR/gradlew" -p "$ROOT_DIR" jvmTest test \
  :kanama-common-api:jvmTest :kanama-common-api:checkPlatformBackendContract

# buildSrc holds build logic with unit tests (the iOS source-line table generator, task 131 item
# 13); Gradle compiles buildSrc for every build but no longer runs its tests, so they run here.
stage "buildSrc unit tests + formatting"
"$ROOT_DIR/gradlew" -p "$ROOT_DIR/buildSrc" test ktfmtCheck

stage "Android remap buildSrc unit tests (task 138 item 28)"
# android/godot-plugin/buildSrc holds the PanamaPort remap and its comment stripper; its Python mirror
# (check_android_remap_sources.py, below) is held to the same inputs.
"$ROOT_DIR/gradlew" -p "$ROOT_DIR/android/godot-plugin/buildSrc" test

stage "public docs local-path guard"
if git -C "$ROOT_DIR" grep -nE '(/Users/[[:alnum:]_.-]+|/home/[[:alnum:]_.-]+|lmuller)' -- \
  README.md AGENTS.md CLAUDE.md docs CONTRIBUTING.md templates example_project; then
  echo "[local_ci] tracked public docs/templates must not contain local machine paths or personal checkout names" >&2
  exit 1
fi

stage "validate Godot API constants"
python3 "$ROOT_DIR/scripts/validate_godot_api.py"

stage "API wrapper coverage report"
python3 "$ROOT_DIR/scripts/api_wrapper_coverage.py"

stage "API wrapper coverage docs check"
python3 "$ROOT_DIR/scripts/api_wrapper_coverage.py" --markdown "$ROOT_DIR/docs/reference/generated/api-coverage.md" --check

stage "API wrapper generator report docs check"
python3 "$ROOT_DIR/scripts/api_wrapper_generator_report.py" --markdown "$ROOT_DIR/docs/reference/generated/wrapper-generator-report.md" --check

stage "enum migration table docs check (task 128 A)"
# docs/reference/generated/enum-migration.md maps every pre-0.5 enum constant to its typed spelling,
# through the generator's one naming function and the frozen prefix lock.
python3 "$ROOT_DIR/scripts/migrate_enum_constants.py" --table "$ROOT_DIR/docs/reference/generated/enum-migration.md" --check

stage "iOS handwritten report docs check"
# docs/reference/generated/ios-backend-handwritten.md is derived from the KANAMA-IOS-* markers (task 138 item 15);
# regenerate with the same command minus --check.
python3 "$ROOT_DIR/scripts/ios_handwritten_report.py" --check

stage "gates index docs check"
# docs/reference/generated/gates.md is derived from this file's stage lines, the workflows and the
# gate ledger (task 99); regenerate with the same command minus --check.
python3 "$ROOT_DIR/scripts/generate_gates_index.py" --markdown "$ROOT_DIR/docs/reference/generated/gates.md" --check

stage "red-run mutations still apply"
# The slow red-run cases only run in the nightly; this checks in seconds that every fixed edit they make still
# finds its text, so renaming a variable a case edits fails here instead of a day later.
python3 "$ROOT_DIR/scripts/gate_red_runs.py" --check-mutations

# The stage name carries the pin, so it does not go stale at a bump (the index page shows `<pin>`).
godot_pin="$(sed -nE 's/^kanamaGodotVersion=(.+)$/\1/p' "$ROOT_DIR/gradle.properties" | tr -d '[:space:]')"
stage "wrapper KDoc staleness check ($godot_pin)"
# Guarded: KDoc is synced from Godot's doc/classes (see docs/contributing/wrapper-maintenance.md
# "Docs version pin"). Runners without a Godot source checkout skip this instead of failing.
kdoc_docs="${GODOT_DOCS:-}"
for candidate in "$HOME/godot-projects/godot/doc/classes" "$HOME/dev/godot/doc/classes"; do
  if [[ -z "$kdoc_docs" && -d "$candidate" ]]; then
    kdoc_docs="$candidate"
  fi
done
if [[ -n "$kdoc_docs" && -d "$kdoc_docs" ]]; then
  python3 "$ROOT_DIR/scripts/sync_kdoc_from_godot_docs.py" --godot-docs "$kdoc_docs" --check
else
  # CI has no Godot source checkout: ci.yml lists kdoc-staleness in KANAMA_ALLOW_SKIP, so the skip is explicit there.
  gate_skip kdoc-staleness "no Godot doc/classes checkout found (set GODOT_DOCS to enable)" || exit 1
fi

stage "API shell wrapper generator coverage check"
PYTHONPATH="$ROOT_DIR/scripts" python3 "$ROOT_DIR/scripts/generate_api_shell_wrappers.py" \
  --from-skip-report "$ROOT_DIR/build/wrapper-generator/skips.txt" --dry-run --fail-if-candidates

stage "wrapper MethodBind signature audit"
python3 "$ROOT_DIR/scripts/audit_wrapper_signatures.py"

stage "exact wrapper ABI policy audit"
PYTHONPATH="$ROOT_DIR/scripts" python3 "$ROOT_DIR/scripts/audit_wrapper_abi_policy.py" --strict

stage "API wrapper inheritance audit"
PYTHONPATH="$ROOT_DIR/scripts" python3 "$ROOT_DIR/scripts/audit_api_wrapper_inheritance.py"

stage "singleton RefCounted lifetime audit"
python3 "$ROOT_DIR/scripts/audit_singleton_refcounted_policy.py"

stage "conservative wrapper generator fixture"
python3 "$ROOT_DIR/scripts/check_wrapper_generator.py"

stage "generated property coverage gate"
python3 "$ROOT_DIR/scripts/check_property_coverage.py"

stage "iOS no-silent-stubs check"
python3 "$ROOT_DIR/scripts/check_ios_no_silent_stubs.py"

stage "Godot version pin consistency"
python3 "$ROOT_DIR/scripts/check_godot_version_pin.py"

stage "Kotlin/KSP pin consistency"
# The release kit, the KSP processor, the Android plugin build and version-support.md restate the
# root build.gradle.kts Kotlin/KSP versions; a bump that misses one fails here.
python3 "$ROOT_DIR/scripts/check_kotlin_pins.py"

stage "kit version pin lockstep"
# A kit carries prebuilt artifacts beside build files that restate the checkout's pins (task 135 item 5).
python3 "$ROOT_DIR/scripts/check_kit_version_pins.py"

stage "GDExtension modernization + backend convergence"
python3 "$ROOT_DIR/scripts/check_gdextension_modernization.py"

stage "native call surface prewarm audit"
python3 "$ROOT_DIR/scripts/check_native_call_surface.py"

stage "claim audit (task 85 aggregator)"
# ONE place that lists the claim checks. Individual stages used to be added here one
# incident at a time, which is how a check can quietly stop being listed. The aggregator
# reports what it SKIPPED as loudly as what it checked, and fails if everything was
# skipped. KANAMA_TASKS_DIR is optional: that repo is local-only, so CI skips it and says so.
"$ROOT_DIR/scripts/audit_claims.sh"

stage "web callback flush audit"
python3 "$ROOT_DIR/scripts/check_web_callback_flush.py" --main \
  "$ROOT_DIR/web-runtime/src/wasmJsMain/kotlin/net/multigesture/kanama/web/Main.kt"

stage "vararg ptrcall audit"
python3 "$ROOT_DIR/scripts/audit_vararg_ptrcalls.py"

stage "type marshal coverage audit"
python3 "$ROOT_DIR/scripts/type_coverage_audit.py"

stage "generator call-shape policy audit"
PYTHONPATH="$ROOT_DIR/scripts" python3 "$ROOT_DIR/scripts/audit_generator_shape_policy.py"

stage "generator object policy audit"
PYTHONPATH="$ROOT_DIR/scripts" python3 "$ROOT_DIR/scripts/audit_generator_object_policy.py"

stage "ptrcall helper layout ABI audit"
python3 "$ROOT_DIR/scripts/audit_ptrcall_helper_layouts.py"

stage "builtin storage size ABI audit"
python3 "$ROOT_DIR/scripts/audit_builtin_storage_sizes.py"

stage "Variant marshalling policy audit"
python3 "$ROOT_DIR/scripts/audit_variant_marshalling_policy.py"

stage "GodotObject script-path audit"
python3 "$ROOT_DIR/scripts/audit_godot_object_script_paths.py"

stage "runtime node/RPC guardrail audit"
python3 "$ROOT_DIR/scripts/audit_runtime_node_lookups.py" "$ROOT_DIR/example_project"

stage "replicated script-property guardrail audit"
python3 "$ROOT_DIR/scripts/audit_replicated_script_properties.py" "$ROOT_DIR/example_project"

stage "value-type builtin parity audit"
python3 "$ROOT_DIR/scripts/audit_value_type_wrappers.py" --strict

stage "value-type builtin operators and methods generated (task 134 B)"
python3 "$ROOT_DIR/scripts/generate_builtin_ops.py" --check

stage "builtin operator/method coverage (task 134 B)"
python3 "$ROOT_DIR/scripts/check_builtin_coverage.py"

stage "ObjectCalls member/name parity (desktop vs iOS)"
python3 "$ROOT_DIR/scripts/check_objectcalls_parity.py"

stage "API exercise inventory drift"
# docs/reference/generated/api-exercise.md classifies every ObjectCalls helper the shared tree calls
# by how a generated exercise row can observe it (static, property pair, const oracle, singleton,
# reach only, excluded). Fails when the page is stale, when scripts/api_exercise_policy.py names a
# class or method the API lacks, and when a referenced helper is classified by nothing; regenerate
# with --report.
python3 "$ROOT_DIR/scripts/generate_api_exercise.py" --check

stage "no default argument on an expect declaration (task 117 D24)"
# Android compiles a copy of the common + JVM sources with every *.expect.kt skipped and `actual`
# stripped, so a default declared only on an `expect` does not exist on that lane: callers that
# omit the argument compile on desktop and iOS and fail on Android. Overloads instead.
python3 "$ROOT_DIR/scripts/check_expect_no_defaults.py"

stage "runtime sources survive the Android source remap (task 131)"
# Android compiles a textual copy of src/jvmMain + src/commonMain with `.invoke(` rewritten to
# `.invokeWithArguments(` for MethodHandles; a Kotlin function value called with `.invoke(` breaks
# that build, and only an Android build ran the audit that sees it. This replays the remap here.
python3 "$ROOT_DIR/scripts/check_android_remap_sources.py"

stage "no public member an expect lacks on an actual (task 117 D1)"
# The compiler forces every expect member to have an actual, but lets an actual class/object carry
# extra PUBLIC members silently: API on one platform only. This is the one-sided-member check of the
# retired check_wrapper_parity.py, now against the expect (ObjectCalls excluded; its parity gate
# above owns it).
python3 "$ROOT_DIR/scripts/check_actual_public_surface.py"

stage "typed Godot enums and required returns (task 128 A)"
# Every enum/bitfield slot of the api tree uses its value class (no raw Long), a `meta: "required"`
# object return is non-null and goes through requireGodotReturn (others stay nullable), no generated
# top-level name shadows a Kotlin default import or a public Kanama type, and every emitted value name
# is the naming function under the frozen prefix lock.
python3 "$ROOT_DIR/scripts/check_typed_enums.py"

stage "public API signatures vs snapshot (task 126)"
# Every public declaration of the API (shared native tree, native + Web value types, the jvm/ios
# per-platform api files, Web wrappers + facades) is held to api-snapshots/*.txt. A removed or
# changed signature is a source break: it fails here until a `- **Source break:**` line in
# CHANGELOG.md `## Unreleased` names its owner and the snapshots are regenerated with --write
# (additions and source-compatible changes only need --write); a public declaration without a
# visible type fails too.
python3 "$ROOT_DIR/scripts/check_public_signature_changes.py"

stage "virtual-method signature table drift (task 128 B)"
# processor/.../virtual-signatures.tsv is generated from extension_api.json (every engine virtual's
# Godot types, the `required` return marker); the processor validates @OverrideVirtual against it,
# including the typed enum slots. A hand edit or an un-regenerated API bump fails here.
python3 "$ROOT_DIR/scripts/generate_virtual_signature_table.py" --check

stage "engine method-name table drift (task 133 B)"
# processor/.../engine-methods.tsv lists every class's own non-virtual method names from
# extension_api.json; the processor refuses a public script function whose Godot name would
# shadow one of the attached class's engine methods (`fun queueFree()` -> queue_free). A hand edit
# or an un-regenerated API bump fails here.
python3 "$ROOT_DIR/scripts/generate_engine_method_table.py" --check

stage "iOS static-method dispatch (no zero instance reaches a guarded C entry, task 117 P2')"
# A zero instance is the generator's static-method marker (NULL_SEGMENT for an `is_static`
# method) and over twenty kanama_ios_godot_* entry points early-return on it, so a static routed
# through one is a silent no-op on a phone — no Kotlin frame, no log line, a default return. This
# gate holds every guarded entry point to exactly one call site in ObjectCalls.kt: its private
# *Dispatch function, which also calls the entry point's _static sibling.
python3 "$ROOT_DIR/scripts/check_ios_static_dispatch.py"

stage "iOS self-test phases (no scene-init row constructs a class needing a late server)"
# The C matrix and the first Kotlin phase run inside initialize_extensions(SCENE), before Godot creates the
# physics and camera servers; Godot 4.8 made TileMapLayer's and the collision nodes' constructors dereference
# PhysicsServer2D/3D, and the first 4.8 iPhone run died in TileMapLayer::TileMapLayer(). The unsafe set is generated
# from the Godot source (scripts/ios_scene_init_unsafe_classes.json, --regenerate at a bump). With a Godot checkout of
# the pinned version (GODOT_SRC, GODOT_DOCS, or the KDoc stage's fallbacks) the gate also fails when that file is stale;
# without one it prints the named skip ios-unsafe-classes-staleness (allowed in ci.yml, like kdoc-staleness).
python3 "$ROOT_DIR/scripts/check_ios_selftest_phases.py"

stage "iOS read-backs run the Godot method once (no measure-then-fill double call, task 129 D)"
# The old no-arg String / Packed*Array read-backs called the method twice (a NULL-buffer measure,
# then a fill), so FileAccess.get_line / DirAccess.get_next lost a line or an entry on the phone.
python3 "$ROOT_DIR/scripts/check_ios_single_call_returns.py"

stage "iOS shim fault coverage (no guarded early return is silent, task 124)"
# The bridge's default failure mode was silence: 131 exported entry points open with guards that
# returned 0 / -1 / nothing when the API had not resolved, the bind was zero, the instance was
# zero or a C string was NULL — and said nothing, which is how every Godot static reached through
# the shared tree stayed a no-op on iOS for six days behind 205 green self-test checks. Every
# guarded early return now reports to the shim's fault sink; this gate holds the NEXT one to it.
python3 "$ROOT_DIR/scripts/check_ios_shim_faults.py"

stage "iOS PT tag table parity (five copies, task 119 item 30)"
# The ptrcall type tags are the wire protocol of the iOS seam and exist five times (C enum,
# generator dict, generated ObjectCalls region, KanamaIosRuntime, BuiltinTags). The drift gate
# compares the generated region by member NAMES only, so a renumber compiles everywhere and fails
# only at the shim's tag dispatch on a phone. This gate is the comparison.
python3 "$ROOT_DIR/scripts/check_pt_tag_tables.py"

stage "script portability (task 138 item 34)"
# Every script CI can invoke, in any mode, uses the tools both a Mac and the ubuntu runner have: no `rg`/`fd`/`gsed`,
# no `grep -P`, no `sed -i` outside scripts/portable.sh, no bash 4+, no macOS-only command outside the listed device
# paths. kanama#328 failed on `rg: command not found` in a Linux-run mode of a macOS script. --self-test first: it
# proves the tokeniser sees each shape (and ignores comments, quoted text and here-documents) and sed_inplace works.
python3 "$ROOT_DIR/scripts/check_script_portability.py" --self-test
python3 "$ROOT_DIR/scripts/check_script_portability.py"

stage "shell script lint (shellcheck)"
# Hard-required (the unzip/ios_template_preflight precedent): the gate itself
# prints install instructions and exits 2 when shellcheck is absent.
"$ROOT_DIR/scripts/check_shell_lint.sh"

stage "swallowed-failure audit (task 118)"
# Every `|| true`, `2>/dev/null`, `except ...: pass` in the gate scripts is justified in the code (a
# `# justified:` comment) or fatal; the audit table in scripts/README-gates.md is generated from those comments.
python3 "$ROOT_DIR/scripts/audit_swallowed_failures.py"

stage "hand-kept copies: iOS annotations, autoload KSP inputs (task 133 C2)"
python3 "$ROOT_DIR/scripts/check_hand_copies.py"

stage "hand-code budget: every hand-written API file listed and line-ratcheted (task 129)"
python3 "$ROOT_DIR/scripts/check_hand_code_budget.py"

stage "JDK install-location table parity (kanama#277)"
python3 "$ROOT_DIR/scripts/check_jdk_locations_parity.py"

stage "JDWP bootstrap/project-setting guard"
if ! grep -Eq 'debug/jdwp_port' "$ROOT_DIR/bootstrap/bootstrap.c" "$ROOT_DIR/example_project/addons/kanama_tools/plugin.gd" "$ROOT_DIR/templates/starter/addons/kanama_tools/plugin.gd"; then
  echo "[local_ci] JDWP project setting is not wired through bootstrap and editor tools" >&2
  exit 1
fi
if ! grep -Eq 'debug/jdwp_enabled' "$ROOT_DIR/bootstrap/bootstrap.c" "$ROOT_DIR/example_project/addons/kanama_tools/plugin.gd" "$ROOT_DIR/templates/starter/addons/kanama_tools/plugin.gd"; then
  echo "[local_ci] JDWP enable setting is not wired through bootstrap and editor tools" >&2
  exit 1
fi
if grep -Eq 'debug/jdwp_port_editor' "$ROOT_DIR/bootstrap/bootstrap.c" "$ROOT_DIR/example_project/addons/kanama_tools/plugin.gd" "$ROOT_DIR/templates/starter/addons/kanama_tools/plugin.gd"; then
  echo "[local_ci] obsolete JDWP editor project setting should not be registered" >&2
  exit 1
fi
# ProjectSettings.set_initial_value takes two arguments; EditorSettings.set_initial_value takes three.
if grep -Eq 'ProjectSettings\.set_initial_value\([^,]+,[^,]+,' "$ROOT_DIR/example_project/addons/kanama_tools/plugin.gd" "$ROOT_DIR/templates/starter/addons/kanama_tools/plugin.gd"; then
  echo "[local_ci] Godot plugin ProjectSettings.set_initial_value must use the GDScript two-argument form" >&2
  exit 1
fi
if ! grep -Eq 'is_editor_process' "$ROOT_DIR/bootstrap/bootstrap.c"; then
  echo "[local_ci] JDWP editor/game-runner split guard is missing" >&2
  exit 1
fi
if ! grep -Eq 'KANAMA_JDWP_PORT' "$ROOT_DIR/bootstrap/bootstrap.c"; then
  echo "[local_ci] JDWP environment override is missing" >&2
  exit 1
fi
if ! grep -Eq 'tools/java_preflight_enabled' "$ROOT_DIR/example_project/addons/kanama_tools/plugin.gd" "$ROOT_DIR/templates/starter/addons/kanama_tools/plugin.gd"; then
  echo "[local_ci] Java runtime preflight setting is not registered in editor tools" >&2
  exit 1
fi
if ! grep -Fq 'libjvm not found. Kanama desktop runtime requires a JDK 25+' "$ROOT_DIR/bootstrap/bootstrap.c"; then
  echo "[local_ci] native bootstrap missing clear libjvm diagnostic" >&2
  exit 1
fi

stage "Gradle templates configure (starters + documented commands)"
"$ROOT_DIR/scripts/check_gradle_templates_configure.sh"

stage "gradle sync"
"$ROOT_DIR/gradlew" -p "$ROOT_DIR" syncExampleAddonJar

stage "ktfmt formatting check"
# Formats hand-written Kotlin; generated api/ wrappers are excluded in build.gradle.kts.
# Run ./gradlew ktfmtFormat to fix reported files.
"$ROOT_DIR/gradlew" -p "$ROOT_DIR" ktfmtCheck

stage "KSP script-property default literals"
find_project_script_registrar() {
  find "$ROOT_DIR/project-scripts/build" \
    -path "*/generated/ksp/main/kotlin/net/multigesture/kanama/generated/$1" \
    -type f | sort | tail -n 1
}

default_probe_registrar="$(find_project_script_registrar "DefaultProbeScriptScriptRegistrar.kt")"
if [[ ! -f "$default_probe_registrar" ]]; then
  echo "[local_ci] missing generated default-probe registrar" >&2
  exit 1
fi
if ! grep -Eq 'private var defaultAmount: Long = 250' "$default_probe_registrar"; then
  echo "[local_ci] generated default-probe amount did not use the source literal" >&2
  exit 1
fi
if ! grep -Eq 'private var defaultTarget: net\.multigesture\.kanama\.types\.NodePath = net\.multigesture\.kanama\.types\.NodePath\("\.\./SceneTarget3D"\)' "$default_probe_registrar"; then
  echo "[local_ci] generated default-probe NodePath did not use the source literal" >&2
  exit 1
fi
if grep -Eq 'val defaults = DefaultProbeScript\(.*MemorySegment\.NULL' "$default_probe_registrar"; then
  echo "[local_ci] default-probe registrar still constructs a NULL-handle default instance" >&2
  exit 1
fi
hello_script_registrar="$(find_project_script_registrar "HelloScriptScriptRegistrar.kt")"
if [[ ! -f "$hello_script_registrar" ]]; then
  echo "[local_ci] missing generated hello-script registrar" >&2
  exit 1
fi
if ! grep -Eq 'ClassDB\.PropertySpec\("Smoke Properties", VariantType\.NIL, 0, "", 64\)' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property export group is missing" >&2
  exit 1
fi
if ! grep -Eq 'ClassDB\.PropertySpec\("Runtime", VariantType\.NIL, 0, "", 256\)' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property export subgroup is missing" >&2
  exit 1
fi
if ! grep -Eq 'ClassDB\.PropertySpec\("smoke_scene", VariantType\.OBJECT, 17, "PackedScene", 6, "PackedScene"\)' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property PackedScene export metadata is missing" >&2
  exit 1
fi
if ! grep -Eq 'ClassDB\.PropertySpec\("smoke_textures", VariantType\.ARRAY, 23, "24/17:Texture2D", 6\)' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property typed Texture2D array metadata is missing" >&2
  exit 1
fi
if ! grep -Eq 'ClassDB\.PropertySpec\("smoke_resource", VariantType\.OBJECT, 17, "SmokeResource", 6, "SmokeResource"\)' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property custom Resource metadata is missing" >&2
  exit 1
fi
if ! grep -Eq 'ClassDB\.PropertySpec\("smoke_resources", VariantType\.ARRAY, 23, "24/17:SmokeResource", 6\)' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property custom Resource array metadata is missing" >&2
  exit 1
fi
# example_project/name_clash/: script classes named like types the registrar imports (Arena,
# Signals). The build above compiled their registrars; this keeps the fixtures from dropping out.
for clash_script in Arena Signals; do
  if [[ ! -f "$(find_project_script_registrar "${clash_script}ScriptRegistrar.kt")" ]]; then
    echo "[local_ci] missing generated registrar for the name-clash fixture ${clash_script}" >&2
    exit 1
  fi
done
resource_owner_registrar="$(find_project_script_registrar "ResourceOwnerSmokeScriptRegistrar.kt")"
if ! grep -Eq 'ClassDB\.PropertySpec\("smoke_resource", VariantType\.OBJECT, 17, "SmokeResource", 6, "SmokeResource"\)' "$resource_owner_registrar"; then
  echo "[local_ci] generated script-property custom Resource metadata is missing" >&2
  exit 1
fi
self_smoke_registrar="$(find_project_script_registrar "SelfSmokeScriptRegistrar.kt")"
if [[ ! -f "$self_smoke_registrar" ]]; then
  echo "[local_ci] missing generated self-smoke registrar" >&2
  exit 1
fi
# The registrar reaches its class through `import <fqName> as ThisClass` (SCRIPT_TYPE_ALIAS), never by
# its simple name, so a script may be called Arena or Signals (example_project/name_clash/).
if ! grep -Eq 'val kt = ThisClass\(net\.multigesture\.kanama\.api\.GodotHandle\(godotObject\)\)' "$self_smoke_registrar" ||
  ! grep -Fq 'import net.multigesture.kanama.example.SelfSmoke as ThisClass' "$self_smoke_registrar"; then
  echo "[local_ci] generated self-smoke registrar does not construct the KanamaScript base-class example" >&2
  exit 1
fi
# 25 = the example HelloScript's exported properties incl. metadata/tool-button
# entries, the task-32 enum export (smoke_difficulty), the task-38 enum-list
# export (smoke_joints), the task-50 throwing-accessor containment fixture
# (smoke_throwing_setter, smoke_throwing_getter), the MutableList export
# (smoke_mutable_textures), and issue #40 typed Map exports (smoke_scalar_map,
# smoke_region_map, smoke_enum_map, smoke_vector_key_map, smoke_vector_resource_map,
# smoke_mutable_map, smoke_nullable_scalar_map). Bump when the example gains/loses one.
if ! grep -Eq 'propertyCount = 25' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property list count does not include metadata/tool-button entries" >&2
  exit 1
fi
# Task 132: a setter's references belong to the owner's property (the runtime registry), not to the
# Kotlin object, so free releases them after the GC collected it. The Kotlin object releases none.
for retained_property in smoke_scene smoke_resource smoke_resources; do
  if ! grep -Fq "ScriptBridge.retainScriptProperty(godotObject, \"$retained_property\"," "$hello_script_registrar"; then
    echo "[local_ci] generated setter of $retained_property does not register its references (ScriptBridge.retainScriptProperty)" >&2
    exit 1
  fi
done
if grep -Eq 'releaseRefCounted' "$hello_script_registrar"; then
  echo "[local_ci] generated registrar still releases setter references through the Kotlin object" >&2
  exit 1
fi
if ! grep -Eq 'cleanup = \{ cleanupKanamaOwnedProperties\(kt\) \}' "$hello_script_registrar"; then
  echo "[local_ci] generated script-property cleanup hook is missing" >&2
  exit 1
fi
if ! grep -Eq 'closeKanamaOwned\("smoke_scene", kt\.smokeScene\)' "$hello_script_registrar"; then
  echo "[local_ci] generated free-path close of a script-assigned resource is missing" >&2
  exit 1
fi
if grep -Fq 'SmokeResourceScriptRegistrar.cleanupKanamaOwnedProperties' "$hello_script_registrar"; then
  echo "[local_ci] generated custom Resource cleanup must not recursively clean child script properties" >&2
  exit 1
fi
if ! grep -Eq 'BuiltinTypes\.initVariantDictionary\(ret, mapOf\(' "$hello_script_registrar"; then
  echo "[local_ci] generated RPC config must return a Variant-wrapped Dictionary" >&2
  exit 1
fi
if ! grep -Eq 'object HelloScriptMethods' "$hello_script_registrar"; then
  echo "[local_ci] generated method helper object is missing" >&2
  exit 1
fi
if ! grep -Eq 'fun greet\(instance: ThisClass, name: String\): String =' "$hello_script_registrar"; then
  echo "[local_ci] generated direct method helper is missing" >&2
  exit 1
fi
if ! grep -Eq 'fun greet\(target: net\.multigesture\.kanama\.api\.GodotObject, name: String\): String\? =' "$hello_script_registrar"; then
  echo "[local_ci] generated GodotObject method helper is missing" >&2
  exit 1
fi
if ! grep -Eq 'fun resetHealth\(target: net\.multigesture\.kanama\.api\.GodotObject\): Boolean' "$hello_script_registrar"; then
  echo "[local_ci] generated Unit-returning GodotObject method helper is missing" >&2
  exit 1
fi
if ! grep -Eq 'object HelloScriptRpcs' "$hello_script_registrar"; then
  echo "[local_ci] generated RPC sender helper object is missing" >&2
  exit 1
fi
if ! grep -Eq 'fun rpcReplaceSmokeScene\(instance: ThisClass\): net\.multigesture\.kanama\.api\.GodotError =' "$hello_script_registrar"; then
  echo "[local_ci] generated RPC sender helper is missing" >&2
  exit 1
fi
if ! grep -Eq 'fun rpcIdReplaceSmokeScene\(instance: ThisClass, peerId: Long\): net\.multigesture\.kanama\.api\.GodotError =' "$hello_script_registrar"; then
  echo "[local_ci] generated RPC peer-targeted sender helper is missing" >&2
  exit 1
fi
if ! grep -Eq 'fun callLocalReplaceSmokeScene\(instance: ThisClass\)' "$hello_script_registrar"; then
  echo "[local_ci] generated call-local RPC sender helper is missing" >&2
  exit 1
fi

stage "external addon install"
install_check_dir="$(mktemp -d "${TMPDIR:-/tmp}/kanama_local_ci_install.XXXXXX")" # per run: concurrent local_ci runs shared a fixed one
"$ROOT_DIR/gradlew" -p "$ROOT_DIR" installAddonJar \
  "-PkanamaProjectDir=$install_check_dir" \
  "-PkanamaProjectScriptsDir=$ROOT_DIR/example_project"
case "$HOST_UNAME" in
  Darwin) native_artifact="libkanama_bootstrap.dylib" ;;
  Linux) native_artifact="libkanama_bootstrap.so" ;;
  MINGW*|MSYS*|CYGWIN*) native_artifact="kanama_bootstrap.dll" ;;
  *)
    echo "[local_ci] unsupported host platform for native artifact check: $HOST_UNAME" >&2
    exit 1
    ;;
esac
for artifact in kanama.jar kanama-scripts.jar kanama.gdextension kanama.version kanama-scripts.version "$native_artifact"; do
  if [[ ! -f "$install_check_dir/addons/kanama/$artifact" ]]; then
    echo "[local_ci] missing installed artifact: $artifact" >&2
    exit 1
  fi
done
# The user-shaped install carries no API exercise rows (they are built only with -PkanamaApiExercise=true).
python3 "$ROOT_DIR/scripts/generate_api_exercise.py" --check-jar "$install_check_dir/addons/kanama/kanama.jar"
if [[ "$HOST_UNAME" == "Linux" ]]; then
  linux_native="$install_check_dir/addons/kanama/$native_artifact"
  stage "Linux native bootstrap preflight: file"
  if ! file "$linux_native" | grep -E 'ELF .*shared object' >/dev/null; then
    echo "[local_ci] Linux native bootstrap is not an ELF shared object: $linux_native" >&2
    exit 1
  fi
  stage "Linux native bootstrap preflight: ldd"
  if ldd "$linux_native" | grep -E 'not found' >/dev/null; then
    echo "[local_ci] Linux native bootstrap has missing dynamic dependencies" >&2
    ldd "$linux_native" >&2 || true  # justified: diagnostics on a path that already exits 1 just below
    exit 1
  fi
  if command -v readelf >/dev/null 2>&1; then
    stage "Linux native bootstrap preflight: readelf"
    readelf -d "$linux_native" >/dev/null
    if readelf -d "$linux_native" | grep -E '/Users/|/home/' >/dev/null; then
      echo "[local_ci] Linux native bootstrap contains local absolute paths" >&2
      readelf -d "$linux_native" >&2
      exit 1
    fi
  else
    gate_skip linux-readelf "readelf not found; Linux dynamic-section preflight not run" || exit 1
  fi
fi
if ! grep -Eq '^res://addons/kanama/kanama\.gdextension$' "$install_check_dir/.godot/extension_list.cfg"; then
  echo "[local_ci] installAddonJar did not enable the Kanama gdextension" >&2
  exit 1
fi
rm -rf "$install_check_dir"

stage "publish to mavenLocal"
"$ROOT_DIR/gradlew" -p "$ROOT_DIR" publishKanamaToMavenLocal

stage "mavenLocal publication"
maven_local="${KANAMA_MAVEN_LOCAL_REPO:-${HOME}/.m2/repository}/net/multigesture/kanama"
# The root runtime is a KMP module (task 104 step 3) that publishes ONE Maven module: its JVM
# variant under the `kanama` artifactId, with the Gradle metadata a modern consumer resolves
# through. The root KMP publication is disabled, so there is no `kanama-jvm` and no `available-at`
# indirection: `implementation("net.multigesture.kanama:kanama:<version>")` reads these files.
for artifact in \
  "kanama/$kanama_version/kanama-$kanama_version.module" \
  "kanama/$kanama_version/kanama-$kanama_version.jar" \
  "annotations/$kanama_version/annotations-$kanama_version.jar" \
  "annotations/$kanama_version/annotations-$kanama_version-sources.jar" \
  "processor/$kanama_version/processor-$kanama_version.jar" \
  "processor/$kanama_version/processor-$kanama_version-sources.jar"; do
  if [[ ! -f "$maven_local/$artifact" ]]; then
    echo "[local_ci] missing mavenLocal artifact: $artifact" >&2
    exit 1
  fi
done
# The published runtime jar carries no API exercise rows (publish tasks refuse -PkanamaApiExercise=true).
python3 "$ROOT_DIR/scripts/generate_api_exercise.py" --check-jar "$maven_local/kanama/$kanama_version/kanama-$kanama_version.jar"

if [[ $skip_bootstrap -eq 0 ]]; then
  if command -v cmake >/dev/null 2>&1; then
    stage "bootstrap JDK resolution (kanama#277)"
    "$ROOT_DIR/scripts/check_bootstrap_jdk_resolution.sh"

    stage "bootstrap cmake build"
    bootstrap_build_dir="$(mktemp -d "${TMPDIR:-/tmp}/kanama_bootstrap_build.XXXXXX")"
    cmake -S "$ROOT_DIR/bootstrap" -B "$bootstrap_build_dir" -DCMAKE_BUILD_TYPE=Release
    cmake --build "$bootstrap_build_dir" --config Release
  else
    gate_skip bootstrap-cmake "cmake not found; bootstrap JDK resolution + cmake build not run" || exit 1
  fi
else
  echo "SKIP: bootstrap build: --skip-bootstrap was passed"
fi

if [[ $skip_docs -eq 0 ]]; then
  if command -v mkdocs >/dev/null 2>&1; then
    stage "mkdocs strict build"
    (cd "$ROOT_DIR" && mkdocs build --strict)
  else
    echo "[local_ci] install with: pip install -r docs/requirements.txt"
    gate_skip mkdocs "mkdocs not found; docs build not run" || exit 1
  fi
else
  echo "SKIP: docs build: --skip-docs was passed"
fi

if [[ $skip_web -eq 0 ]]; then
  # Web bridge + driver static checks (fast, no browser).
  if command -v node >/dev/null 2>&1; then
    stage "web bridge + driver syntax"
    node --check "$ROOT_DIR/web-runtime/src/webSpikeGodot/assets/kanama-web-bridge.js"
    checked_drivers=0
    for driver in "$ROOT_DIR"/scripts/web/drivers/*.mjs "$ROOT_DIR"/scripts/web/drivers/demos/*.mjs; do
      # An unmatched glob stays literal; a driver list that matches nothing must not pass vacuously.
      if [[ ! -e "$driver" ]]; then
        echo "[local_ci] web driver glob matched nothing: $driver" >&2
        exit 1
      fi
      node --check "$driver"
      checked_drivers=$((checked_drivers + 1))
    done
    echo "[local_ci] node --check: $checked_drivers driver(s)"

    # The bridge's simulated clock is game time, not game time x scripted nodes (task 138 item 33 review).
    stage "web bridge simulated-clock self-test"
    node "$ROOT_DIR/scripts/web/bridge_simtime_selftest.mjs"

    # The bridge refuses a Kotlin/Wasm module it cannot run with one line saying what to do: no module, a
    # runtime its main() did not start, a module of another protocol (task 135 item 5).
    stage "web bridge start self-test"
    node "$ROOT_DIR/scripts/web/bridge_bootstrap_selftest.mjs"

    # The bridge's live-script census counts a script once from its first _ready to its teardown,
    # also after request_ready and when a slot's handle value comes back (task 142 review).
    stage "web bridge live-script census self-test"
    node "$ROOT_DIR/scripts/web/bridge_live_scripts_selftest.mjs"

    # The bridge's RefCounted holds where no browser run reaches them: without a working
    # FinalizationRegistry a snapshot hold or a dropped temporary releases nothing, and the lent cap
    # evicts the least recently wrapped lend and bounds a Variant result, never a typed create().
    stage "web bridge RefCounted-hold self-test"
    node "$ROOT_DIR/scripts/web/bridge_rc_ownership_selftest.mjs"

    # The dodge driver's round logic: a round the player was hit in early is resumed to 4 mobs (the cell
    # does not depend on the RNG), a second hit in a round, a hit before a round's first mob or sooner than
    # a mob can reach the player is red, and every run restarts once and judges both rounds' handle
    # retention between rounds, after a forced collection, so a leak in either round is red. Every mob
    # must be freed (off screen or by the round's queue_free), counted from the bridge's mob scripts,
    # and at least one must free itself off screen (screen_exited).
    stage "web dodge round self-test"
    node "$ROOT_DIR/scripts/web/dodge_restart_selftest.mjs"

    # The tpsdemo driver on a page that answers only between frames (Chrome on SwiftShader on the
    # hosted runner: 11-31 s per frame): an evaluate waits up to PAGE_EVALUATE_TIMEOUT_MS, the input
    # hold and the teardown wait for frames, not only for wall time, and a frozen page still fails
    # inside the cell's budget.
    stage "web tpsdemo slow-page self-test"
    node "$ROOT_DIR/scripts/web/tpsdemo_slow_page_selftest.mjs"

    # Correctness lint over the same drivers (task 86: an unused variable held
    # the Safari envelope's performance section back for two weeks). Pinned
    # install: npm ci against the committed scripts/web lockfile.
    stage "web driver lint (eslint)"
    (
      cd "$ROOT_DIR/scripts/web"
      npm ci --no-audit --no-fund
      ./node_modules/.bin/eslint .
    )
  else
    gate_skip web-node "node not found; web driver syntax check + eslint not run" || exit 1
  fi

  # Export-smoke scaffold self-test against the static fake fixture (no browser).
  stage "web export-smoke scaffold self-test"
  "$ROOT_DIR/scripts/web/scaffold_selftest.sh"

  # The builtin-call ceilings against the recorded pre-fix and measured Chrome/Firefox envelopes (task 138 item 33).
  stage "web budget builtin-call self-test"
  python3 "$ROOT_DIR/scripts/web/check_budgets.py" --self-test

  # Generated Web backend dispatch drift gate (Task 60a): the shared backend
  # contract + Web policy must still render the committed dispatch file.
  stage "web backend dispatch drift gate"
  python3 "$ROOT_DIR/scripts/generate_web_backend.py" \
    --output "$ROOT_DIR/web-runtime/src/wasmJsMain/kotlin/net/multigesture/kanama/web/WebCommonGodotBackend.generated.kt" \
    --check

  # Generated Web wrapper tree drift gate (task 96): the same contract plus the
  # Web-local wrapper policy must still render api/generated/ byte for byte, and
  # no hand-written file under api/ may dispatch an opcode the tree owns.
  stage "web wrapper tree drift gate"
  python3 "$ROOT_DIR/scripts/generate_web_wrappers.py" --check

  # The Web API exercise (task 125 P5): one generated row per Web call shape in the web3d fixture
  # (ApiExerciseProbe.kt) and its report page. Fails when a contract shape has no row, a row names an
  # opcode of another shape or the wrong number of arguments, or a committed output is stale.
  stage "Web API exercise drift"
  python3 "$ROOT_DIR/scripts/generate_web_exercise.py" --check

  # Typed Godot enums on Web (task 128 C): every Web wrapper enum/bitfield slot uses its value
  # class, required returns are non-null, and Web value names equal the shared naming function.
  stage "web typed Godot enums and required returns (task 128 C)"
  python3 "$ROOT_DIR/scripts/check_web_typed_enums.py"

  # Kotlin/Wasm compile + the fail-loud gameplay coverage gate, over a project that is not a demo
  # (task 142): a fresh starter goes through the user path -- the kotlin-src merge, KSP over a real
  # script, the Wasm compile of it, and the generic stageWebProject with its derived expected-sources
  # check, plus a shared script compiled for desktop and Web alike. No Godot or export template.
  # In-process so the run leaves no Kotlin daemon behind.
  stage "web Wasm compile + coverage gate"
  web_starter_root="$(mktemp -d "${TMPDIR:-/tmp}/kanama_local_ci_web_starter.XXXXXX")"
  web_starter_dir="$web_starter_root/starter"
  "$ROOT_DIR/gradlew" -p "$ROOT_DIR" --no-daemon -q createStarterProject \
    "-PkanamaStarterProjectDir=$web_starter_dir"
  # One shared script with the starter's explicit imports, using the delegates, the checked casts
  # and the instancing functions: it must compile for desktop (here) and for the Web (below).
  cp "$ROOT_DIR/scripts/fixtures/shared-script/SharedScriptAccess.kt" "$web_starter_dir/kotlin-src/"
  "$ROOT_DIR/gradlew" -p "$ROOT_DIR" --no-daemon -q installAddonJar \
    "-PkanamaProjectDir=$web_starter_root/desktop-install" \
    "-PkanamaProjectScriptsDir=$web_starter_dir/kotlin-src"
  "$ROOT_DIR/gradlew" -p "$ROOT_DIR" --no-daemon \
    -Pkotlin.compiler.execution.strategy=in-process \
    "-PkanamaWebProjectDir=$web_starter_dir" \
    :web-runtime:compileKotlinWasmJs :web-runtime:stageWebProject :web-runtime:generateWebGameplayCoverage
  rm -rf "$web_starter_root"
else
  echo "SKIP: web checks: --skip-web was passed"
fi

for godot_bin in "${godot_bins[@]}"; do
  stage "runtime smoke: $godot_bin"
  "$ROOT_DIR/scripts/runtime_smoke.sh" "$godot_bin"

  stage "@Tool smoke: $godot_bin"
  "$ROOT_DIR/scripts/tool_smoke.sh" "$godot_bin"

  # The Kotlin edit loop in a real editor with the real build (task 143 item 4): build on save, the class's new
  # members, the inspector, the saved scene, and a compile error. About 75 s; no daemon outlives it.
  stage "editor probes: $godot_bin"
  "$ROOT_DIR/scripts/editor_probe_smoke.sh" "$godot_bin"

  stage "JDK lookup parity, bootstrap.c vs plugin: $godot_bin"
  "$ROOT_DIR/scripts/check_jdk_lookup_parity.sh" "$godot_bin"

  stage "hot reload smoke: $godot_bin"
  "$ROOT_DIR/scripts/hot_reload_smoke.sh" "$godot_bin"

  stage "in-process hot reload smoke: $godot_bin"
  "$ROOT_DIR/scripts/hot_reload_in_process_smoke.sh" "$godot_bin"
done

close_stage
print_timings
write_timings_json PASS
echo "[local_ci] PASS"
