# Minimal Core ML (legacy NeuralNetwork) writer, no dependencies: a residual conv net on a [3,H,W] fp32 array.
import struct, sys, random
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
def half(x): return struct.pack('<e',x)
def arr(shape): return b''.join(vint(1,s) for s in shape)+vint(2,65568)   # ArrayFeatureType FLOAT32
def feature(name,shape): return vstr(1,name)+vlen(3, vlen(5, arr(shape)))
def conv(name,inp,out,cin,cout,k,act=None):
    n=cin*cout*k*k
    w=b''.join(half(random.gauss(0,(2.0/(cin*k*k))**0.5)) for _ in range(n))
    b=b''.join(half(0.0) for _ in range(cout))
    p=vint(1,cout)+vint(2,cin)+vint(10,1)+vint(20,k)+vint(20,k)+vint(30,1)+vint(30,1)+vint(40,1)+vint(40,1)
    p+=vlen(51,vint(1,0))+vint(70,1)+vlen(90,vlen(2,w))+vlen(91,vlen(2,b))
    layers=[vstr(1,name)+vstr(2,inp)+vstr(3,out if not act else out+'_c')+vlen(100,p)]
    if act: layers.append(vstr(1,name+'_a')+vstr(2,out+'_c')+vstr(3,out)+vlen(130,vlen(15,vflt(1,0.1))))
    return layers, n+cout
def model(spec, H, W, path):
    layers=[]; params=0; prev='image'; cin=3
    for i,(cout,k) in enumerate(spec):
        last=i==len(spec)-1
        l,p=conv('c%d'%i,prev,'t%d'%i,cin,cout,k,None if last else 'leaky'); layers+=l; params+=p; prev='t%d'%i; cin=cout
    layers.append(vstr(1,'res')+vstr(2,'image')+vstr(2,prev)+vstr(3,'out')+vlen(230,vflt(1,0.0)))
    nn=b''.join(vlen(1,l) for l in layers)
    desc=vlen(1,feature('image',[3,H,W]))+vlen(10,feature('out',[3,H,W]))
    m=vint(1,4)+vlen(2,desc)+vlen(500,nn)
    open(path,'wb').write(m); print(path, params, 'params')
def span(C, L, H, W, path):
    # SPAN body at the low-res size: conv 3->C, L SPAB blocks ((o + f) * (sigmoid(o) - 0.5)), conv C->12 (PixelShuffle 2 input)
    layers=[]; params=0
    l,p=conv('h','image','f0',3,C,3); layers+=l; params+=p; f='f0'
    for i in range(L):
        l,p=conv('a%d'%i,f,'a%d'%i,C,C,3,'leaky'); layers+=l; params+=p
        l,p=conv('b%d'%i,'a%d'%i,'b%d'%i,C,C,3,'leaky'); layers+=l; params+=p
        l,p=conv('o%d'%i,'b%d'%i,'o%d'%i,C,C,3); layers+=l; params+=p
        layers.append(vstr(1,'s%d'%i)+vstr(2,'o%d'%i)+vstr(3,'s%d'%i)+vlen(130,vlen(40,b'')))
        layers.append(vstr(1,'sm%d'%i)+vstr(2,'s%d'%i)+vstr(3,'sm%d'%i)+vlen(230,vflt(1,-0.5)))
        layers.append(vstr(1,'r%d'%i)+vstr(2,'o%d'%i)+vstr(2,f)+vstr(3,'r%d'%i)+vlen(230,vflt(1,0.0)))
        layers.append(vstr(1,'m%d'%i)+vstr(2,'r%d'%i)+vstr(2,'sm%d'%i)+vstr(3,'f%d'%(i+1))+vlen(231,vflt(1,1.0)))
        f='f%d'%(i+1)
    l,p=conv('t',f,'out',C,12,3); layers+=l; params+=p
    nn=b''.join(vlen(1,l) for l in layers)
    desc=vlen(1,feature('image',[3,H,W]))+vlen(10,feature('out',[12,H,W]))
    open(path,'wb').write(vint(1,4)+vlen(2,desc)+vlen(500,nn)); print(path, params, 'params')
H,W=int(sys.argv[1]),int(sys.argv[2])
if len(sys.argv) > 3:   # mkmodel.py h w span C L
    span(int(sys.argv[4]), int(sys.argv[5]), H, W, 'span%s_%s.mlmodel' % (sys.argv[4], sys.argv[5])); sys.exit()
model([(8,3),(16,3),(8,1),(3,1)],H,W,'small.mlmodel')
model([(32,3),(32,3),(32,3),(32,3),(3,3)],H,W,'big.mlmodel')
