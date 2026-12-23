import AppKit
import WebKit

// Keep the AppKit window offscreen. Replace only the system save panel.
@main @MainActor enum TestPoseExport {
    // A fresh viewer and each subject without a saved look start on the
    // shipping default. Choose the same adult figure before testing either.
    static let chooseLady = """
        const picker = document.getElementById("figure");
        const pack = ["lady","maid","miss","male","lad","girl","boy","kid"];
        const ids = Array.from(picker.options, option => option.value);
        if (!PoseModel.originals || ids.length !== pack.length || !pack.every(id => ids.includes(id)))
            throw Error("missing original figures");
        if (picker.disabled || picker.value !== "miss" || PoseViewer.view.figure !== "miss" ||
            PoseViewer.view.hair !== "none") throw Error("unexpected initial look");
        picker.value = "lady";
        picker.dispatchEvent(new Event("change"));
        if (picker.value !== "lady" || PoseViewer.view.figure !== "lady" || PoseViewer.view.hair !== "none")
            throw Error("cannot select Art_Lady");
        """

    // Inspect the first frame without changing any selector. A private
    // legacy build or a stale browser script must not pass as the SAM demo.
    static let checkSAM = """
        const figure = document.getElementById("figure"), hair = document.getElementById("hair");
        const figures = ["sam","lady","maid","miss","male","lad","girl","boy","kid"];
        const styles = ["short","crop","long","waves","pony","twin","lowPony","bun","doubleBun","none"];
        const offers = (select, values) => !select.disabled && select.options.length === values.length &&
            values.every(id => [...select.options].some(option => option.value === id));
        if (document.documentElement.dataset.editableSam !== "required" || !PoseModel.editableSAM ||
            !offers(figure,figures) || !offers(hair,styles)) throw Error("missing SAM package");
        const face = document.getElementById("face"), labels = {maid:"Maid",lady:"Lady",girl:"Girl"};
        if (!face || face.hidden || !face.getClientRects().length || !offers(face,Object.keys(labels)) ||
            ![...face.options].every(option => option.textContent.includes(labels[option.value])))
            throw Error("missing SAM face choices: Maid, Lady, Girl");
        if (face.value !== "maid" || PoseViewer.view.face !== "maid") throw Error("expected Maid on first open");
        if (figure.value !== "sam" || PoseViewer.view.figure !== "sam" ||
            figure.selectedOptions[0].textContent !== "SAM 造型" ||
            hair.value !== "short" || PoseViewer.view.hair !== "short" ||
            hair.selectedOptions[0].textContent !== "及肩短发" ||
            hair.querySelector('[value="none"]').textContent !== "无发")
            throw Error("unexpected SAM default");
        """
    static let front = """
        document.querySelector('[data-view=front]').getAttribute('aria-pressed') === 'true' &&
        PoseViewer.view.yaw === 0 && PoseViewer.view.pitch === 0 &&
        PoseViewer.view.panX === 0 && PoseViewer.view.panY === 0 && PoseViewer.view.zoom === 1
        """

