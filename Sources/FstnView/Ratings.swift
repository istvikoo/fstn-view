import AppKit
import ImageIO

/// Кольорова мітка, як у Lightroom (клавіші 6–9). Назви в XMP — англійські, їх читають
/// Lightroom, Bridge і Capture One.
enum ColorLabel: String, CaseIterable {
    case red = "Red", yellow = "Yellow", green = "Green", blue = "Blue"

    var title: String {
        switch self {
        case .red: return L("Червона")
        case .yellow: return L("Жовта")
        case .green: return L("Зелена")
        case .blue: return L("Синя")
        }
    }

    var color: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1)
        case .yellow: return NSColor(srgbRed: 1, green: 0.84, blue: 0.04, alpha: 1)
        case .green: return NSColor(srgbRed: 0.2, green: 0.85, blue: 0.3, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.25, green: 0.55, blue: 1, alpha: 1)
        }
    }
}

/// Оцінка (0–5 зірок) і кольорова мітка фото.
struct PhotoMark: Equatable {
    var rating = 0
    var label: ColorLabel?

    var stars: String { rating > 0 ? String(repeating: "★", count: rating) : "" }
}

/// Читання і запис оцінок у XMP, щоб їх бачили Lightroom, Bridge і Capture One:
/// - RAW — у файл-супутник `IMG_0001.xmp` поруч (наявний файл Lightroom лише доповнюється);
/// - JPEG — у сам файл без перекодування, інші формати — у власний XMP
enum Ratings {
    enum Failure: LocalizedError {
        case unreadable(URL), unwritable(URL), ambiguous(URL)
        case rollback(Error, Error)
        var errorDescription: String? {
            switch self {
            case .rollback(let cause, let error):
                return cause.localizedDescription + "\n" + L("Не вдалося відновити XMP") + "\n" + error.localizedDescription
            case .ambiguous(let u): return L("Неможливо однозначно визначити власника «%@»", u.lastPathComponent)
            case .unreadable(let u): return L("Не вдалося прочитати «%@»", u.lastPathComponent)
            case .unwritable(let u): return L("Не вдалося записати «%@»", u.lastPathComponent)
            }
        }
    }

    static func sidecar(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("xmp")
    }

    // Один знімок папки на пакет. Список у вікні під час відкриття ще може бути неповним.
    final class Sidecars {
        private var folders: [URL: [String: [String]]] = [:]

        func owned(by photo: URL) -> URL? {
            let folder = photo.deletingLastPathComponent()
            if folders[folder] == nil {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
                folders[folder] = Dictionary(grouping: names) { ($0 as NSString).deletingPathExtension.lowercased() }
            }
            let key = photo.deletingPathExtension().lastPathComponent.lowercased()
            let names = folders[folder]?[key] ?? []
            let images = names.filter { ImageLoader.isSupported(fileName: $0) }
            let raws = images.filter { ImageLoader.isRaw(folder.appendingPathComponent($0, isDirectory: false)) }
            let owners = raws.isEmpty ? images : raws
            guard owners == [photo.lastPathComponent] else { return nil }
            let sides = names.filter { ($0 as NSString).pathExtension.lowercased() == "xmp" }
            guard sides.count <= 1 else { return nil }
            return sides.first.map { folder.appendingPathComponent($0, isDirectory: false) } ?? sidecar(for: photo)
        }

        func includingSidecars(_ photos: [URL]) -> [URL] {
            let sides = Set(photos.compactMap(owned)).filter { FileManager.default.fileExists(atPath: $0.path) }
            return photos + sides.sorted { $0.path < $1.path }
        }
    }

    // MARK: - Читання

    private static func hasSidecarCandidate(_ url: URL) -> Bool {
        let side = sidecar(for: url)
        if FileManager.default.fileExists(atPath: side.path) { return true }
        return (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames != false
    }

    static func read(_ url: URL, sidecars: Sidecars = Sidecars()) -> PhotoMark {
        if hasSidecarCandidate(url),
           let side = sidecars.owned(by: url),
           let data = try? Data(contentsOf: side), let meta = metadata(data) {
            return mark(from: meta)
        }
        return readEmbedded(url)
    }

    private static func readEmbedded(_ url: URL) -> PhotoMark {
        // Фото ще в хмарі — не завантажуємо його заради оцінки (лише .xmp поруч, якщо є)
        guard !ImageLoader.isCloudOnly(url),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return PhotoMark() }
        return mark(from: meta)
    }

