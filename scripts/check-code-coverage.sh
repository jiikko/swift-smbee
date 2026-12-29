#!/usr/bin/env bash
set -euo pipefail

MIN_LINE_COVERAGE="${MIN_LINE_COVERAGE:-50}"
MIN_FUNCTION_COVERAGE="${MIN_FUNCTION_COVERAGE:-0}"
COVERAGE_JSON="${COVERAGE_JSON:-.build/code-coverage.json}"
COVERAGE_REPORT="${COVERAGE_REPORT:-.build/code-coverage-report.txt}"
COVERAGE_MD="${COVERAGE_MD:-.build/code-coverage.md}"
IGNORE_FILENAME_REGEX="${IGNORE_FILENAME_REGEX:-(/Tests/|/.build/)}"
LLVM_COV="${LLVM_COV:-llvm-cov}"
# Ratchet floors: measured local values (2026-07-11) minus a ~5pt margin for
# runner variance. Raise (never lower) as coverage improves. Override as
# `path=percent,path=percent`.
# Measured: SMB2ReadCodecs 95.84, SMB2Header 93.63, POSIXSocketTransport 89.08, SMBCrypto 100.00, AESCCM 95.77
# Code moved out of SMBClient.swift keeps a floor of its own (issue 0326). Measured 2026-12-23:
#           SMBClient 91.30, SMBSessionHandshake 99.10, SMBNegotiatedSession 100.00, SMBTransferSessionState 99.10,
#           SMBSession+Commands 98.99, SMBSessionDiagnostics 100.00, SMBWireRequest 98.71,
#           SMBResponseValidator 99.15, SMBTransferRequest 100.00 (2026-12-24), SMBCompoundedReadSupport 100.00 (2026-12-29)
CRITICAL_FILE_FLOORS="${CRITICAL_FILE_FLOORS:-SMBClient.swift=86,SMBCompoundedReadSupport.swift=95,SMBSessionHandshake.swift=94,SMBNegotiatedSession.swift=95,SMBSessionDiagnostics.swift=95,SMBWireRequest.swift=94,SMBResponseValidator.swift=94,SMBTransferSessionState.swift=94,SMBTransferRequest.swift=95,SMBSession+Commands.swift=94,SMB2ReadCodecs.swift=90,SMB2Header.swift=88,SMB2CreditWindow.swift=88,POSIXSocketTransport.swift=84,SMBCrypto.swift=95,AESCCM.swift=90}"

if ! command -v "$LLVM_COV" >/dev/null 2>&1; then
  swift_bin=$(command -v swift)
  toolchain_llvm_cov="$(dirname "$swift_bin")/llvm-cov"
  if [[ -x "$toolchain_llvm_cov" ]]; then
    LLVM_COV="$toolchain_llvm_cov"
  else
    echo "CODE_COVERAGE_ERROR llvm-cov not found in PATH or Swift toolchain" >&2
    exit 1
  fi
fi

mkdir -p "$(dirname "$COVERAGE_JSON")"

# E2E/Samba-backed tests run in their dedicated workflows; here they skip themselves without SMBEE_E2E. Not --skip:
# SwiftPM on Linux then passes every other test's name in one argument, over the 128 KiB a Linux argument may take
# (issue 316).
echo "CODE_COVERAGE_INFO command=swift test --enable-code-coverage"
# stdbuf keeps per-test output line-buffered so an intermittent hang (issues/013)
# shows the last started test in CI logs instead of an empty buffer.
if command -v stdbuf >/dev/null 2>&1; then
  stdbuf -oL -eL swift test --enable-code-coverage
else
  swift test --enable-code-coverage
fi

profdata=""
# NOTE: `swift test --show-codecov-path` on recent SwiftPM prints the path to the exported
# coverage JSON (e.g. .build/.../codecov/<Package>.json), NOT the llvm `default.profdata`.
# Passing that JSON to `llvm-cov -instr-profile` fails with "invalid instrumentation profile
# data (bad magic)". Only trust the reported path when it is actually a *.profdata file;
# otherwise fall back to locating default.profdata directly.
if codecov_path=$(swift test --show-codecov-path 2>/dev/null | tail -n 1 | tr -d '[:space:]'); then
  if [[ -n "$codecov_path" && "$codecov_path" == *.profdata && -f "$codecov_path" ]]; then
    profdata="$codecov_path"
  fi
