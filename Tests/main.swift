import Foundation
import ImageIO

// swiftc $(find Sources/FstnView -name '*.swift' ! -name main.swift) Tests/main.swift -o /tmp/fstn-tests && /tmp/fstn-tests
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

func checkUnreadableSidecar() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let photo = dir.appendingPathComponent("IMG.DNG")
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
    let other = dir.appendingPathComponent("test.png")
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
    loader.forget(url)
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
