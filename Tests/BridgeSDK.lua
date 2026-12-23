-- Run one iteration of the real plug-in per dofile. The standalone test uses
-- in-memory files. The three-client test also exposes the catalog to Swift.
return function(path, photos, addPhoto, home, files, clock)
    local cat = {
        getPath=function() return path end,
        withWriteAccessDo=function(_,_,fn) fn(); return "executed" end,
        findPhotoByPath=function(_,p) return photos[p] end,
        addPhoto=function(_,p) photos[p]=addPhoto(p); return photos[p] end
    }
    local sdk = {
        LrDate={currentTime=clock},
        LrApplication={activeCatalog=function() return cat end},
        LrTasks={pcall=pcall, startAsyncTask=function(fn) fn() end, yield=function() end,
            sleep=function() _G.LumaStop=true end},
        LrPathUtils={getStandardFilePath=function() return home end},
        LrFileUtils=files
    }
    function import(name) return assert(sdk[name]) end
    return cat, sdk
end
