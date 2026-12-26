// The comparison view is detached from gallery and native bridges. All observations are fixtures.
const $=id=>document.getElementById(id),canvas=$('model');
const face=$('surface-face'),hair=$('surface-hair'),gaze=$('surface-gaze');
for(const [k,v] of Object.entries(PoseModel.samFaces))face.add(new Option(v,k));
for(const [k,v] of Object.entries(PoseModel.hairStyles))hair.add(new Option(v,k));
face.value='maid';hair.value='short';
const labels=['眼睛开合','眯眼','笑眼弧度','眉头高低','眉梢高低','嘴角升降','张嘴','嘴宽','圆嘴'];
const index=i=>Math.min(i*2,i+6);
const minimum=i=>[0,3,4,5,7].includes(i)?-100:0;
const zero=()=>Array(15).fill(0);
function expression(entries){const a=zero();for(const [k,v] of Object.entries(entries)){
 const i=+k;a.splice(index(i),i<6?2:1,...(Array.isArray(v)?v:i<6?[v,v]:[v]));
}return a}
const samples=[
 {v:expression({0:[0,-.08],1:.08,2:.1,3:.05,4:[.12,.02],5:[.48,.54],7:.08}),look:[.018,.002],yaw:.07},
 {v:expression({0:[.23,.18],3:[.12,.34],4:[.42,-.14],5:[-.11,.08],6:.21,8:.38}),look:[-.058,.012],yaw:-.48}
];
const presets=[
 ['眨眼',expression({0:[-1,0],2:[.93,.05],4:[.04,.35],5:[.65,.32],7:.24})],
 ['闭眼笑',expression({0:-1,2:1,3:.13,4:.04,5:.79,6:.62,7:.28})],
 ['惊讶',expression({0:.84,3:.6,4:.84,6:.92,7:-.16,8:.79})],
 ['挑眉',expression({3:[.24,-.31],4:[.85,-.25],5:[.6,.07],1:[0,.33]})],
 ['露齿笑',expression({1:.18,2:.26,5:.84,6:.43,7:.21})],
 ['偏嘴',expression({4:[-.23,.4],5:[-.6,.52],7:.05})]
];
const layouts=['A','B','C'],names=['侧栏常用','底部分区','预设优先'];
let layout=new URLSearchParams(location.search).get('variant')||'A';
let sample=0,values=samples[0].v.slice(),source='模拟识别',chosen=-1,side=0,group=0,more=false,pending=null,frame,refine;
const view={zoom:1,yaw:samples[0].yaw,pitch:0,follow:false,look:samples[0].look};
let mesh,sliders=[],dirty=true;
function geometry(){
 mesh=buildFace(face.value,hair.value);dirty=true;render();
}
function render(){
 if(frame)return;
 frame=requestAnimationFrame(()=>{
   frame=0;
   if(dirty){mesh.deform(values);dirty=false}
   const d=Math.min(devicePixelRatio,1.3,1050/Math.max(canvas.clientWidth,canvas.clientHeight));
   draw(d);
   clearTimeout(refine);refine=setTimeout(()=>draw(Math.min(2,1750/Math.max(canvas.clientWidth,canvas.clientHeight))),130);
   $('degrees').textContent=Math.round(view.yaw*180/Math.PI)+'°  ·  '+Math.round(view.pitch*180/Math.PI)+'°';
   document.querySelectorAll('[data-view]').forEach(b=>b.classList.toggle('active',Math.abs(view.yaw-Number(b.dataset.view))<.02&&Math.abs(view.pitch)<.01));
 });
}
function draw(d){
 const w=Math.max(1,Math.round(canvas.clientWidth*d)),h=Math.max(1,Math.round(canvas.clientHeight*d));
 if(w!==canvas.width||h!==canvas.height){canvas.width=w;canvas.height=h}
 mesh.render(canvas,values,view);
}
function state(){
 $('source').textContent=source;
 $('status').textContent=pending?'稍后将整脸替换':view.follow?'正在跟随观察角度':'样片视线 · '+(sample?'侧向':'正向');
 gaze.setAttribute('aria-pressed',view.follow);
 [...$('presets').children].forEach((b,i)=>b.classList.toggle('active',i===chosen));
 $('replay').textContent=pending?'取消等待':'模拟延迟返回';
 $('values').innerHTML='<div><b>动作</b><b>左侧</b><b>右侧</b></div>'+labels.map((label,i)=>{
  const j=index(i);const cell=k=>'<span>'+fmt(values[k])+' <em>('+fmt(samples[sample].v[k])+')</em></span>';
  return '<div><span>'+label+'</span>'+cell(j)+(i<6?cell(j+1):'<span>整体</span>')+'</div>';
 }).join('');
 for(const {row,input,out,bar,i} of sliders){
   const j=index(i),coupled=i<6&&!side;
   const n=coupled?(values[j]+values[j+1])/2:values[j+ +(i<6&&side===2)];
   const percent=v=>100*(v*100-minimum(i))/(100-minimum(i))+'%';
   input.value=Math.round(n*100);
   bar.style.setProperty('--lo',percent(Math.min(0,n)));bar.style.setProperty('--hi',percent(Math.max(0,n)));
   const different=coupled&&values[j]!==values[j+1];
   out.textContent=different?fmt(values[j])+' / '+fmt(values[j+1]):fmt(n);
   input.setAttribute('aria-valuetext',different?'左 '+fmt(values[j])+' 右 '+fmt(values[j+1]):fmt(n));
   out.title=different?'左 / 右，拖动后两侧相同':'当前值';
   const indices=coupled?[j,j+1]:[j+ +(i<6&&side===2)];
   bar.innerHTML=indices.map(k=>'<b style="left:'+percent(samples[sample].v[k])+'"></b>').join('');
   row.classList.toggle('changed',indices.some(k=>values[k]!==samples[sample].v[k]));
 }
}
function fmt(n){return String(Math.round(n*100))}
function apply(v,how,which=-1){source=how;chosen=which;values=v.slice();dirty=true;state();render()}
function addSlider(i){
 const row=document.createElement('div');row.className='line';
 row.innerHTML='<label for="s'+i+'">'+labels[i]+'</label><div class="track"><div class="bed"></div><input id="s'+i+'" type="range" step="1" min="'+minimum(i)+'" max="100"></div><output for="s'+i+'"></output>';
 const input=row.querySelector('input');
 input.oninput=()=>{
  const j=index(i),v=Number(input.value)/100;
  if(i>=6||side!==2)values[j]=v;
  if(i<6&&side!==1)values[j+1]=v;
  source='手动调整';chosen=-1;dirty=true;state();render();
 };
 sliders.push({row,input,out:row.querySelector('output'),bar:row.querySelector('.bed'),i});
 $('sliders').append(row);
}
function controls(){
 sliders=[];$('sliders').replaceChildren();
 const list=layout==='A'?[0,3,4,5,6,8,...(more?[1,2,7]:[])]:[[0,1,2],[3,4],[5,6,7,8]][group];
 list.forEach(addSlider);
 $('more').hidden=layout!=='A';$('more').textContent=more?'收起精调　⌃':'展开精调　⌄';$('more').setAttribute('aria-expanded',more);
 for(const [id,s] of [['groups',group],['sides',side]]){
  [...$(id).children].forEach((b,j)=>{b.classList.toggle('active',s===j);b.setAttribute('aria-pressed',s===j);
    b.onclick=()=>{if(id==='sides')side=j;else group=j;controls()}});
 }
 state();
}
$('more').onclick=()=>{more=!more;controls();if(more)$('more').scrollIntoView({block:'nearest'})};
function gallery(){
 $('presets').replaceChildren();
 presets.forEach(([title,v],i)=>{
   const b=document.createElement('button');b.title=title;
   if(layout==='C'){
    const c=document.createElement('canvas');c.width=186;c.height=170;
    mesh.deform(v);mesh.render(c,v,{yaw:0,pitch:0,zoom:1.37,follow:false,look:[0,0]});b.append(c);
   }
   b.append(document.createTextNode(title));b.onclick=()=>apply(v,'预设 · '+title,i);$('presets').append(b);
 });
 dirty=true;state();render()
}
function VariantA(){document.body.dataset.layout='A'}
function VariantB(){document.body.dataset.layout='B'}
function VariantC(){document.body.dataset.layout='C'}
function switchTo(key){
 const n=Math.max(0,layouts.indexOf(key));layout=layouts[n];
 const u=new URL(location.href);u.searchParams.set('variant',layout);
 if(location.href!==u.href)try{history.replaceState(null,'',u)}catch{location.hash='variant='+layout}
 $('variant').textContent=layout+'  ·  '+names[n];
 [VariantA,VariantB,VariantC][n]();controls();gallery();$('inspector').scrollTop=0;
}
$('prev').onclick=()=>switchTo(layouts[(layouts.indexOf(layout)+2)%3]);
$('next').onclick=()=>switchTo(layouts[(layouts.indexOf(layout)+1)%3]);
document.addEventListener('keydown',e=>{
 if(e.target.matches('input,select,textarea,[contenteditable]')||document.querySelector('dialog[open]'))return;
 if(['ArrowLeft','ArrowRight'].includes(e.key)){e.preventDefault();$(e.key==='ArrowLeft'?'prev':'next').click()}
});
$('show').onclick=()=>$('info').showModal();
$('save').onclick=()=>{$('name').value='表情 '+(presets.length-5);$('saveBox').showModal();$('name').select()};
$('cancel').onclick=()=>$('saveBox').close();
$('saveBox').querySelector('form').onsubmit=e=>{
 const name=$('name').value.trim();if(!name){e.preventDefault();return}
 presets.push([name,values.slice()]);chosen=presets.length-1;source='已另存 · '+name;gallery();
 $('presets').lastChild.scrollIntoView({block:'nearest'});
};
$('sample').onchange=e=>{
 clearTimeout(pending);pending=null;sample=Number(e.target.value);
 const s=samples[sample];view.look=s.look;view.yaw=s.yaw;view.pitch=0;apply(s.v,'模拟识别')
};
$('replay').onclick=()=>{
 if(pending){clearTimeout(pending);pending=null;state();return}
 pending=setTimeout(()=>{pending=null;apply(samples[sample].v,'模拟识别')},4000);state()
};
$('neutral').onclick=()=>apply(zero(),'中性表情');
$('original').onclick=()=>{clearTimeout(pending);pending=null;apply(samples[sample].v,'模拟识别')};
gaze.onclick=()=>{view.follow=!view.follow;state();render()};
face.onchange=hair.onchange=()=>{geometry();if(layout==='C')gallery()};
const reset=()=>{Object.assign(view,{pitch:0,yaw:samples[sample].yaw,zoom:1});render()};
canvas.ondblclick=$('home').onclick=reset;
document.querySelectorAll('[data-view]').forEach(b=>b.onclick=()=>{view.yaw=Number(b.dataset.view);view.pitch=0;render()});
function zoom(d){view.zoom=clamp(view.zoom*d,.32,2.15);render()}
document.querySelectorAll('[data-zoom]').forEach(b=>b.onclick=()=>zoom(+b.dataset.zoom));
canvas.onwheel=e=>{e.preventDefault();zoom(Math.exp(-e.deltaY*.0018))};
const touches=new Map(),dist=()=>{const [a,b]=[...touches.values()];return Math.hypot(a.clientX-b.clientX,a.clientY-b.clientY)};
canvas.onpointerdown=e=>{canvas.setPointerCapture(e.pointerId);touches.set(e.pointerId,e)};
canvas.onpointermove=e=>{
 const from=touches.get(e.pointerId);if(!from)return;
 const d=touches.size>1?dist():0;touches.set(e.pointerId,e);
 if(d){zoom(dist()/d);return}
 view.yaw+=(e.clientX-from.clientX)*.008;view.pitch=clamp(view.pitch+(e.clientY-from.clientY)*.008,-1.1,1.1);render()
};
canvas.onpointerup=canvas.onlostpointercapture=canvas.onpointercancel=e=>touches.delete(e.pointerId);
geometry();switchTo(location.hash.startsWith('#variant=')?location.hash.slice(-1):layout);
new ResizeObserver(render).observe(canvas);