    /// Готує XMP лише для читання: ImageIO не розуміє одинарних лапок в обгортці (так пише ExifTool),
    /// а на macOS 15 — ще й рядків <?xpacket …?> навколо неї.
    private static func metadata(_ xmp: Data) -> CGImageMetadata? {
        var text = String(decoding: xmp, as: UTF8.self)
            .replacingOccurrences(of: "xmlns:x='adobe:ns:meta/'", with: "xmlns:x=\"adobe:ns:meta/\"")
        if let start = text.range(of: "<x:xmpmeta"), let end = text.range(of: "</x:xmpmeta>", options: .backwards),
           start.lowerBound < end.lowerBound {
            text = String(text[start.lowerBound..<end.upperBound])
        }
        return CGImageMetadataCreateFromXMPData(Data(text.utf8) as CFData)
    }

    private static func mark(from meta: CGImageMetadata) -> PhotoMark {
        func value(_ path: String) -> String? {
            CGImageMetadataCopyStringValueWithPath(meta, nil, path as CFString) as String?
        }
        let rating = value("xmp:Rating").flatMap { Int($0) }.map { min(max($0, 0), 5) } ?? 0
        let label = value("xmp:Label").flatMap { name in
            ColorLabel.allCases.first { $0.rawValue.caseInsensitiveCompare(name) == .orderedSame }
        }
        return PhotoMark(rating: rating, label: label)
    }

    // MARK: - Запис

    /// Записує оцінку в усі файли кадру (напр. IMG_0001.CR3 + IMG_0001.JPG).
    static func write(_ mark: PhotoMark, to files: [URL]) throws {
        guard let first = files.first else { return }
        let raw = files.first(where: ImageLoader.isRaw)
        let photo = files.first { !ImageLoader.isRaw($0) }
        guard files.count == 1 || (files.count == 2 && raw != nil && photo != nil) else {
            throw Failure.unwritable(first)
        }

        // JPEG замінюємо останнім в обох порядках пари. Для відкату достатньо зберегти малий XMP.
        let side = Sidecars().owned(by: raw ?? first)
        var undo: (() throws -> Void)?
        if let side, raw != nil || FileManager.default.fileExists(atPath: side.path) {
            undo = try writeSidecar(mark, to: side, of: raw ?? first)
        } else if let raw {
            throw Failure.ambiguous(sidecar(for: raw))
        }
        guard let photo else { return }
        do {
            if try writeEmbedded(mark, to: photo) { return }
            if raw != nil { throw Failure.unreadable(photo) }
            guard let side else { throw Failure.ambiguous(sidecar(for: photo)) }
            if undo == nil { _ = try writeSidecar(mark, to: side, of: photo) }
        } catch {
            let cause = error
            do { try undo?() } catch {
                throw Failure.rollback(cause, error)
            }
            throw cause
        }
    }

    // MARK: Файл-супутник .xmp

    private static let xmpNS = "http://ns.adobe.com/xap/1.0/"

