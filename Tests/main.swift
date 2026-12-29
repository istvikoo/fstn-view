import AppKit
import ImageIO

// swiftc $(find Sources/FstnView -name '*.swift' ! -name main.swift) Tests/main.swift -o /tmp/fstn-tests && /tmp/fstn-tests
let suppress = ViewerWindowController.shouldSuppressDelete
precondition(suppress(.alertFirstButtonReturn, true))
precondition(!suppress(.alertFirstButtonReturn, false))
precondition(!suppress(.alertSecondButtonReturn, true))
precondition(!suppress(.cancel, true))

let raw = URL(fileURLWithPath: "/IMG.DNG")
let jpg = URL(fileURLWithPath: "/IMG.JPG")
let jpeg = URL(fileURLWithPath: "/IMG.JpEg")
let edits = ["png", "tiff", "heic", "webp"].map { URL(fileURLWithPath: "/IMG." + $0) }
let pair = ViewerWindowController.rawJPEGPair(in:)
precondition(pair(edits + [raw]) == nil)
precondition(pair([raw, jpg, jpeg]) == nil)
precondition(pair([raw, raw, jpg]) == nil)
for photo in [jpg, jpeg] {
    let result = pair(edits + [photo, raw])
    precondition(result?.raw == raw && result?.jpg == photo)
}

// Без обробки подій головного потоку запис має завершитися до переміщення.
func checkMarkBeforeMove() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let photo = dir.appendingPathComponent("IMG.DNG")
    try Data().write(to: photo)
    let destination = dir.appendingPathComponent("Sorted")
    ViewerWindowController.enqueueMark(source: photo, targets: [photo], change: { $0.rating = 5 }) { _ in }
    ViewerWindowController.enqueueMark(source: photo, targets: [photo], change: { $0.label = .red }) { _ in }
    try ViewerWindowController.fileQueue.sync {
        _ = try Sorter.transfer([photo, Ratings.sidecar(for: photo)], to: destination, mode: .move)
    }
    precondition(Ratings.read(destination.appendingPathComponent("IMG.DNG")) == PhotoMark(rating: 5, label: .red))
    precondition(!fm.fileExists(atPath: Ratings.sidecar(for: photo).path))
}
try checkMarkBeforeMove()

// Після Кошика приходить відповідь, а файлова черга працює далі.
func checkRecycle() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let photo = folder.appendingPathComponent("fstn-check-\(UUID().uuidString).jpg")
    try Data([1]).write(to: photo)
    let answered = DispatchSemaphore(value: 0)
    ViewerWindowController.recycle([photo]) { _, trashed, _ in
        trashed.values.forEach { try? FileManager.default.removeItem(at: $0) }
        answered.signal()
    }
    let deadline = Date().addingTimeInterval(15)
    var done = false
    while !done && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        done = answered.wait(timeout: .now()) == .success
    }
    precondition(done)
    let next = DispatchSemaphore(value: 0)
    ViewerWindowController.fileQueue.async { next.signal() }
    precondition(next.wait(timeout: .now() + 5) == .success)
}
try checkRecycle()

func checkUnreadableSidecar() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let photo = dir.appendingPathComponent("IMG.DNG")
    try Data().write(to: photo)
    let side = Ratings.sidecar(for: photo)
    func expectReadFailure() throws {
        do {
            try Ratings.write(PhotoMark(rating: 5), to: [photo])
            preconditionFailure("Недоступний XMP було перезаписано")
        } catch Ratings.Failure.unreadable(let url) { precondition(url == side) }
    }
    try Ratings.write(PhotoMark(rating: 2), to: [photo])
    let original = try Data(contentsOf: side)
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: side.path)
    try expectReadFailure()
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: side.path)
    let after = try Data(contentsOf: side)
    precondition(after == original)

    try fm.removeItem(at: side)
    try fm.createSymbolicLink(atPath: side.path, withDestinationPath: "missing.xmp")
    try expectReadFailure()
    let destination = try fm.destinationOfSymbolicLink(atPath: side.path)
    precondition(destination == "missing.xmp")
}
try checkUnreadableSidecar()

