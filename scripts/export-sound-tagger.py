#!/usr/bin/env python3
"""
Export Xiaomi's open-source Apache-2.0 CED-Tiny (AudioSet-527, 48.0 mAP, 5.5M params)
to a self-contained Core ML model (`YapSoundTagger.mlmodelc`) that takes raw 16 kHz mono
audio (`Float32[1, 40800]` = 2.55 s) and outputs 527 AudioSet class probabilities.

Usage:
  uv run --python 3.12 --with torch --with torchaudio --with coremltools \
    --with safetensors --with huggingface_hub --with numpy \
    scripts/export-sound-tagger.py
"""

from __future__ import annotations

import json
import math
import os
import shutil
import subprocess
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
import torchaudio
from huggingface_hub import hf_hub_download
from safetensors.torch import load_file

REPO_ID = "mispeech/ced-tiny"
SAMPLE_RATE = 16_000
N_FFT = 512
WIN_LENGTH = 512
HOP_LENGTH = 160
N_MELS = 64
F_MIN = 0.0
F_MAX = 8_000.0
NUM_FRAMES = 256  # 16 time patches * 16 frames/patch
WINDOW_SAMPLES = (NUM_FRAMES - 1) * HOP_LENGTH  # 40,800 samples = 2.55 s

OUT_DIR = Path.home() / "Library/Application Support/FluidAudio/Models/yap-sound-tagger-coreml"


