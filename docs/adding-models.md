# Adding Models

How to deploy a new vLLM model and register it with the LiteLLM gateway.

## 1. Create model manifests

Create a new folder under `models/<model-name>/`. Start from `models/_template/` and update the placeholders.

Each model directory should contain:

| File              | Purpose                                                            |
| ----------------- | ------------------------------------------------------------------ |
| `deployment.yaml` | vLLM container spec with GPU requests                              |
| `service.yaml`    | ClusterIP service exposing the vLLM API (default port 8000)        |
| `configmap.yaml`  | vLLM serving args: model ID, `max-model-len`, `max-num-seqs`, etc. |
| `pvc.yaml`        | PersistentVolumeClaim for HuggingFace model cache                  |

**Placeholders to replace:**

| Placeholder     | Description                       | Example                             |
| --------------- | --------------------------------- | ----------------------------------- |
| `MODEL_NAME`    | App label and `served-model-name` | `llama-3-3-70b`                     |
| `MODEL_ID`      | HuggingFace repo ID               | `nvidia/Llama-3.3-70B-Instruct-FP8` |
| `SERVICE_NAME`  | Kubernetes service name           | `llama-3-3-70b-service`             |
| `PORT`          | Container/service port            | `8000`                              |
| `GPU_COUNT`     | `nvidia.com/gpu` resource limit   | `1`                                 |
| `GPU_PRODUCT`   | Node selector value (optional)    | —                                   |
| `MAX_MODEL_LEN` | vLLM `--max-model-len`            | `32000`                             |

**Important:** Always set `MAX_MODEL_LEN` explicitly. The model's default context length often exceeds available GPU memory for KV cache, causing the pod to crash on startup (see [Troubleshooting](#troubleshooting)).

Register the new directory in `models/kustomization.yaml`, commit, and push.

## 2. Deploy

```bash
ssh aisc-deploy@lx04
cd ~/k8-deployments/litellm-k8s
git pull
kubectl apply -k models
```

This creates/updates the ConfigMap, Service, PVC, and Deployment for all models.

## 3. Check pod status

```bash
kubectl get pods -n litellm
```

