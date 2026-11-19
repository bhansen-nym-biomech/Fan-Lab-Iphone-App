"""Portable 2D-only input adapter copied from the frozen Test 2 contract."""
import numpy as np

LANDMARKS = (
    'left_shoulder', 'right_shoulder', 'left_elbow', 'right_elbow',
    'left_wrist', 'right_wrist', 'left_hip', 'right_hip',
    'left_knee', 'right_knee', 'left_ankle', 'right_ankle',
)


def canonicalize_detector(xy, valid, side):
    if side not in ('L', 'R'):
        raise ValueError('per-swing batting side L or R required')
    xy = np.array(xy, copy=True)
    valid = np.array(valid, copy=True)
    if side == 'L':
        order = np.arange(12).reshape(-1, 2)[:, ::-1].reshape(-1)
        xy = xy[:, order]
        valid = valid[:, order]
        xy[..., 0] = 1 - xy[..., 0]
    return xy, valid


def normalize_2d(xy, valid, aspect):
    xy = np.asarray(xy, dtype=float).copy()
    valid = np.asarray(valid, bool)
    if xy.ndim != 3 or xy.shape[1:] != (12, 2) or valid.shape != xy.shape[:2]:
        raise ValueError('expected xy [T,12,2] and valid [T,12]')
    if not np.isfinite(aspect) or aspect <= 0:
        raise ValueError('positive image width/height required')
    valid = valid & np.isfinite(xy).all(-1)
    xy[..., 0] *= aspect
    good = valid[:, [0, 1, 6, 7, 8, 9, 10, 11]].all(-1)
    if not good.any():
        raise ValueError('no 2D normalization support')
    shoulders = (xy[:, 0] + xy[:, 1]) / 2
    hips = (xy[:, 6] + xy[:, 7]) / 2
    torso = np.linalg.norm(shoulders - hips, axis=-1)
    legs = sum(
        np.linalg.norm(xy[:, a] - xy[:, b], axis=-1)
        + np.linalg.norm(xy[:, b] - xy[:, c], axis=-1)
        for a, b, c in ((6, 8, 10), (7, 9, 11))
    ) / 2
    scale = float(np.median((torso + legs)[good]))
    origin = hips[np.flatnonzero(good)[0]]
    if not np.isfinite(scale) or scale <= 1e-8:
        raise ValueError('degenerate 2D scale')
    result = np.where(valid[..., None], (xy - origin) / scale, 0).astype('float32')
    return result, valid, {
        'origin_image_height_units': origin.tolist(),
        'scale_image_height_units': scale,
    }


def prepare_model_input(xy, valid, time_seconds, width, height, side, scaler):
    xy = np.asarray(xy, dtype=float)
    valid = np.asarray(valid, dtype=bool)
    time = np.asarray(time_seconds, dtype='float64')
    if len(xy) < 2 or time.shape != (len(xy),):
        raise ValueError('at least two frames and one timestamp per frame required')
    if not np.isfinite(time).all() or (np.diff(time) <= 0).any():
        raise ValueError('strictly increasing finite timestamps required')
    if width <= 0 or height <= 0:
        raise ValueError('positive frame dimensions required')
    if valid.shape != xy.shape[:2] or xy.shape[1:] != (12, 2):
        raise ValueError('expected twelve xy pairs and masks per frame')
    if np.any(valid & ((xy < 0) | (xy > 1)).any(-1)):
        raise ValueError('mark out-of-frame landmarks unavailable')
    xy, valid = canonicalize_detector(xy, valid, side)
    normalized, valid, metadata = normalize_2d(xy, valid, width / height)
    flat = normalized.reshape(len(xy), 24)
    mask = np.repeat(valid, 2, axis=-1)
    x = np.where(mask, (flat - scaler['x_mean']) / scaler['x_std'], 0)
    x = np.concatenate([x, valid], axis=-1).astype('float32')
    return x, (time - time[0]).astype('float32'), {
        **metadata, 'side': side, 'frame_width': width, 'frame_height': height,
        'input_frame_count': len(xy), 'time_origin_seconds': float(time[0]),
    }


def decode_output(prediction, scaler):
    y = np.asarray(prediction, dtype='float32')
    if y.ndim != 2 or y.shape[1] != 312:
        raise ValueError('expected output [Q,312]')
    physical = y * np.asarray(scaler['y_std']) + np.asarray(scaler['y_mean'])
    return physical[:, :78].reshape(-1, 26, 3), physical[:, 78:].reshape(-1, 26, 3, 3)


def restore_original_side(positions, bases, side, opposite_indices):
    """Invert the training reflection for an original left-handed swing."""
    if side not in ('L', 'R'):
        raise ValueError('per-swing batting side L or R required')
    p = np.asarray(positions)
    b = np.asarray(bases)
    if p.shape[-2:] != (26, 3) or b.shape != p.shape[:-1] + (3, 3):
        raise ValueError('expected positions [Q,26,3] and bases [Q,26,3,3]')
    if side == 'R':
        return p.copy(), b.copy()
    opposite = np.asarray(opposite_indices, dtype=int)
    world = np.diag([-1., 1., 1.])
    local = np.diag([-1., 1., 1.])
    return p[..., opposite, :] @ world.T, world @ b[..., opposite, :, :] @ local
