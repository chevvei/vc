#!/usr/bin/env bash
# KV Cache 压力实验: 固定 max-num-seqs, 只改单请求长度, 逼出抢占(preemption)
# 容量参考: 6.19 GiB = 115,840 tokens, 每 token 约 56 KiB
#   64 seqs x 2560 tokens = 163,840 tokens > 容量 -> 必然触发抢占
# 用法: ./run_kv_pressure.sh                默认跑 512/2048/3072 三档输入长度
# 可调环境变量: UTIL(0.88) NUM_PROMPTS(64) CLIENT_CONC(64) MNS(64) OUT_LEN(512)
set -u
cd "$(dirname "$0")"
M=/home/sti/models/Qwen2.5-Coder-7B-Instruct
VLLM=/home/sti/venvs/vllm/bin/vllm
PY=/home/sti/venvs/vllm/bin/python
UTIL=${UTIL:-0.88}
NUM_PROMPTS=${NUM_PROMPTS:-64}
CLIENT_CONC=${CLIENT_CONC:-64}
MNS=${MNS:-64}
OUT_LEN=${OUT_LEN:-512}
export PYTHONPATH=/home/sti/.cache/vllm-bench-deps HF_HUB_OFFLINE=1
mkdir -p results

SRV_PID=0; SAMP_PID=0
cleanup() {
  kill "$SAMP_PID" 2>/dev/null; wait "$SAMP_PID" 2>/dev/null
  if [ "$SRV_PID" -ne 0 ]; then kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; SRV_PID=0; fi
}
trap cleanup EXIT

wait_gpu_free() {
  for i in $(seq 1 40); do
    nvidia-smi --query-compute-apps=process_name --format=csv,noheader | grep -q "VLLM" || return 0
    sleep 1
  done
  echo "WARN: 显卡仍被占用"
}

"$VLLM" serve "$M" --host 127.0.0.1 --port 8000 \
  --gpu-memory-utilization "$UTIL" --max-model-len 4096 --max-num-seqs "$MNS" \
  > results/server_kv.log 2>&1 &
SRV_PID=$!
for i in $(seq 1 72); do
  [ "$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:8000/health)" = "200" ] && break
  kill -0 "$SRV_PID" 2>/dev/null || { echo "服务启动失败, 见 results/server_kv.log"; exit 1; }
  sleep 5
done
grep -E "Available KV cache|GPU KV cache size|Maximum concurrency" results/server_kv.log | sed -E 's/^.*\] //' | cut -c1-160
echo "max_num_seqs=$MNS util=$UTIL num_prompts=$NUM_PROMPTS client_conc=$CLIENT_CONC out_len=$OUT_LEN"

[ $# -gt 0 ] || set -- 512 2048 3072
for IN_LEN in "$@"; do
  name=kv_in$IN_LEN
  : > "results/.mon_$name"
  ( while true; do
      echo "$(curl -s --max-time 2 http://127.0.0.1:8000/metrics | awk '/^vllm:kv_cache_usage_perc/{kv=$NF} /^vllm:num_requests_running/{run=$NF} /^vllm:num_requests_waiting/{wait=$NF} /^vllm:num_preemptions_total/{pre=$NF} END{print kv, run, wait, pre}') $(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits)" >> "results/.mon_$name"
      sleep 0.5; done ) >/dev/null 2>&1 &
  SAMP_PID=$!; sleep 1

  "$PY" benchmark_serving.py --backend vllm --base-url http://127.0.0.1:8000 --model "$M" --tokenizer "$M" \
    --dataset-name random --random-input-len "$IN_LEN" --random-output-len "$OUT_LEN" \
    --num-prompts "$NUM_PROMPTS" --max-concurrency "$CLIENT_CONC" --ignore-eos --request-rate inf \
    --percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,90,99 \
    --save-result --save-detailed --result-dir results --result-filename "$name.json" > "results/$name.txt" 2>&1
  rc=$?
  kill "$SAMP_PID" 2>/dev/null; wait "$SAMP_PID" 2>/dev/null

  echo "===== $name: input=$IN_LEN output=$OUT_LEN rc=$rc ====="
  grep -E "Successful requests|Benchmark duration|Total generated tokens|Request throughput|Output token throughput|Mean TTFT|Median TTFT|P99 TTFT|Mean TPOT|Median TPOT|Mean E2EL|P99 E2EL" "results/$name.txt" | cut -c1-100
  awk 'NF>=5{ if($1>kv)kv=$1; if($2>run)run=$2; if($3>wait)wait=$3; pre=$4; if($5>mem)mem=$5 } END{printf "max kv=%.3f  max running=%d  max waiting=%d  preemptions=%d  max mem=%d MiB\n", kv, run, wait, pre, mem; if(pre==0) print "  -> 未触发抢占"}' "results/.mon_$name"
done

kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; SRV_PID=0
wait_gpu_free
echo "ALL DONE: $(nvidia-smi --query-gpu=memory.used --format=csv,noheader)"
