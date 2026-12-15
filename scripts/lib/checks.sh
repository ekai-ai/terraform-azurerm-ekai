# shellcheck shell=bash
# Check reporting: ✓ fine, ⚠ works but worth fixing, ✗ won't work (counted in
# CHECK_FAILURES).

CHECK_FAILURES=0

check_ok() { echo "  ✓ $*"; }
check_warn() { echo "  ⚠ $*"; }
check_fail() {
  echo "  ✗ $*"
  CHECK_FAILURES=$((CHECK_FAILURES + 1))
}
