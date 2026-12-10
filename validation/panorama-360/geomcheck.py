import numpy as np, cv2
from PIL import Image
from pano360 import *
d=open('sample.insp','rb').read(); mei,circ=insta360_calibration(d)
img=np.asarray(Image.open('sample.insp').convert('RGB'))
sift=cv2.SIFT_create(8000)
def view(yaw,pitch,lens,N=1200,fov=60):
    o,m,f=render_dual(img,mei,circ,yaw,pitch,size=N,fov=fov,lens=lens,nadir=0)
    return o,m,f
def compare(A,B,N=1200,fov=60):
    (oa,ma,f),(ob,mb,_) = view(*A,N=N,fov=fov), view(*B,N=N,fov=fov)
    K=np.array([[f,0,N/2],[0,f,N/2],[0,0,1]])
    ga=cv2.cvtColor(oa,cv2.COLOR_RGB2GRAY); gb=cv2.cvtColor(ob,cv2.COLOR_RGB2GRAY)
    ka,da=sift.detectAndCompute(ga,ma); kb,db=sift.detectAndCompute(gb,mb)
    mm=cv2.BFMatcher().knnMatch(da,db,k=2); good=[x for x,y in mm if x.distance<0.7*y.distance]
    pa=np.float32([ka[g.queryIdx].pt for g in good]); pb=np.float32([kb[g.trainIdx].pt for g in good])
    Ra=view_rotation(A[0],A[1]); Rb=view_rotation(B[0],B[1])
    Rpred=Rb.T@Ra   # b_from_a
    Hp=K@Rpred@np.linalg.inv(K)
    q=cv2.perspectiveTransform(pa.reshape(-1,1,2),Hp).reshape(-1,2)
    e=np.linalg.norm(q-pb,axis=1)
    inl=e<30
    # rays of matches in rig frame
    ra=(np.c_[pa,np.ones(len(pa))]-[N/2,N/2,0])/[f,f,1]; ra=ra@Ra.T; ra/=np.linalg.norm(ra,axis=1)[:,None]
    rb=(np.c_[pb,np.ones(len(pb))]-[N/2,N/2,0])/[f,f,1]; rb=rb@Rb.T; rb/=np.linalg.norm(rb,axis=1)[:,None]
    return len(pa), np.median(e), np.percentile(e,25), ra, rb, e
if __name__=='__main__':
    for A,B in [((70,0,0),(90,0,0)),((80,0,0),(95,0,0)),((-80,0,0),(-95,0,0)),((110,0,1),(90,0,1)),((100,0,1),(85,0,1))]:
        n,med,q25,ra,rb,e=compare(A,B)
        print(A,B,n,'median err',round(med,2),'q25',round(q25,2))
    for A,B in [((85,0,0),(95,0,1)),((-85,0,0),(-95,0,1)),((90,0,0),(90,0,1)),((-90,0,0),(-90,0,1))]:
        n,med,q25,ra,rb,e=compare(A,B)
        print('CROSS',A,B,n,'median err',round(med,2),'q25',round(q25,2))
