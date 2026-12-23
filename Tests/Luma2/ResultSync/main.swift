import Foundation
do {
    try checkSemanticProfiles(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkFirstResultSync(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkFirstResultAction(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkPublication(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkAutomaticFaces(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkAutomaticLibrary(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
} catch { print(error.localizedDescription); exit(1) }
