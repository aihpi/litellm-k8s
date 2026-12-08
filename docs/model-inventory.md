# Model Inventory

Models deployed via [models/kustomization.yaml](../models/kustomization.yaml). All services listen on port 8000. Register new models with LiteLLM via [scripts/sync-models-to-db.sh](../scripts/sync-models-to-db.sh) (see [Adding Models](adding-models.md)).

Per-token costs for every model below are in [Model Pricing](model-pricing.md); the registry payloads live in [scripts/model-catalog.json](../scripts/model-catalog.json).

**Where each model is registered.** Only 6 of the 14 are in `config.yaml`; the rest exist solely as DB rows. This is intentional — the direction of travel is DB-as-source-of-truth, and listing a model in both places creates two router deployments (see [Model Pricing](model-pricing.md#keep-configyaml-and-the-catalog-in-sync)).

| | config.yaml + DB | config.yaml only | DB only |
| --- | --- | --- | --- |
| Models | `llama-3-3-70b`, `gpt-oss-120b`, `qwen-3-5-9b`, `octen-embedding-8b`, `qwen-image-edit` | `gemma-4-31b` | `granite-4-h-tiny`, `ministral-3-14b`, `qwen3-omni`, `qwen3-vl-32b`, `qwen3-vl-embedding-8b`, `minilm-embedding`, `qwen3-8-27b`, `qwen3-reranker-4b`, `gemma-4-31b-reasoning`, `whisper-large-v3` |
| Costs set in | both, kept identical | config.yaml and [model-catalog.json](../scripts/model-catalog.json), kept identical | [model-catalog.json](../scripts/model-catalog.json) |

`gemma-4-31b-reasoning` is not a separate deployment but a second LiteLLM name on gemma-4-31b, with thinking switched on (see the table below). It was the DB twin of `gemma-4-31b`, renamed on 2026-12-03. Until then `gemma-4-31b` had two router deployments that differed in `merge_reasoning_content_in_choices`, and streaming clients that enabled thinking got `<think>` in `content` on about half of their requests. Running `sync-models-to-db.sh --all` would create a DB twin of `gemma-4-31b` again.

Not registered with LiteLLM: `dinov3-embeddings-api` — deployed and serving, but its usage is entirely unlogged.

| Model | Service | Notes |
| --- | --- | --- |
| llama-3-3-70b | llama-3-3-70b-service | Llama 3.3 70B FP8, 32K context, single H100 |
| gemma-4-31b | gemma-4-31b-service | Gemma 4 31B instruct. Thinking off by default: `enable_thinking` in the chat template defaults to false. A client can turn it on per request with `chat_template_kwargs: {"enable_thinking": true}`. Output capped at 8192 tokens, thinking included (see deployment.yaml) |
| gemma-4-31b-reasoning | gemma-4-31b-service | Same deployment as gemma-4-31b, thinking on: DB row with `extra_body.chat_template_kwargs.enable_thinking: true`. The reasoning comes back separately in `reasoning_content` (`merge_reasoning_content_in_choices: false`). A client that sends its own `chat_template_kwargs` replaces the whole object, so it must include `enable_thinking: true` to keep thinking on |
| gpt-oss-120b | gpt-oss-120b-service | GPT-OSS 120B (`openai/gpt-oss-120b`, native MXFP4), 128K context, KV-cache CPU offload tier; LoRA disabled (MoE+LoRA bug, see deployment.yaml) |
| granite-4-h-tiny | granite-4-h-tiny-service | Granite 4 tiny instruct |
| ministral-3-14b | ministral-3-14b-service | 14B instruct, tensor parallel on 2x A30; LoRA adapters enabled with auto-discovery |
| qwen-3-5-9b | qwen-3-5-9b-service | Qwen 3.5 9B; thinking mode disabled proxy-wide by default |
| qwen3-vl-32b | qwen3-vl-32b-service | Qwen3 VL 32B vision-language model |
| qwen3-omni | qwen3-omni-service | Qwen3 Omni multimodal (vllm-omni image) |
| qwen3-8-27b | qwen3-8-27b-service | Qwen3.8 27B FP8, 128K context, single H100; routed via `hosted_vllm/` |
| qwen-image-edit | qwen-image-edit | Image editing; routed via custom `aihpi-provider` in the LiteLLM fork |
| octen-embedding-8b | octen-embedding-8b-service | Embedding model (4096 dims) |
| qwen3-vl-embedding-8b | qwen3-vl-embedding-8b-service | Vision-language embedding model |
| qwen3-reranker-4b | qwen3-reranker-4b-service | Cross-encoder reranker (Qwen3-Reranker-4B, BF16) on one A30. Cohere-style `/v1/rerank` via `hosted_vllm/`, 16K tokens max per query+document pair. Spend logs 0 for now, see [Model Pricing](model-pricing.md#caveats-worth-knowing-before-you-trust-a-number) |
| whisper-large-v3 | whisper-large-v3-service | Speech recognition (`openai/whisper-large-v3`) on one A30, vLLM 0.20.0. OpenAI-style `/v1/audio/transcriptions`; plain Whisper, no speaker diarization. The pod installs the vLLM audio extra at start (see deployment.yaml) |
| minilm-embedding | minilm-embedding-service | all-MiniLM-L6-v2 on text-embeddings-inference (CPU) |
| dinov3-embeddings-api | dinov3-embeddings-api-service | Image embeddings (DINOv3); custom API (`images: [...]` payload), **not** OpenAI-compatible, not registered in LiteLLM |