class CoreMLMelSpectrogramDB(nn.Module):
    """Exact torchaudio MelSpectrogram(power=2.0) + AmplitudeToDB(top_db=120) using pure Conv1d + matmul."""

    def __init__(self) -> None:
        super().__init__()
        # Exact Hann window (periodic=True matches torch.hann_window default used by torchaudio)
        window = torch.hann_window(WIN_LENGTH, periodic=True, dtype=torch.float64)
        k = torch.arange(N_FFT // 2 + 1, dtype=torch.float64)[:, None]  # [257, 1]
        n = torch.arange(N_FFT, dtype=torch.float64)[None, :]  # [1, 512]
        angle = 2.0 * math.pi * k * n / N_FFT
        cos_basis = torch.cos(angle) * window[None, :]
        sin_basis = -torch.sin(angle) * window[None, :]
        dft_weight = torch.cat([cos_basis, sin_basis], dim=0).unsqueeze(1).float()  # [514, 1, 512]
        self.register_buffer("dft_weight", dft_weight)

        # Exact torchaudio HTK mel filterbank
        fb = torchaudio.functional.melscale_fbanks(
            n_freqs=N_FFT // 2 + 1,
            f_min=F_MIN,
            f_max=F_MAX,
            n_mels=N_MELS,
            sample_rate=SAMPLE_RATE,
            norm=None,
            mel_scale="htk",
        )  # [257, 64]
        self.register_buffer("mel_fb", fb.t().contiguous().float())  # [64, 257]

    def forward(self, audio: torch.Tensor) -> torch.Tensor:
        # audio: [B, WINDOW_SAMPLES]
        x = audio.unsqueeze(1)  # [B, 1, L]
        pad = N_FFT // 2
        x = F.pad(x, (pad, pad), mode="reflect")
        stft = F.conv1d(x, self.dft_weight, stride=HOP_LENGTH)  # [B, 514, 256]
        n_bins = N_FFT // 2 + 1
        real = stft[:, :n_bins, :]
        imag = stft[:, n_bins:, :]
        power = real * real + imag * imag  # [B, 257, 256]
        mel = torch.matmul(self.mel_fb, power)  # [B, 64, 256]
        # torchaudio AmplitudeToDB(stype="power", top_db=120): 10 * log10(max(x, 1e-10))
        mel_db = 10.0 * torch.log10(torch.clamp(mel, min=1e-10))
        max_db = mel_db.amax(dim=(1, 2), keepdim=True)
        mel_db = torch.maximum(mel_db, max_db - 120.0)
        return mel_db


class CedAttention(nn.Module):
    def __init__(self, dim: int, num_heads: int, num_tokens: int) -> None:
        super().__init__()
        self.dim = dim
        self.num_heads = num_heads
        self.head_dim = dim // num_heads
        self.num_tokens = num_tokens
        self.scale = self.head_dim**-0.5
        self.qkv = nn.Linear(dim, dim * 3, bias=True)
        self.proj = nn.Linear(dim, dim)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        qkv = self.qkv(x).reshape(1, self.num_tokens, 3, self.num_heads, self.head_dim).permute(2, 0, 3, 1, 4)
        q, k, v = qkv[0], qkv[1], qkv[2]
        attn = torch.matmul(q, k.transpose(-2, -1)) * self.scale
        attn = F.softmax(attn, dim=-1)
        x = torch.matmul(attn, v).transpose(1, 2).reshape(1, self.num_tokens, self.dim)
        return self.proj(x)


class CedMlp(nn.Module):
    def __init__(self, dim: int, hidden: int) -> None:
        super().__init__()
        self.fc1 = nn.Linear(dim, hidden)
        self.act = nn.GELU()
        self.fc2 = nn.Linear(hidden, dim)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.fc2(self.act(self.fc1(x)))


class CedBlock(nn.Module):
    def __init__(self, dim: int, num_heads: int, num_tokens: int, mlp_ratio: float = 4.0) -> None:
        super().__init__()
        self.norm1 = nn.LayerNorm(dim, eps=1e-6)
        self.attn = CedAttention(dim, num_heads, num_tokens)
        self.norm2 = nn.LayerNorm(dim, eps=1e-6)
        self.mlp = CedMlp(dim, int(dim * mlp_ratio))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        x = x + self.attn(self.norm1(x))
        x = x + self.mlp(self.norm2(x))
        return x


class CedSoundTagger(nn.Module):
    def __init__(self, cfg: dict) -> None:
        super().__init__()
        dim = cfg["embed_dim"]
        depth = cfg["depth"]
        num_heads = cfg["num_heads"]
        mlp_ratio = cfg["mlp_ratio"]
        patch_size = cfg["patch_size"]
        target_len = cfg["target_length"]
        n_mels = cfg["n_mels"]
        num_classes = cfg["outputdim"]
        self.t_patches = NUM_FRAMES // patch_size
        num_tokens = (n_mels // patch_size) * self.t_patches

        self.frontend = CoreMLMelSpectrogramDB()
        self.init_bn = nn.BatchNorm2d(n_mels, momentum=0.01)
        self.patch_proj = nn.Conv2d(1, dim, kernel_size=patch_size, stride=patch_size)
        self.time_pos_embed = nn.Parameter(torch.zeros(1, dim, 1, target_len // patch_size))
        self.freq_pos_embed = nn.Parameter(torch.zeros(1, dim, n_mels // patch_size, 1))
        self.blocks = nn.ModuleList([CedBlock(dim, num_heads, num_tokens, mlp_ratio) for _ in range(depth)])
        self.norm = nn.LayerNorm(dim, eps=1e-6)
        self.head_norm = nn.LayerNorm(dim)
        self.head_linear = nn.Linear(dim, num_classes)

    def load_hf_weights(self, state: dict[str, torch.Tensor]) -> None:
        mapped = {}
        for k, v in state.items():
            if k.startswith("encoder.init_bn."):
                mapped[k.replace("encoder.", "")] = v
            elif k.startswith("encoder.patch_embed.proj."):
                mapped[k.replace("encoder.patch_embed.proj.", "patch_proj.")] = v
            elif k == "encoder.time_pos_embed":
                mapped["time_pos_embed"] = v
            elif k == "encoder.freq_pos_embed":
                mapped["freq_pos_embed"] = v
            elif k.startswith("encoder.blocks."):
                mapped[k.replace("encoder.", "")] = v
            elif k.startswith("encoder.norm."):
                mapped[k.replace("encoder.", "")] = v
            elif k.startswith("outputlayer.0."):
                mapped[k.replace("outputlayer.0.", "head_norm.")] = v
            elif k.startswith("outputlayer.1."):
                mapped[k.replace("outputlayer.1.", "head_linear.")] = v
        missing, unexpected = self.load_state_dict(mapped, strict=False)
        # Only frontend buffers should be missing
        real_missing = [m for m in missing if not m.startswith("frontend.")]
        if real_missing or unexpected:
            raise RuntimeError(f"Weight mismatch: missing={real_missing}, unexpected={unexpected}")

    def forward(self, audio: torch.Tensor) -> torch.Tensor:
        mel_db = self.frontend(audio)  # [B, 64, 256]
        x = mel_db.unsqueeze(1)  # [B, 1, 64, 256]
        x = x.permute(0, 2, 1, 3)  # [B, 64, 1, 256]
        x = self.init_bn(x)
        x = x.permute(0, 2, 1, 3)  # [B, 1, 64, 256]
        x = self.patch_proj(x)  # [B, 192, 4, 16]
        x = x + self.time_pos_embed[:, :, :, : self.t_patches]
        x = x + self.freq_pos_embed
        x = x.flatten(2, 3).permute(0, 2, 1)  # [B, 64, 192]
        for blk in self.blocks:
            x = blk(x)
        x = self.norm(x)
        pooled = x.mean(dim=1)  # [B, 192]
        logits = self.head_linear(self.head_norm(pooled))
        return torch.sigmoid(logits)


def main() -> None:
    print(f"Downloading {REPO_ID} from Hugging Face…")
    cfg_path = hf_hub_download(REPO_ID, "config.json")
    weights_path = hf_hub_download(REPO_ID, "model.safetensors")

    cfg = json.loads(Path(cfg_path).read_text())
    state = load_file(weights_path)

    model = CedSoundTagger(cfg)
    model.load_hf_weights(state)
    model.eval()

    # 1) Verify frontend matches torchaudio exactly.
    rng = np.random.default_rng(42)
    test_np = (rng.standard_normal((1, WINDOW_SAMPLES)) * 0.1).astype(np.float32)
    test_t = torch.from_numpy(test_np)
    ref_mel = torchaudio.transforms.MelSpectrogram(
        f_min=F_MIN, sample_rate=SAMPLE_RATE, win_length=WIN_LENGTH,
        center=True, n_fft=N_FFT, f_max=F_MAX, hop_length=HOP_LENGTH, n_mels=N_MELS,
    )
    ref_db = torchaudio.transforms.AmplitudeToDB(top_db=120)
    with torch.no_grad():
        mel_ours = model.frontend(test_t)
        mel_ref = ref_db(ref_mel(test_t))
        mel_diff = (mel_ours - mel_ref).abs().max().item()
        pt_probs = model(test_t).numpy()
    print(f"Frontend max abs diff vs torchaudio: {mel_diff:.6f} dB")
    assert mel_diff < 1e-2, f"Mel mismatch too high: {mel_diff}"

    # 2) Trace & convert to Core ML FP16 mlprogram.
    print("Tracing & converting to Core ML (FP16 mlprogram, macOS 14+)…")
    with torch.no_grad():
        traced = torch.jit.trace(model, test_t)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="audio", shape=(1, WINDOW_SAMPLES), dtype=np.float32)],
        outputs=[ct.TensorType(name="probs", dtype=np.float32)],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
    )

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    mlpackage = OUT_DIR / "YapSoundTagger.mlpackage"
    mlmodelc = OUT_DIR / "YapSoundTagger.mlmodelc"
    if mlpackage.exists():
        shutil.rmtree(mlpackage)
    if mlmodelc.exists():
        shutil.rmtree(mlmodelc)

    mlmodel.save(str(mlpackage))
    print(f"Saved {mlpackage}")

    # 3) Verify Core ML output vs PyTorch & benchmark speed.
    cm_out = mlmodel.predict({"audio": test_np})["probs"]
    prob_diff = float(np.max(np.abs(cm_out - pt_probs)))
    print(f"Core ML vs PyTorch max prob diff: {prob_diff:.6f}")
    assert prob_diff < 0.02, f"Core ML prob mismatch too high: {prob_diff}"

    # Warmup + latency check
    for _ in range(3):
        _ = mlmodel.predict({"audio": test_np})
    t0 = time.perf_counter()
    for _ in range(20):
        _ = mlmodel.predict({"audio": test_np})
    ms = (time.perf_counter() - t0) * 1000.0 / 20.0
    print(f"Core ML median inference: {ms:.2f} ms per 2.55 s window ({2550.0 / ms:.0f}x realtime)")

    # 4) Compile to .mlmodelc and remove .mlpackage so bundle stays compact.
    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(mlpackage), str(OUT_DIR)],
        check=True,
    )
    shutil.rmtree(mlpackage)

    # 5) Write ordered 527-class labels.json + model metadata.
    id2label = cfg["id2label"]
    labels = [id2label[str(i)] for i in range(len(id2label))]
    (OUT_DIR / "labels.json").write_text(json.dumps(labels, indent=2))
    meta = {
        "source": REPO_ID,
        "license": "Apache-2.0",
        "sampleRate": SAMPLE_RATE,
        "windowSamples": WINDOW_SAMPLES,
        "windowSeconds": WINDOW_SAMPLES / SAMPLE_RATE,
        "numClasses": len(labels),
    }
    (OUT_DIR / "meta.json").write_text(json.dumps(meta, indent=2))

    total_mb = sum(p.stat().st_size for p in OUT_DIR.rglob("*") if p.is_file()) / (1024 * 1024)
    print(f"Compiled {mlmodelc} + labels.json ({total_mb:.2f} MB total)")


if __name__ == "__main__":
    main()
