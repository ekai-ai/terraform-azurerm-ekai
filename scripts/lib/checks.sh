# shellcheck shell=bash
# Check reporting: ✓ fine, ⚠ works but worth fixing, ✗ won't work (counted in
# CHECK_WARNINGS and CHECK_FAILURES).

CHECK_FAILURES=0
CHECK_WARNINGS=0
CHECK_PASSED=0

# Colours only on a terminal, and never with NO_COLOR set.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RED=$'\e[31m' C_YELLOW=$'\e[33m' C_GREEN=$'\e[32m' C_OFF=$'\e[0m'
else
  C_RED="" C_YELLOW="" C_GREEN="" C_OFF=""
fi

# Passing checks are only listed with PREFLIGHT_VERBOSE=1; the summary counts them.
check_ok() {
  CHECK_PASSED=$((CHECK_PASSED + 1))
  if [[ "${PREFLIGHT_VERBOSE:-0}" == 1 ]]; then echo "  ${C_GREEN}✓${C_OFF} $*"; fi
}
check_warn() {
  echo "  ${C_YELLOW}⚠ $*${C_OFF}"
  CHECK_WARNINGS=$((CHECK_WARNINGS + 1))
}
check_fail() {
  echo "  ${C_RED}✗ $*${C_OFF}"
  CHECK_FAILURES=$((CHECK_FAILURES + 1))
}
