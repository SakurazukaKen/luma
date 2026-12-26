-- Run with the exported Luma2Bridge.lrplugin/Init.lua as argv[1].
-- No user preferences, files, catalog writes or synthetic Delete key presses.
local source=assert(arg[1])
local folder="/test/Library/Application Support/Luma2/"
local box=folder.."Bridge/"
local path="/Photos/非日期/"
local files,photos,selected={}, {}, {}
local count,imports,invalid=0,0,false
local list={}
local function master(id,p,stars)
    local photo={localIdentifier=id,path=p,rating=stars,isVirtualCopy=false}
    function photo:getRawMetadata(key) return self[key] end
    function photo:setRawMetadata(key,value) assert(key=="rating"); self.rating=value end
    photos[p]=photo
    return photo
end
local cat,sdk=dofile("Tests/BridgeSDK.lua")("/test.lrcat",photos,function(p)
    imports=imports+1
    return master(200+imports,p,0)
end,"/test",{
    files=function()
        local i=0
        return function() i=i+1; return list[i] end
    end,
    exists=function(p) if files[p] then return "file" end end,
    fileAttributes=function(p) return files[p] and {fileSize=42,fileModificationDate=100} or {} end,
    readFile=function(p) return files[p] end,
    createAllDirectories=function() end,
    delete=function(p) assert(p:match("^/test/")); files[p]=nil end,
    move=function(a,b) files[b]=files[a]; files[a]=nil; return true end
},function() return 10 end)
io.open=function(p) return {write=function(_,v) files[p]=v; return true end,close=function() end} end
sdk.LrTasks.sleep=function() _G.Luma2Stop=true end
cat.kAllPhotos="All"
function cat:setActiveSources(which) assert(which==self.kAllPhotos) end
function cat:getActiveSources() return {self.kAllPhotos} end
function cat:getTargetPhoto() return selected[1] end
function cat:getTargetPhotos() return selected end
function cat:setSelectedPhotos(first,others)
    count=count+1
    selected={first}
    for _,p in ipairs(others) do selected[#selected+1]=p end
    if invalid then selected[#selected+1]=photos[path.."C.JPG"] end
end
sdk.LrApplicationView={switchToModule=function(m) assert(m=="library") end, gridView=function() end}
sdk.LrSelection={selectNone=function() selected={} end}
sdk.LrDialogs={showBezel=function() end}
local function run()
    dofile(source)
    assert(not files[box.."error"],files[box.."error"])
end
local function request(name,body,target)
    local job=box..name
    files[job]=(target or "/test.lrcat").."\n"..body
    list[#list+1]=job
    return job..".reply"
end
local function row(i,p,rating)
    return string.rep("A",36).."\t"..i.."\t"..rating.."\t42\t978307300\t"..path..p.."\n"
end
local receipt=folder.."Recycle/"..string.rep("A",36)..".json"
local restored=folder.."Recycle/Restored/"..string.rep("A",36)..".json"
files[receipt]=true
local a=master(11,path.."A.ARW",4)
local b=master(12,path.."B.JPG",2)
local c=master(13,path.."C.JPG",3)
local v=master(14,path.."V.JPG",2)
v.isVirtualCopy=true
files[c.path]=true
local good=row(11,"A.ARW",4)..row(12,"B.JPG",2)
local reply=request("one.binpick",good..row(13,"C.JPG",3)..row(14,"V.JPG",2)..row(15,"X.JPG",0))
local other=request("other.binpick",good,"/other.lrcat")
run()
assert(count==1 and #selected==2 and selected[1]==a and selected[2]==b)
assert(files[reply]:match("^OK") and not files[other] and photos[a.path]==a)
run()
assert(count==1)
print("PASS · 一批选中一次，不修改主照片或虚拟副本，跳过其他目录和同名占位")
invalid=true
local bad=request("bad.binpick",good)
run()
assert(files[bad]:match("^ERROR") and #selected==0)
invalid=false
print("PASS · 选区含意外照片时取消，不提示确认移除")
files[receipt]=nil
files[restored]=true
files[a.path]=true
files[b.path]=true
photos[a.path]=nil
b.rating=5
local stale=request("stale.binpick",good)
local back=request("back.binrestore",good)
run()
assert(files[stale]:match("^OK") and count==2)
assert(files[back]:match("^OK") and imports==1 and photos[a.path].rating==4 and b.rating==5)
run()
assert(imports==1)
print("PASS · 延迟移除不会选中已恢复照片，自动导入原路径并恢复星级，已有主照片原样保留")
local wrong=request("wrong.binrestore",row(88,"B.JPG",1)..row(89,"gone.JPG",2))
run()
assert(files[wrong]:match("^ERROR") and b.rating==5 and imports==1)
print("PASS · 不覆盖其他主照片，不导入缺失文件")
files[path.."D.JPG"]=true
local partial=request("partial.binrestore",row(91,"D.JPG",3)..row(92,"E.JPG",2))
run()
assert(files[partial]:match("^ERROR") and photos[path.."D.JPG"].rating==3)
photos[path.."D.JPG"].rating=5
files[path.."E.JPG"]=true
files[partial]=nil
run()
assert(files[partial]:match("^OK") and imports==3 and photos[path.."D.JPG"].rating==5 and photos[path.."E.JPG"].rating==2)
print("PASS · 部分恢复重试只补未完成照片，保留首次成功后用户改动的星级")
