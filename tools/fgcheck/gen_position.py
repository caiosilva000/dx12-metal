# Where does a generated frame sit between two real frames? usage: gen_position.py <D3D12MTL_SCREENSHOT_DIR dump dir>
# Needs dumps of CONSECUTIVE presents: run with D3D12MTL_SCREENSHOT_DIR=<dir>, walk sideways in the game and touch
# <dir>/shot in a tight loop (`while :; do touch <dir>/shot; sleep 0.01; done`): <dir>/frame<N>_full.ppm is real frame N,
# <dir>/gen/frame<N>_full.ppm the frame generated before it. Needs ffmpeg, no numpy. Prints, per frame, the real-to-real
# shift and `t` = how far along that shift the generated frame is (a good FG gives ~0.5; 1.0 = a copy of the real frame;
# erratic = wrong motion vectors). Scenes with texture and a steady walk work best (a dark empty wall is noise).
# Also useful: ffmpeg -i gen.ppm -i real.ppm -lavfi psnr -f null -  (a copy of the real frame is > 50 dB, a real
# interpolation sits near the PSNR between the two neighbours).
import sys,glob,os,subprocess,re,statistics as st
d=sys.argv[1]
W,H=216,140
def gray(p):
    r=subprocess.run(['ffmpeg','-v','error','-i',p,'-vf','scale=432:280,crop=%d:%d:108:70,format=gray'%(W,H),'-f','rawvideo','-'],capture_output=True).stdout
    return r
def shift(a,b,R=8):
    # best integer (dx,dy) with b(x+dx,y+dy)~a(x,y), subsampled SAD, parabola refine on x only/ y
    best={}
    m=R
    for dy in range(-R,R+1):
        for dx in range(-R,R+1):
            s=0
            for y in range(m,H-m,3):
                ra=a[y*W+m:y*W+W-m:3]; rb=b[(y+dy)*W+m+dx:(y+dy)*W+W-m+dx:3]
                s+=sum(abs(p-q) for p,q in zip(ra,rb))
            best[(dx,dy)]=s
    (bx,by)=min(best,key=best.get)
    def ref(c,l,r): 
        den=l-2*c+r; return 0 if den<=0 else 0.5*(l-r)/den
    fx=bx+(ref(best[(bx,by)],best[(bx-1,by)],best[(bx+1,by)]) if abs(bx)<R else 0)
    fy=by+(ref(best[(bx,by)],best[(bx,by-1)],best[(bx,by+1)]) if abs(by)<R else 0)
    return fx,fy,best[(bx,by)]
reals=sorted(glob.glob(d+'/frame*_full.ppm'),key=lambda p:int(re.findall(r'(\d+)',os.path.basename(p))[0]))
gens=sorted(glob.glob(d+'/gen/*.ppm'),key=lambda p:int(re.findall(r'(\d+)',os.path.basename(p))[0]))
print(len(reals),len(gens),file=sys.stderr)
num=lambda p:int(re.findall(r'(\d+)',os.path.basename(p))[0])
R={num(p):p for p in reals}; G={num(p):p for p in gens}
out=[]
for n in sorted(R):
    if n-1 in R and n in G:
        a,b,g=gray(R[n-1]),gray(R[n]),gray(G[n])
        ab=shift(a,b); ag=shift(a,g); gb=shift(g,b)
        out.append((n,ab,ag,gb))
for n,ab,ag,gb in out[:40]:
    mag=(ab[0]**2+ab[1]**2)**.5
    if mag<1.0: continue
    t=(ag[0]*ab[0]+ag[1]*ab[1])/(mag*mag)
    u=(gb[0]*ab[0]+gb[1]*ab[1])/(mag*mag)
    print('%d real-real (%.1f,%.1f) |%.1f|  gen position t=%.2f  rest=%.2f'%(n,ab[0],ab[1],mag,t,u))
