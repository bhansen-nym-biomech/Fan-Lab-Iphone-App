"""Run one whole swing through the portable, inference-only CPU graph."""
import argparse
import json
from pathlib import Path
import torch
from load_model import load_wrapper
from preprocess import prepare_model_input, query_times, unpack, restore_original_side, restore_bat


def infer(bundle, sample):
    bundle = Path(bundle)
    schema = json.loads((bundle / 'schema.json').read_text())
    scaler = json.loads((bundle / 'scaler.json').read_text())
    video = sample['video']
    x, t, transform = prepare_model_input(sample['xy'], sample['valid'], sample['time_seconds'],
        video['width'], video['height'], sample['batting_side'], scaler)
    q = query_times(sample, t)
    with torch.inference_mode():
        y, z = load_wrapper(bundle)(torch.from_numpy(x)[None], torch.from_numpy(t)[None],
            torch.ones(1, len(t)), torch.from_numpy(q)[None])
    values = unpack(y[0].numpy())
    result = {k: v.tolist() for k, v in values.items()}
    if sample.get('restore_original_side', False):
        p, b = restore_original_side(values['positions_body_units'], values['basis_coefficients'],
            sample['batting_side'], schema['output']['opposite_indices'])
        bp, bb = restore_bat(values['bat_positions_body_units'], values['bat_basis_coefficients'], sample['batting_side'])
        result.update(positions_original_side_body_units=p.tolist(), basis_original_side_coefficients=b.tolist(),
            bat_positions_original_side_body_units=bp.tolist(), bat_basis_original_side_coefficients=bb.tolist())
    return {**result, 'time_seconds': q.tolist(), 'embedding_512': z[0].numpy().tolist(),
            'input_transform': transform, 'checkpoint_sha256': schema['checkpoint']['source_checkpoint_sha256']}


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--bundle', type=Path, required=True)
    p.add_argument('--input', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    a = p.parse_args(); torch.set_num_threads(1)
    result = infer(a.bundle, json.loads(a.input.read_text()))
    a.output.write_text(json.dumps(result, separators=(',', ':'), allow_nan=False) + '\n')
    print(json.dumps({'output': str(a.output), 'frames': len(result['time_seconds'])}))
