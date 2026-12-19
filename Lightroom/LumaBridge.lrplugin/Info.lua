return {
    LrSdkVersion = 13.0,
    LrSdkMinimumVersion = 6.0,
    LrToolkitIdentifier = "local.sakura.luma.import",
    LrPluginName = "Luma · 选片导入",
    LrInitPlugin = "Init.lua",
    LrLibraryMenuItems = {{ title="Luma · 导入状态", file="Status.lua" }},
    LrForceInitPlugin = true,
    LrShutdownPlugin = "Stop.lua",
    LrShutdownApp = "Stop.lua",
    VERSION = {major=1,minor=3,revision=0,build=1},
}