func checkRollbackAndRetry() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let folder = dir.appendingPathComponent("Sorted")
    let photo = dir.appendingPathComponent("IMG.JPG")
    let side = Ratings.sidecar(for: photo)
    try Data([1]).write(to: photo)
    for mode in [Sorter.Mode.move, .copy] {
        do {
            _ = try Sorter.transfer([photo, side], to: folder, mode: mode)
            preconditionFailure("Відсутній XMP мав спричинити відкат")
        } catch {
            precondition(!(error is Sorter.RollbackFailure))
        }
        let contents = try fm.contentsOfDirectory(atPath: folder.path)
        let bytes = try Data(contentsOf: photo)
        precondition(contents.isEmpty && bytes == Data([1]))
    }

    try Data([2]).write(to: side)
    let moved = try Sorter.transfer([photo, side], to: folder, mode: .move)
    try Data([3]).write(to: photo)
    let partial = Sorter.rollback(moved, mode: .move)
    precondition(partial.restored == [side] && partial.failures.map { $0.item.original } == [photo])
    let conflict = try Data(contentsOf: photo)
    precondition(conflict == Data([3]))
    let message = Sorter.RollbackFailure(cause: nil, failures: partial.failures).localizedDescription
    precondition(message.contains(moved[0].movedTo.path))
    try fm.removeItem(at: photo)
    let retry = Sorter.rollback(partial.failures.map { $0.item }, mode: .move)
    precondition(retry.failures.isEmpty && retry.restored == [photo])
    let restored = try Data(contentsOf: photo)
    precondition(restored == Data([1]))
}
try checkRollbackAndRetry()

func checkEmbeddedRating() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let photo = dir.appendingPathComponent("test.jpg")
    try fm.copyItem(at: URL(fileURLWithPath: "docs/screenshot.jpg"), to: photo)
    for mark in [PhotoMark(rating: 4, label: .blue), PhotoMark(rating: 2), PhotoMark()] {
        try Ratings.write(mark, to: [photo])
        precondition(Ratings.read(photo) == mark)
        precondition(!fm.fileExists(atPath: Ratings.sidecar(for: photo).path))
    }
    let other = dir.appendingPathComponent("standalone.png")
    let original = try Data(contentsOf: URL(fileURLWithPath: "Resources/AppIcon.png"))
    try original.write(to: other)
    let mark = PhotoMark(rating: 3)
    try Ratings.write(mark, to: [other])
    let after = try Data(contentsOf: other)
    precondition(after == original && Ratings.read(other) == mark)
}
try checkEmbeddedRating()

@MainActor func checkImageCache() {
    let loader = ImageLoader.shared
    let url = URL(fileURLWithPath: "Resources/AppIcon.png")
    loader.load(url, priority: .normal, wholeFile: true) { _ in
        preconditionFailure("Скасоване завантаження повернуло результат")
    }
    loader.forget(url)
    var images: [LoadedImage] = []
    for _ in 0..<2 {
        loader.load(url, priority: .veryHigh, wholeFile: true) { image in
            if let image { images.append(image) }
        }
    }
    let deadline = Date().addingTimeInterval(5)
    while images.count < 2 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(images.count == 2 && images[0] === images[1])
    precondition(images[0].cachedHistogram == nil)
    precondition(loader.cached(url) === images[0] && ImageLoader.hasNetworkBytes(url))
    if loader.previewMaxPixel >= 1024 {
        var reused = false
        loader.loadFull(url) { reused = $0 === images[0].preview }
        precondition(reused)
    }
    loader.trimCaches(critical: false)
    precondition(loader.cached(url) === images[0] && !ImageLoader.hasNetworkBytes(url))
    loader.trimCaches(critical: true)
    precondition(loader.cached(url) == nil && !ImageLoader.hasNetworkBytes(url))
}
MainActor.assumeIsolated { checkImageCache() }

