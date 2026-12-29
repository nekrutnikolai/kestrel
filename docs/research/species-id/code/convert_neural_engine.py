# /// script
# requires-python = "==3.12.*"
# dependencies = ["coremltools==9.0", "torch==2.7.0", "torchvision==0.22.0", "numpy==1.26.4", "open_clip_torch==4.3.0"]
# ///
"""Build the Neural Engine version of the image model:  uv run convert_neural_engine.py OUTPUT_DIR

Split into 4 parts because, as one 1.2 GB model, Core ML ran it on the CPU. Needs its own Python 3.12 (uv handles that).
"""
import shutil, sys, tempfile
from pathlib import Path
import coremltools as ct, open_clip, torch

PARTS = 4
OUT = Path(sys.argv[1])
assert not OUT.exists(), f"{OUT} already exists"
torch.set_grad_enabled(False)
v = open_clip.create_model_and_transforms("hf-hub:imageomics/bioclip-2.5-vith14", precision="fp32")[0].visual.eval()
blocks = v.transformer.resblocks
n = len(blocks) // PARTS
assert n * PARTS == len(blocks)


class Part(torch.nn.Module):
    def __init__(self, k):
        super().__init__()
        self.k, self.v, self.b = k, v if k in (0, PARTS - 1) else None, torch.nn.ModuleList(blocks[k * n:(k + 1) * n])

    def forward(self, x):
        if self.k == 0:
            x = self.v._embeds(x)
        for b in self.b:
            x = b(x)
        if self.k == PARTS - 1:
            x = self.v._pool(x)[0]
            if self.v.proj is not None:
                x = x @ self.v.proj
        return x


with tempfile.TemporaryDirectory() as tmp:
    ex = x = torch.randn(1, 3, 224, 224, generator=torch.Generator().manual_seed(0))
    for k in range(PARTS):
        p = Part(k).eval()
        y = p(x)
        m = ct.convert(torch.jit.trace(p, x), inputs=[ct.TensorType(name="x", shape=x.shape)], outputs=[ct.TensorType(name="e")], convert_to="mlprogram",
                       compute_precision=ct.precision.FLOAT16, minimum_deployment_target=ct.target.iOS18, skip_model_load=True)
        m.save(f"{tmp}/part{k}.mlpackage")
        ct.utils.compile_model(f"{tmp}/part{k}.mlpackage", f"{tmp}/new/part{k}.mlmodelc")
        shutil.rmtree(f"{tmp}/part{k}.mlpackage")
        x = y
        print(f"part {k + 1} of {PARTS} converted", flush=True)
    assert torch.allclose(x, v(ex), atol=1e-4), "the split model does not match the original"
    OUT.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(f"{tmp}/new", OUT)
print("Saved to", OUT)
