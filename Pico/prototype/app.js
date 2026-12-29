// Disposable prototype. All photos, workers, jobs, and edits are synthetic or in memory.
const $=s=>document.querySelector(s), popup=$('#pop')
function btn(action,title,glyph='',text='',cls='',disabled=false){
  return '<button title="'+title+'" aria-label="'+title+'" data-act="'+action+'" class="'+cls+'" '+(disabled?'disabled':'')+'>'+(glyph?icon(glyph):'')+text+'</button>'
}
const days=['12 月 18 日','12 月 12 日','12 月 06 日','12 月 02 日'],filters=['全部星级','仅未评分','1 星及以上','2 星及以上','3 星及以上','4 星及以上','5 星']
const shots=Array.from({length:9},(_,id)=>({id,day:1+Math.floor(id/3),name:'LUM_'+(6314+id),stars:[0,0,5,3,0,4,2,5,0][id],fav:id===2||id===7}))
// A longer shoot for comparing thumbnail densities, with its own independent ratings.
for(let i=0;i<64;i++){
 const id=shots.length
 shots.push({id,day:4,name:'LUM_'+(6314+id),stars:[0,0,4,0,0,0,0,0,5,0,0,3,0,0,0][i%15],fav:[8,13,32,51].includes(i)})
}
const modes={A:'底部胶片带',B:'侧边选片墙',C:'环绕选片'}
const params=new URLSearchParams(location.search)
let variant=params.get(params.get('view')==='pose'?'layout':'variant')
if(!Object.hasOwn(modes,variant))variant='A'
let favorites=false,day=0,filter=0,id=0,page=params.get('view')==='grid'?'grid':'photo',person=-1,solo=false
const requestedCols=columnOptions().indexOf(Number(params.get('columns')))
let density=requestedCols>=0?requestedCols:2,lastPick=null
function columnOptions(){
 if(innerWidth<480)return [2,3,4,5]
 if(innerWidth<720)return [3,4,6,8]
 if(innerWidth<950)return [4,6,9,11]
 return [6,9,12,16]
}
function gridControls(){
 return '<div class="densities hud" role="group" aria-label="网格密度">'+columnOptions().map((count,i)=>
  '<button data-act="density:'+i+'" aria-pressed="'+(i===density)+'" title="每行 '+count+' 张">'+count+' 列</button>'
 ).join('')+'</div>'
}
let reviewOrigin=null
let consent=false,modelZoom=1,yaw=0,pitch=0,zoom=1,tx=0,ty=0,toastTimeout,frame,pendingConfirm
// Only complete recognitions get a badge or preview. Sample 3 has no skeleton.
const edits=[],scrolls={},jobs=new Map(),ready=new Set(['0/0','4/0','7/0']),views={},renderers=new Map()
function notify(msg){$('#toast').textContent=msg;clearTimeout(toastTimeout);toastTimeout=setTimeout(()=>$('#toast').textContent='',2400)}
function filtered(s){return (!favorites||s.fav)&&(!filter||(filter===1?!s.stars:s.stars>=filter-1))}
function eligible(s){return (!day||s.day===day)&&filtered(s)}
function matches(){return shots.filter(eligible)}
function neighbor(dir){return (dir<0?matches().reverse():matches()).find(s=>(s.id-id)*dir>0)}
function picClass(i){return i<9?'pic':'pic burst'}
function coords(i){
 if(i>=9){
  const cell=i-9
  // Align tile centres in the 8 × 8 contact sheet, excluding the edges of adjacent frames.
  const axis=n=>((n+.5)*103-50)/724*100+'%'
  return '--x:'+axis(cell%8)+';--y:'+axis(Math.floor(cell/8))
 }
 return '--x:'+([.5,50,99.5][i%3])+'%;--y:'+([.5,50,99.5][Math.floor(i/3)])+'%'}
