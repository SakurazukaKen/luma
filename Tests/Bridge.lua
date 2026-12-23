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
local cat, sdk = dofile("Tests/BridgeSDK.lua")("/test.lrcat", photos, function() return photo(nil) end, "/test", {
    files=function() local done=false; return function() if not done then done=true; return job end end end,
    readFile=function(path) return files[path] end,
    exists=function(path) if files[path] or path:match("^/photos/") then return "file" end end,
    createAllDirectories=function() end,
    delete=function(path) files[path]=nil end,
    move=function(src,dst) files[dst]=files[src]; files[src]=nil; return true end
}, function() return 10 end)
io.open=function(path)
    return {write=function(_,text) files[path]=text; return true end,close=function() end}
end
dofile("Lightroom/LumaBridge.lrplugin/Init.lua")
assert(files[job..".result"]=="OK\t"..base.."new.ARW\nOK\t"..base.."old.JPG\nOK\t"..base.."rated.JPG\n")
assert(not photos[base.."new.JPG"] and photos[base.."new.ARW"]:getRawMetadata()==nil)
assert(photos[base.."old.JPG"]:getRawMetadata()==4 and photos[base.."rated.JPG"]:getRawMetadata()==5)
print("PASS · unrated pair, existing catalog rating, rated import")

-- A rating-only request is pinned to a catalog and the exact master.
local path=base.."old.JPG"
local request="/test.ratings"
local function sync(target, expected, wanted, id)
    files[request..".reply"]=nil
    files[request]=target.."\n"..(40).."\n"..id.."\t"..expected.."\t"..wanted.."\t"..path.."\n"
    job=request
    dofile("Lightroom/LumaBridge.lrplugin/Init.lua")
    return files[request..".reply"]
end
local master=photos[path]
master.localIdentifier=11
local rating=4
local virtual=false
master.getRawMetadata=function(_,key)
    if key=="isVirtualCopy" then return virtual end
    assert(key=="rating")
    return rating
end
master.setRawMetadata=function(_,key,value)
    assert(key=="rating" and rating and not virtual and value==nil)
    rating=value
end
assert(not sync("/different.lrcat",4,0,11) and rating==4)
assert(sync("/test.lrcat",4,0,11)=="11\t0\n" and rating==nil)
assert(sync("/test.lrcat",4,0,11)=="11\t0\n" and rating==nil)
print("PASS · explicit clear, readback, replay and catalog guard")
rating=2
assert(sync("/test.lrcat",4,0,11)=="11\t2\n" and rating==2)
virtual=true
assert(sync("/test.lrcat",2,0,11)=="11\t-\n" and rating==2)
virtual=false
assert(sync("/test.lrcat",2,0,12)=="12\t-\n" and rating==2)
cat.withWriteAccessDo=function(_,_,fn) rating=5; fn(); return "executed" end
assert(sync("/test.lrcat",2,0,11)=="11\t5\n" and rating==5)
photos[path]=nil
assert(sync("/test.lrcat",5,0,11)=="11\t-\n" and photos[path]==nil)
print("PASS · guarded write, changed rating, virtual copy, wrong ID and missing master")
photos[path]=master
cat.withWriteAccessDo=function(_,_,fn) fn(); return "executed" end
master.setRawMetadata=function(_,key,value)
    assert(key=="rating" and value==3 and rating==5)
    rating=value
end
sdk.LrDate.currentTime=function() return 50 end
assert(not sync("/test.lrcat",5,3,11) and rating==5)
sdk.LrDate.currentTime=function() return 10 end
assert(sync("/test.lrcat",5,3,11)=="11\t3\n" and rating==3)
assert(sync("/test.lrcat",5,3,11)=="11\t3\n" and rating==3)
assert(sync("/test.lrcat",3,"-",11)=="11\t3\n" and rating==3)
master.setRawMetadata=function() end
assert(sync("/test.lrcat",3,0,11)=="11\t-\n" and rating==3)
print("PASS · expiration, positive write, read-only probe and failed readback")

-- A mode change can withdraw a request after enumeration or while the SDK
-- is waiting for write access. The next request still needs its own readback.
master.setRawMetadata=function(_,_,value) rating=value end
cat.withWriteAccessDo=function(_,_,fn) files[request]=nil; fn(); return "executed" end
assert(not sync("/test.lrcat",3,0,11) and rating==3)
cat.withWriteAccessDo=function(_,_,fn) fn(); return "executed" end
sdk.LrFileUtils.files=function()
    local rows, i = {"/cancelled.ratings", request}, 0
    return function() i=i+1; return rows[i] end
end
assert(sync("/test.lrcat",3,"-",11)=="11\t3\n" and rating==3)
print("PASS · withdrawn request leaves next readback available")

-- The existing read-only channel can confirm an exact master but cannot
-- rebind it to a proposed archive path. Keep both catalog entries intact.
local original=path
local proposed="/photos/2026/2026-01-02/old.JPG"
path=proposed
assert(sync("/test.lrcat",3,"-",11)=="11\t-\n" and not photos[proposed])
local occupied=photo(1)
occupied.localIdentifier=14
photos[proposed]=occupied
assert(sync("/test.lrcat",3,"-",11)=="11\t-\n" and photos[proposed]==occupied)
path=original
assert(sync("/test.lrcat",3,"-",11)=="11\t3\n" and photos[path]==master and rating==3)
print("PASS · proposed empty and occupied paths fail readback, original master unchanged")