// Необов’язкові аргументи — зразки CR3 з повнорозмірним JPEG у першій доріжці.
func checkCR3(_ url: URL) throws {
    let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    let info = ImageInfo.make(url: url, source: source, props: props)
    let preview = ImageLoader.cr3Preview(url, props: props, maxPixel: 3420)!
    let side = ImageLoader.previewTarget(fullSide: Int(max(info.pixelSize.width, info.pixelSize.height)), maxPixel: 3420)
    precondition(max(preview.width, preview.height) == side)
    precondition((preview.width > preview.height) == (info.pixelSize.width > info.pixelSize.height))

    let partial = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".CR3")
    defer { try? FileManager.default.removeItem(at: partial) }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let header = try file.read(upToCount: 128 * 1024)!
    try header.write(to: partial)
    precondition(ImageLoader.cr3Preview(partial, props: props, maxPixel: 3420) == nil)
}
for path in CommandLine.arguments.dropFirst() {
    try autoreleasepool { try checkCR3(URL(fileURLWithPath: path)) }
}

func checkSharedXMP() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let raw = dir.appendingPathComponent("IMG.DNG")
    let png = dir.appendingPathComponent("IMG.PNG")
    try Data().write(to: raw)
    try fm.copyItem(at: URL(fileURLWithPath: "Resources/AppIcon.png"), to: png)
    try Ratings.write(PhotoMark(rating: 5), to: [raw])
    let side = Ratings.sidecar(for: raw)
    let original = try Data(contentsOf: side)
    let jpg = dir.appendingPathComponent("IMG.JPG")
    let tiff = dir.appendingPathComponent("IMG.TIFF")
    try fm.copyItem(at: URL(fileURLWithPath: "docs/screenshot.jpg"), to: jpg)
    try Data().write(to: tiff)
    func protected(_ photo: URL) throws {
        precondition(Ratings.read(photo).rating != 5)
        precondition(Ratings.Sidecars().includingSidecars([photo]) == [photo])
        do {
            try Ratings.write(PhotoMark(rating: 1), to: [photo])
            preconditionFailure("Запис у спільний XMP")
        } catch Ratings.Failure.ambiguous(let url) { precondition(url == side) }
        let bytes = try Data(contentsOf: side)
        precondition(bytes == original)
    }
    try protected(png)
    try protected(tiff)
    let folder = dir.appendingPathComponent("Sorted")
    let moved = try Sorter.transfer(Ratings.Sidecars().includingSidecars([png]), to: folder, mode: .move)
    for frame in [[jpg, raw], [raw, jpg]] {
        let group = Ratings.Sidecars().includingSidecars(frame)
        precondition(group == frame + [side])
        let transfers = try Sorter.transfer(group, to: folder, mode: .move)
        precondition(transfers.allSatisfy { $0.movedTo.deletingPathExtension().lastPathComponent == "IMG (2)" })
        precondition(Sorter.rollback(transfers, mode: .move).failures.isEmpty)
    }
    precondition(Sorter.rollback(moved, mode: .move).failures.isEmpty)
    let extra = dir.appendingPathComponent("IMG.JPEG")
    try Data().write(to: extra)
    precondition(Ratings.Sidecars().includingSidecars([jpg]) == [jpg])
    let second = dir.appendingPathComponent("IMG.CR3")
    try Data().write(to: second)
    try protected(raw)
    for file in [raw, second, extra, jpg] { try fm.removeItem(at: file) }
    try protected(png)
    try fm.removeItem(at: png)
    precondition(Ratings.read(tiff).rating == 5)
    precondition(Ratings.Sidecars().includingSidecars([tiff]) == [tiff, side])
}
try checkSharedXMP()

