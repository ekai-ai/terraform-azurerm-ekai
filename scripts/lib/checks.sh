# shellcheck shell=bash
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/checks.sh — how preflight.sh and self-deploy.sh report checks:
# one line each, ✓ fine, ⚠ works but worth fixing, ✗ won't work.
# CHECK_FAILURES counts the ✗ lines.
# ──────────────────────────────────────────────────────────────────────────────

CHECK_FAILURES=0

check_ok() { echo "  ✓ $*"; }
check_warn() { echo "  ⚠ $*"; }
check_fail() {
  echo "  ✗ $*"
  CHECK_FAILURES=$((CHECK_FAILURES + 1))
}
