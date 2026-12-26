// PROTOTYPE ONLY. Three variants of the local pose.html comparison UI, via ?variant=A/B/C.
// node deploy/expression-prototype.cjs [output directory] [installed Luma 2 Pose directory]
// Assemble privately outside Git. No server, real photos, network or database.
const fs=require('node:fs'), path=require('node:path'), os=require('node:os'), crypto=require('node:crypto');
const output=process.argv[2]||fs.mkdtempSync(path.join(os.tmpdir(),'luma-expression-'));
const bundle=process.argv[3]||path.join(os.homedir(),'Applications/Luma 2.app/Contents/Resources/Pose');
const read=(file)=>fs.readFileSync(file,'utf8');
const local=name=>read(path.join(__dirname,'web','expression-prototype.'+name));
const installed=name=>read(path.join(bundle,name));
const root=fs.realpathSync(path.join(__dirname,'..'));
const dir=fs.realpathSync(output);
if(dir===root||dir.startsWith(root+path.sep))throw Error('请将私有预览保存在仓库外。');
const assets=installed('pose-female.js');
if(crypto.createHash('sha256').update(assets).digest('hex')!=='afc4f619d1abcb149ad633265abad4c9977f3cc24d2f0a4ed1961193539ece00')throw Error('需要兼容的本机 Luma 2 造型包');
const script=installed('pose-model.js');
if(crypto.createHash('sha256').update(script).digest('hex')!=='514e3fa2b850381d5b399223007b1d28a98695ce430542db6f9fc716727f02fb')throw Error('Incompatible pose renderer');
const model=script
 .replace('const art = {points:local','const art = {eyes,links,points:local')
 .replace('const {out,triangles,normals,tones,ridges} = styled;', 'return {styled,pose,art:faceReference(face),gaze:gazeRig(styled,pose,xyz.length/3)};')
 .replace('get editableSAM()', 'rasterize, surfaceNormals, followCamera, get editableSAM()');
if(!model.includes('rasterize, surfaceNormals, followCamera,'))throw Error('请使用支持目光跟随的版本');
const host=installed('pose.html');
const picker=host.match(/<select id="surface-face"[\s\S]*?<\/button>/)[0].replaceAll(' hidden','');
const head=host.slice(0,host.indexOf('<meta http-equiv'));
const page=head+`<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
<title>Luma · 白模表情试用</title><style>${installed('pose.css')}\n${local('css')}</style></head>`+
 local('html').replace('<!--picker-->',picker)+
 [assets,model,local('rig.js'),local('js')].map(s=>'<script>'+s+'\n</script>').join('')+'</body></html>';
const file=path.join(dir,'pose.html');
fs.writeFileSync(file,page,{mode:0o600,flag:'wx'});console.log(file)
