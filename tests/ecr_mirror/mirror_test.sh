#!/usr/bin/env bash
# Runs modules/ecr_mirror/mirror.sh against a fake `az` and a fake `curl`
# (public.ecr.aws) and checks which imports it asks for. No Azure account needed. Run from the repo root:
#   bash tests/ecr_mirror/mirror_test.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/bin"
cat >"$work/bin/az" <<'FAKE'
#!/usr/bin/env bash
echo "az $*" >>"$AZ_LOG"
case "$*" in
  "acr repository show-tags"*) printf '0.1.0\n0.2.0\n' ;;
  # The ACR has the current backend, an old frontend, and no erd yet.
  "acr repository show "*ekai-backend:latest*) echo "sha256:backend-new" ;;
  "acr repository show "*ekai-frontend:latest*) echo "sha256:frontend-old" ;;
  "acr repository show "*) echo "ERROR: manifest not found" >&2; exit 1 ;;
esac
exit 0
FAKE
cat >"$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >>"$AZ_LOG"
case "$*" in
  *"/token/"*) echo '{"token":"anon-token"}' ;;
  *"/tags/list"*) echo '{"name":"ekai-helm/ekai-saas","tags":["0.1.0","0.2.0","0.3.0"]}' ;;
  *"ekai-backend/manifests/latest"*) printf 'HTTP/2 200\r\nDocker-Content-Digest: sha256:backend-new\r\n\r\n' ;;
  *"ekai-frontend/manifests/latest"*) printf 'HTTP/2 200\r\ndocker-content-digest: sha256:frontend-new\r\n\r\n' ;;
  *) exit 22 ;; # an HTTP error, as curl -f reports it
esac
FAKE
# The script runs in the azure-cli image, which has no awk.
printf '#!/bin/sh\necho "awk: command not found" >&2\nexit 127\n' >"$work/bin/awk"
chmod +x "$work/bin/az" "$work/bin/curl" "$work/bin/awk"
echo "federated-token" >"$work/token"

export PATH="$work/bin:$PATH" AZ_LOG="$work/az.log"
export AZURE_CLIENT_ID=client AZURE_TENANT_ID=tenant AZURE_FEDERATED_TOKEN_FILE="$work/token"
export SUBSCRIPTION_ID=sub SOURCE_REGISTRY=public.ecr.aws/s7m9t1b0 ACR_NAME=ekaiacme
export PREFIX=ekai-acme-mirror IMAGE_TAGS=latest CHART_REPOSITORIES=ekai-helm/ekai-saas
export IMAGE_REPOSITORIES="ekai/ekai-backend ekai/ekai-frontend ekai/ekai-erd"

bash "$root/modules/ecr_mirror/mirror.sh"

fail() { echo "FAIL: $1" >&2; cat "$AZ_LOG" >&2; exit 1; }
imports=$(grep '^az acr import' "$AZ_LOG")

! grep -qF "ekai-backend:latest" <<<"$imports" ||
  fail "an image tag whose digest the ACR already has must not be copied again"
grep -qF -- "--source public.ecr.aws/s7m9t1b0/ekai/ekai-frontend:latest --image ekai-acme-mirror/ekai/ekai-frontend:latest --force" <<<"$imports" ||
  fail "an image tag that moved upstream must be copied again with --force"
grep -qF -- "--source public.ecr.aws/s7m9t1b0/ekai/ekai-erd:latest --image ekai-acme-mirror/ekai/ekai-erd:latest --force" <<<"$imports" ||
  fail "an image tag must be copied when its upstream digest cannot be read"
grep -qF -- "--source public.ecr.aws/s7m9t1b0/ekai-helm/ekai-saas:0.3.0 --image ekai-acme-mirror/ekai-helm/ekai-saas:0.3.0 --force --output none" <<<"$imports" ||
  fail "a chart version the ACR does not have must be copied, with --force so that a tag the ACR already has is not an error"
! grep -qF "ekai-saas:0.1.0" <<<"$imports" || fail "a chart version the ACR has must not be copied again"
[ "$(wc -l <<<"$imports")" -eq 3 ] || fail "expected exactly 3 imports"
grep -qF "https://public.ecr.aws/v2/s7m9t1b0/ekai-helm/ekai-saas/tags/list" "$AZ_LOG" ||
  fail "chart versions must be listed from the source registry"

! grep "^curl " "$AZ_LOG" | grep -qv -- "--max-time" || fail "every curl needs --max-time"

echo "mirror_test: pass"
