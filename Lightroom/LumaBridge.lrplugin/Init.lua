local App = import "LrApplication"
local Tasks = import "LrTasks"
local Paths = import "LrPathUtils"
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
                if item:match("%.job$") then
                    if Files.exists(item..".result") then Files.delete(item) else runJob(cat,item) end
                end
            end
        end)
        if not ok then Tasks.pcall(function() write(folder.."error",clean(msg)) end) end
        Tasks.sleep(ok and 1 or 5)
    end
end)
