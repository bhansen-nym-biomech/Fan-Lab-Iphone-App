"""Create nonidentifying 60-fps phone-shaped points for interface/parity checks."""
import argparse
import json
import math
from pathlib import Path


def make(frames=121, side='R', width=1280, height=720):
    base = [(.46,.32),(.54,.32),(.43,.42),(.57,.42),(.41,.50),(.59,.50),
            (.47,.53),(.53,.53),(.46,.70),(.54,.70),(.45,.89),(.55,.89)]
    xy = []
    valid = []
    for i in range(frames):
        swing = math.sin(2 * math.pi * i / max(1,frames-1))
        frame = [[x + .025*swing + (.018*swing if j in (4,5) else 0),
                  y + (.012*math.cos(2*math.pi*i/max(1,frames-1)) if j in (4,5) else 0)]
                 for j,(x,y) in enumerate(base)]
        mask = [True] * 12
        if 30 <= i < 36:
            frame[5] = [None, None]
            mask[5] = False
        xy.append(frame)
        valid.append(mask)
    return {
        'schema_version': 'hitting-input12-ankles-v2',
        'provenance': 'synthetic interface fixture; no athlete/video/source data',
        'video': {'width': width, 'height': height, 'nominal_fps': 60},
        'batting_side': side,
        'time_seconds': [12.3 + i/60 for i in range(frames)],
        'query_time_seconds': [i/240 for i in range((frames-1)*4+1)],
        'xy': xy,
        'valid': valid,
    }


if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--frames',type=int,default=121)
    parser.add_argument('--side',choices=('L','R'),default='R')
    parser.add_argument('--width',type=int,default=1280)
    parser.add_argument('--height',type=int,default=720)
    args=parser.parse_args()
    if not 2<=args.frames<=576:raise ValueError('fixture frames must fit 2304 output queries')
    args.output.write_text(json.dumps(make(args.frames,args.side,args.width,args.height),separators=(',',':'))+'\n')
    print(args.output)
