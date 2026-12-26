// Disposable prototype. All photos, workers, jobs, and edits are synthetic or in memory.
const $=s=>document.querySelector(s), popup=$('#pop')
const icons={
  star:'<path d="m12 2 3 6.55 7.25.89-5.34 5.08 1.32 7.04L12 18.1 5.77 21.56l1.32-7.04L1.75 9.44 9 8.55z"/>',
  heart:'<path d="M12 21C9 18.7 2 14 2 8.5a5.45 5.45 0 0 1 10-3 5.45 5.45 0 0 1 10 3C22 14 15 18.7 12 21Z"/>',
  grid:'<rect x="3" y="3" width="7" height="7" rx="2"/><rect x="14" y="3" width="7" height="7" rx="2"/><rect x="3" y="14" width="7" height="7" rx="2"/><rect x="14" y="14" width="7" height="7" rx="2"/>',
  cube:'<path d="m12 2 9 5v10l-9 5-9-5V7zm0 20V12m-9-5 9 5 9-5M7.5 4.5l9 5"/>',
  left:'<path d="m15 5-7 7 7 7"/>',right:'<path d="m9 5 7 7-7 7"/>',
  zoom:'<path d="M5 12h14M12 5v14"/>',minus:'<path d="M5 12h14"/>',
  undo:'<path d="m8 4-5 5 5 5M3 9h11a6 6 0 0 1 0 12h-3"/>',
  clear:'<path d="m5 6 14 13m0-13L5 19"/>',
  info:'<circle cx="12" cy="12" r="9.4"/><path d="M12 10v7m0-11v.5"/>',
  check:'<path d="m4 12 6 6L20 6"/>',
  list:'<path d="M9 6h12M9 12h12M9 18h12M3 6h.5M3 12h.5M3 18h.5"/>',
  reset:'<path d="M3 12a9 9 0 1 0 3-6L3 9m0-6v6h6"/>',
  picture:'<rect x="2" y="4" width="20" height="16" rx="3"/><circle cx="8" cy="9" r="1.6"/><path d="m3 17 5-4 4 3 4-5 6 7"/>'}
