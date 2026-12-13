#!/usr/bin/env python3
"""Converts the open restoration models R5 Sync uses on-device to Core ML (.mlpackage).

Not needed to use the app: it downloads ready-made models from the GitHub release.
This script documents (and reproduces) how they were made.

  uv venv -p 3.11 env && . env/bin/activate
  uv pip install "torch==2.2.2" "numpy<2" "coremltools==8.1"
  python tools/convert_models.py --weights DIR --out DIR

Weights (download into --weights):
  Real-ESRGAN general v3 (BSD-3-Clause, xinntao/Real-ESRGAN v0.2.5.0):
    realesr-general-x4v3.pth, realesr-general-wdn-x4v3.pth
  GFPGAN v1.4 (Apache-2.0, TencentARC/GFPGAN v1.3.0): GFPGANv1.4.pth   [--faces]
"""
import argparse
import math
import os
import sys

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

TILE = 256  # input tile edge for the restore model (output is 4x)


# --- Real-ESRGAN SRVGGNetCompact (BSD-3-Clause, from xinntao/Real-ESRGAN realesrgan/archs/srvgg_arch.py)
class SRVGGNetCompact(nn.Module):
    def __init__(self, num_in_ch=3, num_out_ch=3, num_feat=64, num_conv=32, upscale=4):
        super().__init__()
        self.upscale = upscale
        self.body = nn.ModuleList()
        self.body.append(nn.Conv2d(num_in_ch, num_feat, 3, 1, 1))
        self.body.append(nn.PReLU(num_parameters=num_feat))
        for _ in range(num_conv):
            self.body.append(nn.Conv2d(num_feat, num_feat, 3, 1, 1))
            self.body.append(nn.PReLU(num_parameters=num_feat))
        self.body.append(nn.Conv2d(num_feat, num_out_ch * upscale * upscale, 3, 1, 1))
        self.upsampler = nn.PixelShuffle(upscale)

    def forward(self, x):
        out = x
        for layer in self.body:
            out = layer(out)
        out = self.upsampler(out)
        base = F.interpolate(x, scale_factor=self.upscale, mode="nearest")
        return out + base


def load_state(path):
    sd = torch.load(path, map_location="cpu")
    return sd.get("params_ema", sd.get("params", sd))


def restore_model(weights, strength):
    """strength 1 = strong denoise (x4v3), 0 = keep texture (wdn-x4v3); Real-ESRGAN's DNI blend."""
    strong = load_state(os.path.join(weights, "realesr-general-x4v3.pth"))
    weak = load_state(os.path.join(weights, "realesr-general-wdn-x4v3.pth"))
    blended = {k: strength * strong[k] + (1 - strength) * weak[k] for k in strong}
    m = SRVGGNetCompact()
    m.load_state_dict(blended, strict=True)
    return m.eval()


class Wrapped(nn.Module):
    """Image in 0…255 (Core ML image input) → 0…1 for the net → clamp → 0…255 image out."""

    def __init__(self, net):
        super().__init__()
        self.net = net

    def forward(self, x):
        y = self.net(x / 255.0)
        return torch.clamp(y, 0, 1) * 255.0


def convert_restore(weights, out):
    for name, strength in [("R5Restore-Strong", 1.0), ("R5Restore-Medium", 0.5), ("R5Restore-Light", 0.15)]:
        m = Wrapped(restore_model(weights, strength)).eval()
        ex = torch.rand(1, 3, TILE, TILE) * 255
        traced = torch.jit.trace(m, ex)
        ml = ct.convert(
            traced,
            inputs=[ct.ImageType(name="image", shape=ex.shape, color_layout=ct.colorlayout.RGB)],
            outputs=[ct.ImageType(name="restored", color_layout=ct.colorlayout.RGB)],
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ct.target.macOS13,
        )
        ml.short_description = f"Real-ESRGAN general v3 (x4, denoise strength {strength}) — BSD-3-Clause"
        ml.author = "xinntao/Real-ESRGAN; converted for R5 Sync"
        ml.license = "BSD-3-Clause"
        ml.user_defined_metadata.update({"tile": str(TILE), "scale": "4", "strength": str(strength)})
        p = os.path.join(out, name + ".mlpackage")
        ml.save(p)
        print("wrote", p)


def convert_faces(weights, out):
    sys.path.insert(0, os.path.dirname(__file__))
    from gfpgan_clean_arch import GFPGANv1Clean  # vendored arch (Apache-2.0)

    net = GFPGANv1Clean(out_size=512, num_style_feat=512, channel_multiplier=2, decoder_load_path=None,
                        fix_decoder=False, num_mlp=8, input_is_latent=True, different_w=True, narrow=1, sft_half=True)
    net.load_state_dict(load_state(os.path.join(weights, "GFPGANv1.4.pth")), strict=True)
    net.eval()

    class FaceWrap(nn.Module):
        def __init__(self, n):
            super().__init__()
            self.n = n

        def forward(self, x):  # 0…255 RGB 512×512 → normalized −1…1 → back
            y = self.n((x / 255.0 - 0.5) / 0.5, return_rgb=False, randomize_noise=False)[0]
            return torch.clamp((y + 1) / 2, 0, 1) * 255.0

    m = FaceWrap(net).eval()
    ex = torch.rand(1, 3, 512, 512) * 255
    with torch.no_grad():
        traced = torch.jit.trace(m, ex, check_trace=False)
    ml = ct.convert(
        traced,
        inputs=[ct.ImageType(name="face", shape=ex.shape, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.ImageType(name="restored", color_layout=ct.colorlayout.RGB)],
        compute_precision=ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.macOS13,
    )
    ml.short_description = "GFPGAN v1.4 face restoration (512×512 aligned face) — Apache-2.0"
    ml.author = "TencentARC/GFPGAN; converted for R5 Sync"
    ml.license = "Apache-2.0"
    # Float16 overflows inside StyleGAN (black output), so compute stays float32; weights are stored
    # as 8-bit (325 MB → 82 MB, mean difference < 1/255).
    import coremltools.optimize.coreml as cto
    ml = cto.linear_quantize_weights(ml, cto.OptimizationConfig(
        global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=2048)))
    p = os.path.join(out, "R5Faces.mlpackage")
    ml.save(p)
    print("wrote", p)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--weights", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--faces", action="store_true")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    convert_restore(a.weights, a.out)
    if a.faces:
        convert_faces(a.weights, a.out)
