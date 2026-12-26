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

-- Luma 2 recycle requests live outside the import and rating channels.
-- The request remains on disk as the mapping for a later restoration.
local recycle = folder:gsub("Bridge/$","Recycle/")
local function binRows(file,cat)
    local body=Files.readFile(file)
    local header,lines=body:match("^([^\n]+)\n(.+)$")
    if header~=cat:getPath() then return end
    local rows={}
    for line in lines:gmatch("[^\n]+") do
        local receipt,id,rating,size,mtime,path=line:match("^([%x%-]+)\t(%d+)\t([0-5])\t(%d+)\t(%-?%d+)\t(/[^\t\r]+)$")
        assert(path and #receipt==36 and not path:find("/%.luma%-trash/"),"回收记录无效")
        rows[#rows+1]={receipt=receipt..".json",id=tonumber(id),rating=tonumber(rating),
                       size=tonumber(size),mtime=tonumber(mtime),path=path}
    end
    return rows
end

local function catalogActive(cat)
    return not _G.LumaStop and App.activeCatalog():getPath()==cat:getPath()
end

local function sameMaster(photo,e)
    return photo and photo.localIdentifier==e.id and photo:getRawMetadata("isVirtualCopy")==false
        and photo:getRawMetadata("path")==e.path
end

local function removed(e)
    return not Files.exists(e.path) and not Files.exists(recycle.."Restored/"..e.receipt)
        and (Files.exists(recycle..e.receipt) or Files.exists(recycle.."Deleted/"..e.receipt))
end

-- Never trigger Delete. An acknowledged selection is not proof of removal.
local function selectBin(cat,requests)
    local wanted,photos,entries={},{},{}
    for _,request in ipairs(requests) do
        request.skipped=0
        for i,e in ipairs(request.rows) do
            if i%100==0 then Tasks.yield() end
            if not catalogActive(cat) then return end
            local ok,photo=Tasks.pcall(function()
                if not removed(e) then return end
                local p=cat:findPhotoByPath(e.path)
                if sameMaster(p,e) then return p end
            end)
            if ok and photo then
                if not wanted[e.id] then
                    wanted[e.id]=e
                    photos[#photos+1]=photo
                    entries[#entries+1]=e
                end
            else request.skipped=request.skipped+1 end
        end
    end
    local success=true
    if #photos>0 then
        local View=import "LrApplicationView"
        local Selection=import "LrSelection"
        local active=table.remove(photos,1)
        success=Tasks.pcall(function()
            View.switchToModule("library")
            View.gridView()
            local switched=Tasks.pcall(function() cat:setActiveSources(cat.kAllPhotos) end)
            if not switched then cat:setActiveSources({cat.kAllPhotos}) end
            Tasks.yield()
            assert(catalogActive(cat))
            Selection.selectNone()
            cat:setSelectedPhotos(active,photos)
            Tasks.yield()
            assert(catalogActive(cat))
            local sources=cat:getActiveSources()
            assert(#sources==1 and sources[1]==cat.kAllPhotos)
            local selected=cat:getTargetPhotos()
            assert(cat:getTargetPhoto() and #selected==#entries)
            local seen={}
            for _,p in ipairs(selected) do
                local id=p.localIdentifier
                local e=wanted[id]
                assert(e and not seen[id] and sameMaster(p,e) and removed(e))
                seen[id]=true
            end
        end)
        if not catalogActive(cat) then return end
        if not success then Tasks.pcall(Selection.selectNone) end
    end
    local message=success and (#entries>0 and ("已选中 "..#entries.." 张，按 Delete 并选择「移除」，不要从磁盘删除")
        or "本批没有仍需移除的主照片") or "选区核对失败，请清除 LrC 筛选或展开堆叠后重新补同步"
    for _,request in ipairs(requests) do
        write(request.file..".reply",(success and "OK" or "ERROR").."\t"..message.." · 跳过 "..request.skipped)
    end
    if #entries>0 then Tasks.pcall(function() (import "LrDialogs").showBezel(message,12) end) end
end

local function restoreBin(cat,file,rows)
    local failed,firstError=0,nil
    -- Checkpoint only this request's newly-created IDs. On a partial
    -- retry never repeat completed writes or change a user's later edits.
    local journal=file..".progress"
    local done,added={},{}
    if Files.exists(journal) then
        for index,id,state in Files.readFile(journal):gmatch("(%d+) (%d+) (%a+)") do
            if state=="done" then done[tonumber(index)]=true
            else added[tonumber(index)]=tonumber(id) end
        end
    end
    local function checkpoint()
        local lines={}
        for i,id in pairs(added) do
            lines[#lines+1]=i.." "..id.." added"
        end
        for i in pairs(done) do lines[#lines+1]=i.." 0 done" end
        if #lines>0 then write(journal,table.concat(lines,"\n")) end
    end
    local function check(e)
        assert(catalogActive(cat) and Files.exists(file) and Files.exists(recycle.."Restored/"..e.receipt),
               "恢复记录不可用")
        local attrs=Files.fileAttributes(e.path)
        assert(attrs.fileSize==e.size and attrs.fileModificationDate and
            math.abs(attrs.fileModificationDate+978307200-e.mtime)<1,"原位置文件缺失或已替换")
    end
    for first=1,#rows,64 do
        if not catalogActive(cat) then return end
        local last=math.min(first+63,#rows)
        local gate=cat:withWriteAccessDo("Luma · 恢复回收照片",function()
            for i=first,last do
                local e=rows[i]
                local ok,err=Tasks.pcall(function()
                    if done[i] then return end
                    check(e)
                    local existing=cat:findPhotoByPath(e.path)
                    if added[i] then
                        assert(existing and existing.localIdentifier==added[i] and existing:getRawMetadata("isVirtualCopy")==false,
                               "已导入的主照片发生变化")
                        e.added=existing
                    elseif existing then
                        assert(sameMaster(existing,e),"该位置已有其他主照片")
                    else
                        e.added=assert(cat:addPhoto(e.path),"无法导入已恢复的照片")
                    end
                end)
                if not ok then e.err=clean(err) end
            end
        end,{timeout=10})
        if gate=="aborted" or not catalogActive(cat) then return end
        for i=first,last do
            if rows[i].added then added[i]=rows[i].added.localIdentifier end
        end
        checkpoint()
        -- Import can load XMP on commit. Never overwrite a surviving master.
        local stars=cat:withWriteAccessDo("Luma · 恢复原主照片星级",function()
            for i=first,last do
                local e=rows[i]
                if e.added then
                    local ok,err=Tasks.pcall(function()
                        check(e)
                        local p=assert(cat:findPhotoByPath(e.path))
                        assert(p.localIdentifier==e.added.localIdentifier and p:getRawMetadata("isVirtualCopy")==false)
                        if (p:getRawMetadata("rating") or 0)~=e.rating then
                            p:setRawMetadata("rating",e.rating>0 and e.rating or nil)
                        end
                    end)
                    if not ok then e.err=clean(err) end
                end
            end
        end,{timeout=10})
        if stars=="aborted" or not catalogActive(cat) then return end
        for i=first,last do
            local e=rows[i]
            local ok=Tasks.pcall(function()
                if done[i] then return end
                local p=assert(cat:findPhotoByPath(e.path))
                if e.added then
                    assert(p.localIdentifier==e.added.localIdentifier and (p:getRawMetadata("rating") or 0)==e.rating)
                else assert(sameMaster(p,e)) end
            end)
            if not ok or e.err then
                failed=failed+1
                firstError=firstError or e.err or "导入后未能确认原星级"
            else
                added[i]=nil
                done[i]=true
            end
        end
        checkpoint()
        Tasks.yield()
    end
    if catalogActive(cat) then
        local message="LrC 已确认恢复 "..(#rows-failed).."/"..#rows.." 张"
        write(file..".reply",(failed>0 and "ERROR" or "OK").."\t"..message..
              (firstError and (" · 待重试 · "..firstError) or ""))
    end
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
            local picks={}
            for item in Files.files(folder) do
                if item:match("%.ratings$") and not Files.exists(item..".reply") then
                    syncRatings(cat,item)
                elseif folder:match("/Luma2/Bridge/$") and (item:match("%.binpick$") or item:match("%.binrestore$"))
                    and not Files.exists(item..".reply") then
                    local parsed,rows=Tasks.pcall(binRows,item,cat)
                    if not parsed then write(item..".reply","ERROR\t回收请求无法读取，请重新补同步")
                    elseif rows and item:match("%.binpick$") then picks[#picks+1]={file=item,rows=rows}
                    elseif rows then restoreBin(cat,item,rows) end
                elseif item:match("%.job$") then
                    if Files.exists(item..".result") then Files.delete(item) else runJob(cat,item) end
                end
            end
            if #picks>0 and catalogActive(cat) then selectBin(cat,picks) end
        end)
        if not ok then Tasks.pcall(function() write(folder.."error",clean(msg)) end) end
        Tasks.sleep(ok and 1 or 5)
    end
end)
