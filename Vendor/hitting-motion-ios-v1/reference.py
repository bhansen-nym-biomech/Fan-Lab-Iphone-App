"""CPU reference inference from one swing's 2D points; no source 3D inputs."""
import argparse
import json
from pathlib import Path
import sys

import numpy as np
import torch

from preprocess import prepare_model_input, decode_output, restore_original_side


def load_bundle(folder):
    folder = Path(folder)
    sys.path.insert(0, str(folder))
    from model import HittingModel, ModelConfig

    payload = torch.load(folder / 'model-weights.pt', map_location='cpu', weights_only=True)
    model = HittingModel(ModelConfig(**payload['config']))
    model.load_state_dict(payload['model'], strict=True)
    model.eval()
    scaler = json.loads((folder / 'scaler.json').read_text())
    schema = json.loads((folder / 'schema.json').read_text())
    return model, scaler, schema


def infer(bundle, sample):
    model, scaler, schema = load_bundle(bundle)
    video = sample['video']
    x, time, transform = prepare_model_input(
        sample['xy'], sample['valid'], sample['time_seconds'],
        int(video['width']), int(video['height']), sample['batting_side'], scaler,
    )
    query = np.asarray(sample.get('query_time_seconds', time), dtype='float64')
    if query.ndim != 1 or len(query) == 0 or not np.isfinite(query).all():
        raise ValueError('nonempty finite query_time_seconds required')
    if (np.diff(query) <= 0).any() or query[0] < 0 or query[-1] > float(time[-1]) + 1e-6:
        raise ValueError('query times must increase within the observed clip')
    with torch.inference_mode():
        # Frame mask marks sequence padding only. All supplied frames are real,
        # including frames with unavailable 2D joints in the separate 12 masks.
        frame = torch.ones((1, len(time)), dtype=torch.bool)
        latent = model.encode(torch.from_numpy(x)[None], torch.from_numpy(time)[None], frame)
        prediction = model.decode(latent, torch.from_numpy(query.astype('float32'))[None])[0].numpy()
    positions, bases = decode_output(prediction, scaler)
    result = {
        'schema_version': schema['version'],
        'checkpoint_sha256': schema['checkpoint']['source_checkpoint_sha256'],
        'time_seconds': query.tolist(),
        'positions_body_units': positions.tolist(),
        'basis_coefficients': bases.tolist(),
        'embedding_512': latent[0].numpy().tolist(),
        'input_transform': transform,
        'coordinate_frame': schema['output']['coordinate_frame'],
    }
    if sample.get('restore_original_side', False):
        original_p, original_b = restore_original_side(
            positions, bases, sample['batting_side'], schema['output']['opposite_indices'])
        result['positions_original_side_body_units'] = original_p.tolist()
        result['basis_original_side_coefficients'] = original_b.tolist()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', type=Path, required=True)
    parser.add_argument('--input', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    result = infer(args.bundle, json.loads(args.input.read_text()))
    args.output.write_text(json.dumps(result, separators=(',', ':'), allow_nan=False) + '\n')
    print(json.dumps({'output': str(args.output), 'frames': len(result['time_seconds']),
                      'checkpoint_sha256': result['checkpoint_sha256']}))


if __name__ == '__main__':
    main()
