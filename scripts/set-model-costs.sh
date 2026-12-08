#!/bin/bash
set -euo pipefail

# Push per-token costs from scripts/model-catalog.json onto models that are
# ALREADY registered in the LiteLLM DB, via PATCH /model/{model_id}/update.
#
# Why a separate script from sync-models-to-db.sh: /model/new refuses to touch a
# model_name the proxy already knows, so it can't backfill prices onto the
# existing catalog. PATCH can, but only for DB-backed models — rows that come
# from base/litellm/configmap.yaml return 400 ("Cannot edit config-based
# model"). Those get their costs from the configmap's litellm_params instead;
# this script reports them so you can tell the two cases apart.
#
# Why PATCH and not POST /model/update (LiteLLM 1.111.0): POST builds the new
# litellm_params from the request model, not from the stored row. Five booleans
# in GenericLiteLLMParams default to False rather than None, so every POST that
# leaves them out resets them on the row: merge_reasoning_content_in_choices,
# allow_client_keepalive_override, use_in_pass_through, use_litellm_proxy,
# use_xai_oauth. Keys that aren't declared fields (e.g. guardrails) are dropped
# from the row entirely. PATCH starts from the stored params and overlays only
# the keys sent (exclude_unset), so everything else on the row stays as it is.
#
# Placement note: costs go in litellm_params, not model_info. LiteLLM's router
# copies every CustomPricingLiteLLMParams field out of litellm_params into the
# model cost map at load time, so spend tracking picks them up.
#
# Each write makes the proxy reload its model list, so rows whose costs already
# match the catalog are skipped rather than rewritten.
#
# Usage:
#   export LITELLM_MASTER_KEY=sk-...
#   export LITELLM_URL=https://api.aisc.hpi.de   # default http://localhost:4000
#   ./scripts/set-model-costs.sh --dry-run       # preview, no writes
#   ./scripts/set-model-costs.sh

LITELLM_URL=${LITELLM_URL:-http://localhost:4000}
MASTER_KEY=${LITELLM_MASTER_KEY:-}
DRY_RUN=false

if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=true
fi

if [ -z "${MASTER_KEY}" ]; then
  echo "Error: LITELLM_MASTER_KEY is not set." >&2
  exit 1
fi

command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

CATALOG="$(dirname "$0")/model-catalog.json"
[ -f "${CATALOG}" ] || { echo "Error: ${CATALOG} not found." >&2; exit 1; }

model_info=$(curl -sS -f "${LITELLM_URL}/model/info" -H "Authorization: Bearer ${MASTER_KEY}")

updated=0 unchanged=0 skipped=0 config_only=0 failed=0

# One "<model_name>\t<cost_json>" line per catalog entry that defines any *cost*
# field. Not every model is priced per token: qwen-image-edit carries
# input_cost_per_image, and LiteLLM accepts per-second and per-pixel fields too.
# So match on the "cost" substring and forward whatever the catalog defines,
# rather than looking for input/output_cost_per_token specifically.
while IFS=$'\t' read -r name costs; do
  [ -n "${name}" ] || continue

  # A model_name can appear twice in /model/info (once from config.yaml, once
  # from the DB). Only DB-backed rows are updatable, and each has its own id.
  # /model/info doesn't mask cost fields (the "cost" key segment overrides the
  # "token" pattern), so their current values can be compared directly.
  rows=$(jq -c --arg n "${name}" \
    '.data[] | select(.model_name == $n and .model_info.db_model == true)
     | {id: .model_info.id, current: (.litellm_params // {})}' \
    <<<"${model_info}")

  if [ -z "${rows}" ]; then
    if jq -e --arg n "${name}" '.data[] | select(.model_name == $n)' <<<"${model_info}" >/dev/null; then
      echo "config: ${name} (config.yaml model — set costs in base/litellm/configmap.yaml)"
      config_only=$((config_only + 1))
    else
      echo "skip:   ${name} (not registered with the proxy)"
      skipped=$((skipped + 1))
    fi
    continue
  fi

  while IFS= read -r row; do
    [ -n "${row}" ] || continue
    id=$(jq -r '.id' <<<"${row}")

    # Only the cost keys whose stored value differs from the catalog.
    changed=$(jq -c --argjson c "${costs}" \
      '.current as $cur | $c | with_entries(select(.value != $cur[.key]))' <<<"${row}")

    if [ "${changed}" = "{}" ]; then
      echo "same:   ${name} [${id}]"
      unchanged=$((unchanged + 1))
      continue
    fi

    diff=$(jq -r --argjson c "${changed}" \
      '.current as $cur | $c | to_entries | map("\(.key) \($cur[.key] // "unset") -> \(.value)") | join(", ")' \
      <<<"${row}")

    if [ "${DRY_RUN}" = true ]; then
      echo "dry:    ${name} [${id}] ${diff}"
      updated=$((updated + 1))
      continue
    fi

    if curl -sS -f -X PATCH "${LITELLM_URL}/model/${id}/update" \
      -H "Authorization: Bearer ${MASTER_KEY}" \
      -H "Content-Type: application/json" \
      -d "$(jq -cn --argjson c "${changed}" '{litellm_params: $c}')" >/dev/null; then
      echo "update: ${name} [${id}] ${diff}"
      updated=$((updated + 1))
    else
      echo "FAILED: ${name} [${id}]" >&2
      failed=$((failed + 1))
    fi
  done <<<"${rows}"
done < <(jq -r '
  .models[]
  | select(.litellm_params | to_entries | any(.key | test("cost")))
  | [.model_name, (.litellm_params | with_entries(select(.key | test("cost"))) | tojson)]
  | @tsv' "${CATALOG}")

if [ "${DRY_RUN}" = true ]; then verb="would update"; else verb="updated"; fi
echo "done: ${updated} ${verb}, ${unchanged} unchanged, ${skipped} skipped, ${config_only} config-only, ${failed} failed"

if [ "${DRY_RUN}" = false ] && [ "${failed}" -eq 0 ] && [ "${updated}" -gt 0 ]; then
  echo
  echo "Costs now visible to the proxy:"
  # Image models price per image and audio models per second, not per token, so
  # report them on their own line instead of showing a misleading in=$0.0000
  # out=$0.0000.
  curl -sS -f "${LITELLM_URL}/model/info" -H "Authorization: Bearer ${MASTER_KEY}" \
    | jq -r '.data[]
      | [.model_name,
         ((.litellm_params.input_cost_per_token  // .model_info.input_cost_per_token  // 0) * 1000000),
         ((.litellm_params.output_cost_per_token // .model_info.output_cost_per_token // 0) * 1000000),
         (.litellm_params.input_cost_per_image   // .model_info.input_cost_per_image   // 0),
         ((.litellm_params.input_cost_per_second // .model_info.input_cost_per_second  // 0) * 3600)]
      | @tsv' \
    | sort -u \
    | awk -F'\t' '$4 > 0 { printf "  %-24s $%.4f / image\n", $1, $4; next }
                         $5 > 0 { printf "  %-24s $%.4f / audio hour\n", $1, $5; next }
                         { printf "  %-24s in=$%-8.4f out=$%-8.4f / 1M tokens\n", $1, $2, $3 }'
fi

[ "${failed}" -eq 0 ]
