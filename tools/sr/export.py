# sr_weights.npz (MLX) -> Core ML NeuralNetwork .mlmodel, [3,H,W] fp32 in/out (same writer as tests/bench/ane/mkmodel.py)
import sys, struct, numpy as np
def varint(n):
    out=b''
    while True:
        b=n&0x7f; n>>=7
        if n: out+=bytes([b|0x80])
        else: return out+bytes([b])
def key(f,w): return varint((f<<3)|w)
def vint(f,n): return key(f,0)+varint(n & 0xFFFFFFFFFFFFFFFF)
def vlen(f,b): return key(f,2)+varint(len(b))+b
def vstr(f,s): return vlen(f,s.encode())
def vflt(f,x): return key(f,5)+struct.pack('<f',x)
def arr(shape): return b''.join(vint(1,s) for s in shape)+vint(2,65568)
def feature(name,shape): return vstr(1,name)+vlen(3, vlen(5, arr(shape)))
w=np.load(sys.argv[1]); H,W=int(sys.argv[2]),int(sys.argv[3])
n=len([k for k in w.files if k.endswith('_w')])
layers=[]; prev='image'
for i in range(n):
    wt=w[f'c{i}_w'].transpose(0,3,1,2).astype(np.float16); bs=w[f'c{i}_b'].astype(np.float16)
    cout,cin,k,_=wt.shape; last=i==n-1; out='t%d'%i
    p=vint(1,cout)+vint(2,cin)+vint(10,1)+vint(20,k)+vint(20,k)+vint(30,1)+vint(30,1)+vint(40,1)+vint(40,1)
    p+=vlen(51,vint(1,0))+vint(70,1)+vlen(90,vlen(2,wt.tobytes()))+vlen(91,vlen(2,bs.tobytes()))
    layers.append(vstr(1,'c%d'%i)+vstr(2,prev)+vstr(3,out if last else out+'_c')+vlen(100,p))
    if not last: layers.append(vstr(1,'a%d'%i)+vstr(2,out+'_c')+vstr(3,out)+vlen(130,vlen(15,vflt(1,0.1))))
    prev=out
layers.append(vstr(1,'res')+vstr(2,'image')+vstr(2,prev)+vstr(3,'out')+vlen(230,vflt(1,0.0)))
nn=b''.join(vlen(1,l) for l in layers)
desc=vlen(1,feature('image',[3,H,W]))+vlen(10,feature('out',[3,H,W]))
open(sys.argv[4],'wb').write(vint(1,4)+vlen(2,desc)+vlen(500,nn)); print('wrote', sys.argv[4])
