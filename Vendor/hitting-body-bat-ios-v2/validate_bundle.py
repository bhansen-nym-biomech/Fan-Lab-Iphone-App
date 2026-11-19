"""Execute synthetic CPU/Core ML/Swift parity, including masks and reflection."""
import argparse
import json
from pathlib import Path
import platform
import statistics
import subprocess
import tempfile
import time
import numpy as np
import torch
from load_model import load_wrapper
from preprocess import prepare_model_input, query_times
from reference import infer


def arrays(sample, scaler):
    video=sample['video']
    x,t,_=prepare_model_input(sample['xy'],sample['valid'],sample['time_seconds'],
        video['width'],video['height'],sample['batting_side'],scaler)
    q=query_times(sample,t)
    return {'x':x[None], 'time':t[None], 'frame':np.ones((1,len(t)),dtype='float32'), 'query_time':q[None]}


def main(bundle, coreml=False, swift=False):
    bundle=Path(bundle);torch.set_num_threads(1)
    wrapper=load_wrapper(bundle);scaler=json.loads((bundle/'scaler.json').read_text())
    fixtures=sorted((bundle/'fixtures').glob('*-input.json'))
    expected={};values={};report={'platform':platform.platform(),'python':platform.python_version(),
        'torch':torch.__version__,'numpy':np.__version__,'tolerance_max_abs':.001,'fixtures':[]}
    for path in fixtures:
        sample=json.loads(path.read_text());v=arrays(sample,scaler);values[path.stem]=v
        with torch.inference_mode():
            y,z=wrapper(*(torch.from_numpy(v[k]) for k in ('x','time','frame','query_time')))
        y,z=y.numpy(),z.numpy();assert y.shape==(1,len(sample['query_time_seconds']),336) and z.shape==(1,512)
        assert np.isfinite(y).all() and np.isfinite(z).all()
        expected[path.stem]=(y,z)
        expected_path=bundle/'fixtures'/path.name.replace('-input.json','-expected.npz')
        prior_delta=None
        if expected_path.exists():
            with np.load(expected_path) as prior:
                prior_delta=max(float(np.max(np.abs(y-prior['physical_y']))),float(np.max(np.abs(z-prior['embedding_512']))))
                assert prior_delta<1e-5, 'Saved reference differs across validation environments'
        else:
            np.savez_compressed(expected_path,physical_y=y,embedding_512=z)
        report['fixtures'].append({'fixture':path.name,'input_frames':v['x'].shape[1],'query_frames':v['query_time'].shape[1],
                                  'prior_saved_reference_max_abs':prior_delta})
    # Mirroring the synthetic input into original L then canonicalizing recovers R.
    np.testing.assert_allclose(values['right-input']['x'],values['left-input']['x'],atol=1e-6,rtol=0)
    assert (values['missing-tip-input']['x'][...,[24,25,38]]==0).all()
    np.testing.assert_array_equal(values['missing-tip-input']['x'][...,:24],values['right-input']['x'][...,:24])
    assert (values['missing-limb-input']['x'][0,25:55][:,[2,3,6,7,10,11,27,29,31]]==0).all()
    # Explicit padding must not affect real outputs/embedding.
    pv={k:v.copy() for k,v in values['right-input'].items()}
    for k in ('x','time','frame'):
        pv[k]=np.pad(pv[k],((0,0),(0,7),(0,0)) if k=='x' else ((0,0),(0,7)))
    with torch.inference_mode():
        py,pz=wrapper(*(torch.from_numpy(pv[k]) for k in ('x','time','frame','query_time')))
    ey,ez=expected['right-input'];padding_delta=max(float(np.max(np.abs(py.numpy()-ey))),float(np.max(np.abs(pz.numpy()-ez))))
    assert padding_delta<1e-5
    report['padding_pytorch_max_abs']=padding_delta
    if not coreml:
        report['status']='reference_passed';(bundle/'reference-parity.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report));return
    import coremltools as ct
    report['coremltools']=ct.__version__;report['coreml']=[]
    models={}
    for unit in (ct.ComputeUnit.CPU_ONLY,ct.ComputeUnit.CPU_AND_GPU):
        start=time.perf_counter();model=ct.models.MLModel(str(bundle/'HittingBatMotion.mlpackage'),compute_units=unit)
        models[unit]=model;load_seconds=time.perf_counter()-start
        for key,v in [*values.items(),('right-padded',pv)]:
            ey,ez=expected['right-input' if key=='right-padded' else key]
            times=[]
            for _ in range(3):
                start=time.perf_counter();r=model.predict(v);times.append(time.perf_counter()-start)
            y,z=np.asarray(r['physical_y']),np.asarray(r['embedding_512'])
            assert y.shape==ey.shape and z.shape==ez.shape
            dy=float(np.max(np.abs(y-ey)));dz=float(np.max(np.abs(z-ez)))
            assert np.isfinite(y).all() and np.isfinite(z).all() and max(dy,dz)<.001
            report['coreml'].append({'fixture':key,'compute_units':str(unit),'physical_max_abs':dy,'embedding_max_abs':dz,
                'load_seconds':load_seconds,'latency_median_seconds':statistics.median(times),'status':'passed'})
    report['status']='passed';(bundle/'coreml-parity.json').write_text(json.dumps(report,indent=2)+'\n')
    if swift:
        with tempfile.TemporaryDirectory(prefix='hitting-bat-swift-') as temporary:
            tmp=Path(temporary);exe=tmp/'smoke'
            subprocess.run(['xcrun','swiftc','-module-cache-path',str(tmp/'cache'),str(bundle/'HittingBatMotion.swift'),
                str(bundle/'SwiftSmoke.swift'),'-o',str(exe)],check=True,timeout=120,capture_output=True,text=True)
            compiled=models[ct.ComputeUnit.CPU_AND_GPU].get_compiled_model_path()
            checks=[]
            for path in fixtures:
                output=tmp/(path.stem+'-swift.json');sample=json.loads(path.read_text())
                execution=subprocess.run([str(exe),compiled,str(bundle/'scaler.json'),str(path),str(output)],timeout=120,capture_output=True,text=True)
                if execution.returncode:
                    (bundle/'swift-failure.json').write_text(json.dumps({'fixture':path.name,'returncode':execution.returncode,
                        'stdout':execution.stdout,'stderr':execution.stderr},indent=2)+'\n')
                    raise RuntimeError('Swift fixture failed: '+path.name+'; see swift-failure.json')
                observed=json.loads(output.read_text());reference=infer(bundle,sample)
                keys={'positions':'positions_original_side_body_units','bases':'basis_original_side_coefficients',
                      'bat_positions':'bat_positions_original_side_body_units','bat_bases':'bat_basis_original_side_coefficients','embedding':'embedding_512'}
                deltas={key:float(np.max(np.abs(np.asarray(observed[key])-np.asarray(reference[value]).reshape(-1)))) for key,value in keys.items()}
                assert all(np.isfinite(v) and v<.001 for v in deltas.values())
                checks.append({'fixture':path.name,'status':'passed','max_abs':deltas})
            swift_report={'status':'passed','platform':platform.platform(),'checks':checks,'iPhone_execution':'not performed',
                          'swift_version':subprocess.check_output(['xcrun','swift','--version'],text=True).strip()}
            (bundle/'swift-parity.json').write_text(json.dumps(swift_report,indent=2)+'\n')
    print(json.dumps({'status':'passed','fixtures':len(fixtures),'coreml_checks':len(report['coreml']),'swift':swift,
                      'max_coreml_physical_abs':max(r['physical_max_abs'] for r in report['coreml'])}),flush=True)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--bundle',type=Path,required=True)
    p.add_argument('--coreml',action='store_true');p.add_argument('--swift',action='store_true')
    a=p.parse_args();main(a.bundle,a.coreml,a.swift)