fi

if [[ -z "$profdata" ]]; then
  profdata=$(find .build -path '*codecov*default.profdata' -type f | sort | tail -n 1 || true)
fi

if [[ -z "$profdata" || ! -f "$profdata" ]]; then
  echo "CODE_COVERAGE_ERROR coverage profdata not found" >&2
  exit 1
fi

# Linux SwiftPM usually emits an executable file ending in .xctest. macOS emits an
# .xctest bundle with Contents/MacOS/<binary>. Keep both paths for local reuse.
test_binary=$(find .build -type f -name '*PackageTests.xctest' -perm -111 | sort | tail -n 1 || true)
if [[ -z "$test_binary" ]]; then
  test_binary=$(find .build -path '*.xctest/Contents/MacOS/*' -type f -perm -111 | sort | tail -n 1 || true)
fi

if [[ -z "$test_binary" || ! -f "$test_binary" ]]; then
  echo "CODE_COVERAGE_ERROR XCTest binary not found" >&2
  exit 1
fi

echo "CODE_COVERAGE_INFO llvm_cov=$LLVM_COV"
echo "CODE_COVERAGE_INFO profdata=$profdata"
echo "CODE_COVERAGE_INFO test_binary=$test_binary"

"$LLVM_COV" report "$test_binary" \
  -instr-profile "$profdata" \
  -ignore-filename-regex "$IGNORE_FILENAME_REGEX" \
  | tee "$COVERAGE_REPORT"

# `llvm-cov export` emits JSON via `-format=text` (the confusingly-named default). The value
# `json` is NOT a valid `-format` option ("Cannot find option named 'json'") on the toolchain's
# llvm-cov, so use `text` which produces the JSON payload the python parser below expects.
"$LLVM_COV" export "$test_binary" \
  -format=text \
  -instr-profile "$profdata" \
  -ignore-filename-regex "$IGNORE_FILENAME_REGEX" \
  > "$COVERAGE_JSON"

python3 - "$COVERAGE_JSON" "$MIN_LINE_COVERAGE" "$MIN_FUNCTION_COVERAGE" "$COVERAGE_MD" "$CRITICAL_FILE_FLOORS" <<'PY'
import json
import os
import sys

coverage_json, min_line_raw, min_function_raw, markdown_path, critical_floors_raw = sys.argv[1:6]
min_line = float(min_line_raw)
min_function = float(min_function_raw)

critical_floors = {}
for item in critical_floors_raw.split(","):
    item = item.strip()
    if not item:
        continue
    try:
        filename, floor = item.rsplit("=", 1)
        critical_floors[filename.strip()] = float(floor)
    except ValueError:
        print(f"CODE_COVERAGE_ERROR invalid CRITICAL_FILE_FLOORS entry: {item!r}", file=sys.stderr)
        sys.exit(1)

with open(coverage_json, "r", encoding="utf-8") as handle:
    payload = json.load(handle)

data = payload.get("data") or []
if not data:
    print("CODE_COVERAGE_ERROR llvm-cov export returned no data", file=sys.stderr)
    sys.exit(1)

totals = data[0].get("totals", {})
lines = totals.get("lines", {})
functions = totals.get("functions", {})
regions = totals.get("regions", {})

line_percent = float(lines.get("percent", 0.0))
function_percent = float(functions.get("percent", 0.0))
region_percent = float(regions.get("percent", 0.0))

covered_lines = int(lines.get("covered", 0))
counted_lines = int(lines.get("count", 0))
covered_functions = int(functions.get("covered", 0))
counted_functions = int(functions.get("count", 0))

print(
    "CODE_COVERAGE_METRIC "
    f"line_coverage_percent value={line_percent:.2f} min={min_line:.2f} "
    f"covered={covered_lines} count={counted_lines}"
)
print(
    "CODE_COVERAGE_METRIC "
    f"function_coverage_percent value={function_percent:.2f} min={min_function:.2f} "
    f"covered={covered_functions} count={counted_functions}"
)
print(f"CODE_COVERAGE_METRIC region_coverage_percent value={region_percent:.2f}")

