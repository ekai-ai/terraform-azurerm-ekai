#!/usr/bin/env bash
# Copies Ekai's public ECR images and charts into the ACR with `az acr
# import` (the ACR fetches them itself; nothing passes through this pod).
# Settings come from the environment, see modules/ecr_mirror/main.tf.
set -uo pipefail

failed=0

# retry <command...>: a new managed identity, its federated credential and
# its role assignment can take a few minutes to work after the first apply.
# public.ecr.aws also answers many imports with 429 Too Many Requests: the
# ACR fetches anonymously from Azure addresses that other registries share.
# The wait grows with each attempt (RETRY_DELAY seconds, then twice that, up
# to four times), so a throttled import gets about 11 minutes in all.
RETRY_DELAY=${RETRY_DELAY:-30}
retry() {
  local attempt
  for attempt in 1 2 3 4 5 6 7 8; do
    "$@" && return 0
    [ "$attempt" -lt 8 ] && sleep $((RETRY_DELAY * (attempt < 4 ? attempt : 4)))
  done
  return 1
}

# AZURE_CLIENT_ID, AZURE_TENANT_ID and AZURE_FEDERATED_TOKEN_FILE come from
# the AKS workload identity webhook.
retry az login --service-principal --username "$AZURE_CLIENT_ID" --tenant "$AZURE_TENANT_ID" \
  --federated-token "$(cat "$AZURE_FEDERATED_TOKEN_FILE")" --output none || exit 1
az account set --subscription "$SUBSCRIPTION_ID" || exit 1

# import <repository>:<tag>. --force replaces a tag the ACR already has. Without
# it that is an error, which retry would repeat for 11 minutes: for example
# when the ACR finished an import that az reported as failed.
import() {
  echo "import $SOURCE_REGISTRY/$1 -> $ACR_NAME/$PREFIX/$1"
  if ! retry az acr import --name "$ACR_NAME" --source "$SOURCE_REGISTRY/$1" \
    --image "$PREFIX/$1" --force --output none; then
    echo "FAILED: $1" >&2
    failed=1
  fi
}

# ECR Public gives an anonymous token for reads. The pod reads the registry
# from the cluster's own address, so these reads are not throttled.
# --max-time: a read that hangs must not hold up the run.
alias_path="${SOURCE_REGISTRY#public.ecr.aws/}"
token=$(curl -sf --max-time 30 https://public.ecr.aws/token/ | jq -r .token) || exit 1

# upstream_digest <repository>:<tag>: the digest of the tag on public.ecr.aws.
# The azure-cli image has no awk.
upstream_digest() {
  curl -sfI --max-time 30 -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://public.ecr.aws/v2/$alias_path/${1%:*}/manifests/${1##*:}" |
    tr -d '\r' | sed -n 's/^docker-content-digest:[[:space:]]*//Ip'
}

# Image tags move (latest does), so compare the tag on both sides on every
# run. Import only when it moved: every import counts against the
# public.ecr.aws limit and copies the whole image. If the upstream digest
# cannot be read, import anyway.
for repo in $IMAGE_REPOSITORIES; do
  for tag in $IMAGE_TAGS; do
    want=$(upstream_digest "$repo:$tag")
    have=$(az acr repository show --name "$ACR_NAME" --image "$PREFIX/$repo:$tag" \
      --query digest --output tsv 2>/dev/null || true)
    if [ -n "$want" ] && [ "$want" = "$have" ]; then
      echo "up to date: $repo:$tag ($want)"
    else
      import "$repo:$tag"
    fi
  done
done

# Chart versions do not move: copy only the versions the ACR does not have.
for repo in $CHART_REPOSITORIES; do
  if ! upstream=$(curl -sf --max-time 30 -H "Authorization: Bearer $token" \
    "https://public.ecr.aws/v2/$alias_path/$repo/tags/list?n=1000" | jq -r '.tags[]'); then
    echo "FAILED: list the tags of $SOURCE_REGISTRY/$repo" >&2
    failed=1
    continue
  fi
  have=$(az acr repository show-tags --name "$ACR_NAME" --repository "$PREFIX/$repo" \
    --output tsv 2>/dev/null || true)
  for tag in $upstream; do
    grep -qxF -- "$tag" <<<"$have" || import "$repo:$tag"
  done
done

exit "$failed"
