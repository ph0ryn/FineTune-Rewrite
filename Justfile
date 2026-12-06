# Development and CI task entry points.
# CI calls recipes by name and parameters; keep them in sync with
# .github/workflows/check.yml and .github/workflows/release.yml.
set shell := ["bash", "-euo", "pipefail", "-c"]

# Build inputs and paths.
swift_paths := "Package.swift Sources App Tests"
swift_scratch_path := env("SWIFT_SCRATCH_PATH", ".build")
app_derived_data := env("APP_DERIVED_DATA", "DerivedData")
build_jobs := env("BUILD_JOBS", "2")

# Native formatting. The version is pinned so lint results stay reproducible.
# The quotes are part of the value: it is interpolated straight into shell
# commands that forward the patterns to git ls-files.
native_patterns := "'*.h' '*.hpp' '*.cpp' '*.mm'"
clang_format := env("CLANG_FORMAT", "clang-format")
clang_format_version := "21.1.8"

# Shared native test inputs: common_flags, dsp_sources, and verify_fake_hal.
native_test_support := "Tools/NativeTests/nativeTestSupport.sh"

# Check formatting, packaging contracts, Swift unit/contract tests, DSP, and native boundaries.
check configuration="debug": \
  lint \
  (test-unit configuration) \
  (test-contract configuration) \
  (test-dsp configuration) \
  (test-native configuration)

# Show the selected Xcode, Swift, Clang, macOS SDK, and native formatter.
toolchain:
  xcodebuild -version
  xcrun swift --version
  xcrun clang++ --version
  xcrun --sdk macosx --show-sdk-path
  {{ quote(clang_format) }} --version

# Check Swift and native formatting without changing files.
lint: lint-swift lint-native

# Check Swift formatting without changing files.
lint-swift:
  xcrun swift format lint --strict --recursive {{ swift_paths }}

# Check tracked and non-ignored untracked native source formatting.
lint-native: _check-clang-format
  git ls-files --cached --others --exclude-standard -z -- {{ native_patterns }} \
    | xargs -0 {{ quote(clang_format) }} --style=file:.clang-format --dry-run --Werror --

# Format Swift and native sources in place.
format: _check-clang-format format-swift format-native

# Format Swift sources in place.
format-swift:
  xcrun swift format format --in-place --recursive {{ swift_paths }}

# Format tracked and non-ignored untracked native sources in place.
format-native: _check-clang-format
  git ls-files --cached --others --exclude-standard -z -- {{ native_patterns }} \
    | xargs -0 {{ quote(clang_format) }} --style=file:.clang-format -i --

# Build the package in debug or release configuration.
build configuration="debug":
  xcrun swift build --scratch-path {{ quote(swift_scratch_path) }} \
    --jobs {{ quote(build_jobs) }} \
    --configuration {{ quote(configuration) }}

# Run isolated Swift test suites in order (unit, contract, then serialized UI).
test configuration="debug": (test-unit configuration) (test-contract configuration) (test-ui configuration)

# Run a filtered Swift test process and reject an empty match set.
_swift_test configuration filter serialized="false":
  #!/usr/bin/env bash
  set -euo pipefail
  args=(
    --scratch-path {{ quote(swift_scratch_path) }}
    --jobs {{ quote(build_jobs) }}
    --configuration {{ quote(configuration) }}
    --filter {{ quote(filter) }}
  )
  if [[ {{ quote(serialized) }} == "true" ]]; then
    args+=(--no-parallel)
  fi
  # swift test exits 0 when a filter matches nothing, so inspect the output.
  set +e
  output="$(xcrun swift test "${args[@]}" 2>&1)"
  status=$?
  set -e
  printf '%s\n' "$output"
  if (( status != 0 )); then
    exit "$status"
  fi
  if grep -q 'No matching test cases were run' <<<"$output"; then
    printf 'No tests matched filter %s; refusing to treat this as success.\n' {{ quote(filter) }} >&2
    exit 1
  fi

# Run fast, pure unit tests with zero AppKit, WindowServer, HAL, or disk-store dependencies.
test-unit configuration="debug": (_swift_test configuration "DomainTests|ControlTests|AppPresentationContractTests")

# Run DI/I/O boundary, composition wiring, Swift-native ABI, and app-packaging contract tests.
test-contract configuration="debug": test-build-app (_swift_test configuration "PlatformTests|NativeContractTests|AppCompositionTests")

# Run rendered AppKit/View tests in an isolated, serialized process.
test-ui configuration="debug": (_swift_test configuration "AppRenderedTests" "true")

# Run offline DSP and public C ABI scenarios without audio devices.
test-dsp configuration="debug":
  xcrun swift run --scratch-path {{ quote(swift_scratch_path) }} \
    --jobs {{ quote(build_jobs) }} \
    --configuration {{ quote(configuration) }} \
    DSPTests

