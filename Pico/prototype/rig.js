// These hand-authored example poses illustrate the choice of subject only.
function poseFor(i,p){
 const b=PoseModel.demo()
 const [left,right,spread,lean]=[
 [[.32,.77,.19,1.0],[-.32,.25,-.27,0],.14,.02],
 p?[[.44,.65,.39,.93],[-.47,.48,-.7,.41],.21,-.1]:[[.31,.77,.37,1.03],[-.48,.38,-.7,.24],.12,.07],
 [[.47,.63,.69,.71],[-.47,.59,-.72,.57],.12,0],
 [[.32,.24,.4,.02],[-.52,.48,-.77,.42],.41,-.09],
 [[.32,.78,.4,1],[-.4,.72,-.51,.94],.37,-.1],
 [[.43,.5,.7,.43],[-.28,.81,-.18,1],.45,.06],
 [[.38,.64,.37,.92],[-.43,.45,-.72,.31],.38,0],
 [[.49,.47,.64,.32],[-.36,.76,-.27,1],.43,.14],
 [[.28,.79,.22,1],[-.47,.36,-.67,.28],.39,.13]
 ][i<9?i:[3,2,0,2,8,6,7,4][(i-9)%8]]
 b.centerShoulder[0]=lean;b.centerHead[0]=lean+.01
 for(const [arm,side,sign] of [[left,'left',1],[right,'right',-1]]){
  b[side+'Shoulder'][0]+=lean
  b[side+'Elbow']=[arm[0],arm[1],.09];b[side+'Wrist']=[arm[2],arm[3],.19]
  b[side+'Knee']=[sign*(spread+.12)/2,-.42,.08];b[side+'Ankle']=[sign*spread,-.84,-.03]
 }
 return PoseModel.fit(b)
}
const figureFor=i=>[3,5,7].includes(i)?'neutral':'female'
function modelFor(i,p){
 const key=shotKey(i,p)
 if(renderers.has(key))return renderers.get(key)
 const renderer=PoseModel.prepare(poseFor(i,p),undefined,figureFor(i),hair)
 renderers.set(key,renderer)
 return renderer
}
function drawModels(moving=false){
 cancelAnimationFrame(frame)
 if(page!=='model')return
 frame=requestAnimationFrame(()=>{
 for(const c of document.querySelectorAll('.model canvas')){
  const scale=Math.min(920/c.clientHeight,moving?.6:1.45)
  const width=c.width=Math.max(1,Math.floor(c.clientWidth*scale)),height=c.height=Math.max(1,Math.floor(c.clientHeight*scale))
  const layered=overlay&&!solo
  const shift=id===1&&person!==2?(person===0?-.24:.26):id===0?.034:0
  const view={width,height,zoom:modelZoom*(focused?1.28:.87),yaw,pitch,background:'transparent',ground:!layered,
    panX:layered&&!focused?shift:0,panY:layered&&id===0?0:.035,dragging:moving}
  const pixels=modelFor(id,+c.dataset.person)(view)
  c.getContext('2d').putImageData(new ImageData(new Uint8ClampedArray(pixels),width,height),0,0)
 }
 })
}
window.addEventListener('resize',()=>drawModels())
const sample=Number(params.get('sample'))-1
if(['model','pose'].includes(params.get('view'))){
 id=Number.isInteger(sample)&&shots[sample]?sample:0
 enterModel()
}else paint()
