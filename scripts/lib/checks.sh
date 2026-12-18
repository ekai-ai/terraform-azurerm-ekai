# shellcheck shell=bash
# Check reporting: ✓ fine, ⚠ works but worth fixing, ✗ won't work (counted in
# CHECK_WARNINGS and CHECK_FAILURES).

CHECK_FAILURES=0
CHECK_WARNINGS=0

check_ok() { echo "  ✓ $*"; }
check_warn() {
  echo "  ⚠ $*"
  CHECK_WARNINGS=$((CHECK_WARNINGS + 1))
}
check_fail() {
  echo "  ✗ $*"
  CHECK_FAILURES=$((CHECK_FAILURES + 1))
}
