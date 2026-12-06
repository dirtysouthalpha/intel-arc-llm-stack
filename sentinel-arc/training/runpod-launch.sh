#!/usr/bin/env bash
# Sentinel-Arc LoRA launch — RunPod H100 PCIe pod, one command.
# Base pivoted 2026-12-06 (Brandon): Qwen4-35B-A3B replaces Qwen3.8-27B.
# Prepared 2026-12-02 after the first auto-deploy (05:30 EST) idled and
# stopped at 07:09 EST when the $4.81 balance ran out, before training
# was started. Run this immediately after the pod (re)starts so GPU
# time goes to training, not setup debugging.
#
# Usage inside the pod (web terminal or SSH):
#   bash runpod-launch.sh
# Everything persistent lands on the 100GB volume at /workspace.
set -euo pipefail

VOL=/workspace
LOG="$VOL/runpod-launch.log"
exec > >(tee -a "$LOG") 2>&1

echo "=== Sentinel-Arc launch $(date -u +%FT%TZ) ==="
echo "GPU:"; nvidia-smi --query-gpu=name,memory.total --format=csv,noheader || true
echo "Rate: \$2.91/hr total. \$60 cap => hard stop ~20.6h after pod start."
echo "Pod start (UTC, fill from console): ${POD_START_UTC:-unknown}"
date -u +"Launch script start: %FT%TZ"

cd "$VOL"

# --- 1. Get the training pack (main first, Phase A branch as fallback) ---
if [ -d intel-arc-llm-stack/.git ]; then
  cd intel-arc-llm-stack && git pull --ff-only || true
else
  git clone https://github.com/dirtysouthalpha/intel-arc-llm-stack.git
  cd intel-arc-llm-stack
fi
CFG=sentinel-arc/training/axolotl-qwen4-35b-lora.yml
if [ ! -f "$CFG" ]; then
  echo "Config not on main; falling back to Phase A branch."
  git fetch origin muse/sentinel-arc-phase-a-2026-11-17
  git checkout muse/sentinel-arc-phase-a-2026-11-17
fi
[ -f "$CFG" ] || { echo "FATAL: $CFG not found. Stop; do not train a substitute."; exit 1; }

# --- 2. Verify data + config before spending GPU time ---
LINES=$(python3 -c "print(sum(1 for _ in open('sentinel-arc/data/train.jsonl')))")
echo "train.jsonl lines: $LINES (expect 1000)"
[ "$LINES" = "1000" ] || { echo "FATAL: dataset line count wrong."; exit 1; }
python3 - <<'PY'
import json
row = json.loads(open('sentinel-arc/data/train.jsonl').readline())
print("First-row keys:", sorted(row.keys()))
assert {'instruction','output'} <= set(row), "unexpected dataset shape"
PY
grep -q '^base_model: Qwen/Qwen4-35B-A3B' "$CFG" || { echo "FATAL: base_model is not Qwen/Qwen4-35B-A3B."; exit 1; }
echo "Config verified: base_model Qwen/Qwen4-35B-A3B (MoE 35B/3B active; QLoRA 4-bit base)"
# 35B-A3B BF16 weights are ~114 GB: the volume must hold the download + checkpoints.
AVAIL_GB=$(df -BG --output=avail "$VOL" | tail -1 | tr -dc '0-9')
echo "Volume free: ${AVAIL_GB} GB (need >= 140 GB for BF16 download + checkpoints; FP8 repo ~57 GB is the fallback)"
if [ "$AVAIL_GB" -lt 140 ]; then
  echo "Volume too small for BF16 (114 GB) — switching training base to the FP8 repo (~57 GB)."
  echo "LoRA merges into the BF16 base later for GGUF export; training on FP8/4-bit is standard QLoRA practice."
  sed -e 's|^base_model: Qwen/Qwen4-35B-A3B$|base_model: Qwen/Qwen4-35B-A3B-FP8|' -e 's|^load_in_4bit: true$|load_in_4bit: false|' "$CFG" > sentinel-arc/training/axolotl-qwen4-35b-fp8.yml
  CFG=sentinel-arc/training/axolotl-qwen4-35b-fp8.yml
  echo "Using FP8 config: $CFG"
fi

# --- 3. Install Axolotl (Dec 1 verified plan: uv, py3.12, cu130) ---
export UV_TORCH_BACKEND=cu130
command -v uv >/dev/null || pip install -q uv
uv venv --python 3.12 .venv
# shellcheck disable=SC1091
source .venv/bin/activate
uv pip install -q "axolotl[deepspeed]"
python - <<'PY'
import axolotl, torch, transformers
print("axolotl:", getattr(axolotl, "__version__", "unknown"))
print("torch:", torch.__version__, "cuda:", torch.version.cuda)
print("transformers:", transformers.__version__)
PY

# --- 4. Preprocess; fall back to alpaca dataset type if completion fails ---
USE_CFG="$CFG"
if ! axolotl preprocess "$CFG"; then
  echo "Preprocess failed with type: completion — trying alpaca (rows are instruction/input/output)."
  sed 's/type: completion/type: alpaca/' "$CFG" > sentinel-arc/training/axolotl-alpaca.yml
  USE_CFG=sentinel-arc/training/axolotl-alpaca.yml
  axolotl preprocess "$USE_CFG"
fi
echo "Using config: $USE_CFG"

# --- 5. Launch training detached so a disconnect cannot kill it ---
mkdir -p "$VOL/outputs"
nohup accelerate launch -m axolotl.cli.train "$USE_CFG" > "$VOL/train.log" 2>&1 &
echo "Training PID: $!"
echo "Watch: tail -f $VOL/train.log"
echo "Checkpoints: outputs/sentinel-arc-35b-v1 (save_steps 125 = every epoch; keep all 3)."
sleep 120
echo "--- first 2 minutes of training log ---"
tail -n 40 "$VOL/train.log" || true
echo "If loss is not printing/stepping, stop and debug — do not burn the cap."
