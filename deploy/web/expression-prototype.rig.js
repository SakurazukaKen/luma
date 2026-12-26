// Disposable deformation study. Derive all regions in memory from the local neutral mesh.
const clamp=(a,l=0,h=1)=>Math.min(h,Math.max(l,a)), mix=(a,b,t)=>a+(b-a)*t;
function smooth(a,b,v){const x=clamp((v-a)/(b-a));return x*x*(3-2*x)}
function buildFace(id,hair){
 const {styled,pose,art,gaze}=PoseModel.prepare(PoseModel.reference(),null,'sam',hair,0,id);
 const {out,triangles:original,tones,ridges}=styled,{points:P,links}=art;
 const {radius:r,center}=pose,points=Array.from({length:out.length/3},()=>({x:0,y:0,z:0,value:0}));
 gaze.weights.fill(1,4200,5500);
 const lidMix=new Float32Array(P.length),part=[],color=tones.slice(),eyeList=art.irises,eyeIndex=new Set(eyeList.flatMap(e=>e.vertices));
 const [lip,span]=({maid:[-.604,.203],lady:[-.596,.198],girl:[-.566,.15]})[id];
 for(let i=0;i<P.length;i++){
   if(part[i])continue;
   const a=[i];part[i]=a;
   for(const j of a)for(const k of links[j])if(!part[k]){part[k]=a;a.push(k)}
   const cx=a.reduce((s,k)=>s+P[k][0],0)/a.length,cy=a.reduce((s,k)=>s+P[k][1],0)/a.length;
   a.type=a.length>900?'skin':eyeIndex.has(i)?'pupil':tones[i]===118?'brow':
     Math.abs(cx)<.1&&Math.abs(cy-lip)<.13?(a.length===52?cy>lip?'upper':'lower':'tongue'):'extra';
   const tint={upper:237,lower:185,tongue:111,brow:88}[a.type];
   if(tint)for(const j of a)color[j]=tint;
 }
 const edges=art.eyes.map(loop=>{
   const min=Math.min(...loop.map(i=>Math.abs(P[i][0]))),max=Math.max(...loop.map(i=>Math.abs(P[i][0])));
   return {side:Math.sign(P[loop[0]][0]),loop,min,max};
 });
 // Distinguish the lips by paths over the surface, not by a single horizontal cut.
 function paths(sign){
   const dist=P.map(([x,y,z])=>sign*(y-lip)>.019&&z>.81&&Math.abs(x)<.32?0:Infinity);
   for(let k=0;k<24;k++)for(let i=0;i<P.length;i++)if(dist[i]<.42){
    for(const j of links[i]){
     const a=P[i],b=P[j],d=dist[i]+Math.hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2]);
     if(d<dist[j])dist[j]=d;
    }
   }
   return dist;
 }
 const up=paths(1),down=paths(-1);
 const tags=P.map(([x,y,z],i)=>{
   const side=x>0?0:1,ax=Math.abs(x),type=part[i].type;
   const {min,max,loop}=edges.find(e=>e.side===Math.sign(x))||edges[0];
   const s=clamp((ax-min)/(max-min)),t=min+(max-min)*clamp(s,.045,.955);
   const ys=[];
   loop.forEach((k,j)=>{
    const a=P[k],b=P[loop[(j+1)%loop.length]],u=Math.abs(a[0]),v=Math.abs(b[0]);
    if((u<=t&&v>t)||(v<=t&&u>t))ys.push(mix(a[1],b[1],(t-u)/(v-u)));
   });
   const low=Math.min(...ys),high=Math.max(...ys);
   const within=Number.isFinite(low+high)&&z>.48&&ax>min-.13&&ax<max+.1&&y>-.27&&y<.42;
   const onLid=loop.includes(i);
   const fall=within?smooth(min-.115,min+.035,ax)*smooth(max+.08,max-.04,ax):0;
   const mask=onLid?1:fall*smooth(.22,.014,Math.max(0,low-y,y-high))*smooth(.45,.7,z);
   const isLip=type==='skin'&&ax<span*1.15&&Math.abs(y-lip)<.045&&z>.75;
   const lower=Number.isFinite(up[i]-down[i])?smooth(-.008,.008,up[i]-down[i]):+(y<lip);
   if(isLip&&Math.abs(y-lip)<.016&&ax<span)color[i]=75;
   if(type==='skin'&&z>.33&&z<.78&&Math.abs(y-lip)<.11&&ax<.18)color[i]=59;
   return {side,type,low,high,s,mask,onLid,lower};
 });
 const gain=r*clamp(.755*pose.height/r,1,1.09);
 let triangles=original;
 const keep=[];
 for(let i=0;i<original.length;i+=3){
   const tri=original.subarray(i,i+3);
   if(tri.every(k=>P[k]&&Math.abs(P[k][0])<span*.96&&Math.abs(P[k][1]-lip)<.103&&P[k][2]>.78)&&
      tri.some(k=>tags[k].lower>.5)&&tri.some(k=>tags[k].lower<=.5))continue;
   keep.push(...tri);
 }
 let xyz=out.slice(),N=styled.normals,paint=color.slice();
 function deform(v){
   xyz=out.slice();paint=color.slice();lidMix.fill(0);
   let next=4200;const extra=[];
   function strip(n,path){
     for(let i=0;i<=n;i++){
       for(const [x,y,z,tone] of path(i/n)){
         xyz[3*next]=center[0]+gain*x;xyz[3*next+1]=-center[1]-gain*y;xyz[3*next+2]=-center[2]-gain*z;paint[next++]=tone;
       }
       if(i)extra.push(next-4,next-3,next-1,next-4,next-1,next-2);
     }
   }
   for(const side of [0,1])if(v[side]<-.50){
    const a=smooth(.5,.95,-v[side]);
    strip(36,t=>{
      const x=.226+t*.51,u=Math.sin(Math.PI*t);
      const y=(id==='lady'?.082:.047)+.057*(t-.54)+(.145*v[4+side]-.069)*u+.085*(1-a);
      const z=(id==='lady'?1.047:1.128)-.194*x-.319*x*x+.027*u;
      const w=a*(.001+.017*u**.54);
      return [[(side?-1:1)*x,y-w,z,48],[(side?-1:1)*x,y+w,z,58]];
    })
   }
   const jawOpen=v[12],grin=(v[10]+v[11])/2;
   if(jawOpen>.02){
    const d={maid:.938,lady:.882,girl:.976}[id];
    for(let zone=0;zone<3;zone++)strip(34,t=>{
     const x=2*t-1,u=1-x*x;
     const corner=mix(v[11],v[10],t)*.08*(1-u);
     const xx=span*.985*x*(1+.47*v[13]-.34*v[14]+.23*grin);
     const edge=lip+corner;
     const z=d-.157*x*x+.075*v[14]-.048*grin*Math.abs(x);
     const levels=[.048,.042-.038*clamp(grin)-.018*(1-jawOpen),-.105,-.167];
     return [zone,zone+1].map((k)=>[xx,edge+jawOpen*levels[k],z,[239,64,115][zone]]);
    });
   }
   triangles=new Uint16Array([...(v[12]>.02?keep:original),...extra]);
   for(let i=0;i<P.length;i++){
    const [x,y,z]=P[i],ax=Math.abs(x),{side,type,low,high,s,mask,onLid,lower}=tags[i];
    const open=v[side],squint=v[2+side],arc=v[4+side],inner=v[6+side],outer=v[8+side],smile=v[10+side];
    let dx=0,dy=0,dz=0;
    if(type==='brow'){
      dy=.148*mix(inner,outer,smooth(.24,.7,ax));dz=-dy*.13+.013*Math.abs(dy)*5;
    }else if(type!=='pupil'&&mask){
      const u=Math.sin(Math.PI*s),shut=Math.max(-open,0),wide=Math.max(open,0);
      const size=(1-shut)*(1-.55*squint)*(1+.36*wide);
      const middle=id==='lady'?.082:.047;
      const half=id==='lady'?.098:id==='girl'?.142:.128;
      const delta=clamp(y-middle,-half,half);
      const curve=Math.sin(Math.PI*clamp((ax-.21)/.53));
      const line=middle+.062*(s-.55)-.071*curve;
      const q=smooth(.18,.32,ax)*smooth(.83,.64,ax)*smooth(.285,.14,Math.abs(y-middle))*smooth(.52,.69,z);
      dy=((size-1)*delta+shut*(line-middle)+curve*(.135*arc+.028*squint))*q;
      dz=.048*(shut+squint*.2)*q;
      if(shut>.6&&tones[i])paint[i]=mix(paint[i],178,smooth(.6,.97,shut));
    }else if(y<-.305&&z>.32&&ax<.67){
      const jaw=v[12],wide=v[13],round=v[14],u=ax/span;
      const region=smooth(.52,.16,ax)*smooth(.25,.05,Math.abs(y-lip))*smooth(.37,.79,z);
      const corner=smooth(.0,.19,ax)*smooth(.46,.19,ax)*smooth(.215,.03,Math.abs(y-lip))*smooth(.51,.87,z);
      const gap=Math.sqrt(clamp(1-u*u));
      const fall=smooth(.23,.035,Math.abs(y-lip))*smooth(.51,.83,z);
      const lowJaw=smooth(lip+.015,lip-.17,y)*smooth(.57,.14,ax)*smooth(.37,.88,z);
      const lo=type==='lower'||type==='tongue'?1:type==='upper'?0:lower;
      dx=x*(.47*wide-.34*round+.23*smile)*region;
      dy=smile*.085*corner;
      dz=(.073*round-.053*smile*u)*region;
      if(type==='tongue')dy-=jaw*.15;
      else if(type==='upper')dy+=jaw*.038;
      else if(type==='lower')dy-=jaw*.209;
      else {
        dy+=jaw*(gap*fall*(.052-.232*lo)-.122*lowJaw*(1-gap*fall));
        dz-=jaw*.075*lowJaw;
      }
    }
    if(['tongue','upper','lower'].includes(type)&&v[12]>.02)dz-=.15;
    if(open<-.45&&type!=='pupil'&&type!=='brow'&&ax>.14&&ax<.94&&y>-.4&&y<.31&&z>.5) {
      const f=smooth(.48,.96,-open)*smooth(.14,.275,ax)*smooth(.94,.72,ax)*smooth(.31,.19,y)*smooth(-.4,-.16,y)*smooth(.5,.7,z);
      const base=(id==='lady'?.989:1.054)-.194*ax-.32*ax*ax;
      dz=mix(dz,base-z,f);
      if(type==='extra')dz-=.1*f;
      lidMix[i]=f;
    }
    xyz[i*3]+=dx*gain;xyz[i*3+1]-=dy*gain;xyz[i*3+2]-=dz*gain;
   }
   N=PoseModel.surfaceNormals(xyz,triangles);
 }
 function render(canvas,values,view){
   const {yaw,pitch,zoom,follow,look}=view,ctx=canvas.getContext('2d');
   const w=canvas.width,h=canvas.height,ca=Math.cos(yaw),sa=Math.sin(yaw),cb=Math.cos(pitch),sb=Math.sin(pitch);
   let verts=xyz.slice(),norm=N;
   const followRate=follow?smooth(2.18,1.06,Math.abs(yaw)):0;
   for(const {vertices,side} of eyeList){
     const a=look[0]*(1-followRate)*r,b=look[1]*(1-followRate)*r;
     for(const i of vertices){
       verts[i*3]+=a;verts[i*3+1]-=b;verts[i*3+2]+=side*.31*a+.07*Math.abs(a);
     }
   }
   if(follow&&gaze){
    const res=PoseModel.followCamera(verts,N,gaze,[center[0]+sa*cb,center[1]+sb,center[2]+ca*cb]);
    verts=res.vertices;norm=res.lighting;
   }
   const scale=Math.min(w/3.06,h/3.96)/r*zoom;
   for(let i=0,j=0;i<points.length;i++,j+=3){
     const x=verts[j]-center[0],y=-verts[j+1]-center[1],z=-verts[j+2]-center[2];
     const flat=ca*x-sa*z,depth=sa*x+ca*z;
     const nx=norm[j],ny=-norm[j+1],nz=-norm[j+2],nzp=sa*nx+ca*nz;
     let l=ca*nx-sa*nz,m=cb*ny-sb*nzp,n=sb*ny+cb*nzp;
     if(n<0){l=-l;m=-m;n=-n}
     const p=points[i],hair=i>=18439;
     p.x=w/2+flat*scale;p.y=h*.48-(cb*y-sb*depth)*scale;p.z=sb*y+cb*depth;
     const bright=clamp(-.46*l+.66*m+.58*n);
     const light=126+106*bright+21*(1-n)**2+17*n;
     p.value=paint[i]?paint[i]+.09*(light-183):hair?(light*.78+8)*(ridges?.[i-18439]||1):
       (i<5681?light*.78+49:light*.94);
     if(lidMix[i]){
       const ax=P[i][0];
       p.value=mix(p.value,218-26*ax-12*ax*ax+12*P[i][1]+.12*(light-188),lidMix[i]);
     }
   }
   for(const e of eyeList){
    if(values[e.side>0?0:1]<=-.94)for(const j of e.vertices)points[j].x=-500;
   }
   const img=PoseModel.rasterize([],[],{width:w,height:h,dragging:true,yaw:0,pitch:0,zoom:1},null,{points,triangles,editor:true});
   ctx.putImageData(new ImageData(img,w,h),0,0);
 }
 return {deform,render}
}
