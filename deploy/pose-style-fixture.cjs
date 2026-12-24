// UI contract only. No photo, reference geometry or licensed mesh.
// Pad unused slots with the median depth and repeat complete triangles.
function stylePair(offsetX=0) {
  const width=480, height=640, xyz=new Float32Array(18439*3), indices=[];
  for (let i=2; i<xyz.length; i+=3) xyz[i]=1;
  function put(id,x,y,z=0) { xyz.set([x+offsetX,-y,1-z],3*id); }
  function form(start,x,y,z,rx,ry,rz) {
    const m=20;
    for (let i=0; i<=14; i++) {
      const a=(i/14-.5)*Math.PI;
      for (let j=0; j<m; j++) {
        const b=2*Math.PI*j/m, u=start+i*m+j, v=start+i*m+(j+1)%m;
        put(u,x+rx*Math.cos(a)*Math.sin(b),y+ry*Math.sin(a),z+rz*Math.cos(a)*Math.cos(b));
        if (i) indices.push(u-m,v-m,u,v-m,v,u);
      }
    }
  }
  form(700,0,.243,.005,.035,.046,.04);
  form(5900,0,.072,0,.066,.13,.046);
  for (const [start,s] of [[9000,1],[14500,-1]]) {
    form(start,s*.106,.092,0,.018,.084,.016);
    form(start+900,s*.106,-.005,0,.016,.023,.014);
    form(start+1400,s*.045,-.157,0,.023,.14,.025);
    form(start+1900,s*.045,-.3,.01,.021,.014,.044);
  }
  const guide={}, joints={};
  function joint(key,ids,x,y,z=0) {
    for (const i of ids) put(i,x,y,z);
    const u=.5+(x+offsetX)*800/width/(1-z), v=.5-y*800/height/(1-z);
    guide[key]=[u,v,1-z];
    joints[key]={x:u,y:v,visibility:"visible",confidence:.9};
  }
  joint("nose",[2768],0,.235,.049);
  for (const [key,l,r,x,y] of [
    ["Shoulder",[6355,6800,6882,6857],[8000,7414,8020,8055],.065,.169],
    ["Elbow",[8364,8370,8344,8323],[13536,13542,13517,13496],.106,.083],
    ["Wrist",[8906,9017,8893,8835],[14190,14064,14001,14077],.106,.014],
    ["Hip",[5840,6544,6307,5828],[7683,6969,6981,7462],.045,-.018],
    ["Knee",[11628,11607,11619,11590],[16815,16792,16796,16741],.045,-.165],
    ["Ankle",[12220,12212,12262,12250],[17383,17375,17447,17435],.045,-.289]
  ]) {
    joint("left"+key,l,x,y);
    joint("right"+key,r,-x,y);
  }
  put(225,.032,.243); put(3111,-.032,.243);
  // LOD 1 seam at the base of the neck, in body winding order.
  const neck = [5681,...Array.from({length:17},(_,i)=>7021+i),6932,
    ...Array.from({length:19},(_,i)=>5770+i)];
  neck.forEach((id,k)=>{
    const a = 2*Math.PI*k/neck.length;
    put(id,-.027*Math.sin(a),.182-.009*Math.cos(a),.023*Math.cos(a));
  });
  put(2810,0,.289); put(2818,0,.243,-.036);
  put(2787,0,.255,.042); put(2796,0,.267,.039);
  put(2839,0,.197,.028); put(2738,0,.219,.041);
  for (const i of [1734,1930,1929,2619]) put(i,.013,.248,.035);
  for (const i of [4620,4816,4815,5505]) put(i,-.013,.248,.035);
  for (const [l,r,f,b,y,w] of [
    [6678,7820,5715,5740,.016,.065],[6688,7810,5707,5859,.076,.062],
    [6644,7854,5699,5757,.116,.066],[6703,7795,5801,5759,.14,.069]
  ]) {
    put(l,w,y); put(r,-w,y); put(f,0,y,.048); put(b,0,y,-.045);
  }
  const triangles=new Uint16Array(36874*3);
  for (let i=0; i<triangles.length; i++) triangles[i]=indices[i%indices.length];
  const encode=a=>Buffer.from(a.buffer).toString("base64");
  return {data:{format:"mhr-lod1-v1",width,height,vertices:encode(xyz),faces:encode(triangles)},
    projection:{width,height,joints,guide,allowEstimate:true}};
}
module.exports={stylePair};
