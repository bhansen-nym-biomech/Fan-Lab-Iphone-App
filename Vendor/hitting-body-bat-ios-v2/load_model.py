"""Inference-only loader for the unchanged trained architecture and bat heads."""
import json
from pathlib import Path
import torch
from torch import nn
from model import HittingModel, ModelConfig


def load_model(folder):
    payload = torch.load(Path(folder) / 'model-weights.pt', map_location='cpu', weights_only=True)
    if set(payload) != {'model', 'config'}:
        raise ValueError('unexpected state in inference weights')
    model = HittingModel(ModelConfig(**payload['config']))
    model.input = nn.Linear(39, model.config.width)
    model.output = nn.Linear(model.config.width, 336)
    model.load_state_dict(payload['model'], strict=True)
    return model.eval()


class MobileWrapper(nn.Module):
    def __init__(self, model, scaler):
        super().__init__()
        self.model = model
        self.register_buffer('y_mean', torch.tensor(scaler['y_mean'], dtype=torch.float32))
        self.register_buffer('y_std', torch.tensor(scaler['y_std'], dtype=torch.float32))

    def forward(self, x, time, frame, query_time):
        z = self.model.encode(x, time, frame > .5)
        y = self.model.decode(z, query_time)
        return y * self.y_std + self.y_mean, z


def load_wrapper(folder):
    folder = Path(folder)
    return MobileWrapper(load_model(folder), json.loads((folder / 'scaler.json').read_text())).eval()