    private static func writeSidecar(_ mark: PhotoMark, to url: URL, of photo: URL) throws -> () throws -> Void {
        var original: Data?
        var text: String
        do {
            let data = try Data(contentsOf: url)
            // Наявний файл (напр. від Lightroom з налаштуваннями проявки) — міняємо лише
            // xmp:Rating і xmp:Label, решту лишаємо як є.
            guard let existing = String(data: data, encoding: .utf8) else { throw Failure.unreadable(url) }
            original = data
            text = existing
        } catch {
            // Навіть обірване символічне посилання не можна замінювати новим XMP.
            let failure = error as NSError
            var info = stat()
            guard failure.domain == NSCocoaErrorDomain, failure.code == NSFileReadNoSuchFileError,
                  lstat(url.path, &info) == -1, errno == ENOENT else { throw Failure.unreadable(url) }
            text = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="fstn view">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about=""
                xmlns:xmp="\(xmpNS)"/>
             </rdf:RDF>
            </x:xmpmeta>

            """
        }
        text = apply(mark, to: text)
        // Порожній супутник не читається, і повернулась би оцінка з самого фото: пишемо явний нуль
        if mark == PhotoMark(), metadata(Data(text.utf8)) == nil,
           readEmbedded(photo) != PhotoMark() {
            text = setProperty("Rating", "0", in: text)
        }

        // Перевіряємо, що файл лишився правильним XMP і містить саме те, що ми записали
        guard verify(text, has: mark), let data = text.data(using: .utf8) else { throw Failure.unwritable(url) }
        // Наш власний супутник без оцінки і мітки більше не потрібен
        if mark == PhotoMark(), text.contains("x:xmptk=\"fstn view\""),
           metadata(data) == nil {
            guard let original else { return {} }
            try FileManager.default.removeItem(at: url)
            return { try original.write(to: url, options: .withoutOverwriting) }
        }
        if original == data { return {} }
        do { try data.write(to: url, options: .atomic) } catch { throw Failure.unwritable(url) }
        return {
            // Під час запису JPEG інша програма могла змінити XMP.
            guard try Data(contentsOf: url) == data else { throw Failure.unwritable(url) }
            if let original {
                try original.write(to: url, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Міняє лише те, що відрізняється: мітки й оцінки, яких ми не показуємо
    /// (фіолетова, власна назва, «відхилено» −1), лишаються у файлі.
    private static func apply(_ mark: PhotoMark, to text: String) -> String {
        let old = metadata(Data(text.utf8)).map { self.mark(from: $0) } ?? PhotoMark()
        var text = text
        if old.rating != mark.rating {
            text = setProperty("Rating", mark.rating > 0 ? String(mark.rating) : nil, in: text)
        }
        if old.label != mark.label { text = setProperty("Label", mark.label?.rawValue, in: text) }
        return text
    }

    /// Ставить або прибирає xmp:<name> у тексті XMP (атрибут або елемент).
    /// Префікс беремо з файлу: старі програми пишуть xap: замість xmp:.
    private static func setProperty(_ name: String, _ value: String?, in text: String) -> String {
        var text = text
        let declaration = "xmlns:[\\w.-]+\\s*=\\s*[\"']\(NSRegularExpression.escapedPattern(for: xmpNS))[\"']"
        let prefix = text.range(of: declaration, options: .regularExpression)
            .map { text[$0].dropFirst("xmlns:".count).prefix { $0 != "=" && !$0.isWhitespace } }.map(String.init) ?? "xmp"
        let attribute = "\\s+\(prefix):\(name)\\s*=\\s*(\"[^\"]*\"|'[^']*')"
        let element = "\\s*<\(prefix):\(name)>[^<]*</\(prefix):\(name)>"
        let attrNew = value.map { "\n   \(prefix):\(name)=\"\($0)\"" } ?? ""
        let elemNew = value.map { "\n   <\(prefix):\(name)>\($0)</\(prefix):\(name)>" } ?? ""
        if text.range(of: attribute, options: .regularExpression) != nil {
            return text.replacingOccurrences(of: attribute, with: attrNew, options: .regularExpression)
        }
        if text.range(of: element, options: .regularExpression) != nil {
            return text.replacingOccurrences(of: element, with: elemNew, options: .regularExpression)
        }
        guard value != nil, let open = text.range(of: "<rdf:Description") else { return text }
        var insert = attrNew
        // Простір імен може бути оголошений лише в іншому rdf:Description (так пише ExifTool)
        let tag = text[open.lowerBound...].prefix { $0 != ">" }
        if tag.range(of: "xmlns:\(prefix)\\s*=", options: .regularExpression) == nil {
            insert = "\n   xmlns:\(prefix)=\"\(xmpNS)\"" + insert
        }
        text.insert(contentsOf: insert, at: open.upperBound)
        return text
    }

    // MARK: Усередині JPEG

    private static let xmpHeader = Array("http://ns.adobe.com/xap/1.0/".utf8) + [0]

    /// Міняє лише блок XMP усередині JPEG, решта файлу (EXIF з даними камери, MPF, саме зображення)
    /// лишається байт у байт. false — це не JPEG, тоді пишемо .xmp-супутник.
    private static func writeEmbedded(_ mark: PhotoMark, to photo: URL) throws -> Bool {
        let url = photo.resolvingSymlinksInPath()       // підміняємо сам файл, а не посилання на нього
        var bytes: Data
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard try file.read(upToCount: 2) == Data([0xFF, 0xD8]) else { return false }
            try file.seek(toOffset: 0)
            guard let data = try file.readToEnd(), data.count > 4 else { throw Failure.unreadable(url) }
            bytes = data
        } catch { throw Failure.unreadable(url) }

        // Сегменти до початку зображення (SOS)
        var i = 2
        var xmpRange: Range<Int>?          // увесь сегмент APP1 з XMP
        var insertAt = 2                   // куди вставити новий XMP: після APP0 / EXIF
        while i + 4 <= bytes.count, bytes[i] == 0xFF {
            let marker = bytes[i + 1]
            if marker == 0xDA || marker == 0xD9 { break }
            let length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            let end = i + 2 + length
            guard length >= 2, end <= bytes.count else { throw Failure.unreadable(url) }
            if marker == 0xE1, Array(bytes[(i + 4)..<min(end, i + 4 + xmpHeader.count)]) == xmpHeader {
                xmpRange = i..<end
            }
            if marker == 0xE0 || (marker == 0xE1 && xmpRange?.lowerBound != i) { insertAt = end }
            i = end
        }

        var packet: String
        if let r = xmpRange {
            let body = Data(bytes[(r.lowerBound + 4 + xmpHeader.count)..<r.upperBound])
            guard let text = String(data: body, encoding: .utf8) else { throw Failure.unreadable(url) }
            packet = text
        } else {
            guard mark != PhotoMark() else { return true }      // нічого прибирати
            packet = emptyPacket
        }
        packet = apply(mark, to: packet)
        guard verify(packet, has: mark) else { throw Failure.unwritable(url) }

        let payload = xmpHeader + Array(packet.utf8)
        guard payload.count + 2 <= 0xFFFF else { throw Failure.unwritable(url) }
        let segment: [UInt8] = [0xFF, 0xE1, UInt8((payload.count + 2) >> 8), UInt8((payload.count + 2) & 0xFF)] + payload
        bytes.replaceSubrange(xmpRange ?? (insertAt..<insertAt), with: segment)

        // Пишемо в тимчасовий файл поруч, перевіряємо і лише тоді підміняємо оригінал
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).fstn-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: temp) }
        do { try bytes.write(to: temp) } catch { throw Failure.unwritable(url) }
        guard let check = CGImageSourceCreateWithURL(temp as CFURL, nil),
              let original = CGImageSourceCreateWithURL(url as CFURL, nil),
              size(of: check) != nil, size(of: check) == size(of: original) else { throw Failure.unwritable(url) }
        let checkMeta = CGImageSourceCopyMetadataAtIndex(check, 0, nil)
        guard checkMeta.map({ self.mark(from: $0) }) ?? PhotoMark() == mark else { throw Failure.unwritable(url) }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } catch {
            throw Failure.unwritable(url)
        }
        return true
    }

    private static var emptyPacket: String {
        """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="fstn view">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="\(xmpNS)"/>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }

    /// XMP після правки читається і містить саме цю оцінку. Якщо після видалення оцінки
    /// в описі не лишилось жодної властивості, ImageIO такий XMP не читає — тоді досить,
    /// що тегів оцінки в тексті вже немає.
    private static func verify(_ text: String, has mark: PhotoMark) -> Bool {
        guard let data = text.data(using: .utf8) else { return false }
        if let meta = metadata(data) { return self.mark(from: meta) == mark }
        return mark == PhotoMark() && !text.contains(":Rating") && !text.contains(":Label")
    }

    private static func size(of source: CGImageSource) -> [Int]? {
        guard let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return [w, h]
    }
}
