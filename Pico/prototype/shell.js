// Portable prototype. All state and simulated jobs die with this tab.
const paths={
 grid:'M2 2h6v6H2z M12 2h6v6h-6z M2 12h6v6H2z M12 12h6v6h-6z',
 picture:'M2 3h16v14H2z M3 14l5-6 4 4 2-2 4 4 M13 7h.2',
 film:'M2 3h16v14H2z M2 7h16M2 13h16M7 3v4m6-4v4M7 13v4m6-4v4',
 dates:'M2 3h16v14H2z M8 3v14',inspector:'M2 3h16v14H2z M12 3v14',
 star:'M10 1.6l2.6 5.35 5.9.85-4.25 4.15 1 5.9L10 15.1l-5.25 2.75 1-5.9L1.5 7.8l5.9-.85Z',
 unrate:'M2 2l16 16M8 5l2-3.4 2.6 5.35 5.9.85-4.3 4.2M5 7.3l-3.5.5L6 12l-1 5.8 5-2.7 2.4 1.3',
 heart:'M10 17C7 14 2 11 2 6.8A4.3 4.3 0 0 1 10 5a4.3 4.3 0 0 1 8 1.8C18 11 13 14 10 17Z',
 cube:'M10 1.5a2.1 2.1 0 1 1-.01 4.2A2.1 2.1 0 0 1 10 1.5M4 13V9q0-2 2-2h8q2 0 2 2v4M7 10v8m6-8v8m-3-4v4',
 activity:'M1.5 10h4L8 3l4 14 2.5-7h4',undo:'M8 3 3 8l5 5M4 8h8a5 5 0 0 1 0 10H9',
 left:'M12 4l-6 6 6 6',right:'M8 4l6 6-6 6',zoom:'M3 10h14M10 3v14',minus:'M3 10h14',
 clear:'M4 4l12 12M16 4 4 16',check:'M3 10l5 5 9-10',reset:'M3 5v5h5M3 10a7 7 0 1 1 2 5',
 info:'M10 2a8 8 0 1 1-.01 16A8 8 0 0 1 10 2M8 8a2 2 0 1 1 3 1.8q-1 .5-1 1.7M10 14v.1'
}
function icon(name){
 return '<svg viewBox="0 0 20 20" stroke="currentColor" fill="none" stroke-width="1.65" stroke-linejoin="round" stroke-linecap="round" aria-hidden="true"><path d="'+paths[name]+'"/></svg>'
}
const modelBadge=()=>'<i title="有白模">'+icon('cube')+'</i>'
let film=true,inspect=false,datesOpen=false
let overlay=false,focused=false,opacity=62,hair='short',baseView=false
const legacy=new Set(['2/0'])
function resetLook(){
 renderers.clear()
 overlay=focused=baseView=false;opacity=62;hair='short'
}
function toggle(act,title,glyph,on,text='',disabled=false){
 return btn(act,title,glyph,text,on?'active':'',disabled).replace('<button ','<button aria-pressed="'+on+'" ')
}
function help(){
 modal('<h2>空间选片 · 合成图库</h2><p>G 切换网格，E 单张，方向键或 J / K 翻片，I 照片信息，M 白模。单张滚轮翻片，捏合或 + / − 缩放，拖动平移。按 Esc 逐层返回。</p><p>1–5 打星，0 清分，F 收藏，⌘Z 或 Ctrl+Z 撤销。更改评分或收藏后，当前照片会停留到你手动换片。</p><p>这里使用预设动作和公开示范模型。第二张可模拟多人生成，第三张可模拟旧网格补算。无真实上传，刷新丢弃本次修改。</p><div class="line">'+btn('close','关闭说明','','知道了','primary')+'</div>')
}
function photoPanel(s){
 if(!s)return '<h3>照片信息</h3><p>没有选中的照片</p>'
 return '<h3>照片信息</h3><div class="ref '+picClass(id)+'" style="'+coords(id)+'"></div><h4>'+s.name+'</h4><dl>'+
  [['拍摄日',days[s.day-1]],['Luma 评分',s.stars?s.stars+' 星':'未评分'],['收藏',s.fav?'已收藏':'未收藏'],['拍摄主体',id===1?'2 人':'1 人'],['白模',legacy.has(shotKey(id,0))?'仅原片网格':isReady(id)?'可预览':'待生成']].map(([k,v])=>'<dt>'+k+'</dt><dd>'+v+'</dd>').join('')+'</dl>'+
  btn('model','打开白模对照','cube','照片转白模','shade')
}
function controls(){
 const group=id===1,available=person===2||ready.has(shotKey(id,person))
 const styleable=available&&!legacy.has(shotKey(id,person))
 const neutral=[3,5,7].includes(id)
 return '<h3>三维人体白模</h3><h4>拍摄主体</h4><div>'+shots[id].name+'</div>'+
  (group?'<div class="segments">'+[0,1,2].map(p=>toggle('person:'+p,p===2?'双人同场':'人物 '+(p+1),'',person===p,p===2?'双人同场':'人物 '+(p+1),p===2&&(!ready.has('1/0')||!ready.has('1/1')))).join('')+'</div>':'')+
  (available?'<h4>对照与视角</h4><div class="segments">'+toggle('pair','并排','',!solo&&!overlay,'并排')+toggle('overlay','叠加','',overlay&&!solo,'叠加')+toggle('solo','仅白模','',solo,'仅白模')+'</div>'+
    (overlay&&!solo?'<label>不透明度 <output id="blend">'+opacity+'%</output><input id="alpha" type="range" min="10" max="100" value="'+opacity+'"></label>':'')+
    '<div class="segments">'+toggle('focus','聚焦人物','',focused,'聚焦人物',person===2)+btn('mreset','恢复原片视角','reset','原片视角')+'</div>'+
    (styleable?'<h4>造型</h4>'+toggle('base','切换示范基础体','',baseView,baseView?'恢复示范造型':'查看基础体')+
      (!baseView&&!neutral?'<label>发型<select id="hair">'+Object.entries(PoseModel.hairStyles).map(([key,name])=>'<option value="'+key+'" '+(key===hair?'selected':'')+'>'+name+'</option>').join('')+'</select></label>':''):
      '<h4>仅有原片网格</h4><p>可继续查看。补算成功后开放造型。</p>'+jobButton()) :
    '<p>'+(person===-1?'选择照片中的人物':jobs.has(shotKey(id,person))?'正在模拟生成':'未生成白模')+'</p>')+
  '<small>合成样片 · 预设动作与示范造型</small>'
}
function paintShell(s,rows){
 const cmp=page==='model',grid=page==='grid'
 document.body.classList.toggle('overviewOpen',grid)
 document.body.classList.toggle('comparing',cmp)
 $('#views').innerHTML=cmp?btn('back','返回选片','left','返回选片','shade'):
  toggle('dates','拍摄日目录','dates',datesOpen)+'<div class="segments">'+toggle('showGrid','网格','grid',grid,'<span>网格</span>')+toggle('showPhoto','单张','picture',!grid,'<span>单张</span>')+'</div>'
 $('#filters').innerHTML=cmp?'<strong>'+s.name+'</strong>':select('day','拍摄日',['全部日期',...days],day)+select('filter','星级筛选',filters,filter)+toggle('favFilter','仅收藏','heart',favorites)
 $('#zoomBar').innerHTML=grid?gridControls():!cmp&&s?'<div class="hud">'+btn('out','缩小','minus','','',zoom<=1)+btn('fit','适应画面','',Math.round(zoom*100)+'%')+btn('in','放大','zoom','','',zoom>=3)+'</div>'+(variant==='A'?toggle('film','胶片带','film',film):''):''
 $('#tools').innerHTML=btn('tasks','后台任务','activity','<span id="activity">'+(jobs.size||'')+'</span>')+toggle('inspect',cmp?'白模控制':'照片信息栏','inspector',inspect)+btn('help','操作说明','info')
 const tags=[]
 if(!cmp){
  if(day)tags.push(['noDay',days[day-1]])
  if(filter)tags.push(['noStar',filters[filter]])
  if(favorites)tags.push(['favFilter','仅收藏'])
 }
 $('#chips').innerHTML=tags.map(([k,v])=>btn(k,'移除'+v,'clear',v,'chip')).join('')+(tags.length>1?btn('all','清除筛选','','清除全部'):'')
 $('#dates').hidden=!datesOpen||cmp
 if(!$('#dates').hidden)$('#dates').innerHTML='<h3>拍摄日</h3>'+['全部日期',...days].map((d,i)=>toggle('day:'+i,d,'',day===i,d+'<small>'+shots.filter(s=>(!i||s.day===i)&&filtered(s)).length+'</small>')).join('')
 const panel=$('#inspector'),scroll=panel.scrollTop
 panel.hidden=!inspect
 panel.innerHTML=inspect?btn('inspect','收起面板','clear','','panelClose')+(cmp?controls():photoPanel(s)):''
 panel.scrollTop=scroll
 const index=rows.indexOf(s)
 $('#meta').innerHTML='<span>'+(s?s.name+'　'+(index>=0?(index+1)+' / '+rows.length:'筛选外'):'0 / 0')+'</span><span>'+(cmp?'示范白模':grid?columnOptions()[density]+' 列':s?days[s.day-1]+'　'+(s.stars?s.stars+' 星':'未评分'):'')+'</span><span>合成图库 · 本次试用</span>'
 $('#switcher').innerHTML=btn('prevMode','上一布局','left')+'<span>'+variant+'　'+modes[variant]+'</span>'+btn('nextMode','下一布局','right')
 $('#switcher').hidden=cmp||grid||params.get('compare')!=='1'
}
function jobButton(){
 const key=shotKey(id,person),busy=jobs.has(key),old=legacy.has(key)
 const text=busy?'取消任务':old?'模拟补算骨架':'模拟生成'
 return btn(busy?'stop:'+key:'request',text,busy?'clear':'cube',text,'primary')
}
function models(s){
 const key=shotKey(id,person),both=person===2,available=both||ready.has(key)
 const layer=overlay&&!solo&&available
 const selection=person===-1
 let output
 if(selection)output='<div class="empty">选择拍摄主体<div class="line">'+btn('person:0','左侧人物','','人物 1','shade')+btn('person:1','右侧人物','','人物 2','shade')+'</div></div>'
 else if(available)output=(both?[0,1]:[person]).map(p=>'<canvas data-person="'+p+'" aria-label="旋转白模"></canvas>').join('')
 else output='<div class="empty">'+(jobs.has(key)?'正在模拟生成':'还没有白模')+jobButton()+'</div>'
 const choices=id===1&&!selection&&!inspect?'<div class="line">'+[0,1,2].map(p=>toggle('person:'+p,p===2?'双人同场':'人物 '+(p+1),'',person===p,p===2?'双人同场':'人物 '+(p+1),p===2&&(!ready.has('1/0')||!ready.has('1/1')))).join('')+'</div>':''
 const tools=available?'<div class="toolbar glass">'+btn('mout','缩小白模','minus')+btn('mreset','恢复原片视角','reset')+btn('min','放大白模','zoom')+toggle('overlay','叠加','',layer,'叠加')+toggle('solo','收起照片','picture',solo,solo?'恢复对照':'收起照片')+'</div>':''
 return '<section class="pair"><div class="screen '+(solo?'solo':layer?'overlay':'')+(focused?' focused':'')+'" style="--alpha:'+opacity/100+';--cx:'+(id===1?(person===0?25:76):50)+'%">'+(solo?'':photo(s,true))+'<div class="model">'+output+'</div></div><div class="modelbar">'+choices+tools+(legacy.has(key)&&!inspect?jobButton():'')+'</div></section>'
}
function shellAction(k,n){
 if(k==='showGrid'||k==='showPhoto'){
  if((k==='showGrid')!==(page==='grid'))toggleGrid()
  return true
 }
 if(k==='noDay'||k==='day'||k==='noStar'||k==='favFilter'){
  if(innerWidth<950)datesOpen=false
  setFilter(k==='noDay'?0:k==='day'?n:day,k==='noStar'?0:filter,k==='favFilter'?!favorites:favorites)
  return true
 }
 switch(k){
  case 'inspect': inspect=!inspect;if(innerWidth<950)datesOpen=false;break
  case 'dates': datesOpen=!datesOpen;if(innerWidth<950)inspect=false;break
  case 'film': film=!film;break
  case 'pair': solo=overlay=false;break
  case 'overlay': overlay=solo||!overlay;solo=false;break
  case 'base': baseView=!baseView;renderers.clear();break
  case 'focus': focused=!focused;break
  default:return false
 }
 paint(k==='film'||k==='inspect'||k==='dates')
 return true
}
document.addEventListener('change',e=>{
 if(e.target.id==='hair'){hair=e.target.value;renderers.clear();drawModels()}
 if(e.target.id==='day'||e.target.id==='filter')setFilter(+$('#day').value,+$('#filter').value)
})
document.addEventListener('input',e=>{
 if(e.target.id!=='alpha')return
 opacity=Number(e.target.value)
 $('#blend').textContent=opacity+'%'
 $('.pair .screen').style.setProperty('--alpha',opacity/100)
})
function shellKeys(e,k){
 if(e.ctrlKey||e.metaKey||e.altKey)return page==='model'||k!=='z'
 if(k==='i'){handle('inspect');return true}
 if(page==='model'){if(k==='escape')handle('back');return true}
 if(k==='escape'){
  if(inspect){handle('inspect');return true}
  if(datesOpen){handle('dates');return true}
  if(page==='photo'&&zoom>1){changeZoom(1);return true}
  if(page==='photo')toggleGrid()
  return true
 }
 if(k==='e'&&id>=0){if(page==='grid')toggleGrid();return true}
 if(k==='g'){toggleGrid();return true}
 if(k==='z'&&page==='photo'){changeZoom(zoom===1?2:1);return true}
 if(k.startsWith('arrow')&&id>=0){
  e.preventDefault();flip(k==='arrowleft'||k==='arrowup'?-1:1);return true
 }
 return false
}
let wheelUntil=0
function galleryWheel(e){
 if(e.target.closest('.strip')&&Math.abs(e.deltaY)>Math.abs(e.deltaX)){
  e.preventDefault();$('.strip').scrollLeft+=e.deltaY;return
 }
 if(e.target.closest('.board')&&e.ctrlKey){
  e.preventDefault()
  if(performance.now()>wheelUntil){wheelUntil=performance.now()+220;handle('density:'+Math.max(0,Math.min(3,density+Math.sign(e.deltaY))))}
  return
 }
 if(!e.target.closest('.photo')||page!=='photo')return
 e.preventDefault()
 if(e.ctrlKey){changeZoom(zoom-e.deltaY*.01);return}
 if(zoom>1){tx-=e.deltaX*.1;ty-=e.deltaY*.1;clampPan();applyZoom();return}
 const delta=Math.abs(e.deltaX)>Math.abs(e.deltaY)?e.deltaX:e.deltaY
 if(Math.abs(delta)>1&&performance.now()>wheelUntil){wheelUntil=performance.now()+260;flip(Math.sign(delta))}
}
