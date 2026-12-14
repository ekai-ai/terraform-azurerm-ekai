#!/usr/bin/env bash
# Copies Ekai's public ECR images and charts into the ACR with `az acr
# import` (the ACR fetches them itself; nothing passes through this pod).
# Settings come from the environment, see modules/ecr_mirror/main.tf.
set -uo pipefail

failed=0

# retry <command...>: a new managed identity, its federated credential and
# its role assignment can take a few minutes to work after the first apply.
retry() {
  local attempt
  for attempt in 1 2 3 4 5 6; do
    "$@" && return 0
    [ "$attempt" -lt 6 ] && sleep 30
  done
  return 1
}

# AZURE_CLIENT_ID, AZURE_TENANT_ID and AZURE_FEDERATED_TOKEN_FILE come from
# the AKS workload identity webhook.
retry az login --service-principal --username "$AZURE_CLIENT_ID" --tenant "$AZURE_TENANT_ID" \
  --federated-token "$(cat "$AZURE_FEDERATED_TOKEN_FILE")" --output none || exit 1
az account set --subscription "$SUBSCRIPTION_ID" || exit 1

import() { # import <repository>:<tag> [--force]
  echo "import $SOURCE_REGISTRY/$1 -> $ACR_NAME/$PREFIX/$1"
  if ! retry az acr import --name "$ACR_NAME" --source "$SOURCE_REGISTRY/$1" \
    --image "$PREFIX/$1" "${@:2}" --output none; then
    echo "FAILED: $1" >&2
    failed=1
  fi
}

# Image tags move (latest does), so copy them again on every run. --force
# replaces the tag in the ACR when the upstream image changed.
for repo in $IMAGE_REPOSITORIES; do
  for tag in $IMAGE_TAGS; do
    import "$repo:$tag" --force
  done
done

# Chart versions do not move: copy only the versions the ACR does not have.
# ECR Public lists tags with an anonymous token.
alias_path="${SOURCE_REGISTRY#public.ecr.aws/}"
token=$(az rest --method get --skip-authorization-header \
  --url "https://public.ecr.aws/token/" --query token --output tsv) || exit 1
for repo in $CHART_REPOSITORIES; do
  if ! upstream=$(az rest --method get --skip-authorization-header \
    --headers "Authorization=Bearer $token" \
    --url "https://public.ecr.aws/v2/$alias_path/$repo/tags/list?n=1000" \
    --query "tags[]" --output tsv); then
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
