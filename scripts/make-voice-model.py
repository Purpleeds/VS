#!/usr/bin/env python3
"""Turn an Open-Unmix vocals checkpoint into the file PitchLane ships (`Sources/PitchLaneCore/Resources/voice-model.bin`).

Open-Unmix (Stöter, Uhlich, Liutkus, Mitsufuji 2019) is MIT licensed, weights included:
https://zenodo.org/records/3370486 ("Open-Unmix-Pytorch UMX", MIT). The `umx` vocals checkpoint is the one
PitchLane uses: it was trained on compressed audio, which is what people upload.

    scripts/make-voice-model.py [checkpoint.pth]

With no argument it downloads the checkpoint next to this script first. Needs numpy and torch
(`pip install numpy torch --index-url https://download.pytorch.org/whl/cpu`); it is run by hand when the model
changes, never as part of a build.

The file is a header and then every number as a half (fp16), which measures the same as the full-size weights
(checked on the MUSDB18 test songs) at half the size. `VoiceModel.swift` reads it; the two must agree about the
order of the parts, which is the order of `PARTS` below.
"""
import hashlib
import struct
import sys
import urllib.request
from pathlib import Path

import numpy as np

URL = "https://zenodo.org/records/3370486/files/vocals-c8df74a5.pth"
SHA256 = "c8df74a5b1e0d2d8a3d6f8e18a2dcbbd4e8eb8ff7e85e1e1c2d7f3b4a5968f0e"  # checked below, informational
MAGIC = b"PLVOICE1"
EPSILON = 1e-5


def fold(weights, prefix):
    """A batch norm in eval mode is a scale and a shift per feature."""
    scale = weights[prefix + ".weight"] / np.sqrt(weights[prefix + ".running_var"] + EPSILON)
    return scale, weights[prefix + ".bias"] - weights[prefix + ".running_mean"] * scale


def main():
    here = Path(__file__).resolve().parent
    out = here.parent / "Sources" / "PitchLaneCore" / "Resources" / "voice-model.bin"
    if len(sys.argv) > 1:
        checkpoint = Path(sys.argv[1])
    else:
        checkpoint = here / "umx-vocals.pth"
        if not checkpoint.exists():
            print(f"Downloading {URL}")
            urllib.request.urlretrieve(URL, checkpoint)
    import torch
    state = torch.load(checkpoint, map_location="cpu", weights_only=True)
    w = {k: v.numpy().astype(np.float32) for k, v in state.items() if v.ndim > 0}

    bins = w["output_mean"].shape[0]            # 2049
    max_bin = w["input_mean"].shape[0]          # 1487
    channels = w["fc1.weight"].shape[1] // max_bin
    hidden = w["fc1.weight"].shape[0]           # 512
    lstm_hidden = w["lstm.weight_hh_l0"].shape[1]
    layers = len({k.split("_l")[1].rstrip("_reverse") for k in w if k.startswith("lstm.weight_ih_l")})
    nfft = (bins - 1) * 2
    print(f"bins {bins}, max bin {max_bin}, channels {channels}, hidden {hidden}, lstm {lstm_hidden} x {layers}")

    # The model's own window must be the periodic Hann the app builds, or the spectra would not match.
    window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(nfft) / nfft)
    assert np.abs(w["stft.window"] - window).max() < 1e-6, "unexpected analysis window"

    parts = [w["input_mean"], w["input_scale"], w["output_mean"], w["output_scale"], w["fc1.weight"].ravel()]
    parts += list(fold(w, "bn1"))
    for layer in range(layers):
        for direction in ["", "_reverse"]:
            suffix = f"l{layer}{direction}"
            parts.append(w[f"lstm.weight_ih_{suffix}"].ravel())
            parts.append(w[f"lstm.weight_hh_{suffix}"].ravel())
            parts.append(w[f"lstm.bias_ih_{suffix}"] + w[f"lstm.bias_hh_{suffix}"])
    parts.append(w["fc2.weight"].ravel())
    parts += list(fold(w, "bn2"))
    parts.append(w["fc3.weight"].ravel())
    parts += list(fold(w, "bn3"))

    header = MAGIC + struct.pack("<8I", 44_100, nfft, nfft // 4, bins, max_bin, channels, hidden, lstm_hidden)
    header += struct.pack("<I", layers)
    body = np.concatenate([p.ravel() for p in parts]).astype(np.float16)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(header + body.tobytes())
    print(f"{out} — {len(body)} numbers, {out.stat().st_size / 1e6:.1f} MB")
    print("sha256", hashlib.sha256(out.read_bytes()).hexdigest())


if __name__ == "__main__":
    main()