func checkRatingRollback() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let raw = dir.appendingPathComponent("pair.DNG")
    let jpg = dir.appendingPathComponent("pair.JPG")
    let side = Ratings.sidecar(for: raw)
    try Data().write(to: raw)
    let broken = Data([0xff, 0xd8, 0xff])
    let previous = PhotoMark(rating: 2, label: .green)
    for targets in [[raw, jpg], [jpg, raw]] {
        try broken.write(to: jpg)
        func expectFailure(_ mark: PhotoMark) throws {
            do {
                try Ratings.write(mark, to: targets)
                preconditionFailure("Запис у пошкоджений JPEG")
            } catch Ratings.Failure.unreadable(let url) { precondition(url == jpg) }
            let bytes = try Data(contentsOf: jpg)
            precondition(bytes == broken)
        }
        try expectFailure(previous)
        precondition(!fm.fileExists(atPath: side.path))
        try Ratings.write(previous, to: [raw])
        let original = try Data(contentsOf: side)
        for mark in [PhotoMark(rating: 5), PhotoMark()] {
            try expectFailure(mark)
            let restored = try Data(contentsOf: side)
            precondition(restored == original && Ratings.read(raw) == previous)
        }
        try Data(contentsOf: URL(fileURLWithPath: "docs/screenshot.jpg")).write(to: jpg)
        let updated = PhotoMark(rating: 4, label: .blue)
        try Ratings.write(updated, to: targets)
        precondition(Ratings.read(raw) == updated && Ratings.read(jpg) == updated)
        try fm.removeItem(at: side)
    }
}
try checkRatingRollback()

func checkUpdateDigest() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("abc".utf8).write(to: file)
    let valid = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    try Updater.verify(file, digest: valid)
    try Updater.verify(file, digest: valid.uppercased())
    let invalid: [String?] = [nil, "", "sha512:" + valid.dropFirst(7), String(valid.dropLast()), valid.dropLast() + "g"]
    for digest in invalid {
        do {
            try Updater.verify(file, digest: digest)
            preconditionFailure("Некоректна SHA-256")
        } catch { precondition((error as NSError).code == 3) }
    }
    try Data("abcd".utf8).write(to: file)
    do {
        try Updater.verify(file, digest: valid)
        preconditionFailure("Підмінений архів")
    } catch { precondition((error as NSError).code == 2) }
}
try checkUpdateDigest()

