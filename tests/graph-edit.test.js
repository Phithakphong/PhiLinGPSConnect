const fs=require('fs'),vm=require('vm'),assert=require('assert');const src=fs.readFileSync(process.argv[2],'utf8');
const part=(a,b)=>{const i=src.indexOf(a),j=src.indexOf(b,i+1);assert(i>=0&&j>i,a);return src.slice(i,j)};
const ctx={};vm.createContext(ctx);vm.runInContext(part('function surfaceProjector','function drawSurface43'),ctx);
vm.runInContext(`for(const [w,h] of [[900,250],[1440,440],[520,180]])for(const yaw of [-.7,0,2.1])for(const pitch of [.17,.7,1.25]){const pts=Array.from({length:875},(_,i)=>({x:(i%25)/24,y:Math.floor(i/25)/34,z:.1+.8*((i%25)/24)**2}));const p=surfaceProjector(w,h,yaw,pitch,pts);for(const v of pts){const q=p(v.x,v.y,v.z);if(q.x<15||q.x>w-15||q.y<15||q.y>h-15)throw Error('clip')}}`,ctx);
const declarations=`
let mode='current',graphEdit45=true,chosen=new Set([0]),bin={},edits=new Map(),history=[],tables=[{r:2,c:2,ab:[.25,0],bits:8,f:0,name:'test',a:0}];
let graphViewMode='3d',graphPoints=[{i:0,x:20,y:20,depth:0},{i:1,x:40,y:20,depth:0},{i:2,x:20,y:40,depth:0},{i:3,x:40,y:40,depth:0}],graphSurface46=null,graphDrag=null,graphZoom=1,graphSpan=1,graphYaw=0,graphPitch=.7,gestureMode='select';
const $=()=>({value:'0'}),value=(t,b,i)=>i+1,editKey=(t,i)=>i,currentValue=(t,i)=>edits.get(i)?.value??value(t,bin,i),scheduleGraphDraw=()=>{};
const handlers={},graphCanvas={addEventListener:(name,fn)=>handlers[name]=fn,setPointerCapture:()=>{},getBoundingClientRect:()=>({left:0,top:0}),clientHeight:400};
const clampZoom43=(v,a,b)=>Math.min(b,Math.max(a,v)),pinchMetric43=p=>{const [a,b]=[...p.values()];return {d:Math.hypot(a.x-b.x,a.y-b.y)}};
const event=(name,x,y,id=1)=>handlers[name]({clientX:x,clientY:y,pointerId:id,pointerType:'touch',button:0,preventDefault(){}});
const eq=(s,arr)=>[...s].sort().join(',')===arr.join(',');
`;
vm.runInContext(declarations+part('function graphPointFrom',"$('viewMode').onchange=")+`
const face={q:[{x:0,y:0,depth:1},{x:60,y:0,depth:1},{x:60,y:60,depth:1},{x:0,y:60,depth:1}]};
const visible=visibleGraphPoints46([{x:25,y:25,depth:0,i:0},{x:25,y:25,depth:1,i:1},{x:80,y:80,depth:0,i:2}],{faces:[face],w:100,h:100,zoom:1});
if(!eq(visible.map(p=>p.i),[1,2]))throw Error('occlusion');
if(!eq(marqueePoints46(graphPoints,46,46,14,14),[0,1,2,3]))throw Error('reverse selection');
event('pointerdown',10,10);event('pointermove',50,50);if(!eq(chosen,[0,1,2,3])||edits.size||history.length)throw Error('selection modifies map');
event('pointerup',50,50);if(!eq(chosen,[0,1,2,3])||edits.size)throw Error('selection finish');
nudgeGraph45(1);if(edits.size!==4||edits.get(1).value!==2.25||history.length!==1)throw Error('raise');
nudgeGraph45(-1);if(edits.size!==0||history.length!==2)throw Error('lower');
event('pointerdown',20,20);event('pointerup',20,20);if(!eq(chosen,[0]))throw Error('tap');
event('pointerdown',10,10);event('pointermove',50,50);event('pointerdown',70,70,2);event('pointermove',90,90,2);event('pointerup',90,90,2);event('pointerup',50,50);if(!eq(chosen,[0])||edits.size||graphZoom<=1)throw Error('pinch should restore selection');
event('pointerdown',10,10);event('pointermove',50,50);event('pointercancel',50,50);if(!eq(chosen,[0])||edits.size)throw Error('cancel');
mode='reference';nudgeGraph45(1);if(edits.size)throw Error('reference edit');
mode='current';graphEdit45=false;const yaw=graphYaw;event('pointerdown',10,10);event('pointermove',50,50);event('pointerup',50,50);if(graphYaw===yaw||!eq(chosen,[0])||edits.size)throw Error('rotation must not select or edit');
`,ctx);
assert(src.includes("const box=$('graphViewport').getBoundingClientRect()"));assert(src.includes("finishGraphDrag(true)"));assert(src.includes("graphEdit45?1"));assert(!src.includes("$('graphEdit45')"));assert(src.includes("is3d?tr('หมุนกราฟ','Rotate')"));console.log('Viewport fit, single selector, marquee, visible-point picking, group editing, rotation and pinch cancellation checks passed');