If the new pod shows `Running` with `1/1` ready, skip to [step 5](#5-register-with-litellm).

## 4. Debug failures

If the pod shows `Error` or `CrashLoopBackOff`:

```bash
kubectl logs <pod-name> -n litellm
```

### Wrong HuggingFace model ID

```
RepositoryNotFoundError: 404 Client Error.
Repository Not Found for url: https://huggingface.co/openai/llama-3-3-70b/resolve/main/config.json
```

The `MODEL_ID` in the deployment or configmap doesn't exist on HuggingFace. Fix the model ID (e.g., `nvidia/Llama-3.3-70B-Instruct-FP8`), push, then:

```bash
git pull
kubectl apply -k models
```

### KV cache out of memory

```
ValueError: To serve at least one request with the model's max seq len (131072),
20.0 GiB KV cache is needed, which is larger than the available KV cache memory (5.11 GiB).
```

The default context length is too large for available VRAM after loading weights. Add or lower `--max-model-len` in the configmap (e.g., `32000`) and reduce `--max-num-seqs` if needed (e.g., `8`). Push the fix, then:

```bash
git pull
kubectl apply -k models
```

### ConfigMap changes not taking effect

If only the ConfigMap changed but the Deployment spec didn't, Kubernetes won't restart the pod. Force it:

```bash
kubectl rollout restart deploy/<model-name> -n litellm
```

## 5. Verify vLLM startup

Follow the logs until the server is ready:

```bash
kubectl logs <pod-name> -n litellm -f
```

Look for these lines (in order):

```
Loading weights took X seconds
Model loading took X GiB memory
Available KV cache memory: X GiB
GPU KV cache size: X tokens
Maximum concurrency for X tokens per request: X.XXx
Starting vLLM API server on http://0.0.0.0:8000
```

If the model weights are not yet cached on the PVC, the initial download can take 5–30 minutes depending on model size. Subsequent restarts use the cache.

Confirm the service is reachable:

```bash
kubectl get svc -n litellm
```

## 6. Register with LiteLLM

The vLLM pod is now serving, but the LiteLLM gateway doesn't know about it yet. Register the model using one of these methods:

### Option A: LiteLLM UI (recommended)

1. Get the UI password:
   ```bash
   kubectl get secret -n litellm litellm-secret -o jsonpath='{.data.UI_PASSWORD}' | base64 --decode
   ```
2. Go to `http://api.aisc.hpi.de/ui/login/` and log in.
3. Add the model through the UI.

Fill in the input/output cost fields while you're there — a model registered without them logs `spend = 0` (see [Model Pricing](model-pricing.md)).

### Option B: bulk sync (`sync-models-to-db.sh`)

To register every deployed model in one go (fresh DB, disaster recovery, or after adding several models):

```bash
export LITELLM_MASTER_KEY=<your-master-key>
export LITELLM_URL=https://api.aisc.hpi.de
./scripts/sync-models-to-db.sh          # adds models the proxy doesn't know yet
./scripts/sync-models-to-db.sh --all    # also DB-registers models from config.yaml
```

The script is idempotent — model names already known to the proxy are skipped. When you add a new model to the cluster, also add its payload to [scripts/model-catalog.json](../scripts/model-catalog.json) so the registry stays reproducible.

**Include costs in the payload.** Token and embedding models need `input_cost_per_token` and `output_cost_per_token` in `litellm_params`; image models need `input_cost_per_image` instead (LiteLLM checks it before `input_cost_per_pixel`). Without one of these, every request for the model writes `spend = 0` to `LiteLLM_SpendLogs` and it becomes invisible to demand and chargeback reporting. [Model Pricing](model-pricing.md) explains how to source a rate and covers three traps: costs must go in `litellm_params` (not `model_info`), DB rows are changed with `PATCH /model/{model_id}/update` rather than `POST /model/update` (POST resets several boolean params), and YAML needs `5.0e-8` rather than `5e-8` or the value parses as a string. To backfill a model that is already registered, use [scripts/set-model-costs.sh](../scripts/set-model-costs.sh) — `/model/new` skips known names, so it cannot add prices retroactively.

> **Persistence requires two things** (both in place since July 2026): `store_model_in_db: true` under `general_settings` in [base/litellm/configmap.yaml](../base/litellm/configmap.yaml) — the `STORE_MODEL_IN_DB` env var is **ignored** by litellm 1.91.x — and a stable `LITELLM_SALT_KEY` in `litellm-secret`. Without the former, DB models are not loaded at startup; if the salt key (or, when unset, the master key it falls back to) changes, existing DB rows become undecryptable and are silently dropped.

## 7. Test

```bash
curl -sS -H "Authorization: Bearer $LITELLM_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"llama-3-3-70b","messages":[{"role":"user","content":"Hello"}]}' \
  http://api.aisc.hpi.de/v1/chat/completions
```

## Example: Llama 3.3 70B on Hopper (single GPU)

This example walks through the actual deployment of `llama-3-3-70b` on a single H100 GPU, based on the [vLLM Hopper recipe](https://docs.vllm.ai/projects/recipes/en/latest/Llama/Llama3.3-70B.html).

### vLLM recipe baseline

The official recipe provides a `Llama3.3_Hopper.yaml` config:

```yaml
kv-cache-dtype: fp8
async-scheduling: true
no-enable-prefix-caching: true
max-num-batched-tokens: 8192
```

With model `nvidia/Llama-3.3-70B-Instruct-FP8` and `tensor-parallel-size: 1`. This assumes enough VRAM for the full 131K context window.

### What we had to change

The model weights consume ~67.7 GiB, leaving only ~5.1 GiB for KV cache on an 80 GiB GPU. The default `max_seq_len` of 131,072 requires ~20 GiB of KV cache — so the pod crashed on startup with:

```
ValueError: To serve at least one request with the model's max seq len (131072),
20.0 GiB KV cache is needed, which is larger than the available KV cache memory (5.11 GiB).
```

Fix: explicitly set `max-model-len` and reduce `max-num-seqs` in the configmap:

```yaml
# models/llama-3-3-70b/configmap.yaml
kv-cache-dtype: fp8
async-scheduling: true
no-enable-prefix-caching: true
max-num-batched-tokens: 8192
max-model-len: 32000
max-num-seqs: 8
```

### Result

With these settings, the engine reports:

```
Model loading took 67.7 GiB memory and 30.47 seconds
Available KV cache memory: 5.11 GiB
GPU KV cache size: 33,504 tokens
Maximum concurrency for 32,000 tokens per request: 1.05x
```

This means the deployment can handle roughly one full-context (32K) request at a time. For higher concurrency, either lower `max-model-len` further (e.g., 16K gives ~2x concurrency) or use `tensor-parallel-size: 2` across two GPUs to double the available KV cache memory.

### Deployment timeline

The first deploy took ~30 minutes because the model weights (~70 GiB) had to be downloaded from HuggingFace. After that, the PVC cache cut subsequent cold starts to ~30 seconds for weight loading plus ~26 seconds for `torch.compile` warmup.

### Mistakes made along the way

1. **Wrong model ID**: initially configured as `openai/llama-3-3-70b` (doesn't exist). Fixed to `nvidia/Llama-3.3-70B-Instruct-FP8`.
2. **Missing `max-model-len`**: used the recipe as-is without accounting for limited KV headroom. Added `max-model-len: 32000`.
3. **ConfigMap update didn't restart the pod**: had to run `kubectl rollout restart` manually after the configmap fix.

## Deployment checklist

- [ ] Model directory created under `models/` with deployment, service, configmap, and PVC
- [ ] Registered in `models/kustomization.yaml`
- [ ] `MODEL_ID` is a valid HuggingFace repo (or local path)
- [ ] `--max-model-len` set explicitly in configmap
- [ ] GPU requests match available hardware
- [ ] Service port matches container port
- [ ] `kubectl apply -k models` succeeds
- [ ] Pod reaches `Running 1/1`
- [ ] vLLM logs show `Starting vLLM API server`
- [ ] Model registered with LiteLLM (UI or script)
- [ ] `curl` test returns a valid response

## LoRA adapters (optional)

vLLM supports serving LoRA adapters on top of a base model, both **preloaded at startup** (`--lora-modules NAME=path`) and **runtime-loaded** via `POST /v1/load_lora_adapter`. Adapters can be sourced from a Hugging Face repo ID or a local path on a mounted PVC.

Currently enabled on: `ministral-3-14b`, `gpt-oss-120b`.

### Enabling on a new model

Add these to the deployment's vLLM `args`:

```yaml
- "--enable-lora"
- "--max-loras"
- "4"        # 4 on H100 (80GB), 2 on A30 (24GB) — sized to leave KV cache headroom
- "--max-lora-rank"
- "64"
# Optional preloads (also accepts HF repo IDs):
# - "--lora-modules"
# - "my-adapter=/adapters/my-adapter"
```

And this env var to allow runtime load/unload:

```yaml
- name: VLLM_ALLOW_RUNTIME_LORA_UPDATING
  value: "true"
```

`max-loras × max-lora-rank` is what governs the GPU memory pre-allocated for adapter slots. On 24 GB cards (A30) running at `--gpu-memory-utilization 0.95`, start with `max-loras: 2` and watch vLLM's KV cache utilization log line under load before bumping.

### Adapter PVC convention

Add a `<model>-adapters` PVC (`storageClassName: nfs-k8s-general`, `ReadWriteMany`) and mount it at `/adapters`:

```yaml
volumeMounts:
  - name: adapters
    mountPath: /adapters
volumes:
  - name: adapters
    persistentVolumeClaim:
      claimName: <model>-adapters
```

RWX means you can drop adapter files onto the PVC from a temporary debug pod without bouncing the model pod.

### Auto-discovery wrapper (preload everything on the PVC)

Instead of hand-maintaining a `--lora-modules name=path` list in the deployment YAML, the vLLM container can be wrapped in a small shell script that scans `/adapters/*/` at startup and synthesizes the flag automatically. Each subdirectory becomes a preloaded adapter whose served `lora_name` is the directory name.

[models/ministral-3-14b/deployment.yaml](../models/ministral-3-14b/deployment.yaml) is the live example. The wrapper sets `command: ["/bin/bash", "-c"]` and the `args` body runs the scan, then `exec`s `python -m vllm.entrypoints.openai.api_server …` with the discovered list spliced in. If `/adapters` is empty, the flag is omitted and vLLM starts normally.

Use it when you'd otherwise be churning the YAML every time an adapter is added, or when you want adapters dropped onto the PVC to **survive pod restarts** — preloaded adapters do, runtime-loaded ones (see [Health check](#health-check-which-adapters-are-currently-loaded) below) don't. The trade-off: adapter directory names become the served `lora_name` verbatim, and whitespace in names will break the wrapper (it relies on shell word-splitting). `VLLM_ALLOW_RUNTIME_LORA_UPDATING=true` still works alongside it for hot-loading between restarts.

### Uploading adapters with lora-manager (preferred)

The internal [lora-manager](../base/lora-manager/) service accepts adapter uploads via HTTP and handles validation, PVC writes, vLLM hot-load, and LiteLLM registration in one round-trip. It's reachable via the existing LiteLLM ingress at `/v1/lora/upload`, authenticated with the caller's regular `sk-...` API key (no master key needed).

From anywhere that can reach the public LiteLLM ingress — including SLURM hosts that don't have kubectl access:

```bash
tar czf /tmp/my-adapter.tar.gz -C /path/to/adapter .
curl -sS -X POST https://api.aisc.hpi.de/v1/lora/upload \
  -H "Authorization: Bearer sk-..." \
  -F "name=my-adapter" \
  -F "base_model=ministral-3-14b" \
  -F "adapter=@/tmp/my-adapter.tar.gz"
# Optional: -F "access=team-foo" to restrict to a LiteLLM access group.
```

The archive must contain a valid PEFT LoRA adapter (`adapter_config.json` with `peft_type: LORA` and `r <= 64`, plus `*.safetensors` weights). Pickled `.bin` weights are rejected — safetensors only. The name becomes both the vLLM `lora_name` and the LiteLLM `model_name`, so the same `sk-...` key can immediately call:

```bash
curl https://api.aisc.hpi.de/v1/chat/completions \
  -H "Authorization: Bearer sk-..." \
  -d '{"model": "my-adapter", "messages": [{"role": "user", "content": "Hi"}]}'
```

To list uploaded adapters: `GET /v1/lora/adapters` with the same auth header. To remove one: `DELETE /v1/lora/adapters/{base_model}/{name}` (currently requires cluster-internal access).

**Access groups are mandatory at upload time** if you want the adapter to be visible only to specific keys. `model_info.access_groups` is read only when the router row is created and LiteLLM exposes no way to retrofit per-key visibility, so changing it means delete + re-upload. Omit `access` to make the adapter visible to every LiteLLM key.

### Getting adapter weights onto the PVC (fallback)

For cases where lora-manager isn't available (different base model not in its allowlist, debugging, etc.) — spin up a one-shot pod that mounts the adapters PVC, then `kubectl cp` into it:

```bash
kubectl -n litellm run nfs-tools --rm -it --restart=Never \
  --image=busybox \
  --overrides='{"spec":{"containers":[{"name":"nfs-tools","image":"busybox","stdin":true,"tty":true,"volumeMounts":[{"name":"a","mountPath":"/adapters"}]}],"volumes":[{"name":"a","persistentVolumeClaim":{"claimName":"ministral-3-14b-adapters"}}]}}'

# in another terminal:
kubectl -n litellm cp ./my-adapter-dir nfs-tools:/adapters/my-adapter
```

Adapter dirs should contain the standard PEFT layout (`adapter_config.json`, `adapter_model.safetensors`).

### Runtime load and unload

```bash
kubectl -n litellm port-forward svc/ministral-3-14b-service 8000:8000 &

# load from a HF repo:
curl -sS http://localhost:8000/v1/load_lora_adapter \
  -H 'Content-Type: application/json' \
  -d '{"lora_name":"my-adapter","lora_path":"hf-user/some-public-lora"}'

# load from the PVC:
curl -sS http://localhost:8000/v1/load_lora_adapter \
  -H 'Content-Type: application/json' \
  -d '{"lora_name":"my-adapter","lora_path":"/adapters/my-adapter"}'

# unload:
curl -sS http://localhost:8000/v1/unload_lora_adapter \
  -H 'Content-Type: application/json' \
  -d '{"lora_name":"my-adapter"}'
```

Use the loaded `lora_name` as the `model` field in subsequent chat completions.

### Health check: which adapters are currently loaded?

After a pod restart, runtime-loaded adapters are gone (the model cache PVC keeps the *downloaded weights*, but vLLM's loaded-adapter list is in-memory). To check current state:

```bash
kubectl -n litellm port-forward svc/ministral-3-14b-service 8000:8000 &
curl -sS http://localhost:8000/v1/models | jq '.data[].id'
```

The list contains the base served-model-name plus every currently-loaded adapter name. Compare against your expected set and re-load anything missing. Preloading via `--lora-modules` is the way to make a specific adapter survive restarts.

### Registering a LoRA-served name with LiteLLM

Each adapter can be registered as a separate `model_list` entry pointing at the same vLLM service. There's a commented example in `base/litellm/configmap.yaml`; either add an entry there or register at runtime via the LiteLLM UI (the `served-model-name` you give LiteLLM must match the `lora_name` exposed by vLLM). Uploading through [lora-manager](uploading-loras.md) does this registration for you.

### Security note

`POST /v1/load_lora_adapter` and `POST /v1/unload_lora_adapter` are **unauthenticated** on the cluster network. Any pod that can reach the vLLM service can load an arbitrary adapter and shift model behavior. Acceptable today because the `litellm` namespace is locked down, but should be revisited (NetworkPolicy, Authentik-fronted ingress, or a vLLM auth flag once available) before any broader exposure. Track as a hardening follow-up.

## Troubleshooting

| Symptom                           | Cause                                | Fix                                              |
| --------------------------------- | ------------------------------------ | ------------------------------------------------ |
| `RepositoryNotFoundError: 404`    | Wrong HuggingFace model ID           | Fix `MODEL_ID` in deployment/configmap           |
| `KV cache memory` ValueError      | `max_seq_len` too large for GPU VRAM | Lower `--max-model-len`, reduce `--max-num-seqs` |
| Pod in `ContainerCreating`        | PVC not bound or image pull issue    | `kubectl describe pod <pod> -n litellm`          |
| `CrashLoopBackOff`                | Repeated startup failures            | Check logs, fix config, rollout restart          |
| ConfigMap change ignored          | Pod not restarted                    | `kubectl rollout restart deploy/<n> -n litellm`  |
| Slow first startup (10–30 min)    | Downloading weights from HuggingFace | Wait; PVC caches for next time                   |
| Model not in LiteLLM `/v1/models` | Not registered with gateway          | Register via UI or `sync-models-to-db.sh`        |
| UI-added models gone after LiteLLM restart | `store_model_in_db: true` missing from `general_settings` (the `STORE_MODEL_IN_DB` env var is ignored by litellm 1.91.x), or the salt/master key changed | Keep the flag in the configmap; keep `LITELLM_SALT_KEY` stable; re-run `sync-models-to-db.sh` |

## Useful commands

```bash
kubectl get pods -n litellm
kubectl get deploy -n litellm
kubectl get svc -n litellm
kubectl describe pod <pod-name> -n litellm
kubectl logs <pod-name> -n litellm -f
kubectl rollout restart deploy/<name> -n litellm
kubectl scale deploy/<name> -n litellm --replicas=N
kubectl get secret -n litellm litellm-secret -o jsonpath='{.data.UI_PASSWORD}' | base64 --decode
```
