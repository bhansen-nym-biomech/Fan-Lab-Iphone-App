"""Bounded, fixed-shape Core ML conversion with explicit PyTorch parity."""
import argparse
import json
from pathlib import Path
import sys

import numpy as np
import torch
from torch import nn


INPUT_FRAMES = 128
OUTPUT_FRAMES = 512


class MobileWrapper(nn.Module):
    """Model-ready float32 x/time/frame/query -> physical y and embedding."""
    def __init__(self, model, scaler):
        super().__init__()
        self.model = model
        self.register_buffer('y_mean', torch.tensor(scaler['y_mean'], dtype=torch.float32))
        self.register_buffer('y_std', torch.tensor(scaler['y_std'], dtype=torch.float32))

    def forward(self, x, time, frame, query_time):
        latent = self.model.encode(x, time, frame > 0.5)
        standardized = self.model.decode(latent, query_time)
        return standardized * self.y_std + self.y_mean, latent


def load_wrapper(folder):
    sys.path.insert(0, str(folder))
    from model import HittingModel, ModelConfig
    payload = torch.load(Path(folder) / 'model-weights.pt', map_location='cpu', weights_only=True)
    model = HittingModel(ModelConfig(**payload['config']))
    model.load_state_dict(payload['model'], strict=True)
    model.eval()
    scaler = json.loads((Path(folder) / 'scaler.json').read_text())
    return MobileWrapper(model, scaler).eval()


def convert(folder, output, flexible=False):
    import coremltools as ct
    wrapper = load_wrapper(folder)
    x = torch.zeros((1, INPUT_FRAMES, 36), dtype=torch.float32)
    time = torch.arange(INPUT_FRAMES, dtype=torch.float32)[None] / 60
    frame = torch.ones((1, INPUT_FRAMES), dtype=torch.float32)
    query = torch.arange(OUTPUT_FRAMES, dtype=torch.float32)[None] / 240
    with torch.inference_mode():
        traced = torch.jit.trace(wrapper, (x, time, frame, query), strict=False)
        traced_y, traced_z = traced(x, time, frame, query)
        eager_y, eager_z = wrapper(x, time, frame, query)
    trace_error = max((traced_y-eager_y).abs().max().item(), (traced_z-eager_z).abs().max().item())
    if trace_error > 1e-6:
        raise ValueError(f'trace parity failed: {trace_error}')
    if flexible:
        source_length=ct.RangeDim(lower_bound=2,upper_bound=2304,default=INPUT_FRAMES,
                                  symbol='source_length')
        query_length=ct.RangeDim(lower_bound=1,upper_bound=2304,default=OUTPUT_FRAMES,
                                 symbol='query_length')
        input_shapes=((1,source_length,36),(1,source_length),(1,source_length),
                      (1,query_length))
    else:
        input_shapes=((1,INPUT_FRAMES,36),(1,INPUT_FRAMES),(1,INPUT_FRAMES),
                      (1,OUTPUT_FRAMES))
    model = ct.convert(
        traced, convert_to='mlprogram', minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT32,
        inputs=[
            ct.TensorType(name='x', shape=input_shapes[0], dtype=np.float32),
            ct.TensorType(name='time', shape=input_shapes[1], dtype=np.float32),
            ct.TensorType(name='frame', shape=input_shapes[2], dtype=np.float32),
            ct.TensorType(name='query_time', shape=input_shapes[3], dtype=np.float32),
        ],
        outputs=[ct.TensorType(name='physical_y'), ct.TensorType(name='embedding_512')],
    )
    output = Path(output)
    model.save(str(output))
    result = {'coremltools': ct.__version__, 'torch': torch.__version__,
              'minimum_deployment_target': 'iOS18', 'compute_precision': 'float32',
              'input_frames': INPUT_FRAMES, 'output_frames': OUTPUT_FRAMES,
              'flexible_bounded_shapes': flexible,
              'trace_max_abs': trace_error, 'model_path': str(output)}
    (output.parent / 'coreml-conversion.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result), flush=True)
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--flexible', action='store_true')
    args = parser.parse_args()
    convert(args.bundle, args.output, args.flexible)
