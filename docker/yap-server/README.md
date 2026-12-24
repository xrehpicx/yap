# Yap Server

Your own Linux machine transcribes and polishes for your paired iPhone and Mac. It keeps nothing.

`yap server` is a small gateway in front of model servers you run. Your devices talk to it over the same
sealed link they use with a Mac. It answers the compute routes and no others, and has no place to
keep anything. When you ask Lyla something on your iPhone, the lines that fit the question go to its language
model, which can include what was said around you. Your photos and your history are never sent there.

## With Docker

You need Docker Compose 2.20 or newer, and a clone of this repository.

```sh
cd docker/yap-server
cp .env.example .env      # choose cpu, nvidia or rocm, and set YAP_SERVER_LAN_HOST
docker compose up -d      # the first start downloads the models
docker compose exec yap yap server pair
```

| Overlay | Speech | Language | Needs |
|---|---|---|---|
| `docker-compose.cpu.yml` | whisper.cpp `base` | Ollama `gemma4:e2b` | nothing |
| `docker-compose.nvidia.yml` | whisper.cpp `large-v3-turbo`, CUDA | Ollama `gemma4:12b`, CUDA | [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html), amd64 |
| `docker-compose.rocm.yml` | whisper.cpp `large-v3-turbo`, Vulkan | Ollama `gemma4:12b`, ROCm | an amdgpu driver that ROCm supports, amd64 |

## Without Docker

You need Node.js 20.11 or newer, and model servers that speak OpenAI's API.

```sh
npm install -g github:xrehpicx/yap
yap server init \
  --asr-url http://127.0.0.1:8000 --asr-model Systran/faster-whisper-large-v3 \
  --llm-url http://127.0.0.1:11434 --llm-model gemma4:12b
yap server start
```

Speech needs `/v1/audio/transcriptions` (Speaches, or whisper.cpp with
`--inference-path /v1/audio/transcriptions`). Language needs `/v1/chat/completions` (Ollama, vLLM, or
llama.cpp). Either one is enough to start.

To start it with the machine, save this as `~/.config/systemd/user/yap-server.service`, then run
`systemctl --user enable --now yap-server` and `loginctl enable-linger`:

```ini
[Unit]
Description=Yap Server
After=network-online.target

[Service]
ExecStart=/usr/bin/env yap server start
Restart=on-failure
NoNewPrivileges=yes
LimitCORE=0

[Install]
WantedBy=default.target
```

## Pairing

1. Run `yap server pair`. It shows a QR code and a six-digit code, for five minutes.
2. Point the iPhone's camera at the QR code. Or open Yap → Settings → Compute & Streaming → Add Linux
   Server, and type the address and the code. On a Mac: Yap → Settings → iPhone & Nearby → Compute Servers.
3. Both ends show four digits. Say yes on both when they are the same.

`yap server status` lists paired devices. `yap server revoke <device>` unpairs one.

## Privacy

- **Nothing is stored.** Audio and text are in memory until they are answered. The only files are the
  server's key, its settings and its paired devices, in `~/.config/yap/server` (or the `state` volume),
  readable by you alone.
- **Nothing is logged but counts and times**: the route, the status, seconds of audio, words, milliseconds.
- **Everything is sealed** end to end with a key made when you pair. There is no unsealed mode.
- **Local callers only.** It answers private and Tailscale addresses. Do not forward its port to the
  internet. Behind Docker's port mapping the caller's address can be hidden, so keep a firewall too.
- **Privacy Lock:** while it is on, Yap sends nothing here unless you allow it under Settings →
  Privacy & Data → Privacy Lock Details.
- **The model servers are yours.** Yap cannot vouch for one you bring: check what it logs. The ones in
  these templates have no log, no port and no internet access. Swap is the host's to turn off.

## Settings

The environment wins over what `yap server init` saved.

| Variable | |
|---|---|
| `YAP_ASR_BASE_URL`, `YAP_ASR_MODEL`, `YAP_ASR_API_KEY` | Speech server |
| `YAP_LLM_BASE_URL`, `YAP_LLM_MODEL`, `YAP_LLM_API_KEY` | Language model server |
| `YAP_DIARIZE_BASE_URL`, `YAP_DIARIZE_MODEL`, `YAP_DIARIZE_API_KEY` | A speech server that answers in `diarized_json`. Optional, and no Yap app asks for it yet |
| `YAP_ASR_LANGUAGE` | A code like `en`. Left out, the speech server decides |
| `YAP_SERVER_NAME`, `YAP_SERVER_HARDWARE` | What your devices show |
| `YAP_SERVER_PORT` (48391), `YAP_SERVER_BIND` (0.0.0.0) | Where it listens |
| `YAP_SERVER_LAN_HOST`, `YAP_SERVER_TAILSCALE_HOST` | Addresses to put in the QR code |
| `YAP_SERVER_MAX_JOBS` (2) | Jobs at a time. One more hears "busy" and runs elsewhere |
| `YAP_SERVER_HOME` | Where its files are |
