-- Run with Lua 5.1 from the repository root. No catalog or filesystem writes.
local base = "/photos/2026/2026-01-01/"
local job = "/test.job"
local body = "/test.lrcat\n0\t"..base.."new.ARW\t"..base.."new.JPG\n0\t"..base.."old.JPG\t\n5\t"..base.."rated.JPG\t\n"
local files = {[job]=body}
local photos = {}
local function photo(rating)
    return {
        getRawMetadata=function() return rating end,
        setRawMetadata=function(_,key,value)
            assert(key=="rating" and value==5)
            rating=value
        end
    }
end
photos[base.."old.JPG"]=photo(4)
local cat = {
    getPath=function() return "/test.lrcat" end,
    withWriteAccessDo=function(_,_,fn) fn(); return "executed" end,
    findPhotoByPath=function(_,path) return photos[path] end,
    addPhoto=function(_,path) photos[path]=photo(nil); return photos[path] end
}
local sdk = {
    LrApplication={activeCatalog=function() return cat end},
    LrTasks={pcall=pcall, startAsyncTask=function(fn) fn() end, yield=function() end,
        sleep=function() _G.LumaStop=true end},
    LrPathUtils={getStandardFilePath=function() return "/test" end},
    LrFileUtils={
        files=function() local done=false; return function() if not done then done=true; return job end end end,
        readFile=function(path) return files[path] end,
        exists=function(path) if files[path] or path:match("^/photos/") then return "file" end end,
        createAllDirectories=function() end,
        delete=function(path) files[path]=nil end,
        move=function(src,dst) files[dst]=files[src]; files[src]=nil; return true end
    }
}
function import(name) return assert(sdk[name]) end
io.open=function(path)
    return {write=function(_,text) files[path]=text; return true end,close=function() end}
end
dofile("Lightroom/LumaBridge.lrplugin/Init.lua")
assert(files[job..".result"]=="OK\t"..base.."new.ARW\nOK\t"..base.."old.JPG\nOK\t"..base.."rated.JPG\n")
assert(not photos[base.."new.JPG"] and photos[base.."new.ARW"]:getRawMetadata()==nil)
assert(photos[base.."old.JPG"]:getRawMetadata()==4 and photos[base.."rated.JPG"]:getRawMetadata()==5)
print("PASS · unrated pair, existing catalog rating, rated import")
