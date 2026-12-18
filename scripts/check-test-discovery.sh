#!/usr/bin/env bash
set -euo pipefail

TEST_ROOT="${TEST_ROOT:-Tests/SMBeeTests}"
MIN_DISCOVERED_TESTS="${MIN_DISCOVERED_TESTS:-1}"
LIST_FILE="${LIST_FILE:-.build/discovered-tests.txt}"
# LIST_INPUT names an existing `swift test --list-tests` output to check instead of running swift
# (bin/ci/test-check-test-discovery feeds fixtures through it).
LIST_INPUT="${LIST_INPUT:-}"

if [[ ! -d "$TEST_ROOT" ]]; then
  echo "TEST_DISCOVERY_ERROR test root not found: $TEST_ROOT" >&2
  exit 1
fi

if [[ -n "$LIST_INPUT" ]]; then
  if [[ ! -f "$LIST_INPUT" ]]; then
    echo "TEST_DISCOVERY_ERROR list input not found: $LIST_INPUT" >&2
    exit 1
  fi
  LIST_FILE="$LIST_INPUT"
  echo "TEST_DISCOVERY_INFO list=$LIST_INPUT"
else
  mkdir -p "$(dirname "$LIST_FILE")"
  echo "TEST_DISCOVERY_INFO command=swift test --list-tests"
  swift test --list-tests | tee "$LIST_FILE"
fi

# SwiftPM has used slightly different separators across XCTest / toolchain versions:
#   Module.Class/testMethod
#   Module.Class.testMethod
# Keep the parser tolerant and only treat lines under SMBeeTests as discovered tests.
# grep -c exits 1 when nothing matches; under pipefail the old `grep | wc -l` ended the script there
# without an error line.
discovered_count=$(grep -cE '(^|[[:space:]])SMBeeTests[./][A-Za-z0-9_]+[./][A-Za-z0-9_]+' "$LIST_FILE" || true)

# Source side, read per *Tests.swift file: the XCTest-style `func test...()` methods and the test
# classes. The package uses XCTest, not swift-testing.
#
# Test methods and classes inside `#if ... #endif` blocks (e.g. `#if canImport(Network)` macOS-only
# NWConnectionTransport tests) are NOT compiled on every platform, so they are excluded: on Linux
# they are compiled out and never discovered, which would otherwise produce a false
# "discovered < source" failure. Counting only unconditional methods yields a lower bound that
# holds on every platform while still catching a newly added *unconditional* test method that
# fails to be discovered, and every unconditional class should appear at least once in
# --list-tests.
#
# A test class is one whose one-line declaration names a base from TEST_CLASS_BASES. Test classes
# inherit SMBeeTestCase (.swiftlint.yml no_direct_xctestcase_subclass), so a new intermediate base
# has to be added here; a file with unconditional test methods but no class matched this way fails,
# which is what points at this list. Not matched (that file then fails the same way): a declaration
# split over lines, a class whose base is another test class, and a file holding only an extension.
# Classes inside `#if` stay outside the class check (issue 197 kept that loss: the user chose the
# small fix). Tests no longer use `#if DEBUG` (SwiftLint no_debug_only_tests, issue 255).
TEST_CLASS_BASES='XCTestCase|SMBeeTestCase|SMBCLIScriptedTransferTestCase'
mapfile -t source_scan < <(
  find "$TEST_ROOT" -name '*Tests.swift' -print0 \
    | xargs -0 -n1 awk -v bases="$TEST_CLASS_BASES" '
        BEGIN { class_re = "^[[:space:]]*((@[A-Za-z_][A-Za-z0-9_]*|final|public|open|internal)[[:space:]]+)*class[[:space:]]+[A-Za-z0-9_]+(<[^>]*>)?[[:space:]]*:([^{]*[^A-Za-z0-9_])?(" bases ")([^A-Za-z0-9_]|$)" }
        /^[[:space:]]*#[[:space:]]*if/    { depth++; next }
        /^[[:space:]]*#[[:space:]]*endif/ { if (depth > 0) depth--; next }
        depth == 0 && /^[[:space:]]*(public[[:space:]]+|internal[[:space:]]+|private[[:space:]]+)?func[[:space:]]+test[A-Za-z0-9_]*[[:space:]]*\(/ { methods++ }
        depth == 0 && $0 ~ class_re {
          match($0, /class[[:space:]]+[A-Za-z0-9_]+/)
          name = substr($0, RSTART, RLENGTH)
          sub(/^class[[:space:]]+/, "", name)
          print "CLASS\t" name
          classes++
        }
        END { print "FILE\t" FILENAME "\t" (methods + 0) "\t" (classes + 0) }'
)

source_test_count=0
source_test_classes=()
files_without_test_class=()
for entry in "${source_scan[@]}"; do
  IFS=$'\t' read -r kind first second third <<<"$entry"
  case "$kind" in
    CLASS) source_test_classes+=("$first") ;;
    FILE)
      source_test_count=$((source_test_count + second))
      if (( second > 0 && third == 0 )); then
        files_without_test_class+=("$first")
      fi
      ;;
  esac
done
if (( ${#source_test_classes[@]} > 0 )); then
  mapfile -t source_test_classes < <(printf '%s\n' "${source_test_classes[@]}" | sort -u)
fi

missing_classes=()
for class_name in "${source_test_classes[@]}"; do
  if ! grep -Eq "(^|[./])${class_name}([./]|$)" "$LIST_FILE"; then
    missing_classes+=("$class_name")
  fi
done

echo "TEST_DISCOVERY_METRIC discovered_tests actual=${discovered_count} source_lower_bound=${source_test_count} min=${MIN_DISCOVERED_TESTS}"
echo "TEST_DISCOVERY_METRIC discovered_classes actual=${#source_test_classes[@]} missing=${#missing_classes[@]}"

if (( discovered_count < MIN_DISCOVERED_TESTS )); then
  echo "TEST_DISCOVERY_ERROR discovered test count ${discovered_count} is below MIN_DISCOVERED_TESTS=${MIN_DISCOVERED_TESTS}" >&2
  exit 1
fi

if (( discovered_count < source_test_count )); then
  echo "TEST_DISCOVERY_ERROR discovered test count ${discovered_count} is below source XCTest method count ${source_test_count}" >&2
  echo "TEST_DISCOVERY_ERROR this usually means a new XCTest method/file is not being discovered" >&2
  exit 1
fi

if (( ${#source_test_classes[@]} == 0 )); then
  echo "TEST_DISCOVERY_ERROR no test class (base ${TEST_CLASS_BASES}) found under ${TEST_ROOT}" >&2
  exit 1
fi

if (( ${#files_without_test_class[@]} > 0 )); then
  printf 'TEST_DISCOVERY_ERROR files with test methods but no class inheriting %s:' "$TEST_CLASS_BASES" >&2
  printf ' %s' "${files_without_test_class[@]}" >&2
  printf '\n' >&2
  exit 1
fi

if (( ${#missing_classes[@]} > 0 )); then
  printf 'TEST_DISCOVERY_ERROR missing test classes in --list-tests:' >&2
  printf ' %s' "${missing_classes[@]}" >&2
  printf '\n' >&2
  exit 1
fi

echo "TEST_DISCOVERY_OK discovered=${discovered_count} source_lower_bound=${source_test_count} classes=${#source_test_classes[@]}"
