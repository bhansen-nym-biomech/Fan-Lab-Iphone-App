"""Nonidentifying interface fixtures; these measure software parity, not accuracy."""
import copy
import json
import math
from pathlib import Path


def make(frames=121):
    base = [(.46,.32),(.54,.32),(.43,.42),(.57,.42),(.41,.50),(.59,.50),
            (.47,.53),(.53,.53),(.46,.70),(.54,.70),(.45,.89),(.55,.89),(.64,.18)]
    xy = [[[x + .02*math.sin(2*math.pi*i/max(1,frames-1)), y]
           for x,y in base] for i in range(frames)]
    return {'provenance': 'synthetic interface fixture; no athlete data',
            'video': {'width':1280, 'height':720}, 'batting_side':'R',
            'time_seconds':[12.3+i/60 for i in range(frames)],
            'query_time_seconds':[i/240 for i in range((frames-1)*4+1)],
            'xy':xy, 'valid':[[True]*13 for _ in range(frames)], 'restore_original_side':True}


def write_fixtures(folder):
    folder=Path(folder);folder.mkdir(exist_ok=True)
    right=make();left=copy.deepcopy(right);left['batting_side']='L'
    order=[1,0,3,2,5,4,7,6,9,8,11,10,12]
    left['xy']=[[[1-frame[j][0],frame[j][1]] for j in order] for frame in right['xy']]
    limb=copy.deepcopy(right)
    for i in range(25,55):
        for j in (1,3,5):
            limb['valid'][i][j]=False;limb['xy'][i][j]=[None,None]
    tip=copy.deepcopy(right)
    for i in range(len(tip['xy'])):
        tip['valid'][i][12]=False;tip['xy'][i][12]=[None,None]
    fixtures={'right':right,'left':left,'missing-limb':limb,'missing-tip':tip,
              'short':make(2),'long':make(576)}
    for name,sample in fixtures.items():
        (folder/(name+'-input.json')).write_text(json.dumps(sample,separators=(',',':'))+'\n')
    return fixtures
