"""Extract unmodified vendor expected tensors and independent preprocessing fixtures."""
from pathlib import Path
import json, sys, shutil, hashlib
import numpy as np
root=Path(__file__).resolve().parent.parent
vendor=root/'Vendor/hitting-body-bat-ios-v2'
sys.path.insert(0,str(vendor))
from preprocess import prepare_model_input
out=root/'FanLabTests/Fixtures/body-bat-v2-fixtures'
out.mkdir(parents=True,exist_ok=True)
scaler=json.loads((vendor/'scaler.json').read_text())
manifest={}
for name in ['right','left','missing-limb','missing-tip','short','long']:
    source=vendor/f'fixtures/{name}-input.json'
    shutil.copyfile(source,out/source.name)
    sample=json.loads(source.read_text())
    x,time,transform=prepare_model_input(sample['xy'],sample['valid'],sample['time_seconds'],sample['video']['width'],sample['video']['height'],sample['batting_side'],scaler)
    x.astype('<f4').tofile(out/f'{name}-x.f32')
    npz=np.load(vendor/f'fixtures/{name}-expected.npz')
    for key,dest in [('physical_y','physical'),('embedding_512','embedding')]:
        np.asarray(npz[key],dtype='<f4').tofile(out/f'{name}-{dest}.f32')
    (out/f'{name}-preparation.json').write_text(json.dumps(dict(time=time.tolist(),origin=np.asarray(transform['origin_image_height_units']).tolist(),scale=float(transform['scale_image_height_units']))))
    manifest[name]={"input_sha256":hashlib.sha256(source.read_bytes()).hexdigest(),"npz_sha256":hashlib.sha256((vendor/f'fixtures/{name}-expected.npz').read_bytes()).hexdigest()}
(out/'provenance.json').write_text(json.dumps(manifest,indent=2))
print(out)
