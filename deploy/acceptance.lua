-- Appended to a private test copy of the bridge, outside the installed plug-ins.
local App, Tasks, Files = import "LrApplication", import "LrTasks", import "LrFileUtils"
local Date = import "LrDate"
local request = root.."/command"
local response = request..".reply"
local target = root.."/test/test.lrcat"
local masterPath = root.."/Mac/2026/2026-01-05/A.JPG"

local ready = false
local masterID, copyID
local box = root.."/Library/Application Support/"..edition.."/Bridge/"
local stop = edition.."Stop"

local function execute(action, expires)
    local cat = App.activeCatalog()
    if action=="ready" and not ready and cat:getPath()==canonical.."/test/test.lrcat" then
        target = cat:getPath()
    end
    local function check()
        assert(cat:getPath()==target and App.activeCatalog():getPath()==target, "wrong catalog")
        assert(Date.currentTime()<expires and Files.exists(request), "expired")
    end
    check()
    local function inspect(addedMaster, addedCopy)
        check()
        local master, copy
        for _, photo in ipairs(cat:getAllPhotos()) do
            local path = photo:getRawMetadata("path")
            assert(path==masterPath or path==canonical.."/Mac/2026/2026-01-05/A.JPG", "unexpected photo")
            if photo:getRawMetadata("isVirtualCopy") then
                assert(not copy, "extra virtual copy")
                copy = photo
            else
                assert(not master, "extra master")
                master = photo
            end
        end
        if addedMaster then masterID = assert(master).localIdentifier end
        if addedCopy then copyID = assert(copy).localIdentifier end
        assert((master and master.localIdentifier)==masterID, "changed master")
        assert((copy and copy.localIdentifier)==copyID, "changed virtual copy")
        if copy then assert(master and copy:getRawMetadata("masterPhoto").localIdentifier==masterID) end
        check()
        return master, copy
    end
    if action=="ready" then
        assert(not ready and #cat:getAllPhotos()==0, "expected empty catalog")
        ready = true
        return App.versionString().."\t"..target
    end
    assert(ready, "not ready")
    local master, copy = inspect()
    if action=="virtual" then
        assert(master and not copy)
        cat:setActiveSources({cat.kAllPhotos})
        cat:setSelectedPhotos(master, {})
        local selection = cat:getTargetPhotos()
        assert(#selection==1 and selection[1].localIdentifier==master.localIdentifier)
        check()
        assert(#cat:createVirtualCopies("Luma 隔离评分测试")==1)
    end
    if action=="virtual" or action=="clear" then
        local status = cat:withWriteAccessDo("Luma 隔离评分测试",function()
            local original, virtual = inspect(false, action=="virtual")
            assert(original and virtual)
            if action=="virtual" then virtual:setRawMetadata("rating",5)
            else original:setRawMetadata("rating",nil) end
        end,{timeout=3})
        assert(status~="aborted")
        master, copy = inspect()
    end
    if action=="read" or action=="done" or action=="clear" or action=="virtual" then
        local function rating(photo) return photo and (photo:getRawMetadata("rating") or 0) or "-" end
        return master.localIdentifier.." "..rating(master).." "..rating(copy)
    end
    assert(action=="poll")
    -- Validate the whole request before handing the same bytes to Init.lua.
    local item, body
    for file in Files.files(box) do
        if file:match("%.job$") or (file:match("%.ratings$") and not Files.exists(file..".reply")) then
            assert(not item, "extra request")
            item, body = file, Files.readFile(file)
            if item:match("%.job$") then
                local stars = master and "0" or "3"
                assert(body==target.."\n"..stars.."\t"..masterPath.."\t\n", "unexpected import")
            else
                local catalog, id, path = body:match("^([^\n]+)\n%d+\n(%d+)\t[0-5]\t[0-5%-]\t([^\n]+)\n$")
                assert(catalog==target and path==masterPath and master and
                    tonumber(id)==master.localIdentifier, "unexpected rating")
            end
        end
    end
    assert(item, "missing request")
    local flags = {}
    local sdk = {
        LrPathUtils = {getStandardFilePath=function(key) assert(key=="home"); return root end},
        LrTasks = {pcall=Tasks.pcall, yield=Tasks.yield, startAsyncTask=function(fn) fn() end,
                   sleep=function() flags[stop]=true end},
        LrFileUtils = setmetatable({
            files=function(folder)
                assert(folder==box)
                local once = item
                return function() local file=once; once=nil; return file end
            end,
            readFile=function(file) assert(file==item); return body end
        }, {__index=Files})
    }
    inspect()
    bridge(function(name) return sdk[name] or import(name) end, flags)
    assert(not Files.exists(box.."error"), "bridge error")
    inspect(not master)
    return "processed"
end

_G[stop] = false
Tasks.startAsyncTask(function()
    local deadline = Date.currentTime()+1200
    while not _G[stop] and Date.currentTime()<deadline do
        if Files.exists(request) and not Files.exists(response) then
            local body = Files.readFile(request)
            local nonce, expires, action = body:match("^(%x+) (%d+) (.+)$")
            local ok, value = Tasks.pcall(function() return execute(action,tonumber(expires)) end)
            local out = assert(io.open(response..".part","wb"))
            out:write(nonce.." "..(ok and "OK " or "ERROR ")..tostring(value))
            out:close()
            assert(Files.move(response..".part", response))
            if not ok or action=="done" then return end
        end
        Tasks.sleep(.05)
    end
end)