    static func main() async throws {
        setbuf(stdout,nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let args = Array(CommandLine.arguments.dropFirst())
        let originals = args == ["--originals"]
        let samples = args.count == 3 && args.prefix(2).elementsEqual(["--sam","--samples"])
        let sam = args == ["--sam"] || samples
        precondition(originals || sam || args.isEmpty)
        if sam { precondition(applicationID == "local.sakura.Luma2") }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("library.sqlite")
        let controller = PoseWindow()
        var cancelSave = false
        func open(_ library: URL? = nil) async throws -> (NSWindow, WKWebView) {
            let db = try Ratings(library ?? dbURL)
            let window = controller.makePanel(frame: NSRect(x:0,y:0,width:1024,height:768), db:db) {
                _, name, done in done(cancelSave ? nil : root.appendingPathComponent(name))
            }
            guard let window, !window.isVisible else { throw fault("无法创建独立白模窗口") }
            let view = window.contentView as! WKWebView
            for _ in 0..<150 {
                if !view.isLoading && view.url != nil { return (window,view) }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw fault("白模窗口加载超时")
        }
        let (window,view) = try await open()
        if originals {
            _ = try await view.callAsyncJavaScript(chooseLady, contentWorld:.page)
            print("PASS · eight original figures, Art_Lady selected for export and editing")
        } else if sam {
            _ = try await view.callAsyncJavaScript(checkSAM, contentWorld:.page)
            try await expect(front, in:view)
            print("PASS · front-facing editable SAM with Maid face and shoulder-length short hair on first open")
        }
        let demo = try await view.evaluateJavaScript("""
            document.querySelector("#comparison").hidden && !document.querySelector("img") &&
            !webkit.messageHandlers.posePhoto && !webkit.messageHandlers.poseDemo &&
            document.querySelector("#title").textContent.includes("示范动作")
            """)
        precondition(demo as? Bool == true)
        print("PASS · independent demo without photo access")
        func save(_ kind: String, _ name: String, in view: WKWebView) async throws -> Data {
            let output = root.appendingPathComponent(name)
            if fm.fileExists(atPath:output.path) { try fm.removeItem(at:output) }
            _ = try await view.callAsyncJavaScript("""
                document.querySelector("#export").click();
                await document.querySelector('[data-export="' + kind + '"]').onclick();
                if (document.getElementById("export-panel").open) throw Error("save failed");
                """, arguments:["kind":kind], contentWorld:.page)
            return try Data(contentsOf:output)
        }
        func selectHair(_ hair: String) async throws {
            _ = try await view.callAsyncJavaScript("""
                const picker = document.getElementById("hair");
                const before = JSON.stringify(PoseViewer.snapshot);
                const face = PoseViewer.view.face;
                picker.value = hair;
                picker.dispatchEvent(new Event("change"));
                if (picker.disabled || picker.value !== hair || PoseViewer.view.hair !== hair ||
                    PoseViewer.view.face !== face || document.getElementById("face").value !== face ||
                    PoseViewer.view.figure !== "sam" || JSON.stringify(PoseViewer.snapshot) !== before)
                    throw Error("hair changed the pose: " + hair);
                """, arguments:["hair":hair], contentWorld:.page)
        }
        func selectFace(_ face: String, in viewer: WKWebView) async throws {
            _ = try await viewer.callAsyncJavaScript("""
                const picker = document.getElementById("face"), hair = PoseViewer.view.hair;
                const before = JSON.stringify(PoseViewer.snapshot);
                picker.value = face;
                picker.dispatchEvent(new Event("change"));
                if (picker.hidden || picker.disabled || picker.value !== face || PoseViewer.view.face !== face ||
                    PoseViewer.view.figure !== "sam" || PoseViewer.view.hair !== hair ||
                    document.getElementById("hair").value !== hair || JSON.stringify(PoseViewer.snapshot) !== before)
                    throw Error("face switch failed or changed the pose or hair: " + face);
                """, arguments:["face":face], contentWorld:.page)
        }
        func expectSAM(_ face: String, _ hair: String, in viewer: WKWebView) async throws {
            try await expect("""
                PoseViewer.view.figure === 'sam' && PoseViewer.view.hair === '\(hair)' &&
                PoseViewer.view.face === '\(face)' && document.querySelector('#hair').value === '\(hair)' &&
                !document.querySelector('#face').hidden && document.querySelector('#face').value === '\(face)'
                """, in:viewer)
        }
        if sam {
            // Only the photo-free, unsaved wave is ever copied out of this test.
            // Leave the initial camera and figure untouched for all three.
            let start = try await snapshot(view)
            let initial = try await save("png","Luma-pose.png",in:view)
            _ = try await view.evaluateJavaScript("document.querySelector('#edit').click()")
            window.makeFirstResponder(view)
            try await drag(0.183,0.151,58,108)
            try await expect("PoseViewer.snapshot.manual.includes('leftWrist')", in:view)
            _ = try await view.evaluateJavaScript("document.querySelector('#edit').click()")
            try await expect(front, in:view)
            let adjusted = try await save("png","Luma-pose.png",in:view)
            try await selectHair("twin")
            let twin = try await save("png","Luma-pose.png",in:view)
            precondition(!window.isVisible && Set([initial,adjusted,twin]).count == 3)
            try await selectHair("short")
            _ = try await view.evaluateJavaScript("""
                document.querySelector('#edit').click();
                document.querySelector('#restore').click();
                document.querySelector('#edit').click();
                """)
            let reset = try await snapshot(view)
            let restored = try await save("png","Luma-pose.png",in:view)
            precondition(reset == start && restored == initial)
            if samples {
                let folder = URL(fileURLWithPath:args[2], isDirectory:true)
                for (file,bytes) in [("01-default.png",initial),("02-edited.png",adjusted),("03-twin.png",twin)] {
                    try bytes.write(to:folder.appendingPathComponent(file),options:.withoutOverwriting)
                }
            }
            print("PASS · default SAM, manual wrist drag, twin tails and exact restoration")
        }
        cancelSave = true
        _ = try await view.callAsyncJavaScript("""
            document.querySelector("#export").click();
            await document.querySelector('[data-export="json"]').onclick();
            if (!document.querySelector("#export-panel").open ||
                !document.querySelector("#export-status").textContent.includes("已取消") ||
                document.querySelector("[data-preview]:not([hidden])"))
              throw Error("native cancellation");
            document.querySelector("#export-cancel").click();
            """, contentWorld:.page)
        precondition(!fm.fileExists(atPath:root.appendingPathComponent("Luma-pose.json").path))
        cancelSave = false
        print("PASS · native cancellation leaves no file and keeps the format menu")
        let json = try await save("json","Luma-pose.json", in:view)
        let contents = try JSONSerialization.jsonObject(with:json) as! [String:Any]
        let demoJoints = contents["joints"] as! [String:[String:Any]]
        precondition(demoJoints.count == 15)
        let left = demoJoints["leftWrist"]!["position"] as! [Double]
        let right = demoJoints["rightWrist"]!["position"] as! [Double]
        precondition(left[0] > 0 && right[0] < 0 && left[1] > right[1])
        print("PASS · standalone JSON")
        let directions: [(String,Double,Double)] = [
            ("front",0,0), ("left",.pi/2,0), ("right",-.pi/2,0),
            ("back",.pi,0), ("threeQuarter",0.55,0.19), ("top",0,.pi/2)
        ]
        func checkDemoJSON(yaw: Double, pitch: Double) async throws {
            let data = try await save("json","Luma-pose.json", in:view)
            let demo = try JSONSerialization.jsonObject(with:data) as! [String:Any]
            precondition(Set(demo.keys) == ["version","units","axes","camera","mirrored","joints"])
            precondition(demo["version"] as? Int == 1 && demo["units"] as? String == "m")
            precondition(demo["mirrored"] as? Bool == false)
            precondition(demo["axes"] as? [String:String] == ["x":"left","y":"up","z":"front"])
            precondition(demo["camera"] as? [String:Double] ==
                ["yaw":yaw,"pitch":pitch,"panX":0,"panY":0,"zoom":1])
            precondition(demo["joints"] as! NSDictionary == demoJoints as NSDictionary)
        }
        for (name,yaw,pitch) in directions {
            _ = try await view.callAsyncJavaScript("""
                document.querySelector('[data-view=' + name + ']').click();
                const v = PoseViewer.view;
                if (v.yaw !== yaw || v.pitch !== pitch) throw Error(name);
                """, arguments:["name":name,"yaw":yaw,"pitch":pitch], contentWorld:.page)
            try await checkDemoJSON(yaw:yaw,pitch:pitch)
        }
        _ = try await view.callAsyncJavaScript("""
            const click = sel => document.querySelector(sel).click();
            const background = document.getElementById("background");
            if (PoseViewer.view.background !== "dark") throw Error('dark background');
            background.value = "transparent";
            background.dispatchEvent(new Event("change"));
            if (PoseViewer.view.background !== "transparent") throw Error('transparent background');
            click('#ground');
            if (PoseViewer.view.ground) throw Error('ground still visible');
            click('#ground');
            if (!PoseViewer.view.ground) throw Error('ground missing');
            """, contentWorld:.page)
        print("PASS · six camera JSON exports with stable joints, backgrounds and floor toggle")
        _ = try await view.callAsyncJavaScript("""
            document.querySelector('[data-view="front"]').click();
            const canvas = document.querySelector("canvas");
            const ctx = canvas.getContext("2d");
            ctx.fillStyle = "red";
            ctx.fillRect(0,0,canvas.width,canvas.height);
            """, contentWorld:.page)
        let alpha = try await save("transparent","Luma-pose-transparent.png", in:view)
        let image = NSBitmapImageRep(data:alpha)!
        precondition(image.pixelsWide == 1920)
        let w = image.pixelsWide, h = image.pixelsHigh
        func pixel(_ image:NSBitmapImageRep, _ x:Int, _ y:Int) -> NSColor {
            image.colorAt(x:x, y:y)!.usingColorSpace(.sRGB)!
        }
        precondition(pixel(image,0,0).alphaComponent == 0)
        let chest = pixel(image,w/2,h/3)
        precondition(chest.alphaComponent == 1 && chest.greenComponent > 0.4)
        // The three packages have different proportions.
        // Sample the palm and its empty reflection independently of the renderer.
        let handX = h * (sam ? 185 : originals ? 160 : 220) / 1000
        let handY = h * (sam ? 14 : originals ? 22 : 15) / 100
        precondition(pixel(image,w/2 + handX,handY).alphaComponent == 1)
        precondition(pixel(image,w/2 - handX,handY).alphaComponent == 0)
        precondition(pixel(image,w/2 + h/3,h*19/20).alphaComponent == 0)
        if originals || sam {
            let ankleX = sam ? h*95/1000 : h/10, ankleY = sam ? h*90/100 : h*94/100
            for x in [w/2 - ankleX, w/2 + ankleX] {
                precondition(pixel(image,x,ankleY).alphaComponent == 1)
            }
            for y in [0,h-1] {
                precondition((0..<w).allSatisfy { pixel(image,$0,y).alphaComponent == 0 })
            }
            for x in [0,w-1] {
                precondition((0..<h).allSatisfy { pixel(image,x,$0).alphaComponent == 0 })
            }
        }
        print("PASS · transparent PNG and raised anatomical left hand")
        if sam {
            var exports: Set<Data> = [alpha]
            for hair in ["crop","long","waves","pony","twin","lowPony","bun","doubleBun","none"] {
                try await selectHair(hair)
                let styled = try await save("transparent","Luma-pose-transparent.png",in:view)
                precondition(exports.insert(styled).inserted, "重复的 SAM 发型 \(hair)")
                let frame = NSBitmapImageRep(data:styled)!
                precondition(frame.pixelsWide == w && frame.pixelsHigh == h)
                precondition(pixel(frame,w/2 + handX,handY).alphaComponent == 1)
                precondition(pixel(frame,0,0).alphaComponent == 0)
            }
            try await selectHair("short")
            let restored = try await save("transparent","Luma-pose-transparent.png",in:view)
            precondition(restored == alpha)
            try await checkDemoJSON(yaw:0,pitch:0)
            print("PASS · nine distinct SAM hairstyles and no hair, unchanged pose and default PNG")

            // Sample decoded pixels in the frontal wave. A different PNG
            // header, background or hairstyle alone cannot stand in for a face.
            func swatch(_ frame: NSBitmapImageRep, rows: Range<Int>) -> [NSColor] {
                stride(from:rows.lowerBound,to:rows.upperBound,by:4).flatMap { y in
                    stride(from:w/2 - h/16,to:w/2 + h/16,by:4).map { x in pixel(frame,x,y) }
                }
            }
            let head = (h/10)..<(h/4), torso = (h*2/5)..<(h/2)
            let body = swatch(image,rows:torso)
            var faces = [swatch(image,rows:head)]
            for joint in demoJoints.values {
                precondition(Set(joint.keys) == ["position","source","basis","visibility","depth","confidence"])
            }
            for face in ["lady","girl"] {
                try await selectFace(face,in:view)
                let bytes = try await save("transparent","Luma-pose-transparent.png",in:view)
                let frame = NSBitmapImageRep(data:bytes)!
                precondition(frame.pixelsWide == w && frame.pixelsHigh == h)
                let next = swatch(frame,rows:head)
                precondition(!faces.contains(next), "重复的 SAM 脸型 \(face)")
                precondition(swatch(frame,rows:torso) == body, "切换脸型改变了 SAM 躯干")
                faces.append(next)
                try await checkDemoJSON(yaw:0,pitch:0)
            }
            try await selectHair("crop")
            try await selectHair("short")
            try await selectFace("maid",in:view)
            let maid = try await save("transparent","Luma-pose-transparent.png",in:view)
            precondition(maid == alpha)
            print("PASS · three distinct SAM faces, independent hair, same torso and pose JSON, exact Maid restoration")
        }
        func switchFigure(from: String, to: String) async throws {
            _ = try await view.callAsyncJavaScript("""
                const picker = document.querySelector("#figure");
                if (picker.value !== from || PoseViewer.view.figure !== from) throw Error("missing " + from);
                if (originals && (PoseViewer.view.hair !== "none" ||
                    picker.querySelector('[value="female"],[value="neutral"]'))) throw Error("unexpected fallback");
                picker.value = to;
                picker.dispatchEvent(new Event("change"));
                if (picker.value !== to || PoseViewer.view.figure !== to) throw Error("cannot switch to " + to);
                """, arguments:["from":from,"to":to,"originals":originals], contentWorld:.page)
        }
        let first = sam ? "sam" : originals ? "lady" : "female"
        let alternate = sam ? "lady" : originals ? "male" : "neutral"
        try await switchFigure(from:first,to:alternate)
        if sam { try await expect("document.querySelector('#face').hidden",in:view) }
        let changed = try await save("transparent","Luma-pose-transparent.png", in:view)
        precondition(changed != alpha)
        let other = NSBitmapImageRep(data:changed)!
        precondition(other.pixelsWide == w && other.pixelsHigh == h)
        precondition(pixel(other,0,0).alphaComponent == 0 && pixel(other,w/2,h/2).alphaComponent == 1)
        try await checkDemoJSON(yaw:0,pitch:0)
        try await switchFigure(from:alternate,to:first)
        if sam { try await expectSAM("maid","short",in:view) }
        let restoredPNG = try await save("transparent","Luma-pose-transparent.png", in:view)
        precondition(restoredPNG == alpha)
        print("PASS · \(first) → \(alternate) → \(first), restored PNG and unchanged pose JSON")
        _ = try await view.callAsyncJavaScript("""
            const bg = document.getElementById("background");
            bg.value = "light";
            bg.dispatchEvent(new Event("change"));
            document.querySelector('[data-view="back"]').click();
            """, contentWorld:.page)
        let regular = try await save("png","Luma-pose.png", in:view)
        let back = NSBitmapImageRep(data:regular)!
        let corner = pixel(back,0,0)
        precondition(corner.alphaComponent == 1 && corner.redComponent > 0.7)
        precondition(pixel(back,w/2 - handX,handY) != corner)
        precondition(pixel(back,w/2 + handX,handY) == corner)
        print("PASS · opaque light PNG, reversed back view")
        _ = try await view.callAsyncJavaScript("""
            document.getElementById("in").click();
            document.getElementById("in").click();
            """, contentWorld:.page)
        let multi = try await save("views","Luma-pose-views.png", in:view)
        let sheet = NSBitmapImageRep(data:multi)!
        precondition(sheet.pixelsWide == 2880 && sheet.pixelsHigh == 1280)
        let handOffsets = sam ? [236,-114,-236] : originals ? [194,-84,-194] : [250,-95,-250]
        let row = sam ? 181 : originals ? 282 : 200
        for (tile, offset) in handOffsets.enumerated() {
            let center = tile * 960 + 480
            precondition(pixel(sheet,center+offset,row) != corner)
            precondition(pixel(sheet,center-offset,row) == corner)
            precondition(pixel(sheet,center,0) == corner)
            precondition(pixel(sheet,center,500) != corner)
            if originals || sam {
                precondition(pixel(sheet,center,1279) == corner)
                precondition(pixel(sheet,center + [115,-90,-115][tile],1152) != corner)
            }
        }
        print("PASS · aligned front, left and back despite zoom")

        func drag(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat) async throws {
            let target = try await view.evaluateJavaScript("""
                (() => { const box = document.querySelector('canvas').getBoundingClientRect();
                   return [box.left + box.width/2 + box.height*\(x), box.top + box.height*\(y)]; })()
                """) as! [Double]
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let end = type != .leftMouseDown
                let x = target[0] + (end ? dx : 0)
                let y = target[1] + (end ? dy : 0)
                let point = NSPoint(x:x, y:view.isFlipped ? y : view.bounds.height - y)
                let event = NSEvent.mouseEvent(with:type, location:view.convert(point,to:nil),
                    modifierFlags:[], timestamp:ProcessInfo.processInfo.systemUptime,
                    windowNumber:window.windowNumber, context:nil, eventNumber:0, clickCount:1, pressure:1)!
                switch type {
                case .leftMouseDown: view.mouseDown(with:event)
                case .leftMouseDragged: view.mouseDragged(with:event)
                default: view.mouseUp(with:event)
                }
            }
        }

        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:flags,
                timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:window.windowNumber, context:nil,
                characters:characters, charactersIgnoringModifiers:characters, isARepeat:false, keyCode:code)!
            view.keyDown(with:event)
        }
        func expect(_ condition: String, in view: WKWebView, line: Int = #line) async throws {
            for _ in 0..<100 {
                if try await view.evaluateJavaScript(condition) as? Bool == true { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw fault("第 \(line) 行未观察到 \(condition)")
        }
        _ = try await view.evaluateJavaScript("""
            document.querySelector("#reset").click();
            document.querySelector('[data-view="front"]').click();
            """)
        try await drag(-0.4,0.4,38,20)
        try await expect("PoseViewer.view.yaw < 0 && PoseViewer.view.pitch > 0", in:view)
        key("=",24)
        try await expect("document.getElementById('zoom').textContent === '125%'", in:view)
        key("\u{F703}",124,[.shift,.function])
        try await expect("PoseViewer.view.panX > 0", in:view)
        key("0",29)
        if sam {
            try await expect(front, in:view)
        } else {
            try await expect("PoseViewer.view.panX === 0 && PoseViewer.view.zoom === 1 && document.querySelector('[data-view=threeQuarter]').getAttribute('aria-pressed') === 'true'", in:view)
        }
        print("PASS · AppKit mouse rotation, keyboard zoom, Shift-pan and reset")
        func snapshot(_ viewer: WKWebView) async throws -> CustomPose.Snapshot {
            let text = try await viewer.evaluateJavaScript("JSON.stringify(PoseViewer.snapshot)") as! String
            return try JSONDecoder().decode(CustomPose.Snapshot.self, from:Data(text.utf8))
        }
        let original = try await snapshot(view)
        _ = try await view.evaluateJavaScript("""
            document.querySelector('[data-view="front"]').click();
            document.querySelector('#edit').click();
            """)
        // Anatomical landmarks of the front-facing wave, in canvas heights
        // from the top center. Drag the torso last as it also moves the arms.
        let targets: [(String, CGFloat, CGFloat)] = sam ? [
            ("leftWrist",0.183,0.151), ("rightWrist",-0.139,0.472),
            ("leftAnkle",0.091,0.884), ("rightAnkle",-0.091,0.884),
            ("centerHead",0.015,0.164), ("centerShoulder",0,0.326)
        ] : originals ? [
            ("leftWrist",0.16,0.24), ("rightWrist",-0.125,0.48),
            ("leftAnkle",0.10,0.92), ("rightAnkle",-0.10,0.92),
            ("centerHead",0.015,0.21), ("centerShoulder",0,0.365)
        ] : [
            ("leftWrist",0.215,0.14), ("rightWrist",-0.16,0.48),
            ("leftAnkle",0.11,0.9), ("rightAnkle",-0.11,0.9),
            ("centerHead",0.015,0.15), ("centerShoulder",0,0.32)
        ]
        for (name,x,y) in targets {
            try await drag(x,y,32,-25)
            try await expect("PoseViewer.snapshot.manual.includes('\(name)')", in:view)
            let edited = try await snapshot(view)
            precondition(edited.body[name] != original.body[name] && edited.initial == original.body)
        }
        _ = try await view.evaluateJavaScript("document.querySelector('#mirror').click()")
        let mirrored = try await snapshot(view)
        precondition(mirrored.mirrored && mirrored.initial == original.body)
        precondition(mirrored.body["rightWrist"]![0] < 0)
        // The gallery also owns a Command-Z menu item. Verify the window
        // consumes the equivalent before an application menu can take it.
        func poseKey(redo: Bool) throws {
            let event = NSEvent.keyEvent(with:.keyDown, location:.zero,
                modifierFlags:redo ? [.command,.shift] : [.command],
                timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:window.windowNumber, context:nil,
                characters:redo ? "Z" : "z", charactersIgnoringModifiers:redo ? "Z" : "z",
                isARepeat:false, keyCode:6)!
            guard window.performKeyEquivalent(with:event) else { throw fault("白模窗口未处理撤销键") }
        }
        window.makeFirstResponder(view)
        try poseKey(redo:false)
        try await expect("!PoseViewer.snapshot.mirrored && PoseViewer.snapshot.manual.includes('centerShoulder')", in:view)
        try poseKey(redo:true)
        try await expect("PoseViewer.snapshot.mirrored", in:view)
        let redone = try await snapshot(view)
        precondition(redone == mirrored)
        print("PASS · AppKit Command-Z and Shift-Command-Z stay inside the pose window")
        func saveVersion(_ name: String, in editor: WKWebView) async throws {
            _ = try await editor.callAsyncJavaScript("""
                document.querySelector('#pose-name').value = name;
                await document.querySelector('#save-pose').onclick();
                const message = document.querySelector('#pose-status').textContent;
                if (message !== '已保存到本机') throw Error(message);
                document.querySelector('#restore').click();
                """, arguments:["name":name], contentWorld:.page)
        }
        try await saveVersion("招手版本",in:view)
        let restored = try await snapshot(view)
        precondition(restored == original)
        print("PASS · six AppKit joint drags, mirror, local save and restore")
        _ = try await view.evaluateJavaScript("document.querySelector('#independent').click()")
        try await expect("""
            !document.querySelector("input:not(#lens-range),#saved-poses,img") && !document.body.textContent.includes("招手版本") &&
            document.querySelector("#edit").hidden && document.querySelector("#export").hidden
            """, in:view)
        key("=",24)
        try await expect("document.getElementById('zoom').textContent === '125%'", in:view)
        key("0",29)
        key("\u{1B}",53)
        try await expect("!document.querySelector('#edit').hidden && document.querySelector('#editor').hidden", in:view)
        _ = try await view.evaluateJavaScript("""
            document.querySelector('[data-view="front"]').click();
            document.querySelector('#edit').click();
            """)
        try await expect("document.querySelector('#pose-name').value === '招手版本'", in:view)
        print("PASS · AppKit presentation hides version names and Escape leaves edits closed")
        _ = try await view.evaluateJavaScript("""
            document.querySelector('[data-view="left"]').click();
            const foot = document.querySelector("#edit-target");
            foot.value = "rightAnkle";
            foot.dispatchEvent(new Event("change", {bubbles:true}));
            """)
        try await drag(-0.32,0.52,26,-28)
        try await expect("PoseViewer.snapshot.manual.includes('rightAnkle')", in:view)
        let profile = try await snapshot(view)
        precondition(profile.body["rightAnkle"] != original.body["rightAnkle"] &&
                     profile.body["leftAnkle"] == original.body["leftAnkle"])
        _ = try await view.evaluateJavaScript("""
            document.querySelector("#pose-undo").click();
            document.querySelector('[data-view="front"]').click();
            """)
        let beforeEstimate = try await snapshot(view)
        precondition(beforeEstimate == original)
        print("PASS · dragging the selected far foot from empty canvas in profile, then undo")

        // Provide only synthetic joints, with deliberately private extra fields.
        _ = try await view.evaluateJavaScript("""
            PoseViewer.show(PoseModel.demo(), {
                path: "/private/secret-file.CR3", profile: "secret-person",
                evidence: {
                    leftWrist: {visibility:"occluded", depth:"uncertain", confidence:0.41, name:"secret-person"},
                    rightAnkle: {visibility:"missing", path:"/private/secret-file.CR3"},
                    leftKnee: {visibility:"visible", depth:"uncertain", confidence:0.93}
                }
            });
            document.querySelector('#completion').click();
            """)
        try await drag(targets[0].1,targets[0].2,-35,30)
        try await expect("PoseViewer.snapshot.manual.includes('leftWrist')", in:view)
        _ = try await view.evaluateJavaScript("document.querySelector('#mirror').click()")
        let adjusted = try await snapshot(view)
        if sam {
            try await selectHair("none")
            try await selectFace("lady",in:view)
        }
        try await saveVersion("secret-version",in:view)
        if sam { try await selectFace("girl",in:view) }
        _ = try await view.callAsyncJavaScript("""
            const get = id => document.getElementById(id);
            get("look-toggle").click();
            get("hair").value = "pony";
            get("hair").dispatchEvent(new Event("change"));
            get("character-name").value = "secret-character";
            await get("save-look").onclick();
            if (!get("look-status").textContent.includes("已保存")) throw Error("look not saved");
            """, contentWorld:.page)
        window.close()
        precondition(!controller.isPresenting)

        if sam {
            // The previous Mac release stored only a version ID and a hair
            // style. Seed that exact fixture and observe it through the UI.
            let oldURL = root.appendingPathComponent("legacy.sqlite")
            do {
                let old = try Ratings(oldURL)
                let item = CustomPose(name:"旧招手",snapshot:mirrored)
                try old.savePose(item)
                try old.payloads(String.self, "CREATE TABLE local_pose_hair(id TEXT PRIMARY KEY, hair TEXT NOT NULL)")
                try old.payloads(String.self, "INSERT INTO local_pose_hair VALUES(?,?)", [item.id.uuidString,"waves"])
            }
            let (legacy,editor) = try await open(oldURL)
            try await expect("!document.getElementById('look-toggle').disabled",in:editor)
            try await selectFace("girl",in:editor)
            _ = try await editor.evaluateJavaScript("document.querySelector('#edit').click()")
            try await expect("!document.querySelector('#saved-poses').disabled && document.querySelector('#saved-poses').options.length === 1",in:editor)
            try await reopen("旧招手",mirrored,in:editor)
            try await expectSAM("maid","waves",in:editor)
            try await selectFace("lady",in:editor)
            try await saveVersion("新招手",in:editor)
            legacy.close()
            let (migrated,updated) = try await open(oldURL)
            try await expect("!document.getElementById('look-toggle').disabled",in:updated)
            _ = try await updated.evaluateJavaScript("document.querySelector('#edit').click()")
            try await expect("document.querySelector('#saved-poses').options.length === 2",in:updated)
            try await reopen("新招手",mirrored,in:updated)
            try await expectSAM("lady","waves",in:updated)
            try await reopen("旧招手",mirrored,in:updated)
            try await expectSAM("maid","waves",in:updated)
            migrated.close()
            print("PASS · hair-only library opens as Maid and preserves both versions after the first face save")
        }

        let (second,viewer) = try await open()
        defer { second.close() }
        if originals {
            // Inspect the untouched page before explicitly choosing the saved
            // Lady look. Preselecting Lady here would mask a partial restore.
            try await expect("!document.querySelector('#look-toggle').disabled", in:viewer)
            _ = try await viewer.callAsyncJavaScript("""
                const get = id => document.getElementById(id);
                get("look-toggle").click();
                if (get("figure").value !== "miss" || PoseViewer.view.figure !== "miss" ||
                    get("hair").value !== "none" || PoseViewer.view.hair !== "none" ||
                    get("character").value || get("character-name").value)
                    throw Error("unexpected automatic restore");
                """, contentWorld:.page)
            _ = try await viewer.callAsyncJavaScript("""
                const get = id => document.getElementById(id);
                const select = get("character");
                select.value = "secret-character";
                await select.onchange();
                if (get("figure").value !== "lady" || PoseViewer.view.figure !== "lady" ||
                    get("hair").value !== "pony" || PoseViewer.view.hair !== "pony")
                    throw Error("saved Art_Lady look not restored");
                get("look-toggle").click();
                """, contentWorld:.page)
        }
        try await expect("PoseViewer.view.hair === 'pony'", in:viewer)
        if sam { try await expectSAM("girl","pony",in:viewer) }
        _ = try await viewer.callAsyncJavaScript("""
            const get = id => document.getElementById(id);
            const choice = {name:"x",figure:PoseViewer.view.figure,hair:"crop"};
            for (const row of [{...choice,figure:"bogus"},{...choice,hair:"bogus"},
                    {...choice,name:"/private"},{...choice,path:"/private"}]) {
                let rejected = false;
                try { await webkit.messageHandlers.poseLooks.postMessage({selected:row.name,looks:[row]}); }
                catch { rejected = true; }
                if (!rejected) throw Error("accepted an invalid choice");
            }
            get("look-toggle").click();
            if (get("character").value !== "secret-character") throw Error("missing local look");
            get("look-toggle").click();
            if (document.body.textContent.includes("secret-character")) throw Error("name in page");
            """, contentWorld:.page)
        print("PASS · local character and hairstyle survive a nonpersistent viewer restart")
        _ = try await viewer.evaluateJavaScript("document.querySelector('#edit').click()")
        try await expect("document.querySelector('#saved-poses').options.length === 2", in:viewer)
        // JSONSerialization and JavaScript may round the last decimal differently.
        func checkPose(_ actual: CustomPose.Snapshot, _ expected: CustomPose.Snapshot) {
            precondition(actual.sources == expected.sources && actual.evidence == expected.evidence)
            precondition(actual.manual == expected.manual && actual.mirrored == expected.mirrored)
            for (points,reference) in [(actual.body,expected.body),(actual.initial,expected.initial)] {
                precondition(points.keys == reference.keys)
                for (joint,point) in points {
                    precondition(point.count == 3 && zip(point,reference[joint]!).allSatisfy { abs($0 - $1) < 1e-9 })
                }
            }
        }
        func reopen(_ name: String, _ expected: CustomPose.Snapshot, in viewer: WKWebView) async throws {
            _ = try await viewer.callAsyncJavaScript("""
                const select = document.querySelector('#saved-poses');
                select.value = [...select.options].find(o => o.textContent.startsWith(name)).value;
                document.querySelector('#open-pose').click();
                """, arguments:["name":name], contentWorld:.page)
            let actual = try await snapshot(viewer)
            checkPose(actual, expected)
        }
        try await reopen("招手版本",mirrored,in:viewer)
        if sam { try await expectSAM("maid","short",in:viewer) }
        _ = try await viewer.evaluateJavaScript("document.querySelector('#restore').click()")
        let initial = try await snapshot(viewer)
        checkPose(initial, original)
        try await reopen("招手版本",mirrored,in:viewer)
        try await reopen("secret-version",adjusted,in:viewer)
        if sam { try await expectSAM("lady","none",in:viewer) }
        print("PASS · independent SQLite versions after window close, reset and reopen")

        _ = try await viewer.evaluateJavaScript("document.querySelector('[data-view=back]').click()")
        let pose = try await save("json","Luma-pose.json", in:viewer)
        let exported = try JSONSerialization.jsonObject(with:pose) as! [String:Any]
        precondition(exported["mirrored"] as? Bool == true)
        precondition((exported["camera"] as! [String:Double])["yaw"] == Double.pi)
        precondition((exported["axes"] as! [String:String]) == ["x":"left","y":"up","z":"front"])
        let joints = exported["joints"] as! [String:[String:Any]]
        let hand = joints["rightWrist"]!, foot = joints["leftAnkle"]!, knee = joints["rightKnee"]!
        precondition(hand["source"] as? String == "manual" && hand["basis"] as? String == "inferred")
        precondition(hand["visibility"] as? String == "occluded" && hand["depth"] as? String == "uncertain")
        precondition(hand["confidence"] as? Double == 0.41 && (hand["position"] as! [Double])[0] < 0)
        precondition(foot["source"] as? String == "inferred" && foot["visibility"] as? String == "missing")
        precondition(foot["confidence"] is NSNull)
        precondition(knee["source"] as? String == "estimated" && knee["confidence"] as? Double == 0.93)
        let png = try await save("png","Luma-pose.png", in:viewer)
        for file in [pose,png] {
            for forbidden in ["secret-", "file://", root.path, "data:image/"] {
                precondition(file.range(of:Data(forbidden.utf8)) == nil)
            }
        }
        print("PASS · mirrored manual, inferred and estimated evidence without photo or name")

        viewer.configuration.userContentController.removeScriptMessageHandler(forName:"poseExport", contentWorld:.page)
        let download = try await viewer.callAsyncJavaScript("""
            // Browser path. Intercept navigation before it can write outside the test.
            let name, file;
            const create = URL.createObjectURL.bind(URL);
            URL.createObjectURL = blob => { file = blob; return create(blob); };
            document.addEventListener("click", event => {
              if (event.target.download) {
                event.preventDefault();
                name = event.target.download;
              }
            });
            document.querySelector("#export").click();
            document.querySelector('[data-export="transparent"]').click();
            const bytes = new Uint8Array(await file.arrayBuffer());
            return [name,file.type,bytes[0],bytes[1],bytes[2],bytes[3]].join("-");
            """, contentWorld:.page)
        precondition(download as? String == "Luma-pose-transparent.png-image/png-137-80-78-71")
        print("PASS · browser PNG download in the tap event")
        try await checkPresentation(root, originals:originals, sam:sam)
    }

    // Two synthetic subjects in reverse detection order, one unmatched box.
    // Only the bundled viewer and the real comparison bridge can see the JPEG.
    static func checkPresentation(_ root: URL, originals:Bool, sam:Bool) async throws {
        let db = try Ratings(root.appendingPathComponent("comparison.sqlite"))
        let browser = Browser(db)
        browser.sharedDevice = { nil }
        let name = "secret-frame.jpg"
        let image = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:960, pixelsHigh:320,
            bitsPerSample:8, samplesPerPixel:3, hasAlpha:false, isPlanar:false, colorSpaceName:.deviceRGB,
            bytesPerRow:0, bitsPerPixel:0)!
        memset(image.bitmapData!, 0, image.bytesPerRow * image.pixelsHigh)
        for y in 140..<180 {
            for x in [192,768] {
                memset(image.bitmapData! + y * image.bytesPerRow + (x-20)*3, 220, 40*3)
            }
        }
        try image.representation(using:.jpeg,properties:[:])!.write(to:root.appendingPathComponent(name))
        let shot = assemble([["",name]], root:root.path)[0].identified(nil)
        browser.list = [shot]
        let frame = db.annotationFrame(shot)!
        try db.cosLibrary.add(CosEntry(id:"a", type:.character, name:"secret-actor"))
        let person = try db.savePerson(Occurrence(frame:frame, box:[0.10,0.03,0.31,1], role:.primary,
            cos:CosSelection(character:"a")), on:shot)
        let other = try db.savePerson(Occurrence(frame:frame, box:[0.70,0.03,0.91,1], role:.secondary), on:shot)
        let missing = try db.savePerson(Occurrence(frame:frame, box:[0.40,0.03,0.61,1], role:.secondary), on:shot)
        let access = try browser.currentAnalysisAccess()
        let index = try SemanticIndex(directory:root)
        try index.analyzePoses(shot, access:access, detect:{ _ in
            [0.8,0.2].map { center in
                var joints = [
                    "nose":[0,0.1425],"leftShoulder":[0.09,0.24],"rightShoulder":[-0.09,0.24],
                    "leftHip":[0.0525,0.5],"rightHip":[-0.0525,0.5],
                    "leftElbow":[0.24,0.24],"rightElbow":[-0.18,0.36],
                    "leftWrist":[0.24,0.11],"rightWrist":[-0.18,0.425],
                    "leftKnee":[0.0525,0.7125],"rightKnee":[-0.0525,0.7125],
                    "leftAnkle":[0.0525,0.9225],"rightAnkle":[-0.0525,0.9225]
                ].mapValues { PosePoint(x:center+$0[0]/3,y:$0[1],confidence:0.95) }
                if center < 0.5 { joints.removeValue(forKey:"rightWrist") }
                return PoseDetection(joints:joints)
            }
        }, authorized:{ true })
        let photo = try index.poseComparison(on:shot,access:access)
        let second = try photo.message(in:db,on:shot,selected:other.id).index
        let failed = try photo.message(in:db,on:shot,selected:missing.id).index
        let source = try PosePhotoBridge(browser:browser, shot:shot, edit:person, access:access,
            generation:browser.analysisGeneration, content:.comparison(photo))
        let controller = PoseWindow()
        let panel = controller.makePanel(frame:NSRect(x:0,y:0,width:800,height:600),db:db,photo:source) {
            _, name, done in done(root.appendingPathComponent("group-"+name))
        }!
        let viewer = panel.contentView as! WKWebView
        for _ in 0..<150 {
            if (try? await viewer.evaluateJavaScript("!!document.querySelector('main img') && !document.getElementById('independent').disabled")) as? Bool == true { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        _ = try await viewer.callAsyncJavaScript("""
            if (!document.querySelector("main img")) throw Error("comparison unavailable");
            const get = id => document.getElementById(id);
            function chooseFigure() {
                if (sam) {
                    \(checkSAM)
                    return;
                }
                if (!originals) return;
                \(chooseLady)
            }
            chooseFigure();
            get("look-toggle").click();
            if (get("character").options.length !== 1) throw Error("look from another library");
            if (get("character-name").value !== "secret-actor") throw Error("confirmed character missing");
            get("hair").value = "twin";
            get("hair").dispatchEvent(new Event("change"));
            await get("save-look").onclick();
            get("look-toggle").click();
            const canvas = document.querySelector("main canvas");
            function verify(x, focus) {
                if (originals && PoseViewer.view.figure !== "lady") throw Error("unexpected subject figure");
                if (sam && PoseViewer.view.figure !== "sam") throw Error("missing SAM on comparison");
                const photo = document.querySelector("main img").getBoundingClientRect();
                const area = get("photo-frame").getBoundingClientRect();
                const {width,height} = canvas.getBoundingClientRect();
                const camera = PoseModel.camera({...PoseViewer.view,width,height});
                // Original limb lengths vary. The observed waist and shoulder
                // line stay aligned, even when a hand cannot reach the same pixel.
                const body = originals || sam ? PoseModel.landmarks(PoseViewer.body,sam ? "sam" : "lady") : PoseViewer.body;
                const upper = originals || sam ? ["centerShoulder",x,.24] : ["leftWrist",x+.08,.11];
                for (const [part,u,v] of [["root",x,.5],upper]) {
                    const [px,py] = camera.project(body[part]);
                    const dx = photo.left+u*photo.width-(area.left+area.width/2);
                    const dy = photo.top+v*photo.height-(area.top+area.height/2);
                    if (Math.abs(px-width/2-dx) > 1 || Math.abs(py-height/2-dy) > 1 ||
                        (focus && part === "root" && Math.abs(dx) > 1)) throw Error("misaligned "+part);
                }
            }
            await document.querySelector("main img").decode();
            verify(.2,false);
            if (!get("photo-evidence").textContent.includes("右前臂")) throw Error("missing evidence");
            get("focus-subject").click();
            verify(.2,true);
            get("overlay").click();
            verify(.2,true);
            get("figure-opacity").value = "41";
            get("figure-opacity").dispatchEvent(new Event("input"));
            const peek = get("peek-original");
            peek.dispatchEvent(new KeyboardEvent("keydown",{key:" "}));
            if (getComputedStyle(canvas).opacity !== "0") throw Error("peek");
            peek.dispatchEvent(new KeyboardEvent("keyup",{key:" "}));
            if (getComputedStyle(canvas).opacity !== "0.41") throw Error("release");
            get("in").click();
            get("estimated").click();
            verify(.2,true);
            get("edit").click();
            get("pose-name").value = "secret-left";
            get("mirror").click();
            get("subject").value = String(failed);
            await get("subject").onchange();
            if (!get("switch-warning").open) throw Error("draft lost");
            get("keep-subject").click();
            if (!PoseViewer.snapshot.mirrored || get("pose-name").value !== "secret-left") throw Error("undo draft");
            await get("save-pose").onclick();
            if (!get("pose-status").textContent.includes("已保存")) throw Error("cannot save");
            get("subject").value = String(failed);
            await get("subject").onchange();
            if (!get("photo-status").textContent.includes("无法定位") || PoseViewer.snapshot ||
                !canvas.hidden || !get("edit").disabled || !get("export").disabled) throw Error("stale figure");
            get("subject").value = String(second);
            await get("subject").onchange();
            if (PoseViewer.view.hair !== (originals ? "none" : "short")) throw Error("previous subject carried over");
            chooseFigure();
            await document.querySelector("main img").decode();
            get("look-toggle").click();
            get("character-name").value = "secret-other";
            await get("save-look").onclick();
            get("look-toggle").click();
            verify(.8,true);
            if (get("photo-evidence").textContent || PoseViewer.snapshot.mirrored) throw Error("stale evidence");
            get("focus-subject").click();
            verify(.8,false);
            get("export").click();
            await document.querySelector('[data-export="json"]').onclick();
            get("export").click();
            await document.querySelector('[data-export="transparent"]').onclick();
            """, arguments:["second":second,"failed":failed,"originals":originals,"sam":sam], contentWorld:.page)
        let exported = try String(contentsOf:root.appendingPathComponent("group-Luma-pose.json"),encoding:.utf8)
        for secret in ["secret-",person.id.uuidString,other.id.uuidString,"jpeg","box","frame","crop"] {
            precondition(!exported.contains(secret))
        }
        precondition(exported.contains("uncertain"))
        let metadata = try JSONSerialization.jsonObject(with:Data(exported.utf8)) as! [String:Any]
        let offset = (metadata["camera"] as! [String:Double])["panX"]!
        let png = try Data(contentsOf:root.appendingPathComponent("group-Luma-pose-transparent.png"))
        let output = NSBitmapImageRep(data:png)!
        func waistAlpha(_ x: Double) -> CGFloat {
            output.colorAt(x:Int(Double(output.pixelsWide)*(0.5+x)),y:output.pixelsHigh/2)!.alphaComponent
        }
        precondition(offset > 0 && waistAlpha(-offset) == 0 && waistAlpha(offset) == 1)
        print("PASS · matched group crops, opacity and peek, guarded switch, failure, recovery and anonymous export")
        let demonstration = PoseReferenceLibrary.Demonstration(snapshot:try db.customPoses()[0].snapshot,
            visual:photo.frame.visual, stamps:photo.stamps)
        let bridge = try PosePhotoBridge(browser:browser, shot:shot, edit:person, access:access,
            generation:browser.analysisGeneration, content:.independent(demonstration))
        let reference = PoseWindow()
        let demo = reference.makePanel(frame:panel.frame, db:db, photo:bridge)!
        let content = demo.contentView as! WKWebView
        for _ in 0..<150 {
            if (try? await content.evaluateJavaScript("document.body.classList.contains('presenting')")) as? Bool == true {
                break
            }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        _ = try await content.callAsyncJavaScript("""
            const request = await webkit.messageHandlers.poseDemo.postMessage(-1);
            if (JSON.stringify(request).includes("secret-") || document.body.textContent.includes("secret-") ||
                !document.body.classList.contains("presenting") || PoseViewer.view.hair !== "twin" ||
                (originals && PoseViewer.view.figure !== "lady") || (sam && PoseViewer.view.figure !== "sam"))
                throw Error("reference presentation missed the character look or leaked its name");
            """, arguments:["originals":originals,"sam":sam], contentWorld:.page)
        demo.close()
        print("PASS · anonymous reference presentation uses the confirmed character's look")
        _ = try await viewer.callAsyncJavaScript("""
            document.querySelector("#overlay").click();
            document.querySelector("#edit").click();
            document.getElementById("pose-name").value = "secret-draft";
            document.querySelector("#mirror").click();
            document.querySelector("#independent").click();
            if (document.querySelector("img,main[data-comparison],input:not(#lens-range),#saved-poses") ||
                !document.querySelector("#export").hidden || document.body.innerText.includes("secret-"))
                throw Error("private content in presentation");
            let released = false;
            try { await webkit.messageHandlers.posePhoto.postMessage(-1); } catch { released = true; }
            if (!released) throw Error("photo was retained");
            document.querySelector("#independent").click();
            if (document.querySelector("img,input:not(#lens-range),#saved-poses") || document.body.innerText.includes("secret-"))
                throw Error("private content after exit");
            document.querySelector("#edit").click();
            if (document.getElementById("pose-name").value || !PoseViewer.snapshot.mirrored)
                throw Error("private draft or missing mannequin");
            document.querySelector("#independent").click();
            """, contentWorld:.page)
        browser.localAIExcluded.insert(root.path)
        for _ in 0..<60 where panel.contentView === viewer {
            try await Task.sleep(nanoseconds:100_000_000)
        }
        guard controller.isPresenting, panel.contentView != nil, panel.contentView !== viewer else {
            throw fault("授权变化后应移除白模页面，保持图库隐藏，直到主动关闭窗口")
        }
        let notices = panel.contentView!.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(notices.count == 1 && !notices[0].contains("secret-") && notices[0].contains("已停止展示"))
        let allowed = await withCheckedContinuation { done in source.checkOutput { done.resume(returning:$0) } }
        precondition(!allowed)
        panel.close()
        precondition(!controller.isPresenting)
        print("PASS · private overlay handoff, photo release and revocation without reopening the gallery")
    }
}
