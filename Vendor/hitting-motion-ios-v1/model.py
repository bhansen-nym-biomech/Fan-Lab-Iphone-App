"""One whole-swing vector; timestamp-only pointwise decoder, no sequence skip."""
from dataclasses import dataclass
from pathlib import Path
import math
import sys
import torch
from torch import nn
try:
    from benchmark_model import Block
except ImportError:
    sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'movement-embeddings'))
    from benchmark_model import Block

@dataclass
class ModelConfig:
    width:int=512
    latent:int=512
    layers:int=2

class Residual(nn.Module):
    def __init__(self,width):
        super().__init__();self.net=nn.Sequential(nn.LayerNorm(width),nn.Linear(width,width*4),nn.GELU(),nn.Linear(width*4,width))
    def forward(self,x):return x+self.net(x)

class HittingModel(nn.Module):
    def __init__(self,config=ModelConfig()):
        super().__init__();self.config=config;w=config.width
        if w%4 or config.latent!=512 or config.layers!=2:raise ValueError('baseline requires 2 blocks, 512-vector and width divisible by 4')
        self.input=nn.Linear(36,w);self.encoder=nn.ModuleList([Block(w) for _ in range(config.layers)])
        self.norm=nn.LayerNorm(w);self.pool=nn.Parameter(torch.randn(w)/math.sqrt(w))
        self.bottleneck=nn.Linear(w,512);self.latent=nn.Linear(512,w)
        self.decoder=nn.Sequential(*[Residual(w) for _ in range(config.layers)],nn.LayerNorm(w))
        self.output=nn.Linear(w,312)
        self.register_buffer('frequencies',torch.exp(torch.arange(0,w,2)*(-math.log(10000)/w)))
    def time_encoding(self,t):
        phase=t[...,None]*240*self.frequencies
        return torch.stack([phase.sin(),phase.cos()],dim=-1).flatten(-2)
    def encode(self,x,t,valid):
        if not valid.any(1).all():raise ValueError('empty sequence')
        x=torch.where(valid[...,None],x,0);t=torch.where(valid,t,0)
        h=self.input(x)+self.time_encoding(t)
        for layer in self.encoder:h=layer(h,valid)
        h=self.norm(h);scores=(h*self.pool).sum(-1)/math.sqrt(self.config.width)
        scores=scores.masked_fill(~valid,float('-inf'))
        return self.bottleneck((h*scores.softmax(-1)[...,None]).sum(1))
    def decode(self,z,query_time):
        return self.output(self.decoder(self.latent(z)[:,None]+self.time_encoding(query_time)))
    def forward(self,x,time,frame):
        z=self.encode(x,time,frame)
        return self.decode(z,torch.where(frame,time,0)),z
