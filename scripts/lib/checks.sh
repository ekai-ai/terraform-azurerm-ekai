# shellcheck shell=bash
# Check reporting: ✓ fine, ⚠ works but worth fixing, ✗ won't work (counted in
# CHECK_WARNINGS and CHECK_FAILURES).

CHECK_FAILURES=0
CHECK_WARNINGS=0
CHECK_PASSED=0

# Passing checks are only listed with PREFLIGHT_VERBOSE=1; the summary counts them.
check_ok() {
  CHECK_PASSED=$((CHECK_PASSED + 1))
  if [[ "${PREFLIGHT_VERBOSE:-0}" == 1 ]]; then echo "  ✓ $*"; fi
}
check_warn() {
  echo "  ⚠ $*"
  CHECK_WARNINGS=$((CHECK_WARNINGS + 1))
}
check_fail() {
  echo "  ✗ $*"
  CHECK_FAILURES=$((CHECK_FAILURES + 1))
}