# Run native stage/slot/levels ownership tests and fake-HAL C boundary tests.
test-native configuration="debug": (test-native-hal configuration)
  #!/usr/bin/env bash
  set -euo pipefail
  scratch={{ quote(swift_scratch_path) }}
  configuration={{ quote(configuration) }}
  jobs={{ quote(build_jobs) }}
  for product in NativeStageTests NativeSlotTests NativeLevelsTests; do
    xcrun swift build --scratch-path "$scratch" --jobs "$jobs" \
      --configuration "$configuration" --product "$product"
  done
  bin_dir="$(xcrun swift build --scratch-path "$scratch" --configuration "$configuration" --show-bin-path)"
  "$bin_dir/NativeStageTests"
  "$bin_dir/NativeSlotTests"
  "$bin_dir/NativeLevelsTests"

# Compile and run the real native C boundary with only the external HAL provider replaced.
test-native-hal configuration="debug":
  #!/usr/bin/env bash
  set -euo pipefail
  source {{ quote(native_test_support) }}
  configuration={{ quote(configuration) }}
  case "$configuration" in
    debug) flags=(-O0 -g) ;;
    release) flags=(-O3 -DNDEBUG -fno-math-errno -fno-trapping-math) ;;
    *) printf 'Expected debug or release configuration.\n' >&2; exit 64 ;;
  esac
  scratch={{ quote(swift_scratch_path) }}
  directory="$scratch/native-hal-$configuration"
  mkdir -p "$directory"
  executable="$directory/NativeHALContractTests"
  link_map="$directory/link-map.txt"
  # Do not link NativeAudio: its real SystemHal provider must be unreachable here.
  xcrun clang++ "${common_flags[@]}" "${flags[@]}" "${dsp_sources[@]}" \
    Sources/NativeAudio/Runtime/NativeRuntime.cpp Tests/NativeHALContractTests/*.cpp \
    "-Wl,-map,$link_map" -framework CoreFoundation -o "$executable"
  verify_fake_hal "$executable" "$link_map"
  "$executable"

# Run all C++ DSP and native boundary suites under ASan and UBSan without physical audio.
test-native-sanitizers:
  #!/usr/bin/env bash
  set -euo pipefail
  # Sanitizer flags are fixed, so this recipe takes no configuration parameter.
  source {{ quote(native_test_support) }}
  directory={{ quote(swift_scratch_path) }}/native-sanitizers
  mkdir -p "$directory"
  sanitizer_flags=(
    -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer
  )
  xcrun clang++ "${common_flags[@]}" "${sanitizer_flags[@]}" "${dsp_sources[@]}" \
    Tools/DSPTests/main.cpp Tools/DSPTests/LoudnessCompatibilityTests.cpp \
    -o "$directory/DSPTests"
  xcrun clang++ "${common_flags[@]}" "${sanitizer_flags[@]}" "${dsp_sources[@]}" \
    Tests/NativeStageTests/main.cpp -o "$directory/NativeStageTests"
  xcrun clang++ "${common_flags[@]}" "${sanitizer_flags[@]}" \
    Tests/NativeRuntimeTests/CallbackSlotsTests.cpp -o "$directory/NativeSlotTests"
  xcrun clang++ "${common_flags[@]}" "${sanitizer_flags[@]}" \
    Tests/NativeRuntimeTests/CoherentLevelsTests.cpp -o "$directory/NativeLevelsTests"
  executable="$directory/NativeHALContractTests"
  link_map="$directory/hal-link-map.txt"
  xcrun clang++ "${common_flags[@]}" "${sanitizer_flags[@]}" "${dsp_sources[@]}" \
    Sources/NativeAudio/Runtime/NativeRuntime.cpp Tests/NativeHALContractTests/*.cpp \
    "-Wl,-map,$link_map" -framework CoreFoundation -o "$executable"
  verify_fake_hal "$executable" "$link_map"
  "$directory/DSPTests"
  "$directory/NativeStageTests"
  "$directory/NativeSlotTests"
  "$directory/NativeLevelsTests"
  "$executable"

# Verify the public app-build artifact contract without building or launching the product app.
test-build-app:
  bash Tests/BuildAppTests/buildAppContractTests.sh

# Opt in to Xcode bundling and local ad-hoc signing, without launching the app.
build-app configuration="debug":
  bash build.sh {{ quote(configuration) }} {{ quote(app_derived_data) }}

# Fail early when clang-format is missing or not the pinned version.
_check-clang-format:
  #!/usr/bin/env bash
  set -euo pipefail
  version="$({{ quote(clang_format) }} --version)"
  case "$version" in
    *"clang-format version {{ clang_format_version }}") ;;
    *) printf 'Expected clang-format %s; found %s\n' '{{ clang_format_version }}' "$version" >&2; exit 1 ;;
  esac
