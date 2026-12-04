#!/usr/bin/env bash
# vLLM 基线压测一键脚本
# 用法: ./run_baseline.sh [并发1的请求数] [并发16的请求数] [并发数]
# 默认: 16 32 16
set -u
cd "$(dirname "$0")"
M=/home/sti/models/Qwen2.5-Coder-7B-Instruct
export PYTHONPATH=/home/sti/.cache/vllm-bench-deps HF_HUB_OFFLINE=1
NP1=${1:-16}; NP2=${2:-32}; MC=${3:-16}
mkdir -p results

# 健康检查
code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 http://127.0.0.1:8000/health)
[ "$code" = "200" ] || { echo "vLLM 服务未就绪 (health=$code)"; exit 1; }

# 注意: 采样循环不能放在 $(...) 里启动, 否则 bash 会等管道关闭而永久卡死
run_case() {
  local name=$1 np=$2 mc=$3 rc
  ( while true; do nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits >> results/.mem_$name; sleep 0.5; done ) >/dev/null 2>&1 &
  local pid=$!; sleep 1
  /home/sti/venvs/vllm/bin/python benchmark_serving.py \
    --backend vllm --base-url http://127.0.0.1:8000 --model "$M" --tokenizer "$M" \
    --dataset-name random --random-input-len 512 --random-output-len 128 \
    --num-prompts "$np" --max-concurrency "$mc" --ignore-eos --request-rate inf \
    --percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,90,99 \
    --save-result --result-dir results --result-filename "$name.json" > "results/$name.txt" 2>&1
  rc=$?
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  echo "===== $name: num_prompts=$np max_concurrency=$mc rc=$rc ====="
  grep -E "Successful requests|Benchmark duration|Total input tokens|Total generated tokens|Request throughput|Output token throughput|Total Token throughput|Mean TTFT|Median TTFT|P99 TTFT|Mean TPOT|Median TPOT|Mean ITL|Median ITL|P99 ITL|Mean E2EL|Median E2EL|P99 E2EL|Max concurrency|Error|Traceback" "results/$name.txt" | grep -v "Std" | cut -c1-160
  echo "GPU mem peak: $(sort -n "results/.mem_$name" | tail -1) MiB (idle before: $(head -1 "results/.mem_$name") MiB)"
}

run_case c1  "$NP1" 1
run_case c16 "$NP2" "$MC"