// Чужі мітки, «відхилено» і різні стилі запису XMP.
func checkForeignXMP() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let raw = dir.appendingPathComponent("IMG.DNG")
    let side = Ratings.sidecar(for: raw)
    try Data().write(to: raw)
    let ns = "http://ns.adobe.com/xap/1.0/"
    func rate(_ descriptions: String, _ mark: PhotoMark) throws -> String {
        try Data("<?xpacket begin='\u{FEFF}' id='W5M0MpCehiHzreSzNTczkc9d'?>\n<x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>\(descriptions)</rdf:RDF></x:xmpmeta>\n<?xpacket end='w'?>".utf8).write(to: side)
        try Ratings.write(mark, to: [raw])
        precondition(Ratings.read(raw) == mark)
        return try String(contentsOf: side, encoding: .utf8)
    }
    let purple = try rate("<rdf:Description xmlns:xmp='\(ns)' xmp:Label=\"Purple\" xmp:Rating=\"2\"/>", PhotoMark(rating: 4))
    precondition(purple.contains("xmp:Label=\"Purple\""))
    let rejected = try rate("<rdf:Description xmlns:xmp='\(ns)' xmp:Rating='-1'/>", PhotoMark(label: .red))
    precondition(rejected.contains("xmp:Rating='-1'"))
    let exifTool = "<rdf:Description rdf:about='' xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:format>x</dc:format></rdf:Description>"
        + "<rdf:Description rdf:about='' xmlns:xmp='\(ns)'><xmp:CreatorTool>t</xmp:CreatorTool></rdf:Description>"
    for old in [exifTool, "<rdf:Description xmlns:xap='\(ns)' xap:Rating='2'/>", "<rdf:Description xmlns:xmp='\(ns)' xmp:Rating='2'/>",
                "<rdf:Description xmlns:xmp='\(ns)'><xmp:Rating>2</xmp:Rating></rdf:Description>"] {
        _ = try rate(old, PhotoMark(rating: 4, label: .blue))
        _ = try rate(old, PhotoMark())
    }

    // Оцінка всередині PNG: після прибирання не повертається
    let png = dir.appendingPathComponent("embedded.png")
    let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: "Resources/AppIcon.png") as CFURL, nil)!
    let meta = CGImageMetadataCreateMutable()
    CGImageMetadataSetValueWithPath(meta, nil, "xmp:Rating" as CFString, "3" as CFString)
    let dest = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImageAndMetadata(dest, CGImageSourceCreateImageAtIndex(source, 0, nil)!, meta, nil)
    precondition(CGImageDestinationFinalize(dest) && Ratings.read(png).rating == 3)
    for rating in [0, 5, 0] {
        try Ratings.write(PhotoMark(rating: rating), to: [png])
        precondition(Ratings.read(png).rating == rating)
    }

    // JPEG за посиланням: оцінка йде в сам файл, посилання лишається
    let jpg = dir.appendingPathComponent("real.jpg"), link = dir.appendingPathComponent("link.jpg")
    try fm.copyItem(at: URL(fileURLWithPath: "docs/screenshot.jpg"), to: jpg)
    try fm.createSymbolicLink(at: link, withDestinationURL: jpg)
    try Ratings.write(PhotoMark(rating: 5), to: [link])
    let target = try fm.destinationOfSymbolicLink(atPath: link.path)
    precondition(target == jpg.path && Ratings.read(jpg).rating == 5)
}
try checkForeignXMP()

func checkFileStamp() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
    defer { try? FileManager.default.removeItem(at: file) }
    let data = try Data(contentsOf: URL(fileURLWithPath: "docs/screenshot.jpg"))
    try data.write(to: file)
    let image = ImageLoader.decodePreview(url: file, maxPixel: 200)!
    precondition(FileStamp.read(file) == image.stamp)
    try (data + [0]).write(to: file)
    precondition(FileStamp.read(file) != image.stamp)
    precondition(ImageLoader.decodePreview(url: file, maxPixel: 200)!.stamp == FileStamp.read(file))
    try FileManager.default.removeItem(at: file)
    precondition(FileStamp.read(file) == nil)
}
try checkFileStamp()

let names = { (list: [Int]) in list.map { URL(fileURLWithPath: "/IMG_\($0).CR3") } }
precondition(ViewerWindowController.merging(names([10, 2, 3]), into: names([1, 3, 9, 11])) == names([1, 2, 3, 9, 10, 11]))

// Повний RAW має завантажуватись повторно, навіть коли прев’ю залишилось у кеші.
func checkDevelopedZoom(_ url: URL) {
    let loader = ImageLoader.shared
    func loadFullTwice() {
        var results: [CGImage] = []
        for _ in 0..<2 {
            loader.loadDevelopedFull(url) { if let image = $0 { results.append(image) } }
        }
        let deadline = Date().addingTimeInterval(15)
        while results.count < 2 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(results.count == 2 && results[0] === results[1])
        precondition(loader.developedFull(url) === results[0])
    }
    loadFullTwice()
    loader.trimCaches(critical: false)
    precondition(loader.cachedDeveloped(url) != nil && loader.developedFull(url) == nil)
    loadFullTwice()
    loader.trimCaches(critical: true)
    precondition(loader.cachedDeveloped(url) == nil && loader.developedFull(url) == nil)
}
if let path = CommandLine.arguments.dropFirst().first {
    checkDevelopedZoom(URL(fileURLWithPath: path))
}
