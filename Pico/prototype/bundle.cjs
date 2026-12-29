// Optional offline preview. Pass a Luma source checkout to use its current renderer.
const fs=require("node:fs"), path=require("node:path")
const [output,source]=process.argv.slice(2)
if(!output)throw Error('Expected output HTML path')
const read=name=>fs.readFileSync(path.resolve(__dirname,name),'utf8')
const css=read('style.css').replace(/(?:samples|sequence)\.png/g,name=>'data:image/png;base64,'+fs.readFileSync(path.join(__dirname,name)).toString('base64'))
const html=read('index.html').replace(/<link rel="stylesheet".*?>/,()=>'<style>'+css+'</style>')
 .replace(/<script src="([^"]+)"><\/script>/g,(_,name)=>{
  const file=source&&name==='../../deploy/web/pose-model.js'?path.resolve(source,'deploy/web/pose-model.js'):name
  return '<script>'+read(file).replaceAll('</script','<\\/script')+'</script>'
 })
fs.writeFileSync(output,html.replace('</title>','</title><link rel="icon" href="data:,">'))
