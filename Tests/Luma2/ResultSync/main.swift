import Foundation
do {
    if CommandLine.arguments.count == 3 {
        try checkOfflineLibrary(dir(CommandLine.arguments[2]), phase: CommandLine.arguments[1])
        exit(0)
    }
    try checkSemanticProfiles(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkFirstResultSync(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkFirstResultAction(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkPublication(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkAutomaticFaces(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkAutomaticLibrary(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
} catch { print(error.localizedDescription); exit(1) }
