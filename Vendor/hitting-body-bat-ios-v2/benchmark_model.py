"""Documented fixed-vector transformer; no uncompressed skip around its vector."""
import math
import torch
from torch import nn
from torch.nn import functional as F


class Block(nn.Module):
    def __init__(self,width=256,heads=4,activation='gelu'):
        super().__init__()
        if activation not in {'gelu','silu','relu'}:
            raise ValueError('Unsupported feed-forward activation')
        self.activation=activation
        self.heads=heads
        self.norm1=nn.LayerNorm(width)
        self.qkv=nn.Linear(width,3*width)
        self.out=nn.Linear(width,width)
        self.norm2=nn.LayerNorm(width)
        self.ff1=nn.Linear(width,width*4)
        self.ff2=nn.Linear(width*4,width)

    def forward(self,x,valid):
        b,t,d=x.shape
        qkv=self.qkv(self.norm1(x)).reshape(b,t,3,self.heads,d//self.heads).permute(2,0,3,1,4)
        q,k,v=qkv.unbind(0)
        mask=None if valid is None else valid[:,None,None,:]
        a=F.scaled_dot_product_attention(q,k,v,attn_mask=mask,dropout_p=0)
        x=x+self.out(a.transpose(1,2).reshape(b,t,d))
        return x+self.ff2(getattr(F,self.activation)(self.ff1(self.norm2(x))))


class MotionAutoencoder(nn.Module):
    def __init__(self,context_size,width=256,layers=4,latent=256,component_mask_size=0,activation='gelu'):
        super().__init__()
        self.width=width
        self.input=nn.Linear(312,width)
        self.component_mask=nn.Linear(component_mask_size,width,bias=False) if component_mask_size else None
        self.context_encoder=nn.Linear(context_size,width,bias=False)
        self.context_decoder=nn.Linear(context_size,width,bias=False)
        self.encoder=nn.ModuleList([Block(width,activation=activation) for _ in range(layers)])
        self.encoder_norm=nn.LayerNorm(width)
        self.pool_query=nn.Parameter(torch.randn(width)/math.sqrt(width))
        self.bottleneck=nn.Linear(width,latent)
        self.latent=nn.Linear(latent,width)
        self.decoder=nn.ModuleList([Block(width,activation=activation) for _ in range(layers)])
        self.decoder_norm=nn.LayerNorm(width)
        self.output=nn.Linear(width,312)

    def time_encoding(self,time):
        frequency=torch.exp(torch.arange(0,self.width,2,device=time.device,dtype=torch.float32)*(-math.log(10000)/self.width))
        phase=time[:,:,None]*300*frequency
        return torch.stack([phase.sin(),phase.cos()],dim=-1).flatten(-2)

    def forward(self,x,time,context,valid,component_valid=None):
        temporal=self.time_encoding(time)
        h=self.input(x)+temporal+self.context_encoder(context)[:,None]
        if self.component_mask is not None:
            if component_valid is None:
                raise ValueError('This model requires explicit component masks')
            h=h+self.component_mask(component_valid.to(x.dtype))
        for block in self.encoder:
            h=block(h,valid)
        h=self.encoder_norm(h)
        score=(h*self.pool_query).sum(-1)/math.sqrt(self.width)
        score=score.masked_fill(~valid,float('-inf'))
        z=self.bottleneck((h*score.softmax(-1)[:,:,None]).sum(1))
        h=self.latent(z)[:,None]+temporal+self.context_decoder(context)[:,None]
        for block in self.decoder:
            h=block(h,valid)
        return self.output(self.decoder_norm(h)),z


def reconstruction_loss(pred,target,joint_valid):
    pred=pred.reshape(*pred.shape[:2],26,12)
    target=target.reshape_as(pred)
    denom=joint_valid.sum().clamp_min(1)
    pos=((pred[...,:3]-target[...,:3])**2).mean(-1)
    rot=((pred[...,3:]-target[...,3:])**2).mean(-1)
    r=pred[...,3:].float().reshape(*pred.shape[:3],3,3)
    ortho=((r.transpose(-1,-2)@r-torch.eye(3,device=r.device))**2).mean((-2,-1))
    p=(pos*joint_valid).sum()/denom
    o=(rot*joint_valid).sum()/denom
    return p+o+0.01*(ortho*joint_valid).sum()/denom, p.detach(), o.detach()
