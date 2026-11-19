"""Thirteen-point adapter using the unchanged body-only normalization contract."""
import numpy as np
from body_preprocess import LANDMARKS as BODY_LANDMARKS, normalize_2d, restore_original_side

LANDMARKS = BODY_LANDMARKS + ('bat_tip',)
PAIR_ORDER = np.array([1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 12])


def prepare_model_input(xy, valid, time_seconds, width, height, side, scaler):
    xy = np.asarray(xy, dtype='float64').copy()
    valid = np.asarray(valid, dtype=bool).copy()
    time = np.asarray(time_seconds, dtype='float64')
    if xy.ndim != 3 or xy.shape[1:] != (13, 2) or valid.shape != xy.shape[:2]:
        raise ValueError('expected xy [T,13,2] and valid [T,13]')
    if not 2 <= len(xy) <= 2304 or time.shape != (len(xy),):
        raise ValueError('2..2304 observations and one timestamp per frame required')
    if not np.isfinite(time).all() or (np.diff(time) <= 0).any():
        raise ValueError('strictly increasing finite timestamps required')
    if side not in ('L', 'R') or not np.isfinite([width, height]).all() or min(width, height) <= 0:
        raise ValueError('positive image dimensions and per-swing side L/R required')
    valid &= np.isfinite(xy).all(-1)
    if np.any(valid & ((xy < 0) | (xy > 1)).any(-1)):
        raise ValueError('mark out-of-frame landmarks unavailable')
    if side == 'L':
        xy, valid = xy[:, PAIR_ORDER], valid[:, PAIR_ORDER]
        xy[..., 0] = 1 - xy[..., 0]
    aspect = width / height
    body, body_valid, transform = normalize_2d(xy[:, :12], valid[:, :12], aspect)
    tip = xy[:, 12:13].copy()
    tip[..., 0] *= aspect
    tip = np.where(valid[:, 12:13, None],
                   (tip - transform['origin_image_height_units']) / transform['scale_image_height_units'], 0).astype('float32')
    normalized = np.concatenate([body, tip], axis=1)
    valid[:, :12] = body_valid
    mean, std = np.asarray(scaler['x_mean']), np.asarray(scaler['x_std'])
    if mean.shape != (26,) or std.shape != (26,) or not np.isfinite(std).all() or (std <= 0).any():
        raise ValueError('invalid 26-channel input scaler')
    x = np.where(np.repeat(valid, 2, axis=-1), (normalized.reshape(-1, 26) - mean) / std, 0)
    x = np.concatenate([x, valid], axis=-1).astype('float32')
    return x, (time - time[0]).astype('float32'), {
        **transform, 'side': side, 'frame_width': width, 'frame_height': height,
        'input_frame_count': len(xy), 'time_origin_seconds': float(time[0]),
    }


def query_times(sample, elapsed):
    q = np.asarray(sample.get('query_time_seconds', elapsed), dtype='float64')
    if q.ndim != 1 or not 1 <= len(q) <= 2304 or not np.isfinite(q).all():
        raise ValueError('1..2304 finite query times required')
    if (np.diff(q) <= 0).any() or q[0] < 0 or q[-1] > float(elapsed[-1]) + 1e-6:
        raise ValueError('query times must increase within the observed clip')
    return q.astype('float32')


def unpack(physical):
    y = np.asarray(physical, dtype='float32')
    if y.ndim != 2 or y.shape[1] != 336 or not np.isfinite(y).all():
        raise ValueError('expected finite physical output [Q,336]')
    return {'positions_body_units': y[:, :78].reshape(-1, 26, 3),
            'basis_coefficients': y[:, 78:312].reshape(-1, 26, 3, 3),
            'bat_positions_body_units': y[:, 312:318].reshape(-1, 2, 3),
            'bat_basis_coefficients': y[:, 318:336].reshape(-1, 2, 3, 3)}


def restore_bat(positions, bases, side):
    if side not in ('L', 'R'):
        raise ValueError('per-swing side L/R required')
    if side == 'R':
        return positions.copy(), bases.copy()
    mirror = np.diag([-1., 1., 1.])
    # Knob/Top identities do not swap under reflection.
    return positions @ mirror, mirror @ bases @ mirror
