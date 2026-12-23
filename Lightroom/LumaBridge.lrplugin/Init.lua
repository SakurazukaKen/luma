local App = import "LrApplication"
local Tasks = import "LrTasks"
local Paths = import "LrPathUtils"
local Date = import "LrDate"
local Files = import "LrFileUtils"
local folder = Paths.getStandardFilePath("home") .. "/Library/Application Support/Luma/Bridge/"
_G.LumaStop = false

local function write(path, text)
    local tmp = path .. ".part"
    local f = assert(io.open(tmp, "wb"))
    assert(f:write(text))
    f:close()
    if Files.exists(path) then Files.delete(path) end
    assert(Files.move(tmp, path))
end

local function clean(message)
    return (tostring(message):gsub("[\r\n\t]", " "))
end

local function runJob(cat, file)
    local body = Files.readFile(file)
    local target = body:match("^([^\n]+)\n")
    if target ~= cat:getPath() then return end
    local entries = {}
    for line in body:gmatch("[^\n]+") do
        if line ~= target then
            local rating, path, pair = line:match("^([0-5])\t(/[^\t]+)\t([^\t]*)$")
            assert(path and path:match("/%d%d%d%d/%d%d%d%d%-%d%d%-%d%d/[^/]+$"), "无效导入路径")
            entries[#entries+1] = {rating=tonumber(rating),path=path,pair=pair}
        end
    end
    assert(#entries > 0,"导入列表为空")
    local results = {}
    for first=1,#entries,16 do
        if _G.LumaStop or App.activeCatalog():getPath() ~= target then return end
        local last = math.min(first+15,#entries)
        -- Commit the add before setting ratings. Some LrC versions load XMP during the first transaction.
        local gate = cat:withWriteAccessDo("Luma · 添加原片",function()
            for i=first,last do
                local e=entries[i]
                local ok,msg=Tasks.pcall(function()
                    assert(Files.exists(e.path)=="file","本机原片不存在")
                    if e.pair~="" then
                        assert(Files.exists(e.pair)=="file","缺少配套 JPEG")
                        assert(not cat:findPhotoByPath(e.pair),"JPEG 已作为独立照片存在，未改动")
                    end
                    e.photo=cat:findPhotoByPath(e.path) or cat:addPhoto(e.path)
                    assert(e.photo,"无法添加照片")
                end)
                if not ok then e.err=clean(msg) end
            end
        end,{timeout=10})
        if gate=="aborted" then return end
        local ratings=cat:withWriteAccessDo("Luma · 同步星级",function()
            for i=first,last do
                local e=entries[i]
                -- Zero means import only. Preserve any rating from XMP or an existing catalog entry.
                if not e.err and e.photo and e.rating > 0 then
                    local ok,msg=Tasks.pcall(function()
                        if e.photo:getRawMetadata("rating")~=e.rating then
                            e.photo:setRawMetadata("rating",e.rating)
                        end
                    end)
                    if not ok then e.err=clean(msg) end
                end
            end
        end,{timeout=10})
        if ratings=="aborted" then return end
        for i=first,last do
            local e=entries[i]
            if not e.err then
                local ok,msg=Tasks.pcall(function()
                    local photo=assert(cat:findPhotoByPath(e.path),"导入后未找到照片")
                    if e.rating > 0 then assert(photo:getRawMetadata("rating")==e.rating,"星级未同步") end
                    if e.pair~="" then assert(not cat:findPhotoByPath(e.pair),"JPEG 已单独列出") end
                end)
                if not ok then e.err=clean(msg) end
            end
            results[i]=(e.err and ("ERROR\t"..e.err) or "OK").."\t"..e.path
        end
        Tasks.yield()
    end
    write(file..".result",table.concat(results,"\n").."\n")
    Files.delete(file)
end

-- One short-lived request. Unacknowledged edits stay in Luma's journal.
local function syncRatings(cat,file)
    -- Luma can withdraw a request between directory enumeration and this read.
    local ok,body=Tasks.pcall(function() return Files.readFile(file) end)
    if not Files.exists(file) then return end
    assert(ok and body, "无法读取评分请求")
    local target,expires,rows=body:match("^([^\n]+)\n(%d+)\n(.+)$")
    if not target or target~=cat:getPath() then return end
    local function valid()
        return not _G.LumaStop and Date.currentTime()<tonumber(expires) and
            Files.exists(file) and App.activeCatalog():getPath()==target
    end
    local replies={}
    for row in rows:gmatch("[^\n]+") do
        if not valid() then return end
        local id,expected,wanted,path=row:match("^(%d+)\t([0-5])\t([0-5%-])\t(/[^\t\r]+)$")
        assert(path,"无效评分请求")
        local function master()
            local photo=assert(cat:findPhotoByPath(path))
            assert(photo.localIdentifier==tonumber(id) and photo:getRawMetadata("isVirtualCopy")==false)
            return photo
        end
        local function rating(photo) return photo:getRawMetadata("rating") or 0 end
        local ok,value=Tasks.pcall(function()
            local before=rating(master())
            local desired=tonumber(wanted)
            if desired and desired~=before and before==tonumber(expected) then
                local written=false
                local status=cat:withWriteAccessDo("Luma · 更新主照片评分",function()
                    local photo=master()
                    if valid() and rating(photo)==before then
                        photo:setRawMetadata("rating",desired>0 and desired or nil)
                        written=true
                    end
                end,{timeout=3})
                assert(status~="aborted")
                local after=rating(master())
                assert(not written or after==desired)
                return after
            end
            return before
        end)
        replies[#replies+1]=id.."\t"..(ok and tostring(value) or "-")
        Tasks.yield()
    end
    if valid() then write(file..".reply",table.concat(replies,"\n").."\n") end
end

Tasks.startAsyncTask(function()
    Files.createAllDirectories(folder)
    local seen=""
    while not _G.LumaStop do
        local ok,msg=Tasks.pcall(function()
            local cat=App.activeCatalog()
            if not cat then return end
            local path=cat:getPath()
            if path~=seen or Files.exists(folder.."ping") then
                write(folder.."active",path)
                seen=path
                if Files.exists(folder.."ping") then Files.delete(folder.."ping") end
            end
            for item in Files.files(folder) do
                if item:match("%.ratings$") and not Files.exists(item..".reply") then
                    syncRatings(cat,item)
                elseif item:match("%.job$") then
                    if Files.exists(item..".result") then Files.delete(item) else runJob(cat,item) end
                end
            end
        end)
        if not ok then Tasks.pcall(function() write(folder.."error",clean(msg)) end) end
        Tasks.sleep(ok and 1 or 5)
    end
end)
