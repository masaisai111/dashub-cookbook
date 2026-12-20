单机+IFB

```bash
export NCCL_GRAPH_MIXING_SUPPORT=1
export VLLM_USE_BREAKABLE_CUDAGRAPH=1
export VLLM_WEIGHT_OFFLOADING_DISABLE_PIN_MEMORY=1

vllm serve moonshotai/Kimi-K2.5 \
  --trust-remote-code \
  --tensor-parallel-size 8 \
  --enable-expert-parallel \
  --distributed-executor-backend mp \
  --dtype bfloat16 \
  --attention-backend FLASHMLA \
  --moe-backend aiter \
  --all2all-backend allgather_reducescatter \
  --kv-cache-dtype fp8_e4m3 \
  --block-size 64 \
  --enable-prefix-caching \
  --enable-auto-tool-choice \
  --tool-call-parser kimi_k2 \
  --reasoning-parser kimi_k2 \
  --no-async-scheduling \
  --max-num-batched-tokens 16384 \
  --max-num-seqs 64
```
双机+IFB

运行前将 `<MASTER_ADDR>` 和 `<MASTER_PORT>` 替换为 rank 0 的组网地址和端口，两个 rank 使用相同的值。

#### rank 0

```bash
vllm serve moonshotai/Kimi-K2.5 \
  --trust-remote-code \
  --tensor-parallel-size 16 \
  --enable-expert-parallel \
  --distributed-executor-backend mp \
  --nnodes 2 \
  --node-rank 0 \
  --master-addr <MASTER_ADDR> \
  --master-port <MASTER_PORT> \
  --dtype bfloat16 \
  --attention-backend FLASHMLA \
  --moe-backend aiter \
  --all2all-backend allgather_reducescatter \
  --kv-cache-dtype fp8_e5m2 \
  --enable-prefix-caching \
  --enable-auto-tool-choice \
  --tool-call-parser kimi_k2 \
  --reasoning-parser kimi_k2 \
  --cpu-offload-gb 0 \
  --no-async-scheduling \
  --max-model-len 65536 \
  --max-num-batched-tokens 16384 \
  --max-num-seqs 64
```

#### rank 1

```bash
vllm serve moonshotai/Kimi-K2.5 \
  --trust-remote-code \
  --tensor-parallel-size 16 \
  --enable-expert-parallel \
  --distributed-executor-backend mp \
  --nnodes 2 \
  --node-rank 1 \
  --master-addr <MASTER_ADDR> \
  --master-port <MASTER_PORT> \
  --dtype bfloat16 \
  --attention-backend FLASHMLA \
  --moe-backend aiter \
  --all2all-backend allgather_reducescatter \
  --kv-cache-dtype fp8_e5m2 \
  --enable-prefix-caching \
  --enable-auto-tool-choice \
  --tool-call-parser kimi_k2 \
  --reasoning-parser kimi_k2 \
  --cpu-offload-gb 0 \
  --no-async-scheduling \
  --max-model-len 65536 \
  --max-num-batched-tokens 16384 \
  --max-num-seqs 64 \
  --headless
```


PD 分离（SGLang）

本例的 P、D 和 Router 在同一台机器上，使用回环访问。启动前将 `<P_PORT>` 和 `<D_PORT>` 替换为两个不同的实际服务端口，并将 P_TP_SIZE、D_TP_SIZE 设为实测的正整数。跨主机或组内多机时，按启动命令规范添加监听地址和组网参数。

#### Prefill

```bash
sglang serve \
  --model-path hygon/GLM-5-Channel-INT4-w4a8 \
  --trust-remote-code \
  --port <P_PORT> \
  --tp-size ${P_TP_SIZE} \
  --disaggregation-mode prefill
```

#### Decode

```bash
sglang serve \
  --model-path hygon/GLM-5-Channel-INT4-w4a8 \
  --trust-remote-code \
  --port <D_PORT> \
  --tp-size ${D_TP_SIZE} \
  --disaggregation-mode decode
```

#### Router

将 `<P_PORT>` 和 `<D_PORT>` 替换为上述服务的端口，`<ROUTER_PORT>` 替换为 Router 自身的监听端口。

```bash
python3 -m sglang_router.launch_router \
  --pd-disaggregation \
  --prefill http://127.0.0.1:<P_PORT> \
  --decode http://127.0.0.1:<D_PORT> \
  --port <ROUTER_PORT>
```

跨主机部署时，Decode 的 HTTP 监听参数可写作 `--host <D_ADDR>` 和 `--port <D_PORT>`，Router 对应 `--decode http://<D_ADDR>:<D_PORT>`。若实测 Decode 使用分布式初始化，组网参数写作 `--dist-init-addr <D_node0_ip>:<DIST_PORT>`，运行前替换为该组 rank 0 的地址和组网端口。
