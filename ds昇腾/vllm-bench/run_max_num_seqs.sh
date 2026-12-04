#!/usr/bin/env bash
# max-num-seqs 受控实验: 每个取值重启一次 vLLM 服务, 客户端负载保持一致
# 用法: ./run_max_num_seqs.sh [取值...]        默认 8 32 64
# 可调环境变量: UTIL(显存利用率,默认0.88) NUM_PROMPTS(默认128) CLIENT_CONC(客户端并发,默认64)
# 客户端并发要大于最大的 max-num-seqs, 这样服务端上限才是真正起作用的约束
set -u
cd "$(dirname "$0")"
M=/home/sti/models/Qwen2.5-Coder-7B-Instruct
VLLM=/home/sti/venvs/vllm/bin/vllm
PY=/home/sti/venvs/vllm/bin/python
UTIL=${UTIL:-0.88}
NUM_PROMPTS=${NUM_PROMPTS:-128}
CLIENT_CONC=${CLIENT_CONC:-64}
export PYTHONPATH=/home/sti/.cache/vllm-bench-deps HF_HUB_OFFLINE=1
mkdir -p results
SRV_PID=0; SAMP_PID=0
[ $# -gt 0 ] || set -- 8 32 64

cleanup() {
  kill "$SAMP_PID" 2>/dev/null; wait "$SAMP_PID" 2>/dev/null
  if [ "$SRV_PID" -ne 0 ]; then kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; SRV_PID=0; fi
}
trap cleanup EXIT

wait_gpu_free() {  # 等 EngineCore 真正退出并释放显存, 否则下一次启动会算错显存
  for i in $(seq 1 40); do
    nvidia-smi --query-compute-apps=process_name --format=csv,noheader | grep -q "VLLM" || return 0
    sleep 1
  done
  echo "WARN: 仍有 vLLM 进程占着显卡"
}

start_server() {  # $1 = max-num-seqs
  local mns=$1 i code
  "$VLLM" serve "$M" --host 127.0.0.1 --port 8000 \
    --gpu-memory-utilization "$UTIL" --max-model-len 4096 --max-num-seqs "$mns" \
    > "results/server_mns$mns.log" 2>&1 &
  SRV_PID=$!
  for i in $(seq 1 72); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:8000/health)
    [ "$code" = "200" ] && return 0
    kill -0 "$SRV_PID" 2>/dev/null || { echo "server(mns=$mns) 启动失败, 见 results/server_mns$mns.log"; return 1; }
    sleep 5
  done
  echo "server(mns=$mns) 启动超时"; return 1
}

run_case() {  # $1 = max-num-seqs
  local mns=$1 name=mns$mns rc
  wait_gpu_free
  start_server "$mns" || return 1
  grep -E "Available KV cache|GPU KV cache size|Maximum concurrency" "results/server_mns$mns.log" | sed -E 's/^.*\] //' | cut -c1-200

  # 采样 KV 占用/运行中请求数/抢占次数 + nvidia-smi 显存
  ( while true; do
      echo "$(curl -s --max-time 2 http://127.0.0.1:8000/metrics | awk '/^vllm:kv_cache_usage_perc/{kv=$NF} /^vllm:num_requests_running/{run=$NF} /^vllm:num_preemptions_total/{pre=$NF} END{print kv, run, pre}') $(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits)" >> "results/.mon_$name"
      sleep 0.5; done ) >/dev/null 2>&1 &
  SAMP_PID=$!; sleep 1

  "$PY" benchmark_serving.py --backend vllm --base-url http://127.0.0.1:8000 --model "$M" --tokenizer "$M" \
    --dataset-name random --random-input-len 512 --random-output-len 128 \
    --num-prompts "$NUM_PROMPTS" --max-concurrency "$CLIENT_CONC" --ignore-eos --request-rate inf \
    --percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,90,99 \
    --save-result --result-dir results --result-filename "$name.json" > "results/$name.txt" 2>&1
  rc=$?
  kill "$SAMP_PID" 2>/dev/null; wait "$SAMP_PID" 2>/dev/null

  echo "===== $name: max_num_seqs=$mns num_prompts=$NUM_PROMPTS client_conc=$CLIENT_CONC rc=$rc ====="
  grep -E "Successful requests|Benchmark duration|Total input tokens|Total generated tokens|Request throughput|Output token throughput|Mean TTFT|Median TTFT|P99 TTFT|Mean TPOT|Median TPOT|Mean E2EL|P99 E2EL" "results/$name.txt" | cut -c1-120
  awk '{ if($1>kv)kv=$1; if($2>run)run=$2; if($4>mem)mem=$4; pre=$3 } END{printf "max kv_cache_usage=%.3f  max running requests=%d  max GPU mem=%d MiB  preemptions=%d\n", kv, run, mem, pre}' "results/.mon_$name"
  kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; SRV_PID=0
}

for mns in "$@"; do run_case "$mns"; done
wait_gpu_free
echo "ALL DONE, GPU released: $(nvidia-smi --query-gpu=memory.used --format=csv,noheader)"
