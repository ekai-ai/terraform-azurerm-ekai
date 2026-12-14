#!/usr/bin/env bash
# Runs modules/ecr_mirror/mirror.sh against a fake `az` and checks which
# imports it asks for. No Azure account needed. Run from the repo root:
#   bash tests/ecr_mirror/mirror_test.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/bin"
cat >"$work/bin/az" <<'FAKE'
#!/usr/bin/env bash
echo "az $*" >>"$AZ_LOG"
case "$1 $2" in
  "rest --method")
    case "$*" in
      *"/token/"*) echo "anon-token" ;;
      *"/tags/list"*) printf '0.1.0\n0.2.0\n0.3.0\n' ;;
    esac ;;
  "acr repository") printf '0.1.0\n0.2.0\n' ;;
esac
exit 0
FAKE
chmod +x "$work/bin/az"
echo "federated-token" >"$work/token"

export PATH="$work/bin:$PATH" AZ_LOG="$work/az.log"
export AZURE_CLIENT_ID=client AZURE_TENANT_ID=tenant AZURE_FEDERATED_TOKEN_FILE="$work/token"
export SUBSCRIPTION_ID=sub SOURCE_REGISTRY=public.ecr.aws/s7m9t1b0 ACR_NAME=ekaiacme
export PREFIX=ekai-acme-mirror IMAGE_TAGS=latest CHART_REPOSITORIES=ekai-helm/ekai-saas
export IMAGE_REPOSITORIES="ekai/ekai-backend ekai/ekai-frontend"

bash "$root/modules/ecr_mirror/mirror.sh"

fail() { echo "FAIL: $1" >&2; cat "$AZ_LOG" >&2; exit 1; }
imports=$(grep '^az acr import' "$AZ_LOG")

grep -qF -- "--source public.ecr.aws/s7m9t1b0/ekai/ekai-backend:latest --image ekai-acme-mirror/ekai/ekai-backend:latest --force" <<<"$imports" ||
  fail "latest of each image must be copied again with --force"
grep -qF -- "--source public.ecr.aws/s7m9t1b0/ekai/ekai-frontend:latest --image ekai-acme-mirror/ekai/ekai-frontend:latest --force" <<<"$imports" ||
  fail "every image repository must be copied"
grep -qF -- "--source public.ecr.aws/s7m9t1b0/ekai-helm/ekai-saas:0.3.0 --image ekai-acme-mirror/ekai-helm/ekai-saas:0.3.0 --output none" <<<"$imports" ||
  fail "a chart version the ACR does not have must be copied, without --force"
! grep -qF "ekai-saas:0.1.0" <<<"$imports" || fail "a chart version the ACR has must not be copied again"
[ "$(wc -l <<<"$imports")" -eq 3 ] || fail "expected exactly 3 imports"
grep -qF "https://public.ecr.aws/v2/s7m9t1b0/ekai-helm/ekai-saas/tags/list" "$AZ_LOG" ||
  fail "chart versions must be listed from the source registry"

echo "mirror_test: pass"