# Render a Markdown report for the GitHub Actions job summary + an uploadable artifact.
def short_name(path):
    # Strip everything up to and including the last "Sources/" so the table shows
    # repo-relative module paths (e.g. SMBee/SMBClient.swift) instead of runner-absolute paths.
    marker = "Sources/"
    idx = path.rfind(marker)
    return path[idx + len(marker):] if idx >= 0 else os.path.basename(path)

status = "✅ pass" if line_percent >= min_line else "❌ below threshold"
md = []
md.append("## Code coverage")
md.append("")
md.append(f"**Line coverage: {line_percent:.2f}%** (min {min_line:.2f}%) — {status}")
md.append("")
md.append(f"- Lines: {covered_lines}/{counted_lines} ({line_percent:.2f}%)")
md.append(f"- Functions: {covered_functions}/{counted_functions} ({function_percent:.2f}%)")
md.append(f"- Regions: {region_percent:.2f}%")
md.append("")
md.append("| File | Lines % | Functions % | Regions % |")
md.append("| --- | ---: | ---: | ---: |")
files = data[0].get("files", []) or []
critical_results = []
files_by_basename = {os.path.basename(entry.get("filename", "")): entry for entry in files}
for entry in sorted(files, key=lambda f: float(f.get("summary", {}).get("lines", {}).get("percent", 0.0))):
    summary = entry.get("summary", {})
    fl = float(summary.get("lines", {}).get("percent", 0.0))
    ff = float(summary.get("functions", {}).get("percent", 0.0))
    fr = float(summary.get("regions", {}).get("percent", 0.0))
    md.append(f"| {short_name(entry.get('filename', '?'))} | {fl:.2f} | {ff:.2f} | {fr:.2f} |")
md.append(f"| **TOTAL** | **{line_percent:.2f}** | **{function_percent:.2f}** | **{region_percent:.2f}** |")

md.append("")
md.append("### Critical file line-coverage floors")
md.append("")
md.append("| File | Lines % | Floor % | Status |")
md.append("| --- | ---: | ---: | :--- |")
for filename, floor in critical_floors.items():
    entry = files_by_basename.get(os.path.basename(filename))
    if entry is None:
        actual = 0.0
        status = "❌ missing"
        print(f"CODE_COVERAGE_ERROR critical file {filename} was not found in coverage export (actual=missing floor={floor:.2f}%)", file=sys.stderr)
    else:
        actual = float(entry.get("summary", {}).get("lines", {}).get("percent", 0.0))
        status = "✅ pass" if actual >= floor else "❌ below threshold"
    critical_results.append((filename, actual, floor, entry is not None and actual >= floor))
    md.append(f"| {filename} | {actual:.2f} | {floor:.2f} | {status} |")
md_text = "\n".join(md) + "\n"

with open(markdown_path, "w", encoding="utf-8") as handle:
    handle.write(md_text)

# GitHub Actions renders $GITHUB_STEP_SUMMARY as Markdown on the job details page.
summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
if summary_path:
    with open(summary_path, "a", encoding="utf-8") as handle:
        handle.write(md_text)

print(f"CODE_COVERAGE_INFO markdown={markdown_path}")

failed = False
if counted_lines <= 0:
    print("CODE_COVERAGE_ERROR no source lines were counted", file=sys.stderr)
    failed = True
if line_percent < min_line:
    print(
        f"CODE_COVERAGE_ERROR line coverage {line_percent:.2f}% is below threshold {min_line:.2f}%",
        file=sys.stderr,
    )
    failed = True
if min_function > 0 and function_percent < min_function:
    print(
        f"CODE_COVERAGE_ERROR function coverage {function_percent:.2f}% is below threshold {min_function:.2f}%",
        file=sys.stderr,
    )
    failed = True
for filename, actual, floor, passed in critical_results:
    if not passed:
        print(
            f"CODE_COVERAGE_ERROR critical file {filename} line coverage {actual:.2f}% is below floor {floor:.2f}%",
            file=sys.stderr,
        )
        failed = True

if failed:
    sys.exit(1)

print("CODE_COVERAGE_OK")
PY
