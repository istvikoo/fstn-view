import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Готове до показу зображення: зменшена до розміру екрана копія + метадані.
final class LoadedImage {
    let url: URL
    let preview: CGImage
    /// Розмір оригіналу в пікселях (з урахуванням орієнтації).
    let displaySize: CGSize
    let info: ImageInfo
    /// Дата й розмір файлу, з якого це декодовано.
    var stamp: FileStamp
    @MainActor var cachedHistogram: Histogram?
    let decodeTime: Double
    /// RAW, у якого вбудований JPEG замалий (напр. Sony ARW — 1616 px), тому показано проявлений RAW.
    let isDevelopedRAW: Bool

    init(url: URL, preview: CGImage, displaySize: CGSize, info: ImageInfo, decodeTime: Double,
         isDevelopedRAW: Bool = false) {
        self.isDevelopedRAW = isDevelopedRAW
        self.url = url
        self.preview = preview
        self.displaySize = displaySize
        self.info = info
        self.stamp = FileStamp(modified: info.modified, size: info.fileSize)
        self.decodeTime = decodeTime
    }

    var cost: Int { preview.bytesPerRow * preview.height }

    /// Те саме зображення під іншим кадром (проявлений RAW пари показується як її JPEG).
    func shown(as url: URL) -> LoadedImage {
        LoadedImage(url: url, preview: preview, displaySize: displaySize, info: info,
                    decodeTime: decodeTime)
    }
}

struct FileStamp: Equatable {
    let modified: Date?
    let size: Int64?

    /// Читає диск. nil — файлу немає або він недоступний.
    static func read(_ url: URL) -> FileStamp? {
        var url = url
        url.removeAllCachedResourceValues()
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
        return FileStamp(modified: v.contentModificationDate, size: v.fileSize.map { Int64($0) })
    }
}

/// Перший, швидкий етап показу: менша роздільність, поки декодується чітке прев'ю.
struct QuickPreview {
    let url: URL
    let image: CGImage
    let displaySize: CGSize
    let info: ImageInfo
    let decodeTime: Double
}

