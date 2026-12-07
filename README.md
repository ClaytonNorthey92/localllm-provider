# localllm-provider

Hardened home server serving `qwen3.8:27b` (or any set of models you choose) through [Ollama](https://ollama.com), or optionally [vLLM](#using-vllm-instead-of-ollama), on an NVIDIA GPU. It is reachable **only** through a Cloudflare Tunnel.

```
Internet ──► Cloudflare edge + Access ◄── outbound-only tunnel ── cloudflared ──► keepalive:8080 ──► ollama:11434
                                          [br-tunnel: firewalled]   [br-llm-int: no internet ─────────────────]
```

`keepalive` is a small reverse proxy (`keepalive/`). Cloudflare returns a 524 when the origin sends nothing for about 100s, and a non-streaming request to a large model can be silent for longer than that. If a non-streaming inference request has had no response after `KEEPALIVE_INTERVAL` (default 20s), the proxy sends `200 OK` with a JSON content type, then a single space every interval until Ollama's real body arrives. Leading whitespace is valid JSON, so clients parse the response normally. Streaming requests and all other endpoints pass through unchanged.

> **Trade-off:** once padding has started, the status code has already been sent. An Ollama error on a slow request (unknown model, out of memory) reaches the client as `200` with an `{"error": ...}` body. The real status is in the `X-Upstream-Status` HTTP trailer and in `docker compose logs keepalive`. Fast responses keep their real status code.

## Security model

| Control | Where |
|---|---|
| Non-root (uid 65532), distroless image: no shell, no package manager, no setuid binaries | `Dockerfile` |
| Models baked into the image, root-owned and read-only; Ollama needs no network at runtime | `Dockerfile` |
| Ollama cloud features (remote `:cloud` models, web search) disabled with `OLLAMA_NO_CLOUD=1` | `Dockerfile` |
| Read-only root filesystem, only a small `noexec` tmpfs at `/tmp` | `docker-compose.yml` |
| All capabilities dropped, `no-new-privileges`, default seccomp, pid/memory limits | `docker-compose.yml` |
| No published ports, no volumes, no Docker socket | `docker-compose.yml` |
| Container logs capped at 1 MB each (`json-file`, `max-size: 1m`, `max-file: 1`) | `docker-compose.yml` |
| Ollama only on an `internal` network with `gateway_mode_ipv4: isolated`: no route out and no host address on the bridge, so it can reach neither the internet nor the host, and the host can't reach it; only keepalive and cloudflared can | `docker-compose.yml` |
| keepalive proxy: static Go binary (standard library only) on distroless `static`, non-root, read-only, no capabilities, on the internal network only; its unit tests run in CI, not in the image build | `keepalive/`, `docker-compose.yml` |
| cloudflared egress limited to Cloudflare tunnel IPs (7844) + DNS; host and LAN unreachable | `firewall/tunnel-egress.sh` |
| Authentication in front of the API | **Cloudflare Access (you must configure this)** |
| Only inference endpoints exposed; model management (`/api/pull`, `/api/push`, `/api/create`, `/api/copy`, `/api/delete`) blocked | **Cloudflare WAF rule (you must configure this)** |
| Optional client IP allowlist | **Cloudflare Access policy or WAF rule (optional, see Setup step 3)** |

> **Ollama has no authentication.** The tunnel hides your IP but does not stop anyone who finds the hostname. Put a Cloudflare Access policy on the hostname (a service token for API clients, or an identity policy).

## Prerequisites

- Linux host with NVIDIA driver, Docker Engine 28+ (for the isolated gateway mode) + Compose v2, and the [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
- Docker using the iptables (or iptables-nft) firewall backend, so the `DOCKER-USER` chain exists
- A Cloudflare account with a domain

## Setup

1. **Configure versions.**
   ```sh
   cp .env.example .env
   # versions are pinned by tag + sha256 digest; to upgrade, change both (see comments in the file)
   ```
   Choose the models with `MODELS` in `.env`: one or more Ollama tags separated by spaces or commas. The default is `qwen3.8:27b`.
   ```sh
   MODELS=qwen3.8:27b,nomic-embed-text
   ```
   Confirm each tag exists at https://ollama.com/library before building. (The older single-model `MODEL=` setting still works if `MODELS` is unset.)

2. **Create the tunnel.** In Cloudflare Zero Trust go to *Networks → Tunnels → Create tunnel (cloudflared)*. Add a public hostname, e.g. `llm.example.com`, with service `http://keepalive:8080` (the keep-alive proxy in front of Ollama). Copy the tunnel token. If you set up the hostname before the proxy existed, change its service from `http://ollama:11434` to `http://keepalive:8080`.

3. **Protect the hostname with Access.** Go to *Access → Applications → Self-hosted*, select `llm.example.com`, and add a policy. For API clients, create a *Service Token* and use a `Service Auth` policy.

   **Then allow only the inference endpoints.** Ollama has no authentication of its own, so anyone who gets past Access can use every API endpoint, including model management. In the Cloudflare dashboard, go to your domain → *Security → WAF → Custom rules → Create rule*, choose *Edit expression*, set the action to **Block**, and use:
   ```
   (http.host eq "llm.example.com" and not (
     http.request.uri.path in {"/api/generate" "/api/chat" "/api/embed" "/api/tags" "/api/show" "/api/version"}
     or starts_with(http.request.uri.path, "/v1/")
   ))
   ```
   Check it: `curl -i https://llm.example.com/api/pull` (with your Access headers) should return 403 from Cloudflare.

   **Optionally, allow only your own IP addresses.** cloudflared accepts no incoming connections (it dials out to Cloudflare), so a firewall on this server can't filter clients. Their traffic never reaches it directly. Filter at Cloudflare instead, where requests arrive. Pick one of these:

   - **In the Access policy (recommended):** under *Access → Applications → `llm.example.com` → Policies*, edit your policy and add a **Require** rule with the selector *IP ranges*, for example `203.0.113.10/32` and `2001:db8:1234::/48`. *Require* means a request needs a valid service token **and** an allowed IP.
   - **As a WAF rule:** under *Security → WAF → Custom rules*, add a **Block** rule:
     ```
     (http.host eq "llm.example.com" and not ip.src in {203.0.113.10 198.51.100.0/24 2001:db8:1234::/48})
     ```
     To manage addresses in one place, create an IP list under *Manage Account → Configurations → Lists* (for example `llm_clients`) and use `not ip.src in $llm_clients` instead.

   Things to watch:
   - Include your **IPv6** prefix as well as your IPv4 address. Most home connections use IPv6 when they can, and requests from a missing range are blocked.
   - Home IPs change. When yours does, you'll get 403s until you update the list.

   Check it from a network that isn't on the list, such as a phone hotspot: `curl -i https://llm.example.com/api/tags` should return 403.

4. **Store the token.** It must be readable by the container user (uid 65532) and nobody else:
   ```sh
   mkdir -p secrets
   printf '%s' '<TUNNEL_TOKEN>' > secrets/tunnel_token
   sudo chown 65532:65532 secrets/tunnel_token
   sudo chmod 0400 secrets/tunnel_token
   ```

5. **Build.** Pulling the models needs network access at build time. With the default model the image is about 17 GB or more; each extra model adds its own size. All models share one image layer, so changing `MODELS` re-pulls all of them.
   ```sh
   docker compose build
   ```

6. **Apply the egress firewall before starting the containers**, so cloudflared is never unrestricted:
   ```sh
   sudo ./firewall/tunnel-egress.sh apply
   ```
   To make it persistent, install the systemd unit documented at the bottom of the script.

7. **Start.**
   ```sh
   docker compose up -d
   ```

## Using it

```sh
curl https://llm.example.com/api/generate \
  -H "CF-Access-Client-Id: <id>" \
  -H "CF-Access-Client-Secret: <secret>" \
  -d '{"model":"qwen3.8:27b","prompt":"hello","stream":false}'
```

Ollama's OpenAI-compatible API is at `https://llm.example.com/v1/`.

The `model` field picks any model baked into the image; `GET /api/tags` lists them. Models load into memory on first use. Loaded models stay resident (`OLLAMA_KEEP_ALIVE=-1`) until Ollama needs the memory for another one, so set `OLLAMA_MEM_LIMIT` (and GPU memory expectations) for the models you plan to use at the same time. To cap how many are loaded at once, set `OLLAMA_MAX_LOADED_MODELS` in the `ollama` service's `environment:`.

## Using vLLM instead of Ollama

`docker-compose.vllm.yml` runs the same stack with [vLLM](https://docs.vllm.ai) instead of Ollama. The keepalive proxy, cloudflared, networks, firewall and tunnel hostname (`http://keepalive:8080`) are all the same. vLLM serves one model per server process, so each model gets its own container and image, and keepalive routes each request by its `model` field:

```
cloudflared ──► keepalive:8080 ──(route by "model")──► vllm-a:8000   qwen3.8:27b  (RedHatAI/Qwen3.8-27B-INT4)
                                                  └──► vllm-b:8000   qwen3:1.7b   (RedHatAI/Qwen3-1.7B-quantized.w4a16)
```

By default it serves these two models, under the same names as their Ollama tags, so clients work unchanged against either stack.

The two stacks use the same bridge names and subnet, so only one can run at a time: `docker compose down` one before you start the other.

### What's different from the Ollama image

| | Ollama (`Dockerfile`) | vLLM (`vllm/Dockerfile`) |
|---|---|---|
| Base | distroless | official `vllm/vllm-openai`, pinned by digest, then stripped: no `sh`/`bash`/`dash`, no `apt`/`dpkg`/`pip`/`uv`, no setuid/setgid bits |
| User, rootfs, caps, network, ports, logs | uid 65532, read-only, all dropped, internal only, none, 1 MB | same |
| Models | several per image | one per image, pinned to a Hugging Face commit (`VLLM_*_REVISION`) |
| Writable, executable storage | none (`/tmp` is `noexec`) | a `/cache` tmpfs that allows exec (still `nosuid`, `nodev`). vLLM, Triton and torch compile GPU kernels at startup and load them from here. `/tmp` is still `noexec`. |
| Runtime network use | none | none: `HF_HUB_OFFLINE=1`, `TRANSFORMERS_OFFLINE=1`, `VLLM_NO_USAGE_STATS=1`, `DO_NOT_TRACK=1` |

vLLM can't be distroless the way Ollama is: it's a large Python/CUDA application, and Triton runs the system C compiler at runtime. `--trust-remote-code` is never enabled, so a model repo can't run its own Python code.

### Setup

Follow [Setup](#setup) above, with these changes:

1. **Configure.** In `.env` (copied from `.env.example`), set the `VLLM_*` values. Each model is a block of `VLLM_<X>_*` variables:
   - `VLLM_A_MODEL`: Hugging Face repo id.
   - `VLLM_A_REVISION`: commit sha. Get it with `curl -s https://huggingface.co/api/models/<repo> | jq -r .sha`.
   - `VLLM_A_NAME`: what clients send as `"model"`.
   - `VLLM_A_GPU`, `VLLM_A_GPU_UTIL`, `VLLM_A_MAX_LEN`, `VLLM_A_MAX_SEQS`, `VLLM_A_BATCH_TOKENS` and `VLLM_A_MEM_LIMIT`: GPU and memory settings.

   The defaults are 4-bit builds (INT4 weights, 16-bit activations) that fit together on one 24 GB GPU: `vllm-a` = `RedHatAI/Qwen3.8-27B-INT4` (`qwen3.8:27b`, about 19.5 GB of weights, 8k context) and `vllm-b` = `RedHatAI/Qwen3-1.7B-quantized.w4a16` (`qwen3:1.7b`, about 2 GB, 4k context). Both share GPU 0, with `VLLM_A_GPU_UTIL=0.84` and `VLLM_B_GPU_UTIL=0.11`. `vllm-a` runs text-only (`--limit-mm-per-prompt`), so the model's vision encoder isn't loaded. To leave room for the KV cache, each server handles at most 8 requests at once (`VLLM_<X>_MAX_SEQS`) and 2048 tokens per step (`VLLM_<X>_BATCH_TOKENS`); longer prompts are prefilled in chunks. If startup fails with "no available memory for the cache blocks", lower `VLLM_A_BATCH_TOKENS` to 1024, or lower `VLLM_A_GPU_UTIL` to 0.82 if a desktop also uses the GPU. For more context, put `vllm-b` on a second GPU (`VLLM_B_GPU=1`) and raise `VLLM_A_GPU_UTIL` and `VLLM_A_MAX_LEN`. The 4-bit kernels need an Ampere (RTX 30xx) or newer GPU. The pinned vLLM image needs an NVIDIA driver with CUDA 13 support (580 or newer).

   For a **gated model**, store your Hugging Face token and point `HF_TOKEN_FILE` at it. It's passed to the build as a BuildKit secret and is never stored in the image:
   ```sh
   printf '%s' '<HF_TOKEN>' > secrets/hf_token
   chmod 0400 secrets/hf_token
   # .env: HF_TOKEN_FILE=./secrets/hf_token
   ```

2. **Tunnel and Access.** Same as for Ollama. The hostname's service is still `http://keepalive:8080`. vLLM has a different API, so use this WAF rule instead, which allows only the OpenAI-compatible inference endpoints. It blocks `/metrics`, `/tokenize`, `/health` and anything else vLLM exposes:
   ```
   (http.host eq "llm.example.com" and not (
     http.request.uri.path in {"/v1/chat/completions" "/v1/completions" "/v1/embeddings" "/v1/models"}
   ))
   ```

3. **Build.** The vLLM base image is about 20 GB, plus the model weights. Downloading the weights needs network access at build time.
   ```sh
   docker compose -f docker-compose.vllm.yml build
   ```

4. **Firewall.** `firewall/tunnel-egress.sh` works unchanged.

5. **Start.** Loading the model and compiling kernels can take several minutes. keepalive and cloudflared wait for the vLLM healthcheck.
   ```sh
   docker compose down                       # stop the Ollama stack if it's running
   docker compose -f docker-compose.vllm.yml up -d
   ```

### Using it

```sh
curl https://llm.example.com/v1/chat/completions \
  -H "CF-Access-Client-Id: <id>" \
  -H "CF-Access-Client-Secret: <secret>" \
  -H "Content-Type: application/json" \
  -d '{"model":"qwen3.8:27b","messages":[{"role":"user","content":"hello"}]}'
```

Use `"model":"qwen3:1.7b"` for the small model. `GET /v1/models` lists the models from every vLLM server. A request for a model that isn't configured gets a 404 from keepalive. Non-streaming requests are padded exactly as with Ollama.

### Changing the models

- **Swap a model:** change its `VLLM_<X>_MODEL`, `_REVISION` and `_NAME` in `.env`, then rebuild. If `vllm-a` gets a model without image support, delete the `--limit-mm-per-prompt` lines from its `command`.
- **Add a model:**
  1. Copy the `vllm-b` service in `docker-compose.vllm.yml` as `vllm-c`, changing `VLLM_B_` to `VLLM_C_` and the image suffix `-b` to `-c`.
  2. Add `vllm-c` to keepalive's `depends_on`.
  3. Add `${VLLM_C_NAME}=http://vllm-c:8000` to `KEEPALIVE_ROUTES`.
  4. Set the `VLLM_C_*` values in `.env`.
- **Serve one model:** delete the `vllm-b` service, its `KEEPALIVE_ROUTES` line and its keepalive `depends_on` entry.
- **GPU sharing:**
  - Models on one GPU need `*_GPU_UTIL` values that add up to less than 1. vLLM reserves that fraction up front for weights plus KV cache.
  - `vllm-b` starts after `vllm-a` is healthy, so the two don't measure free memory at the same time.
  - To put a model on its own GPU, set its `VLLM_<X>_GPU`, for example `VLLM_B_GPU=1`.

`ci/vllm-config-check.sh` fails if a `vllm-*` service has no matching route.

### Checking the vLLM stack on the GPU host

CI only checks the configuration (see [CI](#ci)), so run these on the host:

```sh
C=localllm-vllm-vllm-a-1
NET=localllm-vllm_llm_internal

# Non-root, read-only, no caps
docker inspect $C --format '{{.Config.User}} ro={{.HostConfig.ReadonlyRootfs}} caps={{.HostConfig.CapDrop}} sec={{.HostConfig.SecurityOpt}}'

# No shell in the image (should fail)
docker compose -f docker-compose.vllm.yml exec vllm-a sh

# GPU in use
docker compose -f docker-compose.vllm.yml logs vllm-a | grep -iE 'cuda|gpu|kv cache'
nvidia-smi

# Models and a reply, through keepalive (the way cloudflared reaches it)
docker run --rm --network $NET curlimages/curl -s http://keepalive:8080/v1/models
docker run --rm --network $NET curlimages/curl -s http://keepalive:8080/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen3.8:27b","messages":[{"role":"user","content":"hello"}],"max_tokens":32}'

# No egress, no DNS, no host (all should fail)
docker run --rm --network container:$C curlimages/curl -m5 https://example.com
docker run --rm --network container:$C curlimages/curl -m5 https://1.1.1.1
docker run --rm --network container:$C curlimages/curl -m5 http://<host-lan-ip>
```

If startup fails with a permission or `exec` error under `/cache`, or a missing-binary error, the stripped image or the tmpfs settings may need adjusting for your vLLM version. `docker compose -f docker-compose.vllm.yml logs vllm-a` shows which file or binary is involved.

## Running on a Windows home computer

The same stack runs on Windows 10/11 with Docker Desktop, using Linux containers on the WSL2 backend. An NVIDIA GPU is passed through to the container by WSL2; no NVIDIA Container Toolkit is installed on Windows.

> **Weaker isolation than Linux.** `firewall/tunnel-egress.sh` cannot run here: Docker's iptables rules live inside Docker Desktop's VM, not on Windows. So cloudflared's egress is **not** restricted to Cloudflare, and it can reach your LAN. Ollama itself is still on the `internal` network with no route out. If that matters to you, use a Linux host.

### Prerequisites

- Windows 10 22H2 or Windows 11, with virtualization enabled in the BIOS/UEFI
- WSL2: `wsl --install` in an admin PowerShell, then `wsl --update`
- The current NVIDIA Game Ready or Studio driver for Windows. Do **not** install a Linux NVIDIA driver inside WSL.
- [Docker Desktop](https://docs.docker.com/desktop/setup/install/windows-install/) with *Settings → General → Use the WSL 2 based engine* enabled, running Linux containers (the default)
- [Git for Windows](https://git-scm.com/download/win). `.gitattributes` keeps Unix line endings on the files that need them.

### Setup (PowerShell)

1. **Give WSL2 enough memory.** Docker Desktop's VM gets half your RAM by default, and the model needs more than `OLLAMA_MEM_LIMIT` (32g by default). Create or edit `%UserProfile%\.wslconfig`:
   ```ini
   [wsl2]
   memory=40GB
   ```
   Then run `wsl --shutdown` and restart Docker Desktop. If you have less RAM, lower `OLLAMA_MEM_LIMIT` in `.env` to fit.

2. **Check that containers can see the GPU** (this is the check from Docker's GPU docs):
   ```powershell
   docker run --rm --gpus=all nvcr.io/nvidia/k8s/cuda-sample:nbody nbody -gpu -benchmark
   ```

3. **Configure versions and create the tunnel.** Follow steps 1–3 of [Setup](#setup) above (`Copy-Item .env.example .env`, then edit `.env`).

4. **Store the tunnel token.** `chown`/`chmod` don't apply to Windows files, so limit access with an ACL instead. The container reads the file through Docker Desktop, which runs as your user.
   ```powershell
   New-Item -ItemType Directory -Force secrets | Out-Null
   Set-Content -NoNewline -Encoding ascii secrets\tunnel_token '<TUNNEL_TOKEN>'
   icacls secrets\tunnel_token /inheritance:r /grant:r "$($env:USERNAME):R"
   ```

5. **Build and start.** Skip the firewall step; it is Linux-only.
   ```powershell
   docker compose build
   docker compose up -d
   ```

### Checking it on Windows

```powershell
# Ask it something (runs the client inside the container; no ports are published)
docker compose exec ollama /usr/bin/ollama run qwen3.8:27b hello

# Then check where the model is loaded: PROCESSOR should say "100% GPU"
docker compose exec ollama /usr/bin/ollama ps
```

If `ollama ps` shows `CPU`, the distroless image did not find the GPU libraries. Under WSL2 these come from `/usr/lib/wsl/lib`. See the GPU item under [Troubleshooting](#troubleshooting).

## Verifying the hardening

```sh
# Non-root, read-only, no caps
docker inspect localllm-ollama-1 --format '{{.Config.User}} ro={{.HostConfig.ReadonlyRootfs}} caps={{.HostConfig.CapDrop}} sec={{.HostConfig.SecurityOpt}}'

# No shell in the image (should fail)
docker compose exec ollama sh

# GPU in use
docker compose logs ollama | grep -i cuda
docker compose exec ollama ollama ps

# Ollama has no egress (should time out / fail)
docker run --rm --network container:localllm-ollama-1 curlimages/curl -m5 https://example.com

# The isolated bridge has no host address (no output)
ip -4 addr show dev br-llm-int | grep inet

# The host cannot reach ollama (should time out / fail)
curl -m5 "http://$(docker inspect -f '{{(index .NetworkSettings.Networks "localllm_llm_internal").IPAddress}}' localllm-ollama-1):11434/"

# Ollama cannot reach the host (should time out / fail)
docker run --rm --network container:localllm-ollama-1 curlimages/curl -m5 http://<host-lan-ip>

# cloudflared cannot reach the internet or LAN (should fail)
docker run --rm --network container:localllm-cloudflared-1 curlimages/curl -m5 https://example.com
docker run --rm --network container:localllm-cloudflared-1 curlimages/curl -m5 http://<host-lan-ip>

# Nothing listening on the host
ss -ltnp | grep 11434   # no output

# Request without Access headers is rejected (403 / redirect to login)
curl -i https://llm.example.com/api/tags
```

## CI

Two GitHub Actions workflows build the hardened image with two small models (`smollm2:135m` and `smollm2:360m`), start it with the hardened compose config, check both appear in `/api/tags`, send `hello` to `/api/generate` for each, and fail unless each returns a non-empty response. They also check the container's user, read-only rootfs, dropped capabilities, `no-new-privileges` and that no ports are published, and they test network isolation:

- the `br-llm-int` bridge has no host address;
- the host can't reach Ollama's container IP;
- Ollama can't reach a listener on any of the host's addresses (a control first proves the listener is reachable from an ordinary container);
- Ollama can't reach the internet, and external DNS names don't resolve from inside it (no DNS leak);
- `OLLAMA_NO_CLOUD=1` is set;
- the keepalive proxy runs as 65532 with a read-only rootfs, no capabilities and `no-new-privileges`, publishes no ports, and is only on the internal network. `/api/tags` through it matches Ollama's, and the `hello` requests go through it with a 100 ms padding interval. Its padding behavior is covered by the Go unit tests in `.github/workflows/keepalive-test.yml` (`ci/keepalive-test.sh`: gofmt, `go vet`, `go test -race` in the pinned `GO_IMAGE`);
- all containers' logs are capped at 1 MB;
- cloudflared, started with the production command line but a fake token and no egress network, listens only on its own loopback, and none of its ports are reachable from Ollama. A control first confirms its metrics server is up.

| Workflow | Runner | Docker |
|---|---|---|
| `.github/workflows/smoke-linux.yml` | `ubuntu-24.04` | Docker Engine |
| `.github/workflows/smoke-windows-wsl2.yml` | `windows-2022` (non-blocking) | Docker Engine inside a WSL2 Ubuntu distro (Linux containers on the WSL2 backend) |
| `.github/workflows/keepalive-test.yml` | `ubuntu-24.04` | Go unit tests for the keepalive proxy, in the pinned `GO_IMAGE` (no network) |
| `.github/workflows/vllm-config.yml` | `ubuntu-24.04` | Static checks for the vLLM stack (`ci/vllm-config-check.sh`): renders `docker-compose.vllm.yml` with `.env.example` and checks every service is non-root, read-only, capability-free, `no-new-privileges`, port- and volume-free with capped logs; vLLM services are internal-only, offline, `noexec` on `/tmp`, without `--trust-remote-code`, and each has a keepalive route; cloudflared and the networks match `docker-compose.yml`; `vllm/Dockerfile` passes `docker build --check`. Nothing is built: the vLLM image needs a GPU and is too large for hosted runners |

Both smoke tests run on the CPU. `ci/compose.ci.yml` removes the GPU reservation and starts cloudflared only for the listener test, with a randomly generated fake token and no egress network; all other hardening is unchanged. The Windows job relies on nested virtualization, which GitHub doesn't officially support on hosted runners.

Run the same test locally with Docker Engine:

```sh
bash ci/smoke-test.sh      # versions and digests come from .env.example
bash ci/keepalive-test.sh  # keepalive proxy unit tests (including model routing)
bash ci/vllm-config-check.sh  # vLLM compose/Dockerfile static checks
```

## Troubleshooting

- **GPU not detected in the distroless image:** the NVIDIA toolkit injects `libcuda` from the host, and some setups don't find it in distroless. Fallback: change the final stage to `FROM ollama/ollama:${OLLAMA_VERSION}`. Then remove `apt`/`dpkg`/`sh`/`bash`, strip setuid bits (`find / -xdev -perm /6000 -exec chmod a-s {} +`) and create a `nologin` user.
- **Tunnel won't connect:** check `dmesg | grep tunnel-egress-drop` for blocked destinations. Cloudflare occasionally documents new edge ranges.
- **Requests fail after about 100s (524), or cloudflared logs `Incoming request ended abruptly: context canceled`:** check that the tunnel hostname's service is `http://keepalive:8080`, not `http://ollama:11434`. `docker compose logs keepalive` shows a `padded ...` line for each request that needed padding. If the client receives every space at once at the end, something is buffering the response: Cloudflare compression is turned off with `Cache-Control: no-transform`, but a proxy on the client's side can still buffer. With a streaming client (`"stream": true`), this proxy isn't needed.
- **A slow request returned 200 with an `{"error": ...}` body:** this is expected once padding has started (see the trade-off above). The real status is in the `X-Upstream-Status` trailer and in the keepalive logs.
- **Updating the models or Ollama:** bump `.env`, then `docker compose build --pull && docker compose up -d`.

## Optional further hardening

- Run Docker rootless, or enable `userns-remap` in `/etc/docker/daemon.json`, so container uids don't map to host uids. Both need extra NVIDIA toolkit configuration (`no-cgroups = true` for rootless).
- Pin `DISTROLESS_IMAGE` and both base images by `@sha256:` digest.
