"""Run the image model on the Apple Neural Engine through Core ML (built by convert_neural_engine.py).

Needs pyobjc-framework-CoreML and numpy. Input: 224x224 RGB / 255, normalised with the CLIP mean and std.
"""
import threading
from pathlib import Path
import numpy as np
import CoreML, objc
from Foundation import NSURL

PARTS = 4


class Unavailable(RuntimeError):
    pass


def _share_on_engine(url, cfg):
    """Fraction of operations Core ML plans to run on the Neural Engine. It can silently use the CPU instead."""
    got, ready = {}, threading.Event()

    def done(plan, err):
        got.update(plan=plan, err=err)
        ready.set()
    CoreML.MLComputePlan.loadContentsOfURL_configuration_completionHandler_(url, cfg, done)
    if not ready.wait(120) or got["plan"] is None:
        raise Unavailable(f"could not read the compute plan: {got.get('err')}")
    n = on = 0
    for f in got["plan"].modelStructure().program().functions().values():
        for op in f.block().operations():
            u = got["plan"].computeDeviceUsageForMLProgramOperation_(op)
            if u is not None:
                n += 1
                on += isinstance(u.preferredComputeDevice(), CoreML.MLNeuralEngineComputeDevice)
    return on / n if n else 0.0


class NeuralEngine:
    def __init__(self, folder):
        cfg = CoreML.MLModelConfiguration.alloc().init()
        cfg.setComputeUnits_(CoreML.MLComputeUnitsCPUAndNeuralEngine)
        self.parts = []
        for k in range(PARTS):
            p = Path(folder) / f"part{k}.mlmodelc"
            if not p.exists():
                raise Unavailable("the converted model is missing")
            url = NSURL.fileURLWithPath_(str(p))
            m, err = CoreML.MLModel.modelWithContentsOfURL_configuration_error_(url, cfg, None)
            if m is None:
                raise Unavailable(f"part {k} did not load: {err}")
            share = _share_on_engine(url, cfg)
            if share < 0.95:
                raise Unavailable(f"macOS would run only {share:.0%} of part {k} on it")
            self.parts.append(m)

    def __call__(self, x):
        """x: float32 array (n, 3, 224, 224), normalised. Returns unit vectors (n, 1024)."""
        return np.stack([self._one(np.ascontiguousarray(i[None], np.float32)) for i in x])

    def _one(self, x):
        with objc.autorelease_pool():
            a, err = CoreML.MLMultiArray.alloc().initWithShape_dataType_error_(list(x.shape), CoreML.MLMultiArrayDataTypeFloat32, None)
            if a is None:
                raise RuntimeError(f"Core ML input failed: {err}")
            _view(a)[...] = x
            for m in self.parts:
                f, err = CoreML.MLDictionaryFeatureProvider.alloc().initWithDictionary_error_({"x": a}, None)
                r, err = m.predictionFromFeatures_error_(f, None)
                if r is None:
                    raise RuntimeError(f"Core ML prediction failed: {err}")
                a = r.featureValueForName_("e").multiArrayValue()
            e = _view(a).astype(np.float32).ravel()
        n = np.linalg.norm(e)
        if not np.isfinite(n) or n == 0:
            raise RuntimeError("Core ML returned an invalid result")
        return e / n


def _view(a):
    """NumPy view of a Core ML array, honouring its strides (they can be padded)."""
    dt = {CoreML.MLMultiArrayDataTypeFloat32: np.float32, CoreML.MLMultiArrayDataTypeFloat16: np.float16}[a.dataType()]
    shape, st = [int(v) for v in a.shape()], [int(v) * dt().itemsize for v in a.strides()]
    size = sum((s - 1) * t for s, t in zip(shape, st)) + dt().itemsize
    return np.ndarray(shape, dt, a.dataPointer().as_buffer(size) if hasattr(a.dataPointer(), "as_buffer") else a.dataPointer(), strides=st)
