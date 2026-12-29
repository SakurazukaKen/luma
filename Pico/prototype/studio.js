// Throwaway interaction study. ?view=pose&variant=A/B/C uses the same model, pose and camera.
// Everything here, including the mock shelf, lives only in this tab.
const studio=(()=>{
 const ui=document.createElement('dialog')
 ui.id='studio'
 ui.setAttribute('aria-label','白模摆姿试验')
 document.body.append(ui)
 const q=s=>ui.querySelector(s)
 const tools={centerHead:'头部',centerShoulder:'躯干',leftWrist:'左腕',rightWrist:'右腕',leftAnkle:'左踝',rightAnkle:'右踝'}
 const names={whole:'整件',...tools}
 const schemes={A:'切换模式',B:'直接抓取',C:'锁定目标'}
 const plus=(a,b)=>a.map((x,i)=>x+b[i]),minus=(a,b)=>a.map((x,i)=>x-b[i]),times=(a,k)=>a.map(x=>x*k)
 const length=a=>Math.hypot(...a),clamp=(n,lo,hi)=>Math.max(lo,Math.min(hi,n))
 const toRad=d=>d*Math.PI/180
 const hash=JSON.stringify
 const shelf=[]
 let s,origin,entry,clean,undoList,redoList,gesture,display,render,mesh,bodyKey,scheduled
 let scheme='A',lastScheme,selected='leftWrist',whole=false,angle=0,elevation=.12
 const el=(key,label,glyph='')=>'<button type="button" data-tool="'+key+'" title="'+label+'" aria-label="'+label+'">'+(glyph?icon(glyph):label)+'</button>'
 const tool=k=>q('[data-tool="'+k+'"]')
 const sc=()=>({width:display.clientWidth,height:display.clientHeight})
 function markup(){
  return '<div class="sTop"><div class="sLeft">'+el('exit','返回白模','left')+'<strong>白模摆姿</strong><small>合成示范 · 仅本次试用</small></div>'+
   '<div class="sLeft">'+el('undo','撤销','undo')+el('redo','重做','undo')+el('reset','复位姿势')+el('shelf','摆件架')+el('save','保存')+'</div></div>'+
   '<div class="sBody"><section class="sView"><div class="sSpace">'+
    '<canvas id="poseSurface" aria-label="可旋转的三维人体白模"></canvas><div id="markers"></div>'+
    '<div class="sTools">'+el('front','正面')+el('side','侧面')+el('back','背面')+el('fit','视角复位','reset')+'</div>'+
    '<div class="sAngle"></div><div id="sMode"></div><div id="sTip"></div></div>'+
    '<div class="sTrial"><div class="sSwitch">'+el('prev','上一方案','left')+'<b></b>'+el('next','下一方案','right')+'</div></div></section>'+
   '<aside class="sPanel"><div class="sCaption"><b id="sTitle"></b><small id="sCount"></small></div>'+
   '<p id="sNote"></p><div class="sParts">'+Object.entries(names).map(([k,n])=>el('pick-'+k,n)).join('')+'</div>'+
   '<div class="sRow" id="depthRow">'+el('far','推远')+'<span id="sDepth"></span>'+el('near','拉近')+'</div>'+
   '<div class="sRow sLocks">'+el('leftLock','固定左脚')+el('rightLock','固定右脚')+'</div>'+
   '<div class="sCaption"><b>整件摆放</b>'+el('home','居中')+'</div>'+
   '<div class="sRow">'+el('smaller','缩小','minus')+'<span id="sSize"></span>'+el('bigger','放大','zoom')+'</div>'+
   '<div class="sRow">'+el('ccw','左转')+'<span id="sTurn"></span>'+el('cw','右转')+'</div>'+
   '<div class="sStatus"><span id="sInfo"></span><small id="sSaved"></small></div></aside></div>'+
   '<div id="sToast" role="status"></div><dialog id="choice"></dialog>'
 }
 function setUrl(){
  const u=new URL(location.href)
  u.searchParams.set('layout',variant)
  u.searchParams.set('view','pose')
  u.searchParams.set('variant',scheme)
  try{history.replaceState(null,'',u)}catch{}
 }
 function open(){
  if(person<0||person===2||!ready.has(shotKey(id,person))||ui.open)return
  ui.innerHTML=markup()
  display=q('#poseSurface')
  scheme=lastScheme||(params.get('view')==='pose'&&Object.hasOwn(schemes,params.get('variant'))?params.get('variant'):'A')
  angle=-.22;elevation=.12
  selected='leftWrist';whole=false
  const b=poseFor(id,person)
  load({pose:b,initial:b,figure:figureFor(id),hair,shift:[0,0,0],pan:[0,0],turn:0,size:1,left:false,right:false},-1)
  space=false
  ui.showModal()
  tool('exit').blur()
  q('#choice').addEventListener('cancel',e=>{e.preventDefault();dismiss()})
  display.parentNode.addEventListener('pointerdown',start)
  display.parentNode.addEventListener('pointermove',move)
  display.parentNode.addEventListener('pointerup',end)
  display.parentNode.addEventListener('pointercancel',lost)
  display.parentNode.addEventListener('lostpointercapture',lost)
  display.parentNode.addEventListener('wheel',wheel,{passive:false})
  display.parentNode.addEventListener('contextmenu',e=>e.preventDefault())
  setUrl()
  update()
 }
 function load(data,index){
  s=structuredClone(data)
  entry=index;origin=hash(s);clean=origin;mesh=null
  undoList=[];redoList=[]
 }
 function dirty(){return hash(s)!==clean}
 function close(){
  cancelAnimationFrame(scheduled)
  gesture=null;render=null;mesh=null
  ui.close()
  ui.replaceChildren()
  syncView()
 }
 let timer
 function tip(t){
  const toast=q('#sToast')
  toast.textContent=t
  clearTimeout(timer)
  timer=setTimeout(()=>toast.textContent='',2000)
 }
 function commit(before){
  if(hash(before)===hash(s))return
  undoList.push(before)
  if(undoList.length>50)undoList.shift()
  redoList=[]
 }
 function historyMove(back){
  const [from,to]=back?[undoList,redoList]:[redoList,undoList]
  if(!from.length)return
  to.push(s);s=from.pop()
 }
 function current(){return whole?'whole':selected}
 function changeScheme(dir){
  lastScheme=scheme='ABC'[('ABC'.indexOf(scheme)+dir+3)%3]
  setUrl()
 }
 function selectTarget(k){
  whole=k==='whole'
  if(!whole)selected=k
 }
 const locked=k=>k.endsWith('Ankle')&&s[k.slice(0,-5)]
 function update(){
  if(!ui.open)return
  const part=current(),target=names[part]
  ui.dataset.scheme=scheme
  ui.dataset.whole=whole
  q('.sSwitch b').textContent=scheme+'　'+schemes[scheme]
  const modes=q('#sMode')
  if(scheme==='A'&&!modes.children.length)modes.innerHTML=el('place','移动整件')+el('joints','摆姿')
  if(scheme!=='A')modes.replaceChildren()
  if(scheme==='A'){
   press('place',whole);press('joints',!whole)
  }
  q('#sTitle').textContent=scheme==='C'?'锁定目标':'调整部位'
  q('#sCount').textContent='撤销 '+undoList.length+' / 50'
  q('#sNote').textContent=scheme==='A'?'先选模式。固定脚底后，试着拖动躯干。':scheme==='B'?'拖圆点调关节，拖身体移动整件。重叠时从下方选取。':'先选部位，随后在画面任意处拖动。按住空格可绕看。'
  q('#sTip').textContent=scheme==='C'?'拖动画面调整'+target+'　·　右键绕看':(scheme==='A'&&whole?'拖动白模移动整件':'拖动圆点摆姿')+'　·　拖空白处绕看'
  for(const k in names)press('pick-'+k,part===k)
  for(const side of ['left','right']){
   press(side+'Lock',s[side])
   tool(side+'Lock').textContent=(s[side]?'解锁':'固定')+(side==='left'?'左':'右')+'脚'
  }
  tool('undo').disabled=!undoList.length
  tool('redo').disabled=!redoList.length
  tool('reset').disabled=hash(s.pose)===hash(s.initial)&&!length(s.shift)
  tool('near').disabled=tool('far').disabled=locked(part)||whole
  q('#depthRow').hidden=whole
  tool('smaller').disabled=s.size<=.5
  tool('bigger').disabled=s.size>=1.4
  q('#sSize').textContent=Math.round(s.size*100)+'%'
  q('#sTurn').textContent=s.turn+'°'
  q('#sSaved').textContent=(entry<0?'临时摆件':'摆件 '+(entry+1))+(dirty()?' · 未保存':'')+'　架上 '+shelf.length+' 件'
  tool('save').textContent=entry<0?'另存':'保存'
  stats()
  redraw()
 }
 function press(key,on){tool(key).setAttribute('aria-pressed',on)}
 function stats(){
  const part=current(),k=gesture?.kind
  const deg=Math.round(angle*180/Math.PI)
  q('.sAngle').textContent='环视 '+((deg%360+360)%360)+'°'
  q('#sInfo').textContent=(k==='orbit'?'绕看':names[part])+(k&&k!=='orbit'?' · 拖动中':'')
  if(!whole){
   const depth=Math.round((s.pose[selected][2]-s.initial[selected][2]+s.shift[2])*100)
   q('#sDepth').textContent=locked(part)?'已固定':(depth>0?'+':'')+depth+' cm'
   q('#sDepth').title='相对初始姿势，沿人物正前方的位移。仅为模型示意。'
  }
 }
 // All edit points live on the fixed-length rig. Project the retargeted display rig for picking.
 function view(data=s){
  const dims=sc()
  const v={...dims,yaw:angle+toRad(data.turn),pitch:elevation,zoom:.82*data.size,
   panX:data.pan[0],panY:data.pan[1]+.034,background:'transparent',ground:true}
  const camera=PoseModel.camera(v),[x,y]=camera.rotate(data.shift)
  v.panX+=x*camera.scale/v.width;v.panY-=y*camera.scale/v.height
  return v
 }
 function redraw(){
  cancelAnimationFrame(scheduled)
  scheduled=requestAnimationFrame(draw)
 }
 function draw(){
  if(!ui.open||!display.clientWidth||!display.clientHeight)return
  const v=view(),camera=PoseModel.camera(v)
  const density=Math.min(gesture ? .65 : 1.5,(gesture?480:1080)/v.height)
  const width=Math.round(v.width*density),height=Math.round(v.height*density)
  if(mesh!==s.pose){
   render=PoseModel.prepare(s.pose,undefined,s.figure,s.hair)
   bodyKey=PoseModel.landmarks(s.pose,s.figure)
   mesh=s.pose
  }
  const pixels=render({...v,width,height,dragging:!!gesture})
  if(display.width!==width||display.height!==height){display.width=width;display.height=height}
  display.getContext('2d').putImageData(new ImageData(new Uint8ClampedArray(pixels),width,height),0,0)
  const layer=q('#markers')
  const handles=Object.keys(tools).map(name=>({name,p:camera.project(bodyKey[name])})).sort((a,b)=>a.p[2]-b.p[2])
  layer.innerHTML=handles.map(({name,p:[x,y]})=>{
   const active=name===current()
   if((whole&&scheme==='A')||(scheme==='C'&&!active))return ''
   const lock=locked(name)
   const side=x>v.width*.67?' flip':''
   return '<span class="sDot'+(active?' chosen':'')+(lock?' fixed':'')+side+'" data-joint="'+name+'" title="'+names[name]+'" style="left:'+x+'px;top:'+y+'px"><i></i><b>'+names[name]+(lock?' · 固定':'')+'</b></span>'
  }).join('')
 }
 // A planted ankle stays fixed in world space. Shorten pelvis travel before either leg overstretches.
 function bend(data,key,delta){
  const body=data.pose
  if(key==='centerShoulder'){
   let travel=delta.map((v,i)=>v*(i===1?1:.36))
   const feet=['left','right'].filter(side=>data[side])
   const valid=t=>feet.every(side=>{
    const dist=length(minus(minus(body[side+'Ankle'],times(travel,t)),body[side+'Hip']))
    return dist<=.8449&&dist>=.035
   })
   if(!valid(1)){
    let a=0,b=1
    for(let i=0;i<18;i++){const t=(a+b)/2;if(valid(t))a=t;else b=t}
    travel=times(travel,a)
   }
   const pose={...body,...PoseModel.tilt(body,key,plus(body[key],minus(delta,travel)))}
   for(const side of feet){
    const ankle=side+'Ankle'
    Object.assign(pose,PoseModel.reach(body,ankle,minus(body[ankle],travel)))
   }
   return {...data,pose,shift:plus(data.shift,travel)}
  }
  const target=plus(body[key],delta)
  const changes=key==='centerHead'?PoseModel.tilt(body,key,target):PoseModel.reach(body,key,target)
  return {...data,pose:{...body,...changes}}
 }
 function onBody(e){
  const rect=display.getBoundingClientRect()
  const x=(e.clientX-rect.left)*display.width/rect.width,y=(e.clientY-rect.top)*display.height/rect.height
  return display.getContext('2d').getImageData(Math.floor(x),Math.floor(y),1,1).data[3]>150
 }
 let space=false
 function start(e){
  if(e.target.closest('button')||![0,2].includes(e.button))return
  if(gesture){cancel();tip('双手冲突，已取消本次拖动');return}
  if(!e.isPrimary)return
  const joint=e.target.closest('[data-joint]')?.dataset.joint
  let kind='orbit'
  if(!space&&e.button!==2){
   if(scheme==='C')kind=current()
   else if(joint)kind=joint
   else if((scheme==='B'||whole)&&onBody(e))kind='whole'
  }
  if(kind!=='orbit'){
   selectTarget(kind)
   if(locked(kind)){tip('脚底已固定，请先解锁');update();return}
  }
  gesture={id:e.pointerId,kind,x:e.clientX,y:e.clientY,before:s,angle,elevation,camera:PoseModel.camera(view())}
  display.parentNode.setPointerCapture(e.pointerId)
  display.parentNode.classList.add('grabbing')
  update()
 }
 function move(e){
  if(!gesture||gesture.id!==e.pointerId)return
  const {kind,before,camera}=gesture,dx=e.clientX-gesture.x,dy=e.clientY-gesture.y
  if(!gesture.moved&&Math.hypot(dx,dy)<3)return
  gesture.moved=true
  if(kind==='orbit'){
   angle=gesture.angle+dx*.012
   elevation=clamp(gesture.elevation+dy*.008,-1.05,1.05)
  }else if(kind==='whole'){
   s={...before,pan:[clamp(before.pan[0]+dx/display.clientWidth,-.42,.42),clamp(before.pan[1]+dy/display.clientHeight,-.39,.39)]}
  }else{
   const delta=minus(camera.unproject([dx,dy,0]),camera.unproject([0,0,0]))
   s=bend(before,kind,delta)
  }
  stats()
  redraw()
 }
 function finish(abort){
  if(!gesture)return
  const g=gesture;gesture=null
  if(abort){s=g.before;angle=g.angle;elevation=g.elevation}
  else if(g.moved&&g.kind!=='orbit')commit(g.before)
  const stage=display.parentNode
  stage.classList.remove('grabbing')
  if(stage.hasPointerCapture(g.id))stage.releasePointerCapture(g.id)
  update()
 }
 function cancel(){finish(true)}
 function lost(e){if(gesture?.id===e.pointerId)cancel()}
 function end(e){
  if(gesture?.id!==e.pointerId)return
  move(e);finish(false)
 }
 function wheel(e){
  e.preventDefault();e.stopPropagation()
  if(!gesture&&e.deltaY)action(e.deltaY<0?'bigger':'smaller')
 }
 function action(k){
  if(gesture){cancel();return}
  const before=s
  if(k.startsWith('pick-'))selectTarget(k.slice(5))
  else switch(k){
   case 'undo':historyMove(true);update();return
   case 'redo':historyMove(false);update();return
   case 'reset':s={...s,pose:s.initial,shift:[0,0,0]};break
   case 'home':s={...s,size:1,turn:0,pan:[0,0]};break
   case 'front':case 'side':case 'back':
    angle=toRad(({front:0,side:90,back:180})[k]-s.turn)
    elevation=.035;break
   case 'fit':angle=0;elevation=.12;break
   case 'prev':case 'next':changeScheme(k==='prev'?-1:1);break
   case 'place':whole=true;break
   case 'joints':whole=false;break
   case 'smaller':case 'bigger':s={...s,size:clamp(Math.round(s.size*10)+(k==='bigger'?1:-1),5,14)/10};break
   case 'ccw':case 'cw':s={...s,turn:(s.turn+(k==='ccw'?-15:15))%360};break
   case 'leftLock':s={...s,left:!s.left};break
   case 'rightLock':s={...s,right:!s.right};break
   case 'near':case 'far':
    if(!whole&&!locked(selected))s=bend(s,selected,[0,0,k==='near' ? .03 : -.03])
    break
   case 'save':save(false);return
   case 'copy':dismiss();save(true);return
   case 'exit':guard(close);return
   case 'shelf':list();return
   case 'cancel':dismiss();return
   case 'discard':proceed(false);return
   case 'keep':proceed(true);return
   default:if(k.startsWith('load-'))return restore(+k.slice(5))
    if(k.startsWith('delete-'))return remove(+k.slice(7))
    if(k.startsWith('erase-'))return erase(+k.slice(6))
  }
  commit(before)
  update()
 }
 // Simulate local save/copy without retaining a source, a photo id or a gallery binding.
 function save(copy){
  if(copy||entry<0)entry=shelf.length
  shelf[entry]=structuredClone(s)
  clean=hash(s)
  tip('已暂存到本次试用的摆件架')
  update()
 }
 let continuation
 function ask(html){
  const popup=q('#choice')
  popup.innerHTML=html
  if(!popup.open)popup.showModal()
 }
 function dismiss(){
  continuation=null
  q('#choice').close()
 }
 function guard(next){
  if(!dirty())return next()
  continuation=next
  ask('<h2>保留这次调整？</h2><p>摆件架只在本次试用有效。刷新或关闭网页会清空。</p><div class="line">'+el('cancel','取消')+el('discard','放弃')+el('keep','保存')+'</div>')
 }
 function proceed(keep){
  const next=continuation
  dismiss()
  if(keep)save(false)
  next()
 }
 function list(){
  ask('<h2>摆件架</h2><p>本次试用的临时副本，刷新网页后清空。</p>'+
   shelf.map((item,i)=>'<div class="sItem"><b>摆件 '+(i+1)+'</b><small>'+Math.round(item.size*100)+'% · '+item.turn+'°</small>'+el('load-'+i,'打开')+el('delete-'+i,'删除')+'</div>').join('')+
   '<div class="line">'+el('cancel','返回')+el('copy','另存副本')+'</div>')
 }
 function restore(index){
  dismiss()
  guard(()=>{load(shelf[index],index);update()})
 }
 function remove(index){
  ask('<h2>删除摆件 '+(index+1)+'？</h2><p>其他副本与初始白模不受影响。</p><div class="line">'+el('cancel','取消')+el('erase-'+index,'确认删除')+'</div>')
 }
 function erase(index){
  shelf.splice(index,1)
  if(entry===index){entry=-1;clean=origin}
  else if(entry>index)entry--
  dismiss();update()
 }
 ui.addEventListener('click',e=>{
  e.stopPropagation()
  const b=e.target.closest('[data-tool]')
  if(b&&!b.disabled)action(b.dataset.tool)
 })
 for(const event of ['pointerdown','pointermove','pointerup','pointercancel','wheel'])ui.addEventListener(event,e=>e.stopPropagation())
 window.addEventListener('keydown',e=>{
  if(!ui.open)return
  e.stopPropagation()
  if(q('#choice').open||e.target.closest('input,textarea,select,[contenteditable]'))return
  if(e.key==='Escape'){
   e.preventDefault()
   if(gesture)cancel()
   else action('exit')
   return
  }
  if(e.code==='Space'&&!e.target.closest('button:focus-visible')){space=true;e.preventDefault();return}
  const command=e.metaKey||e.ctrlKey
  const k=command&&e.key.toLowerCase()==='z'?(e.shiftKey?'redo':'undo'):({ArrowLeft:'prev',ArrowRight:'next'})[e.key]
  if(k){e.preventDefault();action(k)}
 },true)
 window.addEventListener('keyup',e=>{if(e.code==='Space')space=false})
 ui.addEventListener('cancel',e=>{e.preventDefault();action('exit')})
 window.addEventListener('blur',()=>{space=false;cancel()})
 document.addEventListener('visibilitychange',()=>{if(document.hidden)cancel()})
 window.addEventListener('resize',()=>{if(ui.open){cancel();redraw()}})
 return {open}
})()
if(params.get('view')==='pose')studio.open()
