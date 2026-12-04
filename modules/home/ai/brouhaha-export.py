"""Export Brouhaha's checkpoint to ONNX, so auto-dictate runs it without torch.

Usage: brouhaha-export.py BROUHAHA_SRC CHECKPOINT OUT_ONNX

The model takes audio (batch, 1, samples) at 16 kHz and returns, per frame of
about 17 ms, speech probability, SNR and C50 in dB.
"""

import sys

import torch

src, checkpoint, out = sys.argv[1:4]
sys.path.insert(0, src)
import brouhaha  # noqa: E402,F401  registers Brouhaha's model class
from pyannote.audio import Model  # noqa: E402

model = Model.from_pretrained(checkpoint, strict=False).eval()
torch.onnx.export(
    model,
    (torch.zeros(1, 1, 6 * 16000),),
    out,
    input_names=["audio"],
    output_names=["frames"],
    dynamic_axes={"audio": {2: "samples"}, "frames": {1: "frames"}},
    opset_version=17,
    dynamo=False,
)
