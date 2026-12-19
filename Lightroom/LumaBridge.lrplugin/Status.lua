local app = import "LrApplication"
local dialogs = import "LrDialogs"
local path = app.activeCatalog():getPath()
dialogs.message("Luma · 选片导入", "当前目录：" .. path .. "\n拷贝完成后会自动添加到匹配的目录。仅导入每组主文件并同步星级。")