const shotKey=(i,p)=>i+'/'+p
const isReady=i=>ready.has(shotKey(i,0))||ready.has(shotKey(i,1))
const label=s=>s.name+' · '+(s.stars?s.stars+' 星':'未评分')+(s.fav?' · 已收藏':'')
function tile(s,side=''){
  let status=s.fav?icon('heart'):'';if(s.stars)status+=icon('star')+s.stars
  return '<button class="tile '+picClass(s.id)+' '+side+(s.id===id?' current':'')+'" aria-pressed="'+(s.id===id)+'" title="'+days[s.day-1]+' · '+label(s)+'" aria-label="'+label(s)+'" style="'+coords(s.id)+'" data-act="shot:'+s.id+'">'+(side?icon(side.endsWith('right')?'right':'left'):'')+(status?'<b>'+status+'</b>':'')+(isReady(s.id)?modelBadge():'')+'</button>'
}
function select(key,name,items,value){
  return '<select id="'+key+'" aria-label="'+name+'">'+items.map((e,i)=>'<option value="'+i+'" '+(i===value?'selected':'')+'>'+e+'</option>').join('')+'</select>'
}
function resetPhoto(){zoom=1;tx=ty=0}
function viewSave(){if(id>=0)views[id]=[zoom,tx,ty]}
function go(i){
 if(i==null)return
 viewSave();id=i;[zoom,tx,ty]=views[i]||[1,0,0];solo=false;paint(true)
}
function toggleGrid(){
 page=page==='grid'?'photo':'grid'
 lastPick=null;paint(true)
}
function pick(i){
 if(page!=='grid')return go(i)
 const now=performance.now()
 if(lastPick?.id===i&&id===i&&now-lastPick.at<480)return toggleGrid()
 lastPick={id:i,at:now}
 go(i)
}
function flip(dir){let s=neighbor(dir);if(s)go(s.id);else if(!eligible(shots[id])){s=neighbor(-dir);if(s)go(s.id);else{viewSave();id=-1;paint()}}else notify(dir<0?'已到第一张':'已到最后一张')}
function arrows(dir){return btn(dir<0?'prev':'next',dir<0?'上一张':'下一张',dir<0?'left':'right','','arrow',!neighbor(dir)&&eligible(shots[id]))}
function toolBar(s){
 return '<div class="toolbar glass"><div class="ratings">'+btn('star:0','清分','unrate')+[1,2,3,4,5].map(n=>btn('star:'+n,n+' 星','star','',s.stars>=n?'lit':'')).join('')+'</div><div class="divider"></div>'+
 btn('heart',s.fav?'取消收藏':'收藏','heart','',s.fav?'fav':'')+btn('undo','撤销并回到原片','undo','','',!edits.length)+'<div class="divider"></div>'+
 btn('model','照片转白模','cube','照片转白模','primary')+'</div>'
}
const outline=['M22 27Q19 23 24 22L29 26 35 19 37 12 40 13 40 22 34 32 31 43 34 55 39 69 35 72 36 84 32 85 28 73 17 74 6 65 22 43 22 36 6 45 4 43 12 37 21 32Z','M73 28Q74 24 79 27L81 31 87 29 90 18 86 16 87 14 93 16 92 29 85 37 83 46 93 64 89 70 88 84 84 85 80 72 73 84 68 85 73 68 49 60 53 54 76 46 72 39 55 44 54 41 66 36 77 33Z']
function polygons(){
 return '<svg viewBox="0 0 100 100" class="outline">'+outline.map((d,i)=>'<g data-act="person:'+i+'"><path d="'+d+'" class="'+(person===i||person===2?'selected':'')+'"/><circle cx="'+(i?76:24)+'" cy="51" r="4.6" fill="#fff"/><text x="'+(i?76:24)+'" y="52.5">'+(i+1)+'</text></g>').join('')+'</svg>'
}
function photo(s,comparison=false){
 return '<div class="photo '+(comparison&&id===1?'duo':'')+'"><div class="'+picClass(s.id)+'" style="'+coords(s.id)+'">'+(comparison&&id===1?polygons():'')+'</div>'+
 (!comparison&&!eligible(s)?'<div class="flag">已移出筛选 · 翻片后更新</div>':'')+'</div>'
}
function VariantA(s,rows){return '<div class="desk A"><div class="screen">'+arrows(-1)+photo(s)+arrows(1)+'</div>'+(film?'<div class="strip" data-scroll="strip">'+gridRows().map(s=>tile(s)).join('')+'</div>':'')+toolBar(s)+'</div>'}
function VariantB(s,rows){return '<div class="desk B"><aside class="rail glass" data-scroll="rail"><div class="line">照片组 <small>'+rows.length+' 张</small></div><div class="wall">'+rows.map(s=>tile(s)).join('')+'</div></aside><div class="viewer"><div class="screen">'+photo(s)+'</div><div class="arrows line">'+arrows(-1)+'<strong>'+s.name+'</strong>'+arrows(1)+'</div></div>'+toolBar(s)+'</div>'}
function VariantC(s,rows){
 const side=d=>{const r=neighbor(d);return r?tile(r,'side '+(d===1?'right':'left')):'<div style="width:16%;text-align:center">'+arrows(d)+'</div>'}
 return '<div class="desk C"><div class="screen">'+side(-1)+photo(s)+side(1)+'</div></div>'+toolBar(s)
}
function gridRows(){
 // Keep a photo that has just left the filter at the same position until the user moves.
 return shots.filter(s=>eligible(s)||s.id===id)
}
function grid(s){
 const columns=columnOptions()[density]
 const status=eligible(s)?days[s.day-1]:'已移出筛选 · 暂留'
 return '<section class="overview"><div class="board" data-scroll="grid"><div class="grid" style="--cols:'+columns+'">'+
  gridRows().map(s=>tile(s)).join('')+'</div></div>'+
  '<div class="overviewBar"><div class="selection"><strong>'+s.name+'</strong><small>'+status+'</small></div>'+toolBar(s)+
  btn('grid','打开当前照片','picture','查看单张','shade')+'</div></section>'
}
function gridStep(direction){
 lastPick=null
 const list=gridRows(),index=list.indexOf(shots[id]),cols=columnOptions()[density]
 const target=index+({arrowup:-cols,arrowdown:cols,arrowleft:-1,arrowright:1})[direction]
 if(target>=0&&target<list.length)go(list[target].id)
}
function empty(){return '<div class="empty">当前筛选没有照片<div class="line">'+btn('all','清除筛选','','查看全部','shade')+btn('undo','撤销并回到原片','undo','撤销','shade',!edits.length)+'</div></div>'}
function paint(focus=false){
 syncView()
 const old=$('[data-scroll]');if(old)scrolls[old.dataset.scroll]=[old.scrollLeft,old.scrollTop]
 const rows=matches(),s=shots[id],cmp=page==='model',overview=page==='grid'
 paintShell(s,rows)
 $('#work').innerHTML=!s?empty():cmp?models(s):overview?grid(s):({A:VariantA,B:VariantB,C:VariantC})[variant](s,rows)
 const box=$('[data-scroll]');if(box){[box.scrollLeft,box.scrollTop]=scrolls[box.dataset.scroll]||[0,0]
  if(focus||!scrolls[box.dataset.scroll]){
   const current=box.querySelector('.current')
   if(current){
    const a=box.getBoundingClientRect(),b=current.getBoundingClientRect()
    if(b.top<a.top||b.bottom>a.bottom||b.left<a.left||b.right>a.right)current.scrollIntoView({block:'nearest',inline:'nearest'})
   }
  }}
 applyZoom();if(cmp)drawModels()
}
function applyZoom(){
 const pic=$('.photo>.pic')
 if(pic&&page!=='model')pic.style.transform='translate('+tx+'%,'+ty+'%) scale('+zoom+')'
}
function changeZoom(next){zoom=Math.max(1,Math.min(3,next));if(zoom===1)resetPhoto();clampPan();paint()}
function clampPan(){const r=(zoom-1)*50;tx=Math.max(-r,Math.min(r,tx));ty=Math.max(-r,Math.min(r,ty))}
function syncView(){
 if($('#studio')?.open)return
 const u=new URL(location.href)
 const inGrid=(page==='model'?reviewOrigin?.page:page)==='grid'
 u.searchParams.delete('layout')
 u.searchParams.set('variant',variant)
 u.searchParams.delete('sample')
 if(inGrid){
  u.searchParams.set('view','grid')
  u.searchParams.set('columns',String(columnOptions()[density]))
 }else{
  u.searchParams.delete('view')
  u.searchParams.delete('columns')
 }
 if(page==='model'){
  u.searchParams.set('view','model')
  u.searchParams.set('sample',String(id+1))
 }
 if(u.href!==location.href)try{history.replaceState(null,'',u)}catch{/* Local file viewer. */}
}
function mode(step){
 variant='ABC'[('ABC'.indexOf(variant)+step+3)%3]
 paint()
}
function edit(k,x){
 const s=shots[id];if(!s||s[k]===x)return
 edits.push({id,k,old:s[k],day,filter,favorites,zoom,tx,ty,page});s[k]=x;paint()
}
function undo(){
 const e=edits.pop();if(!e)return
 viewSave();const s=shots[e.id];s[e.k]=e.old
 ;({id,day,filter,favorites,zoom,tx,ty,page}=e);paint(true);notify('已撤销 · '+s.name)
}
function setFilter(d,f,fav=favorites){viewSave();day=d;filter=f;favorites=fav
 const m=matches();if(!m.includes(shots[id]))id=m[0]?.id??-1
 ;[zoom,tx,ty]=views[id]||[1,0,0];paint(true)
}
function modal(html){popup.innerHTML=html;if(!popup.open)popup.showModal()}
function taskList(){
 const keys=[...jobs.keys(),...ready]
 modal('<h2>后台任务 · 模拟</h2>'+keys.map(key=>{
   const [i,p]=key.split('/').map(Number),s=shots[i],busy=jobs.has(key)
   return '<div class="task"><div class="'+picClass(i)+'" style="'+coords(i)+'"></div><span>'+s.name+' · 人物 '+(p+1)+'<small>'+(busy?'正在模拟识别':'白模已就绪')+'</small></span>'+btn((busy?'stop:':'open:')+key,busy?'取消任务':'查看白模','',busy?'取消':'查看','shade')+'</div>'
 }).join('')+'<div class="line">'+btn('close','返回','','返回','primary')+'</div>')
}
function request(){
 const key=shotKey(id,person)
 if(ready.has(key)||jobs.has(key)||person<0||person===2)return
 if(consent)return enqueue(key)
 pendingConfirm=key
 modal('<h2>确认整图分析</h2><p>识别所选人物并生成白模。接收方为「演示计算节点」，此原型仅模拟识别，不会向外发送照片。</p><p>正式应用会发送整张照片，包括同框其他人。识别和生成白模可能需要再次发送。</p><p>本次使用期间，同一图库和节点只确认一次。更换图库或节点将再次确认。</p><div class="line">'+btn('close','取消','','取消','shade')+btn('confirm','本次允许并识别','','本次允许并识别','primary')+'</div>')
}
function enqueue(key){
 if(key!==shotKey(id,person)||jobs.has(key)||ready.has(key))return
 const task=setTimeout(()=>finishRecognition(key,task,{skeleton:true,mesh:true}),4200)
 jobs.set(key,task)
 paint()
}
function finishRecognition(key,task,result){
 if(!jobs.has(key)||jobs.get(key)!==task)return
 jobs.delete(key)
 const complete=result?.skeleton&&result.mesh
 if(complete)ready.add(key)
 const photoId=+key.split('/')[0]
 notify(shots[photoId].name+(complete?' · 白模已就绪':' · 未识别，请重试'))
 if(popup.open&&popup.querySelector('.task'))taskList()
 if(page==='model'&&shotKey(id,person)===key)return paint()
 $('#activity').textContent=jobs.size||''
 if(id===1&&ready.has('1/0')&&ready.has('1/1')){
  for(const both of document.querySelectorAll('[data-act="person:2"]'))both.disabled=false
 }
 const tile=$('[data-act="shot:'+photoId+'"]')
 if(complete&&tile&&!tile.querySelector('i'))tile.insertAdjacentHTML('beforeend',modelBadge())
 const status=$('#modelStatus')
 if(status&&photoId===id)status.textContent=modelStatus(id)
}
function enterModel(p,source=id){
 if(page!=='model')reviewOrigin={id,page,day,filter,zoom,tx,ty,inspect,datesOpen}
 resetLook();inspect=innerWidth>=950;datesOpen=false
 id=source;person=p??(id===1?-1:0)
 page='model';modelZoom=1;pitch=yaw=0;solo=false;paint()
}
function handle(action){
 const [k,v]=action.split(':'),n=Number(v)
 if(k!=='shot')lastPick=null
 if(shellAction(k,n))return
 if(k==='prevMode'||k==='nextMode'){mode(k==='nextMode'?1:-1);return}
 if(k==='help')return help()
 if(k==='close'){popup.close();return}
 if(k==='tasks')return taskList()
 if(k==='confirm'){popup.close();consent=true;enqueue(pendingConfirm);return}
 if(k==='stop'){clearTimeout(jobs.get(v));jobs.delete(v);if(popup.open)taskList();paint();notify('已取消识别');return}
 if(k==='open'){
  popup.close()
  const [x,p]=v.split('/').map(Number)
  return enterModel(p,x)
 }
 if(k==='all')return setFilter(0,0,false)
 if(k==='grid')return toggleGrid()
 if(k==='density'){density=n;lastPick=null;paint(true);return}
 if(k==='undo')return undo()
 if(k==='shot')return pick(n)
 if(k==='prev'||k==='next')return flip(k==='prev'?-1:1)
 if(k==='star')return edit('stars',n)
 if(k==='heart')return edit('fav',!shots[id].fav)
 if(k==='fit'||k==='in'||k==='out')return changeZoom(k==='fit'?1:zoom+(k==='in'?.5:-.5))
 if(k==='model')return enterModel()
 if(k==='pose')return studio.open()
 if(k==='back'){
  ;({id,page,day,filter,zoom,tx,ty,inspect,datesOpen}=reviewOrigin)
  reviewOrigin=null;solo=false;resetLook();paint();return
 }
 if(k==='person')return enterModel(n)
 if(k==='request')return request()
 if(k==='solo'){solo=!solo;if(!solo)overlay=false;paint();return}
 if(k==='mreset'){pitch=yaw=0;modelZoom=1;focused=false;paint()}
 if(k==='min'||k==='mout'){modelZoom=Math.min(2.4,Math.max(.55,modelZoom+(k==='min'?.2:-.2)));drawModels()}
}
document.addEventListener('click',e=>{const b=e.target.closest('[data-act]');if(b&&!b.disabled)handle(b.dataset.act)})
document.addEventListener('keydown',e=>{
 if(!popup.open&&e.key==='Escape'&&e.target.closest('input,select')){e.target.blur();return}
 if(popup.open||e.target.closest('input,textarea,select,[contenteditable]')||e.repeat)return
 let k=e.key.toLowerCase()
 if(page==='grid'&&!e.ctrlKey&&!e.metaKey&&!e.altKey&&k.startsWith('arrow')){
  e.preventDefault();if(id>=0)gridStep(k);return
 }
 if(shellKeys(e,k))return
 if((e.ctrlKey||e.metaKey)&&k==='z'){e.preventDefault();handle('undo');return}
 if(e.ctrlKey||e.metaKey||e.altKey)return
 if(id<0)return
 if(page==='grid'&&k==='enter'&&!e.target.closest('button:not(.tile)')){
  e.preventDefault()
  const tile=e.target.closest('.tile')
  if(tile)go(Number(tile.dataset.act.split(':')[1]))
  return toggleGrid()
 }
 if(page==='grid'&&(k==='+'||k==='='||k==='-')){handle('density:'+Math.max(0,Math.min(3,density+(k==='-'?1:-1))));return}
 const act=({j:'prev',k:'next',f:'heart',m:'model',g:'grid','+':'in','-':'out'})[k]||(/^[0-5]$/.test(k)?'star:'+k:null)
 if(act)handle(act)
})
window.addEventListener('resize',()=>paint(true))
let drag
document.addEventListener('pointerdown',e=>{
 if(!e.target.closest('canvas,.photo')||e.target.closest('[data-act]')||popup.open)return
 const model=e.target.matches('canvas')
 if(page!=='photo'&&!model)return
 e.target.setPointerCapture(e.pointerId)
 drag={model,x:e.clientX,y:e.clientY,yaw,pitch,tx,ty,id:e.pointerId,w:e.target.clientWidth}
})
document.addEventListener('pointermove',e=>{
 if(!drag||drag.id!==e.pointerId)return
 let x=e.clientX-drag.x,y=e.clientY-drag.y
 if(drag.model){yaw=drag.yaw+x*.012;pitch=Math.max(-1.2,Math.min(1.2,drag.pitch+y*.009));drawModels(true)}
 else if(zoom>1){tx=drag.tx+x*100/drag.w;ty=drag.ty+y*100/drag.w;clampPan();applyZoom()}
})
document.addEventListener('pointerup',e=>{
 if(!drag||drag.id!==e.pointerId)return
 const d=drag;drag=null
 if(d.model)drawModels()
 else if(zoom===1&&Math.abs(e.clientX-d.x)>42&&Math.abs(e.clientY-d.y)<Math.abs(e.clientX-d.x))handle(e.clientX<d.x?'next':'prev')
})
document.addEventListener('pointercancel',()=>{drag=null})
document.addEventListener('wheel',e=>{
 if(popup.open)return
 if(e.target.closest('.model canvas')){e.preventDefault();modelZoom=Math.max(.55,Math.min(2.5,modelZoom-e.deltaY*.002));drawModels()}
 else galleryWheel(e)
},{passive:false})