/// Швидке завантаження: декодування одразу під розмір екрана, кеш і попереднє завантаження сусідніх файлів.
final class ImageLoader {
    static let shared = ImageLoader()

    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)

    private init() {
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            self.trimCaches(critical: self.pressure.data.contains(.critical))
        }
        pressure.activate()
    }

    func trimCaches(critical: Bool) {
        fullCache.removeAllObjects()
        rawFullCache.removeAllObjects()
        Self.networkBytes.removeAllObjects()
        if critical {
            cache.removeAllObjects()
            rawCache.removeAllObjects()
            ThumbnailCache.shared.removeAll()
        }
    }

    /// Розширення, які вміє читати ImageIO на цій системі (JPEG, PNG, HEIC, WebP, AVIF, RAW тощо).
    static let supportedExtensions: Set<String> = {
        let ids = (CGImageSourceCopyTypeIdentifiers() as? [String]) ?? []
        var exts = Set<String>()
        for id in ids {
            guard let type = UTType(id) else { continue }
            for ext in type.tags[.filenameExtension] ?? [] { exts.insert(ext.lowercased()) }
        }
        exts.remove("pdf")
        return exts
    }()

    /// Розширення RAW-форматів (CR3, CR2, NEF, ARW, DNG…). Рахується один раз: перевірка «чи це RAW»
    /// викликається для кожного файлу папки, а створення UTType для кожного виклику повільне.
    /// (Тип береться за розширенням, як у Finder: .tif — це TIFF, хоч якийсь RAW-формат теж його оголошує.)
    private static let rawExtensions: Set<String> = supportedExtensions.filter {
        UTType(filenameExtension: $0)?.conforms(to: .rawImage) ?? false
    }

    static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func isSupported(fileName: String) -> Bool {
        supportedExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    /// Вміст папки одним проходом readdir: лише імена і чи це папка, без окремого запиту
    /// про кожен файл. На мережевому диску це в десятки разів швидше, ніж FileManager
    /// (500 файлів: 0,6 с замість 20 с). Приховані (з крапкою) пропускаються.
    static func directoryEntries(_ folder: URL) -> [(name: String, isFolder: Bool)] {
        guard let dir = opendir(folder.path) else { return [] }
        defer { closedir(dir) }
        var entries: [(name: String, isFolder: Bool)] = []
        while let entry = readdir(dir) {
            var raw = entry.pointee.d_name
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &raw) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard !name.hasPrefix(".") else { continue }
            let isFolder: Bool
            switch Int32(entry.pointee.d_type) {
            case DT_DIR: isFolder = true
            case DT_REG: isFolder = false
            case DT_LNK, DT_UNKNOWN:
                var st = stat()
                isFolder = stat(folder.appendingPathComponent(name).path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            default: continue
            }
            entries.append((name, isFolder))
        }
        return entries
    }

    static func isRaw(_ url: URL) -> Bool {
        rawExtensions.contains(url.pathExtension.lowercased())
    }

    /// Файл лише в хмарі (Google Drive, iCloud, Dropbox…): на Mac є тільки назва, а вміст
    /// система завантажить з інтернету при першому читанні. Такі файли не читаємо наперед.
    static func isCloudOnly(_ url: URL) -> Bool {
        // Такі файли бувають лише в папках хмарних сервісів; деінде (напр. на мережевому диску,
        // де кожен запит до файлу йде через мережу) навіть не перевіряємо
        let path = url.path
        guard cloudRoots.contains(where: { path.hasPrefix($0) }) else { return false }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return st.st_flags & UInt32(SF_DATALESS) != 0
    }

    private static let cloudRoots: [String] = {
        let home = NSHomeDirectory()
        return [home + "/Library/CloudStorage/", home + "/Library/Mobile Documents/"]
    }()

    /// Папка на мережевому диску (SMB, AFP, NFS…): кожне читання йде через мережу.
    static func isNetworkVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
    }

    // MARK: - Файли з мережевого диска

    /// Вміст фото з мережевого диска, прочитаний одним шматком. З нього робиться і прев'ю,
    /// і оригінал для зуму — без другого читання через мережу.
    private static let networkBytes: NSCache<NSURL, NSData> = {
        let c = NSCache<NSURL, NSData>()
        c.totalCostLimit = 300 * 1024 * 1024
        return c
    }()

    static func hasNetworkBytes(_ url: URL) -> Bool { networkBytes.object(forKey: url as NSURL) != nil }

    /// Уже прочитаний вміст фото з мережевого диска (для мініатюри — без нового читання).
    static func networkData(_ url: URL) -> Data? { networkBytes.object(forKey: url as NSURL) as Data? }

    private static func source(for url: URL, data: Data? = nil) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let data = data ?? networkData(url) {
            return CGImageSourceCreateWithData(data as CFData, options)
        }
        return CGImageSourceCreateWithURL(url as CFURL, options)
    }

    /// Миттєве прев'ю для мережевого диска: лише маленька картинка з початку файлу
    /// (кілька десятків КБ замість усього фото). nil — якщо її у файлі немає.
    static func decodeEmbeddedQuick(url: URL) -> QuickPreview? {
        let start = CFAbsoluteTimeGetCurrent()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let info = ImageInfo.make(url: url, source: source, props: props)
        // Без «FromImage…» ImageIO віддає лише вбудоване прев'ю і не читає саме фото
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return QuickPreview(url: url, image: image, displaySize: displaySize(info: info, image: image), info: info,
                            decodeTime: CFAbsoluteTimeGetCurrent() - start)
    }

    /// Скільки зображень у папці (без сортування — для панелі папок).
    static func countImages(in folder: URL) -> Int {
        if isNetworkVolume(folder) {
            return directoryEntries(folder).reduce(0) { $0 + (!$1.isFolder && isSupported(fileName: $1.name) ? 1 : 0) }
        }
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                   options: [.skipsHiddenFiles])) ?? []
        return items.reduce(0) { $0 + (isSupported($1) ? 1 : 0) }
    }

    static func listImages(in folder: URL) -> [URL] {
        if isNetworkVolume(folder) {
            return directoryEntries(folder)
                .filter { !$0.isFolder && isSupported(fileName: $0.name) }
                .map(\.name)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { folder.appendingPathComponent($0, isDirectory: false) }
        }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )) ?? []
        return items
            // Папка з назвою на кшталт «x.jpg» — не фото
            .filter { !$0.hasDirectoryPath && isSupported($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Найбільша сторона прев'ю: розмір найбільшого екрана в фізичних пікселях.
    let previewMaxPixel: Int = {
        let side = NSScreen.screens
            .map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }
            .max() ?? 3000
        return Int(side)
    }()

    /// Маленькі прев'ю: не більше двох читань одразу, непотрібні скасовуються.
    let quickQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FstnView.quick"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInteractive
        return q
    }()

    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FstnView.decode"
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInitiated
        return q
    }()

    private let fullQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FstnView.full"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private let cache: NSCache<NSURL, LoadedImage> = {
        let c = NSCache<NSURL, LoadedImage>()
        c.totalCostLimit = 500 * 1024 * 1024
        return c
    }()

    private let fullCache: NSCache<NSURL, CGImage> = {
        let c = NSCache<NSURL, CGImage>()
        c.totalCostLimit = 600 * 1024 * 1024
        return c
    }()

    private final class Pending<Value> {
        let op: Operation
        var callbacks: [(Value?) -> Void] = []
        init(op: Operation) { self.op = op }
    }

    private var pending: [URL: Pending<LoadedImage>] = [:]
    private struct FullPending {
        let url: URL
        let token: UUID
        let op: Operation
        var callbacks: [(CGImage?) -> Void]
    }

    /// Запит оригіналу для кожного «слота»: 0 — головне фото, 1 — друге фото в режимі порівняння.
    private var fullPendings: [Int: FullPending] = [:]

    // MARK: - Прев'ю (викликати з головного потоку)

    /// Прибрати файл з кешу (після видалення).
    func forget(_ url: URL) {
        cache.removeObject(forKey: url as NSURL)
        Self.networkBytes.removeObject(forKey: url as NSURL)
        fullCache.removeObject(forKey: url as NSURL)
        rawCache.removeObject(forKey: url as NSURL)
        rawFullCache.removeObject(forKey: url as NSURL)
        pending.removeValue(forKey: url)?.op.cancel()
        if let entry = rawPending.removeValue(forKey: url) {
            entry.op.cancel()
            entry.callbacks.forEach { $0(nil) }
        }
        for (slot, request) in fullPendings where request.url == url {
            request.op.cancel()
            fullPendings[slot] = nil
        }
    }

    func cached(_ url: URL) -> LoadedImage? {
        cache.object(forKey: url as NSURL)
    }

    /// onQuick — якщо задано, спершу швидко (~30 мс) віддається прев'ю в меншій роздільності,
    /// а потім, як завжди, чітке через completion.
    /// wholeFile — файл з мережевого диска: читаємо його цілком одним шматком.
    func load(_ url: URL, priority: Operation.QueuePriority, wholeFile: Bool = false,
              onQuick: ((QuickPreview) -> Void)? = nil,
              completion: ((LoadedImage?) -> Void)?) {
        if let hit = cache.object(forKey: url as NSURL) {
            completion?(hit)
            return
        }
        if let p = pending[url] {
            if let completion { p.callbacks.append(completion) }
            if priority.rawValue > p.op.queuePriority.rawValue { p.op.queuePriority = priority }
            return
        }

        let maxPixel = previewMaxPixel
        let op = BlockOperation()
        let entry = Pending<LoadedImage>(op: op)
        if let completion { entry.callbacks.append(completion) }

        // Швидке прев'ю декодується паралельно з чітким, щоб не затримувати його
        if let onQuick {
            quickQueue.addOperation { [weak self, weak entry] in
                guard entry != nil, let quick = ImageLoader.decodeQuick(url: url, maxPixel: maxPixel) else { return }
                DispatchQueue.main.async {
                    guard let entry, self?.pending[url] === entry else { return }
                    onQuick(quick)
                }
            }
        }
        op.addExecutionBlock { [weak self, weak entry] in
            let data = wholeFile && !Self.isRaw(url) && !Self.hasNetworkBytes(url) ? try? Data(contentsOf: url) : nil
            let result = ImageLoader.decodePreview(url: url, maxPixel: maxPixel, data: data)
            DispatchQueue.main.async {
                guard let self, let entry, self.pending[url] === entry else { return }
                self.pending[url] = nil
                if let data { Self.networkBytes.setObject(data as NSData, forKey: url as NSURL, cost: data.count) }
                if let result { self.cache.setObject(result, forKey: url as NSURL, cost: result.cost) }
                entry.callbacks.forEach { $0(result) }
            }
        }
        op.queuePriority = priority
        pending[url] = entry
        queue.addOperation(op)
    }

    /// Скасовує ще не розпочаті завантаження, які вже не потрібні (користувач швидко гортає).
    func cancelPending(keeping keep: Set<URL>) {
        for (url, entry) in pending where !keep.contains(url) && !entry.op.isExecuting && !entry.op.isFinished {
            entry.op.cancel()
            pending[url] = nil
        }
    }

    // MARK: - Проявка RAW (клавіша A)

    private let rawCache: NSCache<NSURL, LoadedImage> = {
        let c = NSCache<NSURL, LoadedImage>()
        c.totalCostLimit = 300 * 1024 * 1024
        return c
    }()

    private let rawFullCache: NSCache<NSURL, CGImage> = {
        let c = NSCache<NSURL, CGImage>()
        c.totalCostLimit = 400 * 1024 * 1024
        return c
    }()

    /// Проявка важка для пам'яті й процесора — по одному файлу за раз.
    private let rawQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FstnView.raw"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private var rawPending: [URL: Pending<(LoadedImage, CGImage)>] = [:]

    func cachedDeveloped(_ url: URL) -> LoadedImage? {
        rawCache.object(forKey: url as NSURL)
    }

    /// Проявлений RAW у повній роздільності (для зуму), якщо він ще в кеші.
    func developedFull(_ url: URL) -> CGImage? {
        rawFullCache.object(forKey: url as NSURL)
    }

    func loadDeveloped(_ url: URL, priority: Operation.QueuePriority, completion: ((LoadedImage?) -> Void)?) {
        if let hit = cachedDeveloped(url) {
            completion?(hit)
            return
        }
        develop(url, priority: priority) { completion?($0?.0) }
    }

    // Прев’ю може залишитись у кеші після витіснення повнорозмірного RAW.
    func loadDevelopedFull(_ url: URL, completion: @escaping (CGImage?) -> Void) {
        if let full = developedFull(url) {
            completion(full)
            return
        }
        develop(url, priority: .veryHigh) { completion($0?.1) }
    }

    private func develop(_ url: URL, priority: Operation.QueuePriority,
                         completion: @escaping ((LoadedImage, CGImage)?) -> Void) {
        if let p = rawPending[url] {
            p.callbacks.append(completion)
            if priority.rawValue > p.op.queuePriority.rawValue { p.op.queuePriority = priority }
            return
        }
        let maxPixel = previewMaxPixel
        let op = BlockOperation()
        let entry = Pending<(LoadedImage, CGImage)>(op: op)
        entry.callbacks.append(completion)
        op.addExecutionBlock { [weak self, weak entry] in
            let result = ImageLoader.developRAW(url: url, maxPixel: maxPixel)
            DispatchQueue.main.async {
                guard let self, let entry, self.rawPending[url] === entry else { return }
                self.rawPending[url] = nil
                if let (image, full) = result {
                    self.rawCache.setObject(image, forKey: url as NSURL, cost: image.cost)
                    self.rawFullCache.setObject(full, forKey: url as NSURL, cost: full.bytesPerRow * full.height)
                }
                entry.callbacks.forEach { $0(result) }
            }
        }
        op.queuePriority = priority
        rawPending[url] = entry
        rawQueue.addOperation(op)
    }

    func cancelDeveloped(keeping keep: Set<URL>) {
        for (url, entry) in rawPending where !keep.contains(url) && !entry.op.isExecuting && !entry.op.isFinished {
            entry.op.cancel()
            rawPending[url] = nil
        }
    }

    private static let rawContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false,
    ])

    /// Справжня проявка RAW вбудованим у macOS рушієм (як у Переглядачі та Фото).
    /// Проявляємо один раз у повній роздільності: з неї ж робиться прев'ю під екран, а зум 100% — миттєвий.
    static func developRAW(url: URL, maxPixel: Int) -> (LoadedImage, CGImage)? {
        let start = CFAbsoluteTimeGetCurrent()
        guard let filter = CIRAWFilter(imageURL: url), let output = filter.outputImage,
              let space = CGColorSpace(name: CGColorSpace.displayP3),
              let full = rawContext.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: space),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let info = ImageInfo.make(url: url, source: source, props: props)
        let preview = scaled(full, maxSide: maxPixel) ?? full
        let image = LoadedImage(url: url, preview: preview, displaySize: CGSize(width: full.width, height: full.height),
                                info: info, decodeTime: CFAbsoluteTimeGetCurrent() - start)
        return (image, full)
    }

    private static func scaled(_ image: CGImage, maxSide: Int) -> CGImage? {
        let side = max(image.width, image.height)
        guard side > maxSide else { return image }
        let k = Double(maxSide) / Double(side)
        let w = max(1, Int((Double(image.width) * k).rounded())), h = max(1, Int((Double(image.height) * k).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: - Повна роздільність (для масштабу 100% і більше)

    /// Оригінал для зуму. completion = nil — просто завантажити наперед.
    /// Повторний запит того ж файлу, поки він ще вантажиться, не запускає декодування вдруге.
    func loadFull(_ url: URL, slot: Int = 0, completion: ((CGImage?) -> Void)?) {
        // Прев’ю вже має повну роздільність — другий декодер і копія не потрібні.
        if let hit = cached(url),
           hit.info.pixelSize == CGSize(width: hit.preview.width, height: hit.preview.height) {
            completion?(hit.preview)
            return
        }
        if let hit = fullCache.object(forKey: url as NSURL) {
            completion?(hit)
            return
        }
        if let p = fullPendings[slot], p.url == url {
            if let completion { fullPendings[slot]?.callbacks.append(completion) }
            return
        }
        fullPendings[slot]?.op.cancel()

        let token = UUID()
        let op = BlockOperation()
        op.addExecutionBlock { [weak self] in
            let image = ImageLoader.decodeFull(url: url)
            DispatchQueue.main.async {
                guard let self, let p = self.fullPendings[slot], p.token == token else { return }
                if let image {
                    self.fullCache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
                }
                self.fullPendings[slot] = nil
                p.callbacks.forEach { $0(image) }
            }
        }
        fullPendings[slot] = FullPending(url: url, token: token, op: op, callbacks: completion.map { [$0] } ?? [])
        fullQueue.addOperation(op)
    }

    // MARK: - Декодування

    // У CR3 з одним JPEG у першій доріжці читаємо лише таблицю й сам JPEG.
    // Якщо структура інша, декодування залишається за ImageIO для RAW.
    static func cr3Preview(_ url: URL, props: [CFString: Any], maxPixel: Int) -> CGImage? {
        guard url.pathExtension.lowercased() == "cr3", maxPixel > 0,
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 128 * 1024),
              header.dropFirst(4).starts(with: "ftypcrx ".utf8) else { return nil }

        func number(_ offset: Int) -> Int {
            header[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        func box(_ type: String, in range: Range<Int>) -> Range<Int>? {
            var i = range.lowerBound
            while i + 8 <= range.upperBound {
                let size = number(i)
                guard size >= 8, i + size <= range.upperBound else { return nil }
                if header[(i + 4)..<(i + 8)].elementsEqual(type.utf8) { return (i + 8)..<(i + size) }
                i += size
            }
            return nil
        }
        var table = header.indices
        for type in ["moov", "trak", "mdia", "minf", "stbl"] {
            guard let child = box(type, in: table) else { return nil }
            table = child
        }
        guard let sizes = box("stsz", in: table), sizes.count == 16,
              number(sizes.lowerBound + 4) == 0, number(sizes.lowerBound + 8) == 1,
              let offsets = box("co64", in: table), offsets.count == 16,
              number(offsets.lowerBound + 4) == 1, number(offsets.lowerBound + 8) == 0 else { return nil }
        let length = number(sizes.lowerBound + 12)
        let offset = number(offsets.lowerBound + 12)
        guard (6...32 * 1024 * 1024).contains(length), offset >= table.upperBound,
              (try? file.seek(toOffset: UInt64(offset))) != nil,
              var jpeg = try? file.read(upToCount: length), jpeg.count == length,
              jpeg.starts(with: [0xff, 0xd8, 0xff, 0xdb]), jpeg.suffix(2).elementsEqual([0xff, 0xd9]) else { return nil }

        // JPEG камери без EXIF. Додаємо лише орієнтацію в пам’яті для повороту через ImageIO.
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        guard (1...8).contains(orientation) else { return nil }
        if orientation != 1 {
            let exif: [UInt8] = [0xff, 0xe1, 0, 34, 69, 120, 105, 102, 0, 0, 77, 77, 0, 42, 0, 0, 0, 8,
                                 0, 1, 1, 18, 0, 3, 0, 0, 0, 1, 0, UInt8(orientation), 0, 0, 0, 0, 0, 0]
            jpeg.insert(contentsOf: exif, at: 2)
        }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              p[kCGImagePropertyPixelWidth] as? Int == width, p[kCGImagePropertyPixelHeight] as? Int == height
        else { return nil }
        let target = previewTarget(fullSide: max(width, height), maxPixel: maxPixel)
        guard let image = makeThumbnail(source, maxPixel: target, fromImageAlways: true),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    static func decodePreview(url: URL, maxPixel: Int, data: Data? = nil) -> LoadedImage? {
        let start = CFAbsoluteTimeGetCurrent()
        guard let source = source(for: url, data: data),
              CGImageSourceGetCount(source) > 0 else { return nil }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let info = ImageInfo.make(url: url, source: source, props: props)
        let fullSide = Int(max(info.pixelSize.width, info.pixelSize.height))
        let isRaw = isRaw(url)
        // Для стандартного RAW-декодера лишаємо розмір екрана.
        let target = isRaw ? (fullSide > 0 ? min(maxPixel, fullSide) : maxPixel)
                           : previewTarget(fullSide: fullSide, maxPixel: maxPixel)

        var preview = isRaw ? cr3Preview(url, props: props, maxPixel: maxPixel) : nil
        if isRaw && preview == nil {
            // RAW за замовчуванням показуємо з вбудованого JPEG камери, навіть якщо він невеликий (Sony ARW — 1616 px).
            // Справжня проявка — лише за клавішею A.
            preview = makeThumbnail(source, maxPixel: target, fromImageAlways: false)
        }
        // Вбудованого JPEG немає або він замалий для екрана — проявляємо сам RAW
        let developedFromRaw = isRaw && preview == nil
        if preview == nil {
            preview = makeThumbnail(source, maxPixel: target, fromImageAlways: true)
        }
        guard let preview else { return nil }

        let size = displaySize(info: info, image: preview)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        return LoadedImage(url: url, preview: preview, displaySize: size, info: info, decodeTime: elapsed,
                           isDevelopedRAW: developedFromRaw)
    }

    /// Розмір прев'ю. Якщо оригінал можна зменшити рівно вдвічі (вчетверо…) приблизно до розміру екрана —
    /// беремо саме такий розмір: JPEG тоді декодується значно швидше (масштабування прямо під час декодування).
    static func previewTarget(fullSide: Int, maxPixel: Int) -> Int {
        guard fullSide > 0 else { return maxPixel }
        guard fullSide > maxPixel else { return fullSide }
        var side = fullSide
        while (side + 1) / 2 >= Int(Double(maxPixel) * 0.97) { side = (side + 1) / 2 }
        if side < fullSide, Double(side) <= Double(maxPixel) * 1.25 { return side }
        return maxPixel
    }

    /// Розмір оригіналу для показу; якщо пропорції прев'ю трохи інші (вбудоване прев'ю RAW) — підганяємо.
    private static func displaySize(info: ImageInfo, image: CGImage) -> CGSize {
        let size = info.pixelSize
        guard size.width > 0, size.height > 0 else { return CGSize(width: image.width, height: image.height) }
        let previewAspect = CGFloat(image.width) / CGFloat(image.height)
        let fullAspect = size.width / size.height
        if abs(previewAspect - fullAspect) / fullAspect > 0.01 {
            return CGSize(width: size.width, height: (size.width / previewAspect).rounded())
        }
        return size
    }

    /// Швидке прев'ю: ¼ оригіналу (для великих фото це ~30 мс навіть для CR3).
    /// nil — якщо фото й так невелике і швидкий етап не потрібен.
    static func decodeQuick(url: URL, maxPixel: Int) -> QuickPreview? {
        let start = CFAbsoluteTimeGetCurrent()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let info = ImageInfo.make(url: url, source: source, props: props)
        let fullSide = Int(max(info.pixelSize.width, info.pixelSize.height))
        var quickSide = (fullSide + 3) / 4
        if quickSide < 800 { quickSide = (fullSide + 1) / 2 }
        // Якщо швидке прев'ю майже таке ж велике, як звичайне, — сенсу немає
        guard fullSide > 0, Double(quickSide) < Double(previewTarget(fullSide: fullSide, maxPixel: maxPixel)) * 0.6 else { return nil }

        guard let image = makeThumbnail(source, maxPixel: quickSide, fromImageAlways: !isRaw(url)) else { return nil }
        return QuickPreview(url: url, image: image, displaySize: displaySize(info: info, image: image), info: info,
                            decodeTime: CFAbsoluteTimeGetCurrent() - start)
    }

    /// Вбудований JPEG камери як є (навіть якщо він маленький) — для клавіші A на файлах на кшталт Sony ARW.
    static func decodeEmbedded(url: URL) -> LoadedImage? {
        let start = CFAbsoluteTimeGetCurrent()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let info = ImageInfo.make(url: url, source: source, props: props)
        let fullSide = Int(max(info.pixelSize.width, info.pixelSize.height))
        guard fullSide > 0, let embedded = makeThumbnail(source, maxPixel: fullSide, fromImageAlways: false) else { return nil }
        return LoadedImage(url: url, preview: embedded, displaySize: displaySize(info: info, image: embedded), info: info,
                           decodeTime: CFAbsoluteTimeGetCurrent() - start)
    }

    static func decodeFull(url: URL) -> CGImage? {
        guard let source = source(for: url) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let side = max(w, h)
        guard side > 0 else { return nil }
        // RAW: «оригінал» — це вбудований JPEG камери в найбільшому розмірі, який є у файлі
        // (у Canon повнорозмірний, у Sony ARW лише 1616 px). Сам RAW проявляється тільки за клавішею A.
        if isRaw(url), let embedded = makeThumbnail(source, maxPixel: side, fromImageAlways: false) {
            return embedded
        }
        return makeThumbnail(source, maxPixel: side, fromImageAlways: true)
    }

    private static func makeThumbnail(_ source: CGImageSource, maxPixel: Int, fromImageAlways: Bool) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        if fromImageAlways {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
        } else {
            options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