function icon(k){return '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'+icons[k]+'</svg>'}
function btn(action,title,glyph='',text='',cls='',disabled=false){
  return '<button title="'+title+'" aria-label="'+title+'" data-act="'+action+'" class="'+cls+'" '+(disabled?'disabled':'')+'>'+(glyph?icon(glyph):'')+text+'</button>'
}
const days=['12 月 18 日','12 月 12 日','12 月 06 日','12 月 02 日'],filters=['全部星级','仅未评分','已评分','3 星以上','4 星以上','5 星','仅收藏']
const shots=Array.from({length:9},(_,id)=>({id,day:1+Math.floor(id/3),name:'LUM_'+(6314+id),stars:[0,0,5,3,0,4,2,5,0][id],fav:id===2||id===7}))
// A longer shoot for comparing thumbnail densities, with its own independent ratings.
for(let i=0;i<64;i++){
 const id=shots.length
 shots.push({id,day:4,name:'LUM_'+(6314+id),stars:[0,0,4,0,0,0,0,0,5,0,0,3,0,0,0][i%15],fav:[8,13,32,51].includes(i)})
}
const modes={A:'底部胶片带',B:'侧边选片墙',C:'环绕选片'}
const params=new URLSearchParams(location.search)
let variant=params.get('variant')
if(!Object.hasOwn(modes,variant))variant='A'
let day=0,filter=0,id=0,page=params.get('view')==='grid'?'grid':'photo',person=-1,solo=false
const requestedCols=columnOptions().indexOf(Number(params.get('columns')))
let density=requestedCols>=0?requestedCols:2,openedFromGrid=false,lastPick=null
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
const edits=[],scrolls={},jobs=new Map(),ready=new Set(['0/0','2/0','4/0','7/0']),views={},renderers=new Map()
const stats={A:[0,0],B:[0,0],C:[0,0]}
function notify(msg){$('#toast').textContent=msg;clearTimeout(toastTimeout);toastTimeout=setTimeout(()=>$('#toast').textContent='',2400)}
function eligible(s){return (!day||s.day===day)&&[true,!s.stars,s.stars>0,s.stars>=3,s.stars>=4,s.stars===5,s.fav][filter]}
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
  let status=s.fav?'♥ ':'';if(s.stars)status+='★'+s.stars
  return '<button class="tile '+picClass(s.id)+' '+side+(s.id===id?' current':'')+'" aria-pressed="'+(s.id===id)+'" title="'+days[s.day-1]+' · '+label(s)+'" aria-label="'+label(s)+'" style="'+coords(s.id)+'" data-act="shot:'+s.id+'">'+(side?icon(side.endsWith('right')?'right':'left'):'')+(status?'<b>'+status+'</b>':'')+(isReady(s.id)?'<i>◇</i>':'')+'</button>'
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
 openedFromGrid=page==='grid'
 page=openedFromGrid?'photo':'grid'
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
 return '<div class="toolbar glass"><div class="ratings">'+btn('star:0','清分','clear')+[1,2,3,4,5].map(n=>btn('star:'+n,n+' 星','star','',s.stars>=n?'lit':'')).join('')+'</div><div class="divider"></div>'+
 btn('heart',s.fav?'取消收藏':'收藏','heart','',s.fav?'fav':'')+btn('undo','撤销并回到原片','undo','','',!edits.length)+'<div class="divider"></div>'+
 btn('model','照片转白模','cube','白模','primary')+'</div>'
}
const outline=['M22 27Q19 23 24 22L29 26 35 19 37 12 40 13 40 22 34 32 31 43 34 55 39 69 35 72 36 84 32 85 28 73 17 74 6 65 22 43 22 36 6 45 4 43 12 37 21 32Z','M73 28Q74 24 79 27L81 31 87 29 90 18 86 16 87 14 93 16 92 29 85 37 83 46 93 64 89 70 88 84 84 85 80 72 73 84 68 85 73 68 49 60 53 54 76 46 72 39 55 44 54 41 66 36 77 33Z']
function polygons(){
 return '<svg viewBox="0 0 100 100" class="outline">'+outline.map((d,i)=>'<g data-act="person:'+i+'"><path d="'+d+'" class="'+(person===i||person===2?'selected':'')+'"/><circle cx="'+(i?76:24)+'" cy="51" r="4.6" fill="#fff"/><text x="'+(i?76:24)+'" y="52.5">'+(i+1)+'</text></g>').join('')+'</svg>'
}
function photo(s,comparison=false){
 return '<div class="photo '+(comparison&&id===1?'duo':'')+'"><div class="'+picClass(s.id)+'" style="'+coords(s.id)+'">'+(comparison&&id===1?polygons():'')+'</div>'+
 (!comparison&&!eligible(s)?'<div class="flag">已移出筛选 · 翻片后更新</div>':'')+'</div>'
}
function VariantA(s,rows){return '<div class="desk A"><div class="screen">'+arrows(-1)+photo(s)+arrows(1)+'</div><div class="strip" data-scroll="strip">'+rows.map(s=>tile(s)).join('')+'</div>'+toolBar(s)+'</div>'}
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
function models(s){
 const key=shotKey(id,person),show=ready.has(key),queued=jobs.has(key),both=person===2
 let output
 if(person===-1)output='<div class="empty">点击照片中的人物轮廓或编号<br>为两人分别生成白模后，可双人同场</div>'
 else if(show||both)output=(both?[0,1]:[person]).map(p=>'<canvas data-person="'+p+'" aria-label="旋转白模"></canvas>').join('')+'<div class="caption">拖动旋转 · 滚轮缩放</div>'
 else if(queued)output='<div class="empty">正在模拟生成，可返回继续选片'+btn('stop:'+key,'取消生成','','取消生成','shade')+'</div>'
 else output='<div class="empty">'+(id===1?'人物 '+(person+1)+' · ':'')+'还没有白模'+btn('request','生成白模','cube','模拟生成','primary')+'</div>'
 const choices=id===1?'<div class="line">'+[0,1].map(p=>btn('person:'+p,'人物 '+(p+1),'','人物 '+(p+1),person===p?'shade active':'shade')).join('')+btn('person:2','双人同场','','双人同场',both?'shade active':'shade',!ready.has('1/0')||!ready.has('1/1'))+'</div>':''
 const controls=(show||both)?'<div class="toolbar glass">'+btn('mout','缩小白模','minus','','icon')+btn('mreset','复位白模','reset','','icon')+btn('min','放大白模','zoom','','icon')+btn('solo',solo?'恢复对照':'收起照片','picture',solo?'恢复对照':'收起照片')+'</div>':''
 return '<section class="pair"><div class="screen '+(solo?'solo':'')+'">'+(solo?'':photo(s,true))+'<div class="model">'+output+'</div></div><div class="modelbar">'+choices+controls+btn('back','返回选片','left','返回选片','primary')+'</div></section>'
}
function paint(focus=false){
 syncView()
 const old=$('[data-scroll]');if(old)scrolls[old.dataset.scroll]=[old.scrollLeft,old.scrollTop]
 const rows=matches(),s=shots[id],cmp=page==='model',idx=rows.indexOf(s)
 $('#filters').innerHTML=select('day','拍摄日',['全部日期',...days],day)+select('filter','筛选条件',filters,filter)
 for(const el of document.querySelectorAll('select'))el.disabled=cmp
 const overview=page==='grid'
 document.body.classList.toggle('overviewOpen',overview)
 $('#zoomBar').innerHTML=overview?gridControls():s&&page==='photo'?'<div class="hud">'+btn('out','缩小','minus','', '',zoom<=1)+btn('fit','适应画面','',Math.round(zoom*100)+'%')+btn('in','放大','zoom','','',zoom>=3)+'</div>':''
 $('#tools').innerHTML=btn('grid',overview?'查看单张':'高密度网格',overview?'picture':'grid','<span class="gridLabel">'+(overview?'单张':'网格')+'</span>','shade gridEntry',cmp)+btn('tasks','生成任务','list','<span class="hide">任务</span>'+(jobs.size?' '+jobs.size:''),'shade')+btn('help','操作说明','info')
 $('#work').innerHTML=!s?empty():cmp?models(s):overview?grid(s):({A:VariantA,B:VariantB,C:VariantC})[variant](s,rows)
 const box=$('[data-scroll]');if(box){[box.scrollLeft,box.scrollTop]=scrolls[box.dataset.scroll]||[0,0]
  if(focus||!scrolls[box.dataset.scroll]){
   const current=box.querySelector('.current')
   if(current){
    const a=box.getBoundingClientRect(),b=current.getBoundingClientRect()
    if(b.top<a.top||b.bottom>a.bottom||b.left<a.left||b.right>a.right)current.scrollIntoView({block:'nearest',inline:'nearest'})
   }
  }}
 const info=s?'<strong>'+s.name+'</strong>　'+(idx>=0?(idx+1)+' / '+rows.length:'筛选外')+'　'+(s.stars?s.stars+' 星':'未评分')+(s.fav?' · 已收藏':'')+(page==='photo'?'　'+Math.round(zoom*100)+'%':''):'0 / 0'
 $('#meta').innerHTML='<span>'+info+'</span><span>模拟 · '+(cmp?'预设姿势':'已评分 '+shots.filter(s=>s.stars).length+'/'+shots.length)+'　'+stats[variant][0]+' 次操作 · '+Math.round(stats[variant][1])+' px</span><span>'+(cmp?'白模仅作流程演示':'滑动翻片 · 滚轮放大 · 1–5 打星')+'</span>'
 if(overview){
  $('#meta').innerHTML='<span>'+rows.length+' 张 · '+columnOptions()[density]+' 列　'+(!s?'没有符合条件的照片':idx>=0?'当前第 '+(idx+1)+' 张':'当前照片不在筛选内')+'</span>'+
   '<span>单击选中 · 双击看大图 · 方向键移动 · 1–5 打星 · G 切换视图</span><span>选片原型 · 合成样片</span>'
 }
 $('#switcher').innerHTML=btn('prevMode','上一布局','left')+'<span><small>空间选片原型 · 合成样片</small>'+variant+'　'+modes[variant]+'</span>'+btn('nextMode','下一布局','right')
 applyZoom();if(cmp)drawModels()
}
function applyZoom(){
 const pic=$('.photo>.pic')
 if(pic)pic.style.transform=page==='model'?'none':'translate('+tx+'%,'+ty+'%) scale('+zoom+')'
}
function changeZoom(next){zoom=Math.max(1,Math.min(3,next));if(zoom===1)resetPhoto();clampPan();paint()}
function clampPan(){const r=(zoom-1)*50;tx=Math.max(-r,Math.min(r,tx));ty=Math.max(-r,Math.min(r,ty))}
function syncView(){
 const u=new URL(location.href)
 const inGrid=(page==='model'?reviewOrigin?.page:page)==='grid'
 u.searchParams.set('variant',variant)
 if(inGrid){
  u.searchParams.set('view','grid')
  u.searchParams.set('columns',String(columnOptions()[density]))
 }else{
  u.searchParams.delete('view')
  u.searchParams.delete('columns')
 }
 if(u.href!==location.href)try{history.replaceState(null,'',u)}catch{/* Local file viewer. */}
}
function mode(step){
 variant='ABC'[('ABC'.indexOf(variant)+step+3)%3]
 paint()
}
function edit(k,x){
 const s=shots[id];if(!s||s[k]===x)return
 edits.push({id,k,old:s[k],day,filter,zoom,tx,ty,page});s[k]=x;paint()
}
function undo(){
 const e=edits.pop();if(!e)return
 viewSave();const s=shots[e.id];s[e.k]=e.old
 ;({id,day,filter,zoom,tx,ty,page}=e);paint(true);notify('已撤销 · '+s.name)
}
function setFilter(d,f){viewSave();day=d;filter=f
 const m=matches();if(!m.includes(shots[id]))id=m[0]?.id??-1
 ;[zoom,tx,ty]=views[id]||[1,0,0];paint(true)
}
function modal(html){popup.innerHTML=html;if(!popup.open)popup.showModal()}
function taskList(){
 const keys=[...jobs.keys(),...ready]
 modal('<h2>生成任务 · 模拟</h2>'+keys.map(key=>{
   const [i,p]=key.split('/').map(Number),s=shots[i],busy=jobs.has(key)
   return '<div class="task"><div class="'+picClass(i)+'" style="'+coords(i)+'"></div><span>'+s.name+' · 人物 '+(p+1)+'<small>'+(busy?'正在模拟生成':'白模已就绪')+'</small></span>'+btn((busy?'stop:':'open:')+key,busy?'取消任务':'查看白模','',busy?'取消':'查看','shade')+'</div>'
 }).join('')+'<div class="line">'+btn('close','返回','','返回','primary')+'</div>')
}
function request(){
 const key=shotKey(id,person);if(ready.has(key)||jobs.has(key)||person<0)return
 pendingConfirm=key
 if(consent)return enqueue(key)
 modal('<h2>确认整图分析</h2><p>接收方为「演示计算节点」，当前使用合成图库。此原型不会向外发送照片。</p><p>正式应用会发送整张照片，包括同框其他人。识别和生成白模可能需要再次发送。</p><p>本次使用期间，同一图库和节点只确认一次。更换图库或节点将再次确认。</p><div class="line">'+btn('close','取消','','取消','shade')+btn('confirm','本次允许并生成','','本次允许并生成','primary')+'</div>')
}
function enqueue(key){
 if(key!==shotKey(id,person)||jobs.has(key)||ready.has(key))return
 jobs.set(key,setTimeout(()=>{
  ready.add(key);jobs.delete(key)
  const name=shots[+key.split('/')[0]].name
  notify(name+' · 白模已就绪')
  if(popup.open&&popup.querySelector('.task'))taskList()
  if(page==='model'&&shotKey(id,person)===key)paint()
  else{
   if(id===1&&ready.has('1/0')&&ready.has('1/1')){
    const both=$('[data-act="person:2"]');if(both)both.disabled=false
   }
   const b=$('[data-act="tasks"]');b.innerHTML=icon('list')+'<span class="hide">任务</span>'+(jobs.size?' '+jobs.size:'')
   const t=$('[data-act="shot:'+key.split('/')[0]+'"]');if(t&&!t.querySelector('i'))t.insertAdjacentHTML('beforeend','<i>◇</i>')}
 },4200));paint()
}
function enterModel(p,source=id){
 if(page!=='model')reviewOrigin={id,page,day,filter,zoom,tx,ty}
 id=source;person=p??(id===1?-1:0)
 page='model';modelZoom=1;pitch=yaw=0;solo=false;paint()
}
function handle(action){
 const [k,v]=action.split(':'),n=Number(v)
 if(k!=='shot')lastPick=null
 if(!k.endsWith('Mode')&&!['help','close'].includes(k))stats[variant][0]++
 if(k==='prevMode'||k==='nextMode'){mode(k==='nextMode'?1:-1);return}
 if(k==='help')return modal('<h2>试选同一批样片</h2><p>三种布局共用照片、缩放、星级、收藏与筛选。单张下用底部或键盘左右箭头切换布局。在 100% 大小时可向左右滑动主图，或用 J / K 翻片。滚轮缩放，放大后拖动平移。</p><p>按 G 在网格与单张间切换。顶部选择每行张数，也可用 + / − 调整大小。单击选中，双击或按回车看单张。网格中用方向键移动，按 M 打开白模。</p><p>1–5 打星，0 清分，F 收藏，⌘Z 或 Ctrl+Z 撤销。打完星会停留在当前张。</p><p>打开第二张合照的白模，点选人物并模拟生成。返回后继续选片，用「任务」查看。查看后返回原先选片的位置。白模采用预设姿势，可拖动旋转，并非从照片推理。</p><p>底部按布局累计操作次数和指针移动像素，仅供桌面比较。缩略图上的 ◇ 表示已有白模。刷新后清空本次操作。</p><div class="line">'+btn('close','关闭说明','','开始试选','primary')+'</div>')
 if(k==='close'){popup.close();return}
 if(k==='tasks')return taskList()
 if(k==='confirm'){popup.close();consent=true;enqueue(pendingConfirm);return}
 if(k==='stop'){clearTimeout(jobs.get(v));jobs.delete(v);if(popup.open)taskList();paint();notify('已取消模拟生成');return}
 if(k==='open'){
  popup.close()
  const [x,p]=v.split('/').map(Number)
  return enterModel(p,x)
 }
 if(k==='all')return setFilter(0,0)
 if(k==='grid')return toggleGrid()
 if(k==='density'){density=n;lastPick=null;paint(true);return}
 if(k==='undo')return undo()
 if(k==='shot')return pick(n)
 if(k==='prev'||k==='next')return flip(k==='prev'?-1:1)
 if(k==='star')return edit('stars',n)
 if(k==='heart')return edit('fav',!shots[id].fav)
 if(k==='fit'||k==='in'||k==='out')return changeZoom(k==='fit'?1:zoom+(k==='in'?.5:-.5))
 if(k==='model')return enterModel()
 if(k==='back'){
  ;({id,page,day,filter,zoom,tx,ty}=reviewOrigin)
  reviewOrigin=null;solo=false;paint();return
 }
 if(k==='person')return enterModel(n)
 if(k==='request')return request()
 if(k==='solo'){solo=!solo;paint();return}
 if(k==='mreset'){pitch=yaw=0;modelZoom=1;drawModels()}
 if(k==='min'||k==='mout'){modelZoom=Math.min(2.4,Math.max(.55,modelZoom+(k==='min'?.2:-.2)));drawModels()}
}
document.addEventListener('click',e=>{const b=e.target.closest('[data-act]');if(b&&!b.disabled)handle(b.dataset.act)})
document.addEventListener('change',e=>{if(e.target.matches('select')){stats[variant][0]++;setFilter(+$('#day').value,+$('#filter').value)}})
document.addEventListener('keydown',e=>{
 if(popup.open||e.target.closest('input,textarea,select,[contenteditable]')||e.repeat)return
 let k=e.key.toLowerCase()
 if(page==='grid'&&!e.ctrlKey&&!e.metaKey&&!e.altKey&&k.startsWith('arrow')){
  e.preventDefault();gridStep(k);return
 }
 if(!e.ctrlKey&&!e.metaKey&&!e.altKey&&(k==='arrowleft'||k==='arrowright')){e.preventDefault();mode(k==='arrowleft'?-1:1);return}
 if(page==='model'){if(k==='escape')handle('back');return}
 if((e.ctrlKey||e.metaKey)&&k==='z'){e.preventDefault();handle('undo');return}
 if(e.ctrlKey||e.metaKey||e.altKey)return
 if(k==='g'||(k==='escape'&&(page==='grid'||openedFromGrid))){e.preventDefault();handle('grid');return}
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
window.addEventListener('resize',()=>{if(page==='grid')paint(true)})
let drag,lastPt
document.addEventListener('pointerdown',e=>{
 if(!e.target.closest('canvas,.photo')||e.target.closest('[data-act]')||popup.open)return
 const model=e.target.matches('canvas')
 if(page!=='photo'&&!model)return
 e.target.setPointerCapture(e.pointerId)
 drag={model,x:e.clientX,y:e.clientY,yaw,pitch,tx,ty,id:e.pointerId,w:e.target.clientWidth}
})
document.addEventListener('pointermove',e=>{
 if(lastPt&&e.target.closest('main'))stats[variant][1]+=Math.hypot(e.clientX-lastPt[0],e.clientY-lastPt[1])
 lastPt=[e.clientX,e.clientY]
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
 else if(e.target.closest('.photo')&&page==='photo'){e.preventDefault();changeZoom(zoom-e.deltaY*.003)}
},{passive:false})
