import Foundation

@main
enum TestTransfer {
    static func main() throws {
        let args = CommandLine.arguments
        if args[3].hasPrefix("protect-") { return try testProtection(args) }
        if args[3] == "ratings" { return try testRatingSync(args) }
        if ["sync", "offline", "pause", "resume", "expired", "revoked"].contains(args[3]) { return try testLibrarySync(args) }
        let source = dir(args[1])
        let names = args[3] == "subset" ? ["微光.ARW"] : ["微光.ARW", "微光.JPG", "微光.xmp"]
        for name in names {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        let shot = assemble([[""] + names], root: source.path)[0]
        let stage = try StagedGroup(BatchInput(photo: shot, rating: 0, catalogDate: "260103"),
                                    base: dir(args[2]).resolvingSymlinksInPath(), nas: true, direct: true)
        do {
            try stage.write(editRating: false) { _, _ in
                if args[3] == "partial" { _exit(0) }
            }
            if args[3] == "unverified" { _exit(0) }
            _ = try stage.verify { _, _ in }
            precondition(args[3] != "subset")
        } catch is ImportConflict {
            precondition(args[3] == "subset")
        }
    }
}
