"""Compare padded fixed-shape Core ML output with the same CPU PyTorch graph."""
import argparse
import json
from pathlib import Path
import statistics
import time

import coremltools as ct
import numpy as np
import torch

from export_coreml import INPUT_FRAMES, OUTPUT_FRAMES, load_wrapper
from preprocess import prepare_model_input


def inputs(sample, scaler, padded=True):
    video=sample['video']
    x,t,_=prepare_model_input(sample['xy'],sample['valid'],sample['time_seconds'],
                              video['width'],video['height'],sample['batting_side'],scaler)
    q=np.asarray(sample['query_time_seconds'],dtype='float32')
    if padded and (len(x)>INPUT_FRAMES or len(q)>OUTPUT_FRAMES):
        raise ValueError('fixture exceeds fixed Core ML shapes')
    if not padded and (len(x)>2304 or len(q)>2304):
        raise ValueError('fixture exceeds bounded flexible Core ML shapes')
    source_size=INPUT_FRAMES if padded else len(x)
    query_size=OUTPUT_FRAMES if padded else len(q)
    values={
        'x':np.zeros((1,source_size,36),dtype='float32'),
        'time':np.zeros((1,source_size),dtype='float32'),
        'frame':np.zeros((1,source_size),dtype='float32'),
        'query_time':np.zeros((1,query_size),dtype='float32'),
    }
    values['x'][0,:len(x)]=x;values['time'][0,:len(x)]=t
    values['frame'][0,:len(x)]=1;values['query_time'][0,:len(q)]=q
    return values,len(x),len(q)


def run(bundle,model_path,fixture,output,padded=True):
    scaler=json.loads((bundle/'scaler.json').read_text())
    sample=json.loads(fixture.read_text())
    values,n,q=inputs(sample,scaler,padded)
    wrapper=load_wrapper(bundle)
    torch.set_num_threads(2)
    args=tuple(torch.from_numpy(values[k]) for k in ('x','time','frame','query_time'))
    with torch.inference_mode():
        wrapper(*args)
        t0=time.perf_counter();reference_y,reference_z=wrapper(*args)
        torch_seconds=time.perf_counter()-t0
    expected_y=reference_y.numpy();expected_z=reference_z.numpy()
    checks=[]
    for unit in (ct.ComputeUnit.CPU_ONLY,ct.ComputeUnit.CPU_AND_GPU):
        model=ct.models.MLModel(str(model_path),compute_units=unit)
        model.predict(values)
        timings=[]
        for _ in range(3):
            start=time.perf_counter();result=model.predict(values);timings.append(time.perf_counter()-start)
        y=np.asarray(result['physical_y']);z=np.asarray(result['embedding_512'])
        if y.shape!=(1,values['query_time'].shape[1],312) or z.shape!=(1,512):
            raise ValueError('Core ML shape mismatch')
        diff_y=np.abs(y[:,:q]-expected_y[:,:q]);diff_z=np.abs(z-expected_z)
        checks.append({'compute_units':str(unit),'physical_max_abs':float(diff_y.max()),
                       'physical_mean_abs':float(diff_y.mean()),'embedding_max_abs':float(diff_z.max()),
                       'latency_median_seconds':statistics.median(timings),
                       'finite':bool(np.isfinite(y).all() and np.isfinite(z).all())})
    report={'fixture':str(fixture),'input_frames':n,'query_frames':q,
            'model_input_frames':values['x'].shape[1],
            'model_query_frames':values['query_time'].shape[1],
            'torch_cpu_seconds':torch_seconds,'checks':checks,
            'tolerance_physical_max_abs':1e-3,'tolerance_embedding_max_abs':1e-3,
            'status':'passed' if all(c['finite'] and c['physical_max_abs']<1e-3 and
                                     c['embedding_max_abs']<1e-3 for c in checks) else 'failed'}
    output.write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps(report),flush=True)
    if report['status']!='passed':raise SystemExit(1)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle',type=Path,required=True)
    parser.add_argument('--model',type=Path,required=True)
    parser.add_argument('--fixture',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--unpadded',action='store_true')
    args=parser.parse_args()
    run(args.bundle,args.model,args.fixture,args.output,not args.unpadded)
