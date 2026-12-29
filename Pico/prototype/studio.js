// Throwaway eye + hand study. The pointer stands in for gaze and grip, Q/E for wrist roll.
// Everything here, including the mock shelf, lives only in this tab.
const studio=(()=>{
 const ui=document.createElement('dialog')
 ui.id='studio'
 ui.setAttribute('aria-label','白模摆姿试验')
 document.body.append(ui)
 const q=s=>ui.querySelector(s)
 const tools={centerHead:'头部',centerShoulder:'躯干',leftWrist:'左腕',rightWrist:'右腕',leftAnkle:'左踝',rightAnkle:'右踝'}
 const names={whole:'整件',...tools}
 const plus=(a,b)=>a.map((x,i)=>x+b[i]),minus=(a,b)=>a.map((x,i)=>x-b[i]),times=(a,k)=>a.map(x=>x*k)
 const length=a=>Math.hypot(...a),clamp=(n,lo,hi)=>Math.max(lo,Math.min(hi,n))
 const toRad=d=>d*Math.PI/180
 const hash=JSON.stringify
 const shelf=[]
 let s,origin,entry,clean,undoList,redoList,gesture,display,render,mesh,bodyKey,scheduled
 let selected=null,whole=false,angle=0,elevation=.12
 const el=(key,label,glyph='')=>'<button type="button" data-tool="'+key+'" title="'+label+'" aria-label="'+label+'">'+(glyph?icon(glyph):label)+'</button>'
 const tool=k=>q('[data-tool="'+k+'"]')
 const sc=()=>({width:display.clientWidth,height:display.clientHeight})
 function markup(){
  return '<div class="sTop"><div class="sLeft">'+el('exit','返回白模','left')+'<strong>白模摆姿</strong><small>合成示范 · 仅本次试用</small></div>'+
   '<div class="sLeft">'+el('undo','撤销','undo')+el('redo','重做','undo')+el('reset','复位姿势')+el('shelf','摆件架')+el('save','保存')+'</div></div>'+
   '<div class="sBody"><section class="sView"><div class="sSpace">'+
    '<canvas id="poseSurface" aria-label="可旋转的三维人体白模"></canvas><div id="markers"></div>'+
    '<div class="sTools">'+el('front','正面')+el('side','侧面')+el('back','背面')+el('fit','视角复位','reset')+'</div>'+
    '<div class="sAngle"></div><div id="sTip">移到圆点预选 · 按住抓取 · 右键拖动绕看</div></div>'+
    '<div class="sTrial"><div class="sGrasp"><i></i><b id="sAim"></b></div></div></section>'+
   '<aside class="sPanel"><div class="sCaption"><b id="sTitle"></b><small id="sCount"></small></div>'+
   '<p id="sNote">按住控制点拖动。抓取时按 Q / E 转腕，松键停转。按住 Shift 加快。</p>'+
   '<div class="sMeter"><div class="sArc"><i id="sNeedle"></i></div><div>腕偏角<b id="wristAngle"></b></div><div>转速<b id="wristSpeed"></b></div></div>'+
   '<div class="sModes"><span>位移 1 ∶ 1</span><span>滚轮调腕偏 · R 回正</span></div><div class="sParts">'+Object.entries(names).map(([k,n])=>el('pick-'+k,n)).join('')+'</div>'+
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
  u.searchParams.delete('variant')
  try{history.replaceState(null,'',u)}catch{}
 }
 function open(){
  if(person<0||person===2||!ready.has(shotKey(id,person))||ui.open)return
  ui.innerHTML=markup()
  display=q('#poseSurface')
  angle=-.22;elevation=.12
  selected=null;whole=false
  const b=poseFor(id,person)
  load({pose:b,initial:b,figure:figureFor(id),hair,shift:[0,0,0],pan:[0,0],roll:{},turn:0,size:1,left:false,right:false},-1)
  focus=null
  ui.showModal()
  tool('exit').blur()
  q('#choice').addEventListener('cancel',e=>{e.preventDefault();dismiss()})
  display.parentNode.addEventListener('pointerdown',start)
  display.parentNode.addEventListener('pointerover',aim)
  // The list duplicates the same targets if two projected joints overlap.
  const list=q('.sParts')
  list.addEventListener('pointerover',aim)
  list.addEventListener('pointerleave',()=>pointAt(null))
  list.addEventListener('pointerdown',start)
  display.parentNode.addEventListener('pointerleave',()=>pointAt(null))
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
 function selectTarget(k){
  whole=k==='whole'
  if(!whole)selected=k
 }
 const locked=k=>k?.endsWith('Ankle')&&s[k.slice(0,-5)]
 function update(){
  if(!ui.open)return
  const part=current()
  q('#sTitle').textContent='手眼协同'
  q('#sCount').textContent='撤销 '+undoList.length+' / 50'
  feedback()
  for(const side of ['left','right']){
   press(side+'Lock',s[side])
   tool(side+'Lock').textContent=(s[side]?'解锁':'固定')+(side==='left'?'左':'右')+'脚'
  }
  tool('undo').disabled=!undoList.length
  tool('redo').disabled=!redoList.length
  tool('reset').disabled=hash(s.pose)===hash(s.initial)&&!length(s.shift)&&!Object.values(s.roll).some(Boolean)
  tool('near').disabled=tool('far').disabled=!part||locked(part)||whole
  q('#depthRow').hidden=!part||whole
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
  syncWrist()
  const deg=Math.round(angle*180/Math.PI)
  q('.sAngle').textContent='环视 '+((deg%360+360)%360)+'°'
  q('#sInfo').textContent=k==='orbit'?'绕看':k?names[k]+' · 抓取中':part?'上次选中 · '+names[part]:'等待抓取'
  if(!whole&&selected){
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
   render=PoseModel.prepare(s.pose,undefined,s.figure,s.hair,toRad(s.roll.centerHead||0))
   bodyKey=PoseModel.landmarks(s.pose,s.figure)
   mesh=s.pose
  }
  const pixels=render({...v,width,height,dragging:!!gesture})
  if(display.width!==width||display.height!==height){display.width=width;display.height=height}
  display.getContext('2d').putImageData(new ImageData(new Uint8ClampedArray(pixels),width,height),0,0)
  const layer=q('#markers')
  const handles=Object.keys(names).map(name=>({name,p:camera.project(bodyKey[name==='whole'?'root':name])})).sort((a,b)=>a.p[2]-b.p[2])
  layer.innerHTML=handles.map(({name,p:[x,y]})=>{
   const active=name===(gesture?.kind||focus)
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
 // The grip fixes the target and the camera basis. Each pose is solved from the
 // grab-time snapshot. Only wrist angular velocity is integrated over time.
 const limits={centerHead:65,centerShoulder:48,leftWrist:85,rightWrist:85,leftAnkle:32,rightAnkle:32}
 const cross=([x,y,z],[a,b,c])=>[y*c-z*b,z*a-x*c,x*b-y*a]
 function rotatePoint(p,a,b,degrees){
  const axis=minus(b,a),len=length(axis)
  if(len<1e-6)return p
  const u=times(axis,1/len),v=minus(p,a)
  const dot=u.reduce((sum,x,i)=>sum+x*v[i],0)
  const c=Math.cos(toRad(degrees)),sn=Math.sin(toRad(degrees))
  return plus(a,plus(plus(times(v,c),times(cross(u,v),sn)),times(u,dot*(1-c))))
 }
 function twist(data,key,delta){
  if(!delta)return data
  if(key==='whole')return {...data,turn:(data.turn+delta)%360}
  const pose={...data.pose},roll={...data.roll,[key]:(data.roll[key]||0)+delta}
  if(key==='centerShoulder'){
   for(const k in pose)if(/^(left|right)(Shoulder|Elbow|Wrist)$|^centerHead$/.test(k)){
    pose[k]=rotatePoint(pose[k],pose.root,pose.centerShoulder,delta)
   }
  }else if(key!=='centerHead'){
   // Swivel the bend plane around the fixed end target, keeping both bone lengths.
   const side=key.startsWith('left')?'left':'right',arm=key.endsWith('Wrist')
   const hinge=side+(arm?'Elbow':'Knee'),pivot=pose[side+(arm?'Shoulder':'Hip')]
   pose[hinge]=rotatePoint(pose[hinge],pivot,pose[key],delta)
  }
  return {...data,pose,roll}
 }
 function speedFor(deg){
  return Math.sign(deg)*90*clamp((Math.abs(deg)-5)/40,0,1)
 }
 let focus=null,clockId=0
 function pointAt(key){
  if(gesture||focus===key)return
  focus=key
  feedback()
 }
 function feedback(){
  const key=gesture?.kind||focus
  const held=gesture&&key!=='orbit'
  ui.dataset.phase=held?'grab':key&&key!=='orbit'?'aim':'idle'
  for(const dot of ui.querySelectorAll('.sDot'))dot.classList.toggle('chosen',dot.dataset.joint===key)
  q('#sAim').textContent=key==='orbit'?'绕看白模':key?names[key]+(locked(key)?' · 已固定':held?' · 已抓住':' · 可抓取'):'注视控制点'
  q('#sAim').dataset.key=key||''
  for(const k in names)press('pick-'+k,k===(key||current()))
 }
 function syncWrist(){
  const g=gesture,active=g&&g.kind!=='orbit'
  const wrist=active?g.wrist:0,rate=active?g.rate:0
  const stop=active&&g.blocked
  q('#wristAngle').textContent=wrist+'°'
  q('#wristSpeed').textContent=stop?'已到限位':(rate>0?'+':'')+rate.toFixed(1).replace(/\.0$/,'')+'°/s'
  q('#sNeedle').style.transform='rotate('+wrist+'deg)'
  q('#sTurn').textContent=Math.round(s.turn)+'°'
 }
 function applyGrip(){
  const g=gesture,{kind,before,camera,dx,dy,dz}=g
  let moved=before
  if(kind==='whole'){
   moved={...before,pan:[clamp(before.pan[0]+dx/display.clientWidth,-.42,.42),clamp(before.pan[1]+dy/display.clientHeight,-.39,.39)]}
  }else if(dx||dy||dz){
   const delta=minus(camera.unproject([dx,dy,dz]),camera.unproject([0,0,0]))
   moved=bend(before,kind,delta)
  }
  s=twist(moved,kind,g.spin)
  stats()
  redraw()
 }
 function advance(now){
  const g=gesture
  if(!g||g.kind==='orbit')return
  const seconds=Math.max(0,now-g.time)/1000
  g.time=now
  if(!g.rate||!seconds)return
  const base=g.before.roll[g.kind]||0
  const next=g.spin+g.rate*seconds
  const cap=limits[g.kind]
  const spin=cap?clamp(next,-cap-base,cap-base):next
  g.blocked=spin!==next
  if(spin!==g.spin){g.spin=spin;applyGrip()}
  else syncWrist()
 }
 function tick(){
  if(!gesture?.rate)return
  advance(performance.now())
  if(!gesture.blocked)clockId=requestAnimationFrame(tick)
 }
 function wrist(deg){
  const g=gesture
  if(!g||g.kind==='orbit')return
  advance(performance.now())
  cancelAnimationFrame(clockId)
  g.wrist=clamp(deg,-45,45)
  g.rate=speedFor(g.wrist);g.blocked=false
  syncWrist()
  if(g.rate)clockId=requestAnimationFrame(tick)
 }
 function aim(e){
  if(gesture)return
  pointAt(pointKey(e))
 }
 function pointKey(e){
  return e.target.closest('[data-joint]')?.dataset.joint||e.target.closest('[data-tool^="pick-"]')?.dataset.tool.slice(5)||null
 }
 function start(e){
  const joint=pointKey(e)
  if((!joint&&e.target.closest('button'))||![0,2].includes(e.button))return
  if(gesture){cancel();tip('双手冲突，已取消本次抓取');return}
  if(!e.isPrimary)return
  const kind=e.button===2?'orbit':joint
  // A miss never grabs the body or a previously highlighted point.
  if(!kind){pointAt(null);return}
  if(kind!=='orbit'){
   if(locked(kind)){tip('脚底已固定，请先解锁');return}
   selectTarget(kind)
  }
  gesture={id:e.pointerId,kind,x:e.clientX,y:e.clientY,before:s,angle,elevation,camera:PoseModel.camera(view()),
   dx:0,dy:0,dz:0,spin:0,wrist:0,rate:0,time:performance.now()}
  display.parentNode.setPointerCapture(e.pointerId)
  display.parentNode.classList.add('grabbing')
  update()
 }
 function move(e){
  if(!gesture){aim(e);return}
  if(gesture.id!==e.pointerId)return
  const g=gesture
  g.dx=e.clientX-g.x;g.dy=e.clientY-g.y
  if(g.kind==='orbit'){
   angle=g.angle+g.dx*.012;elevation=clamp(g.elevation+g.dy*.008,-1.05,1.05)
   stats();redraw()
  }else applyGrip()
 }
 function finish(abort){
  if(!gesture)return
  if(!abort)advance(performance.now())
  cancelAnimationFrame(clockId)
  const g=gesture
  gesture=null;focus=null
  if(abort){s=g.before;angle=g.angle;elevation=g.elevation}
  else if(g.kind!=='orbit')commit(g.before)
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
  if(!e.deltaY)return
  if(gesture){gesture.key=null;wrist(gesture.wrist-Math.sign(e.deltaY)*5)}
  else action(e.deltaY<0?'bigger':'smaller')
 }
 function action(k){
  if(gesture){cancel();return}
  const before=s
  if(k.startsWith('pick-'))selectTarget(k.slice(5))
  else switch(k){
   case 'undo':historyMove(true);update();return
   case 'redo':historyMove(false);update();return
   case 'reset':s={...s,pose:s.initial,shift:[0,0,0],roll:{}};break
   case 'home':s={...s,size:1,turn:0,pan:[0,0]};break
   case 'front':case 'side':case 'back':
    angle=toRad(({front:0,side:90,back:180})[k]-s.turn)
    elevation=.035;break
   case 'fit':angle=0;elevation=.12;break
   case 'smaller':case 'bigger':s={...s,size:clamp(Math.round(s.size*10)+(k==='bigger'?1:-1),5,14)/10};break
   case 'ccw':case 'cw':s={...s,turn:(s.turn+(k==='ccw'?-15:15))%360};break
   case 'leftLock':s={...s,left:!s.left};break
   case 'rightLock':s={...s,right:!s.right};break
   case 'near':case 'far':
    if(selected&&!whole&&!locked(selected))s=bend(s,selected,[0,0,k==='near' ? .03 : -.03])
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
   shelf.map((item,i)=>'<div class="sItem"><b>摆件 '+(i+1)+'</b><small>'+Math.round(item.size*100)+'% · '+Math.round(item.turn)+'°</small>'+el('load-'+i,'打开')+el('delete-'+i,'删除')+'</div>').join('')+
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
  if(gesture&&gesture.kind!=='orbit'){
   const g=gesture
   if(['KeyQ','KeyE','KeyR','KeyW','KeyS','ShiftLeft','ShiftRight'].includes(e.code)){
    e.preventDefault()
    if(!e.repeat){
     if(e.code==='KeyR'){g.key=null;wrist(0)}
     else if(e.code==='KeyW'||e.code==='KeyS'){
      if(g.kind!=='whole'){g.dz+=e.code==='KeyW' ? .02 : -.02;applyGrip()}
     }else{
      if(e.code==='KeyQ'||e.code==='KeyE')g.key=e.code
      if(g.key)wrist((g.key==='KeyQ'?-1:1)*(e.shiftKey?45:25))
     }
    }
    return
   }
  }
  const command=e.metaKey||e.ctrlKey
  const k=command&&e.key.toLowerCase()==='z'?(e.shiftKey?'redo':'undo'):null
  if(k){e.preventDefault();action(k)}
 },true)
 window.addEventListener('keyup',e=>{
  if(!gesture?.key)return
  if(e.code===gesture.key){gesture.key=null;wrist(0)}
  else if(e.code.startsWith('Shift'))wrist(gesture.key==='KeyQ'?-25:25)
 })
 window.addEventListener('blur',()=>{cancel();if(ui.open)pointAt(null)})
 document.addEventListener('visibilitychange',()=>{if(document.hidden)cancel()})
 window.addEventListener('resize',()=>{if(ui.open){cancel();redraw()}})
 return {open}
})()
if(params.get('view')==='pose')studio.open()
