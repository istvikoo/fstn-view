import AppKit
import SwiftUI

final class ViewerWindowController: NSWindowController, NSWindowDelegate {
    let state = ViewerState()
    /// Область фото: одна половина або дві поруч (порівняння).
    private let stage = SplitStageView()
    /// Активна половина в режимі порівняння: 0 — ліва, 1 — права. Поза порівнянням — завжди ліва.
    private var activeSide = 0
    /// Половина, з якою працюють усі дії (гортання, оцінки, зум, A, Delete…).
    private var canvas: ImageCanvasView { activeSide == 0 ? stage.left : stage.right }
    private var passiveCanvas: ImageCanvasView { activeSide == 0 ? stage.right : stage.left }
    private var panel: NSView!
    private var panelTrailing: NSLayoutConstraint!
    private var canvasToEdge: NSLayoutConstraint!
    private var canvasToPanel: NSLayoutConstraint!
    /// Закріплена (клавіша I) — завжди видна і відсуває фото.
    private var isPinned = false
    /// Тимчасово показана, бо миша біля правого краю.
    private var autoShown = false

    /// Панель папок ліворуч: виїжджає біля лівого краю, P — закріпити.
    private let folderPanel = FolderPanelView()
    private var folderLeading: NSLayoutConstraint!
    private var stageToLeftEdge: NSLayoutConstraint!
    private var stageToFolders: NSLayoutConstraint!
    private var foldersPinned = false
    private var foldersAutoShown = false
    private static let foldersDefaultsKey = "folderPanelPinned"

    /// Смуга мініатюр знизу: виїжджає, коли миша біля нижнього краю.
    private let strip = ThumbnailStripView()
    private var stripBottom: NSLayoutConstraint!
    private var stripShown = false

    /// Усі зображення папки. `files` — те, що гортаємо: без RAW, у яких є JPEG-пара.
    private var allFiles: [URL] = [] {
        didSet { regroup() }
    }
    private var files: [URL] = [] {
        didSet { strip.setFiles(files, current: index) }
    }
    /// JPEG → його RAW-пара (IMG_0001.JPG → IMG_0001.CR3). RAW схований зі списку, A проявляє саме його.
    private var pairedRaw: [URL: URL] = [:]
    /// Файли з однаковою назвою без розширення (для пошуку пари без перебору всієї папки).
    private var sameName: [String: [URL]] = [:]
    private static let groupPairsKey = "groupRawJpegPairs"
    private var index = 0
    private var direction = 1
    private var current: LoadedImage? {
        didSet { updateHistogram() }
    }
    private var histogramWork: DispatchWorkItem?
    private var fullRequestedFor: URL?
    private var showingFull = false
    /// Фото, для якого зараз на екрані швидке прев'ю (чекаємо чітке).
    private var quickShownFor: URL?
    private var fullPrefetch: DispatchWorkItem?
    /// Фото, для якого зараз показано проявлений RAW (клавіша A), і яке зараз проявляється.
    private var rawShownFor: URL?
    private var rawDeveloping: URL?
    /// Фото, для якого на екрані вбудований JPEG камери замість типової проявки (A на Sony ARW тощо).
    private var embeddedShownFor: URL?
    /// Що повертає ⌘Z: видалені в Кошик або переміщені у «Відсортовано» файли.
    /// Один запис — одна дія (напр. пара RAW+JPEG з .xmp або всі позначені фото разом).
    private var undoStack: [[Sorter.Transfer]] = []
    private var undoInProgress = false
    /// Поворот кожного фото на екрані (L / R), поки програма відкрита.
    private var rotations: [URL: Int] = [:]
    private var listingToken = UUID()
    /// Папка, яку зараз переглядаємо (навіть якщо в ній немає фото).
    private var openedFolder: URL?
    /// Папка на мережевому диску (SMB тощо): кожне фото йде через мережу, тож вантажимо ощадливо.
    private var isNetworkFolder = false
    /// Фото, яке зараз завантажується з мережі (поки на екрані розмите прев'ю).
    private var networkLoading: URL?
    /// Оцінки й мітки кадрів (прочитані з XMP), щоб не читати файл щоразу.
    private var marks: [URL: PhotoMark] = [:]
    nonisolated static let fileQueue = DispatchQueue(label: "fstn.files", qos: .userInitiated)
    /// Незавершені зміни файлів — вихід із програми чекає на них.
    nonisolated static let fileWrites = DispatchGroup()
    /// Оцінки для показу читаємо окремо, щоб повільний диск не затримував Delete, M і запис оцінок.
    private let markQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FstnView.marks"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    /// Спільний список папки для читання оцінок (лише в markQueue).
    private var markSidecars = Ratings.Sidecars()
    /// Зум, з яким показати наступне фото (гортання в збільшеному вигляді).
    private var pendingView: ImageCanvasView.ViewState?
    private let loader = ImageLoader.shared

    private static let panelDefaultsKey = "infoPanelPinned"
    private static let panelSize: CGFloat = 290

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = AppInfo.name
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.minSize = NSSize(width: 520, height: 360)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        UserDefaults.standard.register(defaults: [Self.panelDefaultsKey: false, Self.groupPairsKey: true])
        isPinned = UserDefaults.standard.bool(forKey: Self.panelDefaultsKey)
        foldersPinned = UserDefaults.standard.bool(forKey: Self.foldersDefaultsKey)

        // Панель: напівпрозорий фон + SwiftUI-вміст
        let host = NSHostingView(rootView: InfoPanelView(state: state))
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .withinWindow
        blur.state = .active
        blur.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            host.topAnchor.constraint(equalTo: blur.topAnchor),
            host.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
        ])
        panel = blur

        // Фото на всю ширину, панель — шаром поверх нього біля правого краю
        let container = HoverTrackingView()
        container.clipsToBounds = true
        for v in [stage, strip, blur, folderPanel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        panelTrailing = blur.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        canvasToEdge = stage.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        canvasToPanel = stage.trailingAnchor.constraint(equalTo: blur.leadingAnchor)
        stripBottom = strip.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: ThumbnailStripView.height)
        folderLeading = folderPanel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: -FolderPanelView.width)
        stageToLeftEdge = stage.leadingAnchor.constraint(equalTo: container.leadingAnchor)
        stageToFolders = stage.leadingAnchor.constraint(equalTo: folderPanel.trailingAnchor)
        NSLayoutConstraint.activate([
            folderLeading,
            folderPanel.topAnchor.constraint(equalTo: container.topAnchor),
            folderPanel.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            folderPanel.widthAnchor.constraint(equalToConstant: FolderPanelView.width),
            stage.topAnchor.constraint(equalTo: container.topAnchor),
            stage.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            blur.topAnchor.constraint(equalTo: container.topAnchor),
            blur.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            blur.widthAnchor.constraint(equalToConstant: Self.panelSize),
            panelTrailing,
            strip.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: ThumbnailStripView.height),
            stripBottom,
        ])
        strip.onSelect = { [weak self] i in self?.goTo(index: i) }
        strip.onCompare = { [weak self] i in self?.compare(with: i) }
        window.contentView = container
        container.onMouseMoved = { [weak self] point in self?.mouseMoved(to: point) }
        folderPanel.onOpen = { [weak self] url in
            guard let self else { return }
            self.open(url)
            self.window?.makeFirstResponder(self.canvas)
        }
        container.onMouseExited = { [weak self] in
            self?.setFoldersAutoShown(false)
            self?.setAutoShown(false)
            self?.setStripShown(false)
        }
        applyPanelState(animated: false)
        applyFolderPanelState(animated: false)

        window.setFrameAutosaveName("FstnViewMain")
        if !window.setFrameUsingName("FstnViewMain") { window.center() }

        for c in [stage.left, stage.right] {
            c.onNavigate = { [weak self] step in self?.navigate(step) }
            c.onZoomChanged = { [weak self, unowned c] in
                guard let self, c === self.canvas else { return }
                self.zoomChanged()
            }
            c.onKeyDown = { [weak self] event in self?.handleKey(event) ?? false }
            c.onDropURL = { [weak self] url in self?.open(url) }
            c.onContextMenu = { [weak self, unowned c] in
                guard let self else { return nil }
                _ = self.activate(c)
                return self.contextMenu()
            }
            c.onActivate = { [weak self, unowned c] in self?.activate(c) ?? false }
            c.onViewChanged = { [weak self, unowned c] in
                guard let self, c === self.canvas else { return }
                self.syncPassive()
            }
        }
        showHint { L("Відкрийте зображення (⌘O) або перетягніть його сюди") }
        window.makeFirstResponder(canvas)
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: AppLanguage.changed, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Відкриття

    func open(_ url: URL) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)

        let isFolder = isDir.boolValue
        let folder = isFolder ? url : url.deletingLastPathComponent()
        if comparing { exitCompare() }
        // Повороти — лише на час перегляду папки; в іншій папці вони вже не потрібні
        if openedFolder != folder.standardizedFileURL { rotations = [:] }
        openedFolder = folder.standardizedFileURL
        isNetworkFolder = ImageLoader.isNetworkVolume(folder)
        markQueue.cancelAllOperations()
        markReads.removeAll()
        markSidecars = Ratings.Sidecars()
        marks = [:]                 // оцінки могли змінити в іншій програмі — читаємо заново
        // Дерево папок читає диск — оновлюємо його вже після того, як фото з'явилось
        DispatchQueue.main.async { [weak self] in self?.folderPanel.setCurrentFolder(folder) }
        let token = UUID()
        listingToken = token

        // Файл показуємо одразу, не чекаючи, поки прочитається вміст папки.
        if !isFolder {
            allFiles = [url]
            index = 0
            showCurrent()
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let list = ImageLoader.listImages(in: folder)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.listingToken == token else { return }
                if isFolder {
                    self.allFiles = list
                    self.index = 0
                    if list.isEmpty {
                        self.current = nil
                        self.updatePosition()
                        self.clearInfo()
                        self.showHint { L("У папці «%@» немає зображень", folder.lastPathComponent) }
                        self.window?.title = folder.lastPathComponent
                    } else {
                        self.showCurrent()
                    }
                } else {
                    let name = url.lastPathComponent
                    // Шлях могли дати з іншим регістром літер, ніж на диску («RAW» замість «raw»):
                    // тоді шукаємо файл у списку за назвою
                    let listed = list.first { $0.lastPathComponent == name }
                        ?? list.first { $0.lastPathComponent.compare(name, options: .caseInsensitive) == .orderedSame }
                    let same: (URL) -> Bool = { $0 == listed }
                    if listed != nil {
                        self.allFiles = list
                        if let i = self.files.firstIndex(where: same) {
                            self.index = i
                            // Далі працюємо з адресою зі списку — показуємо фото вже за нею
                            if listed != url { self.showCurrent(); return }
                        } else if let jpg = self.pairedRaw.first(where: { same($0.value) })?.key,
                                  let i = self.files.firstIndex(of: jpg) {
                            // Відкрили RAW, у якого є JPEG-пара: показуємо пару як один кадр
                            self.index = i
                            self.showCurrent()
                            return
                        }
                    }
                    self.updatePosition()
                    self.preloadNeighbors()
                }
            }
        }
    }

    // MARK: - Порівняння двох фото поруч (⌘+клік по мініатюрі)

    private(set) var comparing = false
    /// Фото в неактивній половині.
    private var otherURL: URL?
    /// Те, що показано в неактивній половині (прев'ю), і чи там зараз оригінал.
    private var otherImage: LoadedImage?
    private var otherShowsFull = false
    /// У неактивній половині — проявлений RAW (A), а не JPEG камери.
    private var otherDeveloped = false

    /// ⌘+клік: показати фото праворуч від поточного. Повторно по іншому — замінити праве,
    /// по тому, що вже в порівнянні, — закрити порівняння.
    func compare(with target: Int) {
        guard files.indices.contains(target) else { return }
        let url = files[target]
        if comparing {
            if url == otherURL || url == files[index] {
                exitCompare()
                return
            }
            if activeSide == 0 { switchSide() }       // замінюємо саме праве фото
            index = target
            showCurrent(keepingView: canvas.viewState)
            window?.makeFirstResponder(canvas)
            return
        }
        guard target != index else { return }
        let view = canvas.viewState
        comparing = true
        otherURL = files[index]
        otherImage = current ?? otherURL.flatMap { loader.cached($0) }
        otherShowsFull = showingFull && current != nil
        otherDeveloped = rawShownFor == otherURL
        loadOtherIfNeeded()
        updateCompareLayout()
        stage.isSplit = true
        activeSide = 1                                // нове фото праворуч і активне
        stage.left.isHighlighted = false
        stage.right.isHighlighted = true
        index = target
        showCurrent(keepingView: view)
        window?.makeFirstResponder(canvas)
    }

    /// Клік або колесо над половиною. true — вона щойно стала активною.
    private func activate(_ c: ImageCanvasView) -> Bool {
        guard comparing, c !== canvas else { return false }
        switchSide()
        return true
    }

    /// Зробити активною іншу половину: її фото стає «поточним» для всіх дій.
    private func switchSide() {
        guard comparing, let other = otherURL, let i = files.firstIndex(of: other) else {
            exitCompare()
            return
        }
        let developed = otherDeveloped
        otherURL = files.indices.contains(index) ? files[index] : nil
        otherDeveloped = otherURL != nil && rawShownFor == otherURL
        otherImage = current ?? otherURL.flatMap { loader.cached($0) }
        otherShowsFull = showingFull && current != nil
        loadOtherIfNeeded()
        activeSide = 1 - activeSide
        stage.left.isHighlighted = activeSide == 0
        stage.right.isHighlighted = activeSide == 1
        index = i
        showCurrent(keepingView: canvas.viewState)
        if developed, rawShownFor != other { toggleRawDevelop() }      // половина лишається проявленою
        window?.makeFirstResponder(canvas)
    }

    /// Esc або ⌘+клік по фото з порівняння: назад до одного фото (активного).
    func exitCompare() {
        guard comparing else { return }
        let view = canvas.viewState
        comparing = false
        otherURL = nil
        otherImage = nil
        stage.left.isHighlighted = false
        stage.right.isHighlighted = false
        let wasRight = activeSide == 1
        activeSide = 0
        stage.isSplit = false
        stage.isStacked = false
        strip.setCompare(nil)
        if wasRight {
            // Ліва половина ще показує інше фото (зі своїм поворотом) — показуємо це фото в ній заново,
            // а не як «те саме фото», інакше лишиться чужий поворот
            current = nil
            quickShownFor = nil
            showCurrent(keepingView: view)
        } else {
            updatePosition()
        }
        stage.right.showHint("")
        window?.makeFirstResponder(canvas)
    }

    /// Друге фото ще не дочиталось (на ньому було швидке прев'ю) — довантажуємо, щоб половини йшли разом.
    private func loadOtherIfNeeded() {
        guard otherImage == nil, let url = otherURL else { return }
        loader.load(url, priority: .veryHigh) { [weak self] image in
            guard let self, let image, self.comparing, self.otherURL == url, self.otherImage == nil else { return }
            self.otherImage = image
            self.otherShowsFull = false
            self.otherDeveloped = false
            let passive = self.passiveCanvas
            passive.setRotation(self.rotations[url] ?? 0)
            passive.setImage(image.preview, size: image.displaySize, resetView: true)
            self.updateCompareLayout()
            self.syncPassive()
        }
    }

    /// Неактивна половина повторює зум і позицію активної; якщо збільшено — показує оригінал.
    private func syncPassive() {
        guard comparing, let other = otherImage, otherImage?.url == otherURL else { return }
        let passive = passiveCanvas
        passive.apply(canvas.viewState)
        let needed = passive.zoom * max(other.displaySize.width, other.displaySize.height)
        let have = CGFloat(max(other.preview.width, other.preview.height))
        if needed > have * 1.02 {
            guard !otherShowsFull else { return }
            otherShowsFull = true
            let url = other.url
            let developed = otherDeveloped
            let completion: (CGImage?) -> Void = { [weak self] image in
                guard let self, let image, self.otherURL == url, self.otherShowsFull,
                      self.otherDeveloped == developed else { return }
                self.passiveCanvas.replaceImage(image)
            }
            if developed {
                loader.loadDevelopedFull(pairedRaw[url] ?? url, completion: completion)
            } else {
                loader.loadFull(url, slot: 1, completion: completion)
            }
        } else if otherShowsFull {
            otherShowsFull = false
            passive.replaceImage(other.preview)
        }
        updatePassiveOverlay()
    }

    /// Розкладка порівняння: авто (де фото більші), поруч або одне над одним.
    enum CompareLayout: Int { case auto = 0, sideBySide, stacked }
    private static let compareLayoutKey = "compareLayout"

    var compareLayout: CompareLayout {
        get { CompareLayout(rawValue: UserDefaults.standard.integer(forKey: Self.compareLayoutKey)) ?? .auto }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.compareLayoutKey)
            updateCompareLayout()
            if comparing { flash(compareLayoutTitle) }
        }
    }

    var compareLayoutTitle: String {
        switch compareLayout {
        case .auto: return L("Порівняння: авто (%@)", stage.isStacked ? L("одне над одним") : L("поруч"))
        case .sideBySide: return L("Порівняння: поруч")
        case .stacked: return L("Порівняння: одне над одним")
        }
    }

    /// \\ — авто → поруч → одне над одним → авто.
    func cycleCompareLayout() {
        compareLayout = CompareLayout(rawValue: (compareLayout.rawValue + 1) % 3) ?? .auto
    }

    /// Ставить розкладку половин. В «авто» — ту, де обидва фото разом займають більше місця:
    /// вертикальні — поруч, горизонтальні — одне над одним.
    private func updateCompareLayout() {
        guard comparing else { return }
        let stacked: Bool
        switch compareLayout {
        case .sideBySide: stacked = false
        case .stacked: stacked = true
        case .auto:
            func size(_ image: LoadedImage?) -> CGSize? {
                guard let image else { return nil }
                let s = image.displaySize
                return (rotations[image.url] ?? 0) % 2 == 1 ? CGSize(width: s.height, height: s.width) : s
            }
            let sizes = [size(current), size(otherImage)].compactMap { $0 }.filter { $0.width > 0 && $0.height > 0 }
            guard !sizes.isEmpty else { return }
            func area(_ stacked: Bool) -> CGFloat {
                let cell = stage.cellSize(stacked: stacked)
                return sizes.reduce(0) { sum, s in
                    let k = min(cell.width / s.width, cell.height / s.height)
                    return sum + s.width * s.height * k * k
                }
            }
            stacked = area(true) > area(false) * 1.05
        }
        stage.isStacked = stacked
    }

    /// Короткий рядок неактивної половини: ім'я, зірки, мітка, масштаб.
    private func updatePassiveOverlay() {
        guard comparing, let url = otherURL else { return }
        var parts = [url.lastPathComponent]
        let mark = marks[url]
        if let mark, mark.rating > 0 { parts.append(mark.stars) }
        if passiveCanvas.hasImage { parts.append("\(Int((passiveCanvas.zoom * 100).rounded()))%") }
        passiveCanvas.setOverlayText(parts.joined(separator: "  "), dot: mark?.label?.color)
        if mark == nil { loadMark(for: url) }
    }

    // MARK: - Пари RAW+JPEG

    var groupsPairs: Bool { UserDefaults.standard.bool(forKey: Self.groupPairsKey) }

    // За неоднозначного збігу не можна автоматично видаляти жоден сусідній файл.
    static func rawJPEGPair(in group: [URL]) -> (raw: URL, jpg: URL)? {
        let raws = group.filter(ImageLoader.isRaw)
        let jpegs = group.filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
        guard raws.count == 1, jpegs.count == 1 else { return nil }
        return (raws[0], jpegs[0])
    }

    /// Будує `files` з `allFiles`: RAW з JPEG-парою ховається, JPEG стає одним кадром.
    private func regroup() {
        var groups: [String: [URL]] = [:]
        for u in allFiles { groups[Self.nameKey(u), default: []].append(u) }
        sameName = groups
        guard groupsPairs else {
            pairedRaw = [:]
            files = allFiles
            return
        }
        var pairs: [URL: URL] = [:]
        var hidden = Set<URL>()
        for group in groups.values where group.count > 1 {
            guard let (raw, jpg) = Self.rawJPEGPair(in: group) else { continue }
            pairs[jpg] = raw
            hidden.insert(raw)
        }
        pairedRaw = pairs
        files = hidden.isEmpty ? allFiles : allFiles.filter { !hidden.contains($0) }
    }

    /// Меню «Вигляд»: обʼєднувати пари RAW+JPEG чи показувати всі файли окремо.
    func toggleGroupPairs() {
        // Друге фото порівняння може зникнути зі списку (RAW ховається за JPEG) — закриваємо порівняння
        if comparing { exitCompare() }
        let here = files.indices.contains(index) ? files[index] : nil
        UserDefaults.standard.set(!groupsPairs, forKey: Self.groupPairsKey)
        regroup()
        guard let here else { return }
        if let i = files.firstIndex(of: here) {
            index = i
            updatePosition()
        } else {
            let jpg = pairedRaw.first(where: { $0.value == here })?.key
            index = jpg.flatMap { files.firstIndex(of: $0) } ?? 0
            showCurrent()
        }
    }

    /// Файл, який зараз на екрані: RAW-пара після A, інакше сам кадр. Для E, ⌘C, ⌘R.
    private var displayedFile: URL? {
        guard files.indices.contains(index) else { return nil }
        let url = files[index]
        if rawShownFor == url, let raw = pairedRaw[url] { return raw }
        return url
    }

    /// Інфо-панель: у пари показуємо другий файл (RAW біля JPEG, або JPEG біля проявленого RAW).
    private func infoWithPair(_ info: ImageInfo, for url: URL) -> ImageInfo {
        guard let raw = pairedRaw[url] else { return info }
        var info = info
        info.pair = info.url == raw ? url : raw
        return info
    }

    // MARK: - Перегляд

    /// `keepingView` — показати фото в тому ж масштабі й точці, що й попереднє.
    private func showCurrent(keepingView: ImageCanvasView.ViewState? = nil) {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        pendingView = keepingView
        updatePosition()
        window?.title = url.lastPathComponent
        // Значок файлу в заголовку macOS читає з диска одразу; з мережевого диска це ~0,8 с затримки
        // на кожному фото, тому там значка немає
        window?.representedURL = isNetworkFolder ? nil : url
        fullRequestedFor = nil
        // RAW проявляється лише для того фото, де натиснули A
        rawShownFor = nil
        rawDeveloping = nil
        embeddedShownFor = nil
        fullPrefetch?.cancel()
        loader.quickQueue.cancelAllOperations()
        var keepRaw = copyingRaws
        if comparing, otherDeveloped, let other = otherURL { keepRaw.insert(pairedRaw[other] ?? other) }
        loader.cancelDeveloped(keeping: keepRaw)

        if let hit = loader.cached(url) {
            display(hit, fromCache: true)
            // Порівняння у збільшеному вигляді: якщо RAW цього фото вже проявляли (A), показуємо його
            if keepingView != nil, ImageLoader.isRaw(url) || pairedRaw[url] != nil,
               let dev = loader.cachedDeveloped(pairedRaw[url] ?? url) {
                display(pairedRaw[url] == nil ? dev : dev.shown(as: url), fromCache: true, developed: true)
            }
            refreshIfChanged()
        } else {
            let fromCloud = ImageLoader.isCloudOnly(url)
            let overNetwork = !fromCloud && isNetworkFolder
            if overNetwork {
                // Мережа: попереднє фото прибираємо одразу (щоб оцінка чи Delete не пішли «не тому» фото),
                // потім маленьке прев'ю з початку файлу, а чітке — слідом
                networkLoading = url
                current = nil
                clearInfo()
                state.fileName = url.lastPathComponent
                showHint { L("Завантаження «%@» з мережі…", url.lastPathComponent) }
                updateOverlay()
                // Швидке гортання: прев'ю фото, яке вже проминули, не читаємо — інакше десятки
                // мережевих читань змагаються з поточним фото
                let quickOp = BlockOperation()
                quickOp.addExecutionBlock { [weak self, weak quickOp] in
                    guard quickOp?.isCancelled == false else { return }
                    let quick = ImageLoader.decodeEmbeddedQuick(url: url)
                    DispatchQueue.main.async {
                        guard let self, self.files.indices.contains(self.index), self.files[self.index] == url,
                              self.current?.url != url, self.quickShownFor != url else { return }
                        if let quick { self.showQuick(quick) }
                    }
                }
                loader.quickQueue.addOperation(quickOp)
            }
            if fromCloud {
                // Вміст ще в хмарі: замість «зависання» пояснюємо, що фото завантажується
                current = nil
                clearInfo()
                state.fileName = url.lastPathComponent
                showHint { L("Завантаження «%@» з хмари…", url.lastPathComponent) }
            }
            let startLoad = { [weak self] in
            guard let self else { return }
            self.loader.load(url, priority: .veryHigh, wholeFile: overNetwork, onQuick: fromCloud || overNetwork ? nil : { [weak self] quick in
                guard let self, self.files.indices.contains(self.index), self.files[self.index] == url,
                      self.current?.url != url else { return }
                self.showQuick(quick)
            }) { [weak self] image in
                guard let self else { return }
                if fromCloud {
                    // Фото завантажилось (навіть якщо вже перейшли далі): тепер є мініатюра,
                    // і оцінку з самого файлу можна прочитати
                    if let i = self.files.firstIndex(of: url) { self.strip.refresh(i) }
                    for u in self.markTargets(url) {
                        self.markReads[u] = nil
                        self.marks[u] = nil
                    }
                }
                if overNetwork, ThumbnailCache.shared.cached(url) == nil, let i = self.files.firstIndex(of: url) {
                    // У файлі не було вбудованої мініатюри — тепер, коли він прочитаний, робимо її з нього
                    self.strip.refresh(i)
                }
                guard self.files.indices.contains(self.index), self.files[self.index] == url else { return }
                if self.networkLoading == url { self.networkLoading = nil }
                if let image {
                    self.display(image, fromCache: false)
                } else {
                    self.current = nil
                    self.clearInfo()
                    self.state.fileName = url.lastPathComponent
                    self.showHint { L("Не вдалося відкрити «%@»", url.lastPathComponent) }
                    self.updateOverlay()
                }
            }
            }
            if fromCloud || overNetwork {
                // З хмари чи мережі вантажимо, лише якщо користувач затримався на фото: при швидкому
                // гортанні проміжні фото не завантажуються даремно
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.files.indices.contains(self.index), self.files[self.index] == url else { return }
                    startLoad()
                }
            } else {
                startLoad()
            }
        }
        preloadNeighbors()
    }

    /// Фото змінили в іншій програмі — прибираємо старе з кешів і показуємо нове. Диск читаємо у фоні.
    func refreshIfChanged() {
        var urls = files.indices.contains(index) ? [files[index]] : []
        if comparing, let otherURL { urls.append(otherURL) }
        for url in urls {
            let cached = ([url] + [pairedRaw[url]].compactMap { $0 }).flatMap { u in
                [loader.cached(u), loader.cachedDeveloped(u)].compactMap { $0 }
            }
            guard !cached.isEmpty else { continue }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let fresh = cached.map { FileStamp.read($0.url) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    let changed = zip(cached, fresh).filter { $1 != nil && $0.stamp != $1 }.map { $0.0.url }
                    // Поки читали диск, інша перевірка могла вже оновити кеш
                    let stale = Set(changed.filter { u in
                        cached.contains { $0.url == u && (self.loader.cached(u) === $0 || self.loader.cachedDeveloped(u) === $0) }
                    })
                    guard !stale.isEmpty else { return }
                    for u in stale {
                        self.loader.forget(u)
                        ThumbnailCache.shared.forget(u)
                        if let i = self.files.firstIndex(of: u) { self.strip.refresh(i) }
                    }
                    self.marks[url] = nil
                    self.markReads[url] = nil
                    if self.files.indices.contains(self.index), self.files[self.index] == url {
                        let developed = self.rawShownFor == url
                        self.showCurrent(keepingView: self.canvas.viewState)
                        if developed, self.rawShownFor != url { self.toggleRawDevelop() }
                    } else if self.comparing, self.otherURL == url {
                        self.otherImage = nil
                        self.loadOtherIfNeeded()
                    }
                }
            }
        }
    }

    /// Оцінку записали в сам JPEG: зображення те саме, тож кеш лишається дійсним.
    private func updateStamps(_ urls: [URL]) {
        let cached = urls.compactMap { loader.cached($0) }
        DispatchQueue.global(qos: .userInitiated).async {
            let fresh = cached.map { FileStamp.read($0.url) }
            DispatchQueue.main.async {
                for (image, stamp) in zip(cached, fresh) { if let stamp { image.stamp = stamp } }
            }
        }
    }

    /// Перший етап: показати швидке прев'ю, поки декодується чітке.
    private func showQuick(_ quick: QuickPreview) {
        current = nil                     // щоб зум не взяв оригінал попереднього фото
        quickShownFor = quick.url
        hintMaker = nil
        canvas.setRotation(rotations[quick.url] ?? 0)
        canvas.setImage(quick.image, size: quick.displaySize, resetView: true, keeping: pendingView)
        state.fileName = quick.url.lastPathComponent
        state.info = infoWithPair(quick.info, for: quick.url)
        updateOverlay()
    }

    private func display(_ image: LoadedImage, fromCache: Bool, developed: Bool = false, embedded: Bool = false) {
        // Проявлений RAW або обраний JPEG уже на екрані — запізніле звичайне прев'ю їх не перекриває
        if !developed && !embedded && (rawShownFor == image.url || embeddedShownFor == image.url) { return }
        // Те саме фото (швидке прев'ю → чітке, або JPEG ↔ проявлений RAW) — не скидаємо зум
        let keepView = quickShownFor == image.url || current?.url == image.url
        current = image
        showingFull = false
        fullRequestedFor = nil
        quickShownFor = nil
        rawShownFor = developed ? image.url : nil
        embeddedShownFor = embedded ? image.url : nil
        if !keepView { canvas.setRotation(rotations[image.url] ?? 0) }
        canvas.setImage(image.preview, size: image.displaySize, resetView: !keepView, keeping: keepView ? nil : pendingView)
        // Оригінал для зуму вантажимо, лише якщо користувач затримався на фото: це ~120 МБ на кадр 32 Мп.
        // Для проявленого RAW оригінал уже є.
        fullPrefetch?.cancel()
        let url = image.url
        if networkLoading == url { networkLoading = nil }
        // З мережі оригінал наперед беремо лише з уже прочитаних байтів (без другого читання через мережу)
        if !developed && !embedded && (!isNetworkFolder || ImageLoader.hasNetworkBytes(url)) {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.current?.url == url else { return }
                self.loader.loadFull(url, completion: nil)
            }
            fullPrefetch = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
        state.fileName = image.info.url.lastPathComponent
        state.info = infoWithPair(image.info, for: image.url)
        updateCompareLayout()
        let ms = Int((image.decodeTime * 1000).rounded())
        hintMaker = nil
        let (pw, ph) = (image.preview.width, image.preview.height)
        let (fw, fh) = (Int(image.displaySize.width), Int(image.displaySize.height))
        let developedByDefault = image.isDevelopedRAW
        setDecodeText { embedded
            ? L("Вбудований JPEG камери %d×%d", pw, ph)
            : developed || developedByDefault
            ? L("RAW проявлено за %d мс · %d×%d", ms, fw, fh)
            : fromCache
            ? L("З кешу (декодовано за %d мс)", ms)
            : L("Декодовано за %d мс · прев'ю %d×%d", ms, pw, ph) }
        updateOverlay()
        // Мережа: наступне фото готуємо лише тепер, коли поточне вже на екрані, — не ділимо з ним швидкість
        if isNetworkFolder { preloadNeighbors() }
    }

    private func updateHistogram() {
        histogramWork?.cancel()
        histogramWork = nil
        guard isPinned || autoShown, let image = current else {
            if state.histogram != nil { state.histogram = nil }
            return
        }
        state.histogram = image.cachedHistogram
        guard image.cachedHistogram == nil else { return }
        let work = DispatchWorkItem { [weak self, weak image] in
            guard let image else { return }
            let histogram = Histogram.compute(from: image.preview)
            DispatchQueue.main.async {
                image.cachedHistogram = histogram
                guard let self, self.current === image, self.isPinned || self.autoShown else { return }
                self.state.histogram = histogram
            }
        }
        histogramWork = work
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    private func clearInfo() {
        state.info = nil
        setDecodeText(nil)
    }

    // MARK: - Тексти, що залежать від мови

    private var hintMaker: (() -> String)?
    private var decodeTextMaker: (() -> String)?

    private func showHint(_ make: @escaping () -> String) {
        hintMaker = make
        canvas.showHint(make())
    }

    private func setDecodeText(_ make: (() -> String)?) {
        decodeTextMaker = make
        state.decodeText = make?() ?? ""
    }

    /// Мову змінили в меню — перемальовуємо все, що вже показано.
    @objc private func languageChanged() {
        if let hintMaker, !canvas.hasImage { canvas.showHint(hintMaker()) }
        state.decodeText = decodeTextMaker?() ?? ""
        state.info = state.info          // панель перебудує розділи новою мовою
        zoomChanged()
    }

    private func updatePosition() {
        state.position = files.isEmpty ? "" : "\(index + 1) / \(files.count)"
        strip.setCurrent(index)
        strip.setCompare(comparing ? otherURL.flatMap { files.firstIndex(of: $0) } : nil)
        updateOverlay()
    }

    /// «IMG.CR3  ( 6720 x 4480 = 30.1 MP , 8,9 MB )  [ 19 / 20 ]  27%»
    private func updateOverlay() {
        guard files.indices.contains(index) else {
            canvas.setOverlayText("")
            return
        }
        let here = files[index]
        let pair = pairedRaw[here]
        var parts = [(rawShownFor == here ? pair : nil)?.lastPathComponent ?? here.lastPathComponent]
        if let info = state.info, info.url == here || info.url == pair {
            let w = Int(info.pixelSize.width), h = Int(info.pixelSize.height)
            var details = "\(w) x \(h) = \(String(format: "%.2f", Double(w * h) / 1_000_000)) MP"
            if let bytes = info.fileSize {
                details += " , " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            }
            parts.append("( \(details) )")
        }
        parts.append("[ \(index + 1) / \(files.count) ]")
        let mark = marks[here]
        if let mark, mark.rating > 0 { parts.append(mark.stars) }
        if let flashText { parts.append("· \(flashText)") }
        if embeddedShownFor == here {
            parts.append("[ JPEG ]")
        } else if rawShownFor == here || (current?.url == here && current?.isDevelopedRAW == true) {
            parts.append("[ RAW ]")
        } else if rawDeveloping == here {
            parts.append("[ RAW… ]")
        } else if networkLoading == here {
            parts.append(L("[ завантаження… ]"))
        } else if pair != nil {
            parts.append("[ JPEG+RAW ]")
        }
        if canvas.hasImage {
            parts.append("\(Int((canvas.zoom * 100).rounded()))%")
        }
        canvas.setOverlayText(parts.joined(separator: "  "), dot: mark?.label?.color)
        if mark == nil { loadMark(for: here) }
        updatePassiveOverlay()
    }

    private func preloadNeighbors() {
        guard !files.isEmpty else { return }
        var offsets = [direction, 2 * direction, -direction]
        if isNetworkFolder {
            // Через мережу — лише одне наступне фото і лише коли поточне вже показано
            let shown = files.indices.contains(index) && current?.url == files[index]
            offsets = shown ? [direction] : []
        }
        // Фото, яких ще немає на Mac, наперед не тягнемо з хмари — це забирало б канал у поточного
        let urls = offsets.map { index + $0 }.filter { files.indices.contains($0) }.map { files[$0] }
            .filter { !ImageLoader.isCloudOnly($0) }
        var keep = Set(urls)
        if files.indices.contains(index) { keep.insert(files[index]) }
        // Фото другої половини порівняння ще може вантажитись — його не скасовуємо
        if comparing, let other = otherURL { keep.insert(other) }
        loader.cancelPending(keeping: keep)
        for (i, url) in urls.enumerated() {
            loader.load(url, priority: i == 0 ? .high : .normal, wholeFile: isNetworkFolder, completion: nil)
        }
    }

    func navigate(_ step: Int) {
        guard !files.isEmpty else { return }
        let target = min(max(index + step, 0), files.count - 1)
        guard target != index else { NSSound.beep(); return }
        direction = step >= 0 ? 1 : -1
        index = target
        // Збільшене фото — наступне показуємо в тому ж масштабі й точці (порівняння кадрів)
        showCurrent(keepingView: canvas.viewState)
    }

    func goTo(first: Bool) {
        guard !files.isEmpty else { return }
        let target = first ? 0 : files.count - 1
        guard target != index else { return }
        direction = first ? 1 : -1
        index = target
        showCurrent(keepingView: canvas.viewState)
    }

    private func zoomChanged() {
        guard canvas.hasImage, let cur = current else {
            state.zoomText = ""
            return
        }
        let pct = Int((canvas.zoom * 100).rounded())
        state.zoomText = canvas.isFit ? L("Вписано · %d%%", pct) : "\(pct)%"
        updateOverlay()

        // Коли прев'ю вже не вистачає для поточного масштабу — показуємо оригінал.
        let needed = canvas.zoom * max(cur.displaySize.width, cur.displaySize.height)
        let have = CGFloat(max(cur.preview.width, cur.preview.height))
        if needed > have * 1.02 {
            guard !showingFull, embeddedShownFor != cur.url else { return }
            guard fullRequestedFor != cur.url else { return }
            let url = cur.url
            fullRequestedFor = url
            let developed = rawShownFor == url
            let completion: (CGImage?) -> Void = { [weak self] image in
                guard let self, self.current?.url == url, self.fullRequestedFor == url,
                      (self.rawShownFor == url) == developed else { return }
                self.fullRequestedFor = nil
                guard let image else {
                    self.setDecodeText { L("Не вдалося завантажити оригінал") }
                    return
                }
                self.canvas.replaceImage(image)
                self.showingFull = true
                let (fw, fh) = (image.width, image.height)
                self.setDecodeText { L("Оригінал %d×%d", fw, fh) }
                if !developed { self.prefetchNextFull() }
            }
            if developed {
                loader.loadDevelopedFull(pairedRaw[url] ?? url, completion: completion)
            } else {
                loader.loadFull(url, completion: completion)
            }
        } else {
            // Повернулися до малого масштабу — назад на прев'ю (воно чіткіше при зменшенні)
            fullRequestedFor = nil
            if showingFull {
                canvas.replaceImage(cur.preview)
                showingFull = false
            }
        }
    }

    /// Поки фото збільшене, наперед вантажимо оригінал наступного — гортання в зумі без розмитого прев'ю.
    private func prefetchNextFull() {
        guard !canvas.isFit else { return }
        let next = index + direction
        guard files.indices.contains(next), !ImageLoader.isCloudOnly(files[next]),
              !isNetworkFolder || ImageLoader.hasNetworkBytes(files[next]) else { return }
        loader.loadFull(files[next], completion: nil)
    }

    // MARK: - Оцінки і мітки (1–5, 6–9)

    /// Файли кадру, яким ставиться оцінка: фото і його RAW/JPEG-пара.
    private func markTargets(_ url: URL) -> [URL] { [url] + companions(of: url) }

    private var markReads: [URL: Operation] = [:]

    private func loadMark(for url: URL) {
        let targets = markTargets(url)
        guard markReads[url] == nil, transferring.isDisjoint(with: targets) else { return }
        // Швидке гортання: оцінки фото, які вже проминули, не читаємо
        let shown = [files.indices.contains(index) ? files[index] : nil, otherURL]
        for (u, op) in markReads where !shown.contains(u) && !op.isExecuting && !op.isFinished {
            op.cancel()
            markReads[u] = nil
        }
        let source = markSource(url), sidecars = markSidecars
        let request = BlockOperation()
        request.addExecutionBlock { [weak self, weak request] in
            let mark = Ratings.read(source, sidecars: sidecars)
            DispatchQueue.main.async {
                guard let self, let request, self.markReads[url] === request else { return }
                self.markReads[url] = nil
                // Під час перенесення файлу на місці немає — прочитане не є його оцінкою
                guard self.marks[url] == nil, self.transferring.isDisjoint(with: targets) else { return }
                self.marks[url] = mark
                if self.files.indices.contains(self.index), self.files[self.index] == url || self.otherURL == url { self.updateOverlay() }
            }
        }
        markReads[url] = request
        markQueue.addOperation(request)
    }

    /// 1–5: поставити зірки. Повторне натискання тієї ж цифри — прибрати оцінку.
    func setRating(_ rating: Int) {
        changeMark { $0.rating = $0.rating == rating ? 0 : rating }
    }

    /// 6–9: кольорова мітка. Повторне натискання — прибрати.
    func setLabel(_ label: ColorLabel?) {
        changeMark { $0.label = $0.label == label ? nil : label }
    }

    private func changeMark(_ change: @escaping (inout PhotoMark) -> Void) {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        let targets = markTargets(url)
        guard transferring.isDisjoint(with: targets) else { NSSound.beep(); return }
        Self.enqueueMark(source: markSource(url), targets: targets, change: change) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let mark):
                for u in targets { self.marks[u] = mark }
                self.updateStamps(targets)
                self.updateOverlay()
            case .failure(let error):
                for u in targets {
                    self.marks[u] = nil
                    self.markReads[u] = nil          // могло прочитати ще не скасований запис
                }
                self.updateOverlay()
                self.showError(L("Не вдалося зберегти оцінку"), error)
            }
        }
    }

    // Переміщення не має вклинитися між читанням оцінки та записом XMP.
    nonisolated static func enqueueMark(source: URL, targets: [URL], change: @escaping (inout PhotoMark) -> Void,
                                        completion: @escaping (Result<PhotoMark, Error>) -> Void) {
        fileQueue.async(group: fileWrites) {
            let result = Result {
                var mark = Ratings.read(source)
                change(&mark)
                try Ratings.write(mark, to: targets)
                return mark
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: - Проявка RAW (клавіша A)

    /// A: проявити поточне RAW-фото (лише його) або RAW-пару поточного JPEG. Повторне A — назад.
    func toggleRawDevelop() {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        let pair = pairedRaw[url]
        guard ImageLoader.isRaw(url) || pair != nil else { NSSound.beep(); return }

        // Файли, де вбудований JPEG замалий (Sony ARW): за замовчуванням проявлений RAW,
        // A перемикає на JPEG камери і назад.
        if pair == nil, embeddedShownFor == url || (current?.url == url && current?.isDevelopedRAW == true) {
            if embeddedShownFor == url {
                embeddedShownFor = nil
                if let developed = loader.cached(url) { display(developed, fromCache: true) } else { showCurrent() }
                updateOverlay()
            } else {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let image = ImageLoader.decodeEmbedded(url: url)
                    DispatchQueue.main.async {
                        guard let self, self.files.indices.contains(self.index), self.files[self.index] == url else { return }
                        if let image { self.display(image, fromCache: false, embedded: true) } else { NSSound.beep() }
                    }
                }
            }
            return
        }

        if rawShownFor == url {
            rawShownFor = nil
            if let embedded = loader.cached(url) { display(embedded, fromCache: true) } else { showCurrent() }
            updateOverlay()
            return
        }
        guard rawDeveloping != url else { return }
        rawDeveloping = url
        updateOverlay()
        setDecodeText { L("Проявка RAW…") }
        loader.loadDeveloped(pair ?? url, priority: .veryHigh) { [weak self] image in
            guard let self, self.files.indices.contains(self.index), self.files[self.index] == url,
                  self.rawDeveloping == url else { return }
            self.rawDeveloping = nil
            if let image {
                // Проявлений RAW пари показуємо як той самий кадр (JPEG), щоб зум і поворот лишились
                self.display(pair == nil ? image : image.shown(as: url), fromCache: false, developed: true)
            } else {
                self.setDecodeText { L("Не вдалося проявити RAW") }
                self.updateOverlay()
            }
        }
    }

    // MARK: - Видалення

    static func shouldSuppressDelete(_ response: NSApplication.ModalResponse, checked: Bool) -> Bool {
        checked && response == .alertFirstButtonReturn
    }

    private static let skipDeleteConfirmKey = "skipDeleteConfirmation"
    /// Відкрито діалог-аркуш (видалення, «Перемістити позначені…») — другий не відкриваємо.
    private var isShowingSheet = false

    /// Delete / Backspace. Поки користувач не поставив «Більше не показувати», спершу питаємо.
    func deleteCurrent() {
        guard files.indices.contains(index), !isShowingSheet, !transferring.contains(files[index]) else { return }
        let url = files[index]
        if UserDefaults.standard.bool(forKey: Self.skipDeleteConfirmKey) {
            moveToTrash(url)
            return
        }

        let names = ([url] + companions(of: url)).map { $0.lastPathComponent }.joined(separator: ", ")
        let alert = NSAlert()
        alert.messageText = L("Перемістити фото в Кошик?")
        alert.informativeText = L("«%@» буде переміщено в Кошик, а не видалено назавжди. Повернути фото можна з Кошика або клавішами ⌘Z, поки програма відкрита.", names)
        alert.addButton(withTitle: L("Перемістити в Кошик"))
        alert.addButton(withTitle: L("Скасувати")).keyEquivalent = "\u{1b}"   // Esc — скасувати
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L("Більше не показувати")

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.isShowingSheet = false
            if Self.shouldSuppressDelete(response, checked: alert.suppressionButton?.state == .on) {
                UserDefaults.standard.set(true, forKey: Self.skipDeleteConfirmKey)
            }
            if response == .alertFirstButtonReturn { self.moveToTrash(url) }
            self.window?.makeFirstResponder(self.canvas)
        }
        isShowingSheet = true
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    /// Пара до фото: файл з тим самим іменем, але іншим розширенням, якщо один із них RAW
    /// (IMG_3447.CR3 + IMG_3447.JPG). Видаляються і відновлюються разом.
    private func companions(of url: URL) -> [URL] {
        guard let group = sameName[Self.nameKey(url)], group.count > 1,
              let (raw, jpg) = Self.rawJPEGPair(in: group) else { return [] }
        if url == raw { return [jpg] }
        return url == jpg ? [raw] : []
    }

    /// Ім'я без розширення — однакове у RAW і JPEG одного кадру. Усі файли списку — з однієї папки.
    private static func nameKey(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.lowercased()
    }

    /// Звідки читати оцінку кадру: з RAW (його .xmp головний), інакше з самого файлу.
    private func markSource(_ url: URL) -> URL {
        pairedRaw[url] ?? companions(of: url).first(where: ImageLoader.isRaw) ?? url
    }

    /// Усі файли кадру: фото, його RAW/JPEG-пара і файл-супутник з оцінкою (IMG_0001.xmp).
    /// Складається з двох кроків: фото — з головного потоку, а наявність .xmp перевіряється
    /// вже у фоні (на мережевому диску це звернення до сервера).
    private func framePhotos(_ url: URL) -> [URL] { [url] + companions(of: url) }

    /// Переміщує кадр (фото, пару RAW+JPEG і .xmp) в Кошик і показує наступне.
    private func moveToTrash(_ url: URL) {
        // Кадр уже видаляється або переноситься — друге натискання не має слати його в Кошик ще раз
        let photos = framePhotos(url)
        guard transferring.isDisjoint(with: photos) else { return }
        transferring.formUnion(photos)
        Self.recycle(photos) { [weak self] group, trashed, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.transferring.subtract(photos)
                let moved = group.compactMap { original in trashed[original].map { (original: original, movedTo: $0) } }
                if !moved.isEmpty { self.undoStack.append(moved) }
                if let error {
                    if moved.isEmpty {
                        // Нічого не перемістилось — найчастіше на диску немає Кошика (мережева папка, флешка)
                        self.offerPermanentDelete(url, group: group, error: error)
                        return
                    }
                    // Частину файлів кадру (напр. RAW з пари) не вдалося перемістити — теж повідомляємо
                    self.showError(L("Не вдалося перемістити «%@» у Кошик", url.lastPathComponent), error)
                }
                self.removeFromList(Set(moved.map { $0.original }))
            }
        }
    }

    /// Переміщує фото з їхніми .xmp у Кошик у порядку файлової черги. Черга стоїть до кінця операції.
    /// completion отримує всі файли кадру і приходить не з головного потоку.
    nonisolated static func recycle(_ photos: [URL], completion: @escaping ([URL], [URL: URL], Error?) -> Void) {
        fileWrites.enter()
        fileQueue.async {
            let group = Ratings.Sidecars().includingSidecars(photos)
            // recycle повертається до завершення операції. Призупиняємо тільки файлову чергу.
            fileQueue.suspend()
            // Відповідь приходить на чергу виклику: з призупиненої fileQueue вона не прийшла б ніколи
            DispatchQueue.global(qos: .userInitiated).async {
                NSWorkspace.shared.recycle(group) { trashed, error in
                    completion(group, trashed, error)
                    fileQueue.resume()
                    fileWrites.leave()
                }
            }
        }
    }

    /// Кошик недоступний: як і Finder, пропонуємо видалити одразу. Питаємо щоразу —
    /// «Більше не показувати» сюди не стосується, бо повернути файл уже не можна.
    private func offerPermanentDelete(_ url: URL, group: [URL], error: Error) {
        guard !isShowingSheet else { return }
        let names = group.map { $0.lastPathComponent }.joined(separator: ", ")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L("Не вдалося перемістити «%@» у Кошик", url.lastPathComponent)
        alert.informativeText = error.localizedDescription + "\n\n"
            + L("Видалити «%@» назавжди? Цю дію не можна скасувати.", names)
        let delete = alert.addButton(withTitle: L("Видалити назавжди"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""                                             // Enter не видаляє випадково
        alert.addButton(withTitle: L("Скасувати")).keyEquivalent = "\u{1b}"   // Esc — скасувати

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.isShowingSheet = false
            self.window?.makeFirstResponder(self.canvas)
            if response == .alertFirstButtonReturn { self.deletePermanently(url, group: group) }
        }
        isShowingSheet = true
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    private func deletePermanently(_ url: URL, group: [URL]) {
        guard transferring.isDisjoint(with: group) else { return }
        transferring.formUnion(group)
        Self.fileQueue.async(group: Self.fileWrites) { [weak self] in
            var removed = Set<URL>()
            var failure: Error?
            for file in group {
                do {
                    try FileManager.default.removeItem(at: file)
                    removed.insert(file)
                } catch {
                    failure = error
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.transferring.subtract(group)
                if let failure { self.showError(L("Не вдалося видалити «%@»", url.lastPathComponent), failure) }
                if !removed.isEmpty {
                    self.removeFromList(removed)
                    self.foldersChanged([url.deletingLastPathComponent()])
                }
            }
        }
    }

    /// Прибирає зі списку файли, яких у папці більше немає (видалені або переміщені), і показує наступне фото.
    private func removeFromList(_ removed: Set<URL>) {
        markSidecars = Ratings.Sidecars()       // власник .xmp міг змінитися
        for u in removed {
            loader.forget(u)
            ThumbnailCache.shared.forget(u)
            markReads[u] = nil
            marks[u] = nil
        }
        let currentURL = files.indices.contains(index) ? files[index] : nil
        let before = files.prefix(index).filter { removed.contains($0) }.count
        if comparing, let other = otherURL, removed.contains(other) { exitCompare() }
        allFiles.removeAll { removed.contains($0) }
        if files.isEmpty {
            current = nil
            index = 0
            clearInfo()
            state.fileName = ""
            updatePosition()
            showHint { L("У папці більше немає зображень") }
            return
        }
        if let currentURL, !removed.contains(currentURL) {
            // Поточне фото лишилось — лише зсуваємо номер
            index = files.firstIndex(of: currentURL) ?? 0
            updatePosition()
        } else {
            // Прибрали поточне — показуємо наступне (або попереднє, якщо це було останнє)
            index = min(max(index - before, 0), files.count - 1)
            // Наступне фото — те саме, що вже в другій половині: порівнювати його з собою нема сенсу
            if comparing, files[index] == otherURL { exitCompare() }
            showCurrent()
        }
    }

    var canUndo: Bool { !undoInProgress && !undoStack.isEmpty }

    /// ⌘Z: повертає останнє видалене (з Кошика) або переміщене (з «Відсортовано») на старе місце.
    func undo() {
        guard canUndo else { NSSound.beep(); return }
        undoInProgress = true
        // Поки триває відновлення, нові операції можуть доповнити стек.
        let position = undoStack.count - 1
        let group = undoStack[position]
        Self.fileQueue.async(group: Self.fileWrites) { [weak self] in
            let result = Sorter.rollback(group, mode: .move)
            DispatchQueue.main.async {
                guard let self else { return }
                self.undoInProgress = false
                if result.failures.isEmpty {
                    self.undoStack.remove(at: position)
                } else {
                    self.undoStack[position] = result.failures.map { $0.item }
                    self.showError(L("Не вдалося відновити всі файли. Повторіть ⌘Z після усунення помилки."),
                                   Sorter.RollbackFailure(cause: nil, failures: result.failures))
                }
                self.showRestored(result.restored, from: group.map { $0.movedTo.deletingLastPathComponent() })
            }
        }
    }

    private func showRestored(_ restored: [URL], from folders: [URL]) {
        guard let first = restored.first(where: { $0.pathExtension.lowercased() != "xmp" }) else { return }
        foldersChanged(folders + [first.deletingLastPathComponent()])
        // Повертаємо у список, якщо переглядаємо ту саму папку
        let folder = first.deletingLastPathComponent().standardizedFileURL.path
        if openedFolder?.path == folder {
            markSidecars = Ratings.Sidecars()
            allFiles = Self.merging(restored.filter { $0.pathExtension.lowercased() != "xmp" }, into: allFiles)
            let shown = restored.first { files.contains($0) } ?? first
            index = files.firstIndex(of: shown) ?? 0
            showCurrent()
        } else {
            open(first)
        }
    }

    static func merging(_ restored: [URL], into list: [URL]) -> [URL] {
        let known = Set(list)
        return (list + restored.filter { !known.contains($0) })
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    // MARK: - Відсортовано (M / C, «Перемістити позначені…»)

    /// Куди переносити: обрана папка або «Відсортовано» в поточній.
    var sortFolderName: String {
        guard let url = files.first else { return Sorter.customFolder?.lastPathComponent ?? L("Відсортовано") }
        return Sorter.destination(for: url).lastPathComponent
    }

    /// Кадри, які зараз переносяться, — щоб повторне M чи Delete не чіпали їх удруге.
    private var transferring = Set<URL>()

    private func recordMove(_ done: [Sorter.Transfer]) {
        undoStack.append(done)
        removeFromList(Set(done.map { $0.original }))
    }

    /// M — перемістити поточне фото (з парою і .xmp), C — скопіювати.
    func sendCurrent(_ mode: Sorter.Mode) {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        let photos = framePhotos(url)
        guard transferring.isDisjoint(with: photos) else { return }
        transferring.formUnion(photos)
        // Перенесення затягнулось (інший диск, хмара) — показуємо, що воно йде
        let slow = DispatchWorkItem { [weak self] in self?.flash(mode == .move ? L("Переміщення…") : L("Копіювання…"), sticky: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: slow)
        Self.fileQueue.async(group: Self.fileWrites) { [weak self] in
            // Папку призначення і .xmp шукаємо тут, у фоні: на мережевому диску це звернення до сервера
            let folder = Sorter.destination(for: url)
            let result = Result { try Sorter.transfer(Ratings.Sidecars().includingSidecars(photos), to: folder, mode: mode) }
            DispatchQueue.main.async {
                slow.cancel()
                guard let self else { return }
                self.transferring.subtract(photos)
                switch result {
                case .success(let done):
                    if mode == .move {
                        self.recordMove(done)
                    }
                    self.flash(mode == .move ? L("Переміщено в «%@»", folder.lastPathComponent) : L("Скопійовано в «%@»", folder.lastPathComponent))
                    self.foldersChanged([folder, url.deletingLastPathComponent()])
                case .failure(let error):
                    self.flashText = nil
                    self.updateOverlay()
                    if let rollback = error as? Sorter.RollbackFailure {
                        if mode == .move { self.recordMove(rollback.failures.map { $0.item }) }
                        self.foldersChanged([folder, url.deletingLastPathComponent()])
                    }
                    self.showError(L("Не вдалося перенести «%@»", url.lastPathComponent), error)
                }
            }
        }
    }

    private static let sortRuleKey = "sortMarkedRule"
    private static let sortModeKey = "sortMarkedCopy"

    /// «Перемістити позначені…»: усі фото з потрібною оцінкою або міткою — одним махом.
    func sendMarked() {
        guard let first = files.first, !isShowingSheet else { return }
        let frames = files
        let missing = frames.filter { marks[$0] == nil }
        let sources = missing.map(markSource)
        if !missing.isEmpty { flash(L("Читання оцінок…"), sticky: true) }
        Self.fileQueue.async { [weak self] in
            let sidecars = Ratings.Sidecars()
            let found = sources.map { Ratings.read($0, sidecars: sidecars) }
            let folder = Sorter.destination(for: first)
            DispatchQueue.main.async {
                guard let self else { return }
                for (u, m) in zip(missing, found) where self.marks[u] == nil { self.marks[u] = m }
                self.flashText = nil
                self.updateOverlay()
                let current = Set(self.files)
                let remaining = frames.filter(current.contains)
                guard !remaining.isEmpty, !self.isShowingSheet else { return }
                self.showSortDialog(frames: remaining, folder: folder)
            }
        }
    }

    /// Правила відбору в діалозі: ★1+ … ★5+, потім кольорові мітки.
    private func matches(_ mark: PhotoMark, rule: Int) -> Bool {
        rule < 5 ? mark.rating >= rule + 1 : mark.label == ColorLabel.allCases[rule - 5]
    }

    private func showSortDialog(frames: [URL], folder: URL) {
        let rule = NSPopUpButton()
        for r in 1...5 { rule.addItem(withTitle: L("%@ і вище", String(repeating: "★", count: r))) }
        for label in ColorLabel.allCases { rule.addItem(withTitle: L("Мітка: %@", label.title)) }
        rule.selectItem(at: min(UserDefaults.standard.integer(forKey: Self.sortRuleKey), rule.numberOfItems - 1))
        let mode = NSPopUpButton()
        mode.addItems(withTitles: [L("Перемістити"), L("Скопіювати")])
        mode.selectItem(at: UserDefaults.standard.bool(forKey: Self.sortModeKey) ? 1 : 0)
        let count = NSTextField(labelWithString: "")
        let whereLabel = NSTextField(labelWithString: L("Куди: %@", (folder.path as NSString).abbreviatingWithTildeInPath))
        whereLabel.lineBreakMode = .byTruncatingMiddle
        whereLabel.textColor = .secondaryLabelColor

        func selected() -> [[URL]] {
            var busy = transferring
            return frames.compactMap { url in
                guard matches(marks[url] ?? PhotoMark(), rule: rule.indexOfSelectedItem) else { return nil }
                let photos = framePhotos(url)
                guard busy.isDisjoint(with: photos) else { return nil }
                busy.formUnion(photos)
                return photos
            }
        }
        let alert = NSAlert()
        alert.messageText = L("Перемістити позначені фото")
        alert.addButton(withTitle: L("Перемістити"))
        alert.addButton(withTitle: L("Скасувати")).keyEquivalent = "\u{1b}"
        let refresh = {
            let chosen = selected()
            let selection = rule.indexOfSelectedItem
            count.stringValue = L("Підходить: %d фото (…)", chosen.count)
            DispatchQueue.global(qos: .userInitiated).async {
                let sidecars = Ratings.Sidecars()
                let fileCount = chosen.reduce(0) { $0 + sidecars.includingSidecars($1).count }
                DispatchQueue.main.async {
                    guard rule.indexOfSelectedItem == selection else { return }
                    count.stringValue = L("Підходить: %d фото (%d файлів)", chosen.count, fileCount)
                }
            }
            alert.buttons.first?.title = mode.indexOfSelectedItem == 1 ? L("Скопіювати") : L("Перемістити")
            alert.buttons.first?.isEnabled = !chosen.isEmpty
        }
        let actions = PopUpActions(refresh)
        rule.target = actions; rule.action = #selector(PopUpActions.changed)
        mode.target = actions; mode.action = #selector(PopUpActions.changed)

        func row(_ title: String, _ control: NSView) -> NSStackView {
            let label = NSTextField(labelWithString: title)
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: 90).isActive = true
            return NSStackView(views: [label, control])
        }
        let stack = NSStackView(views: [row(L("Які фото:"), rule), row(L("Дія:"), mode), whereLabel, count])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: 120)
        whereLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 340).isActive = true
        alert.accessoryView = stack
        refresh()

        isShowingSheet = true
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            _ = actions
            guard let self else { return }
            self.isShowingSheet = false
            self.window?.makeFirstResponder(self.canvas)
            UserDefaults.standard.set(rule.indexOfSelectedItem, forKey: Self.sortRuleKey)
            UserDefaults.standard.set(mode.indexOfSelectedItem == 1, forKey: Self.sortModeKey)
            guard response == .alertFirstButtonReturn else { return }
            self.transferMarked(selected(), to: folder, mode: mode.indexOfSelectedItem == 1 ? .copy : .move)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    private func transferMarked(_ groups: [[URL]], to folder: URL, mode: Sorter.Mode) {
        guard !groups.isEmpty else { return }
        let busy = Set(groups.joined())
        transferring.formUnion(busy)
        flash(mode == .move ? L("Переміщення…") : L("Копіювання…"), sticky: true)
        Self.fileQueue.async(group: Self.fileWrites) { [weak self] in
            var done: [Sorter.Transfer] = []
            var failure: (URL, Error)?
            var frameCount = 0
            let sidecars = Ratings.Sidecars()
            let names = Sorter.DestinationNames()
            for photos in groups {
                do {
                    done += try Sorter.transfer(sidecars.includingSidecars(photos), to: folder, mode: mode, names: names)
                    frameCount += 1
                } catch {
                    if mode == .move, let rollback = error as? Sorter.RollbackFailure {
                        done += rollback.failures.map { $0.item }
                    }
                    failure = (photos[0], error)
                    break
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.transferring.subtract(busy)
                if mode == .move, !done.isEmpty {
                    self.recordMove(done)
                }
                self.flash(mode == .move ? L("Переміщено %d фото в «%@»", frameCount, folder.lastPathComponent)
                                         : L("Скопійовано %d фото в «%@»", frameCount, folder.lastPathComponent))
                self.foldersChanged([folder] + groups.prefix(1).map { $0[0].deletingLastPathComponent() })
                if let (url, error) = failure {
                    self.showError(L("Не вдалося перенести «%@»", url.lastPathComponent), error)
                }
            }
        }
    }

    /// Після переміщення: оновити в панелі папок кількість фото і нові підпапки.
    /// Кілька M/C поспіль збираються в одне оновлення — кожна папка читається один раз.
    private func foldersChanged(_ folders: [URL]) {
        let scheduled = !foldersToRefresh.isEmpty
        for f in folders {
            foldersToRefresh.insert(f.standardizedFileURL)
            foldersToRefresh.insert(f.deletingLastPathComponent().standardizedFileURL)
        }
        guard !scheduled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            let all = self.foldersToRefresh
            self.foldersToRefresh = []
            self.folderPanel.refresh(all)
        }
    }

    private var foldersToRefresh = Set<URL>()

    /// Меню «Файл → Папка для відсортованих…».
    func chooseSortFolder() {
        let alert = NSAlert()
        alert.messageText = L("Папка для відсортованих фото")
        let now = Sorter.customFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath }
            ?? L("підпапка «%@» у папці з фото", L("Відсортовано"))
        alert.informativeText = L("Зараз: %@", now)
        alert.addButton(withTitle: L("Обрати папку…"))
        alert.addButton(withTitle: L("Підпапка «%@»", L("Відсортовано")))
        alert.addButton(withTitle: L("Скасувати")).keyEquivalent = "\u{1b}"
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = L("Обрати")
                panel.message = L("Куди переносити фото клавішами M і C")
                let done: (NSApplication.ModalResponse) -> Void = { r in
                    if r == .OK, let url = panel.url { Sorter.customFolder = url }
                }
                // Аркуш із аркуша не відкривається — чекаємо, поки закриється попередній
                DispatchQueue.main.async {
                    if let window = self.window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
                }
            case .alertSecondButtonReturn:
                Sorter.customFolder = nil
            default:
                break
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    // MARK: - Меню на правий клік

    private func contextMenu() -> NSMenu? {
        guard files.indices.contains(index) else { return nil }
        let url = files[index]
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = [],
                  enabled: Bool = true, _ action: @escaping () -> Void) {
            let i = ClosureMenuItem(title: title, keyEquivalent: key, action: action)
            i.keyEquivalentModifierMask = mods
            i.isEnabled = enabled
            menu.addItem(i)
        }
        let editorTitle = externalEditorName.map { L("Відкрити в %@ (E)", $0) } ?? L("Відкрити в іншій програмі (E)")
        item(editorTitle) { [weak self] in self?.openInExternalEditor() }
        item(L("Показати у Finder"), "r", .command) { [weak self] in self?.showInFinder() }
        menu.addItem(.separator())
        item(L("Перемістити в «%@» (M)", sortFolderName)) { [weak self] in self?.sendCurrent(.move) }
        item(L("Скопіювати в «%@» (C)", sortFolderName)) { [weak self] in self?.sendCurrent(.copy) }
        item(L("Перемістити позначені…")) { [weak self] in self?.sendMarked() }
        menu.addItem(.separator())
        if comparing {
            item(L("Розкладка порівняння (\\): %@", compareLayoutTitle)) { [weak self] in self?.cycleCompareLayout() }
            item(L("Закрити порівняння (Esc)")) { [weak self] in self?.exitCompare() }
            menu.addItem(.separator())
        }
        item(L("Копіювати файл"), "c", .command) { [weak self] in self?.copyFileToPasteboard() }
        item(L("Копіювати як картинку"), "c", [.command, .option]) { [weak self] in self?.copyToPasteboard() }
        menu.addItem(.separator())
        let rateItem = NSMenuItem(title: L("Оцінка і мітка"), action: nil, keyEquivalent: "")
        let rateMenu = NSMenu()
        rateMenu.autoenablesItems = false
        let mark = marks[url] ?? PhotoMark()
        for r in 1...5 {
            let i = ClosureMenuItem(title: String(repeating: "★", count: r) + "  (\(r))", keyEquivalent: "") { [weak self] in self?.setRating(r) }
            i.state = mark.rating == r ? .on : .off
            rateMenu.addItem(i)
        }
        rateMenu.addItem(.separator())
        for (n, label) in ColorLabel.allCases.enumerated() {
            let i = ClosureMenuItem(title: "\(label.title)  (\(n + 6))", keyEquivalent: "") { [weak self] in self?.setLabel(label) }
            i.state = mark.label == label ? .on : .off
            let dot = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
                label.color.setFill(); NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill(); return true
            }
            i.image = dot
            rateMenu.addItem(i)
        }
        rateItem.submenu = rateMenu
        menu.addItem(rateItem)
        menu.addItem(.separator())
        item(L("Повернути ліворуч (L)")) { [weak self] in self?.rotate(by: -1) }
        item(L("Повернути праворуч (R)")) { [weak self] in self?.rotate(by: 1) }
        item(L("Проявити RAW / вбудований JPEG (A)"), enabled: ImageLoader.isRaw(url) || pairedRaw[url] != nil) { [weak self] in self?.toggleRawDevelop() }
        item(canvas.isFit ? L("Реальний розмір 100% (Z)") : L("Вписати у вікно (0)")) { [weak self] in self?.toggleActualSize() }
        menu.addItem(.separator())
        item(L("Перемістити в Кошик (Delete)")) { [weak self] in self?.deleteCurrent() }
        item(L("Скасувати видалення або переміщення"), "z", .command, enabled: canUndo) { [weak self] in self?.undo() }
        menu.addItem(.separator())
        item(L("Закріпити інформаційну панель (I)")) { [weak self] in self?.togglePanel() }
        menu.items.last?.state = isPinned ? .on : .off
        item(L("Повний екран (F / Enter)")) { [weak self] in self?.toggleFullScreen() }
        return menu
    }

    // MARK: - Буфер обміну

    /// Коротке повідомлення в зеленому рядку («Скопійовано»).
    private var flashText: String?

    /// `sticky` — операція триває: напис лишається, поки його не замінить результат.
    private func flash(_ text: String, sticky: Bool = false) {
        flashText = text
        updateOverlay()
        if sticky { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.flashText == text else { return }
            self.flashText = nil
            self.updateOverlay()
        }
    }

    /// ⌘C: скопіювати сам файл (як у Finder).
    func copyFileToPasteboard() {
        guard let file = displayedFile else { return }
        Clipboard.write(file: file)
        flash(L("Файл скопійовано"))
    }

    /// ⌥⌘C: скопіювати як картинку (як зараз на екрані — з поворотом і проявкою RAW).
    func copyToPasteboard() {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        let rotation = rotations[url] ?? 0
        flash(L("Копіювання…"), sticky: true)
        guard rawShownFor == url else { return copyJPEG(of: url, developed: nil, rotation: rotation) }
        // Повний RAW міг уже вийти з кешу, хоча прев'ю на екрані, — тоді проявляємо ще раз
        let raw = pairedRaw[url] ?? url
        copyingRaws.insert(raw)
        loader.loadDevelopedFull(raw) { [weak self] full in
            guard let self else { return }
            self.copyingRaws.remove(raw)
            guard let full else { return self.copyFailed() }
            self.copyJPEG(of: url, developed: full, rotation: rotation)
        }
    }

    /// RAW, які проявляються для копіювання: гортання їх не скасовує.
    private var copyingRaws = Set<URL>()

    private func copyJPEG(of url: URL, developed: CGImage?, rotation: Int) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let jpeg = Clipboard.jpegData(for: url, developed: developed, rotation: rotation)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let jpeg else { return self.copyFailed() }
                Clipboard.write(jpeg: jpeg)
                self.flash(L("Скопійовано"))
            }
        }
    }

    private func copyFailed() {
        NSSound.beep()
        flash(L("Не вдалося скопіювати"))
    }

    // MARK: - Поворот, Finder, інша програма

    /// L / R: повернути фото на екрані на 90°.
    func rotate(by step: Int) {
        guard files.indices.contains(index) else { return }
        let url = files[index]
        let value = (((rotations[url] ?? 0) + step) % 4 + 4) % 4
        rotations[url] = value
        canvas.setRotation(value)
        updateCompareLayout()
    }

    /// ⌘R: показати поточний файл у Finder.
    func showInFinder() {
        guard let file = displayedFile else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    private static let editorKey = "externalEditorPath"

    var externalEditorName: String? {
        guard let path = UserDefaults.standard.string(forKey: Self.editorKey) else { return nil }
        return FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
    }

    /// E: відкрити поточне фото в обраній програмі (Lightroom, Photoshop, DxO…). Перший раз — спитати яку.
    func openInExternalEditor() {
        guard let url = displayedFile else { return }
        if let path = UserDefaults.standard.string(forKey: Self.editorKey), FileManager.default.fileExists(atPath: path) {
            if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) }
            NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: path),
                                    configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { DispatchQueue.main.async { self.showError(L("Не вдалося відкрити «%@»", url.lastPathComponent), error) } }
            }
        } else {
            chooseExternalEditor(thenOpen: true)
        }
    }

    func chooseExternalEditor(thenOpen: Bool = false) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.message = L("Оберіть програму, в якій відкривати фото клавішею E")
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let app = panel.url else { return }
            UserDefaults.standard.set(app.path, forKey: Self.editorKey)
            if thenOpen { self.openInExternalEditor() }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    // MARK: - Панель і повний екран

    var isPanelPinned: Bool { isPinned }

    /// Клавіша I / Tab: закріпити або відкріпити панель.
    func togglePanel() {
        isPinned.toggle()
        autoShown = false
        UserDefaults.standard.set(isPinned, forKey: Self.panelDefaultsKey)
        applyPanelState(animated: true)
    }

    private func mouseMoved(to point: NSPoint) {
        // Нижній край — смуга мініатюр (y у вікні рахується знизу)
        if !stripShown, point.y <= 6, !files.isEmpty {
            setStripShown(true)
        } else if stripShown, point.y > ThumbnailStripView.height + 30 {
            setStripShown(false)
        }

        // Лівий край — панель папок
        if !foldersPinned {
            if !foldersAutoShown, point.x <= 6, point.y > ThumbnailStripView.height {
                setFoldersAutoShown(true)
            } else if foldersAutoShown, point.x > FolderPanelView.width + 30 {
                setFoldersAutoShown(false)
            }
        }

        // Правий край — інформаційна панель
        guard !isPinned, let width = window?.contentView?.bounds.width else { return }
        if !autoShown, point.x >= width - 8 {
            setAutoShown(true)
        } else if autoShown, point.x < width - Self.panelSize - 30 {
            setAutoShown(false)
        }
    }

    private func setStripShown(_ shown: Bool) {
        guard stripShown != shown, let container = window?.contentView else { return }
        stripShown = shown
        strip.isOnScreen = shown
        if shown { strip.scrollToCurrent(animated: false) }
        // Лише виїжджає знизу, без зміни прозорості: на повністю прозорій смузі
        // macOS іноді не малює мініатюри, які встигли завантажитися.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            stripBottom.animator().constant = shown ? 0 : ThumbnailStripView.height
            container.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            if shown { self?.strip.redrawVisible() }
        })
    }

    /// Перехід до фото за номером (клік по мініатюрі).
    func goTo(index target: Int) {
        guard files.indices.contains(target), target != index else { return }
        direction = target > index ? 1 : -1
        index = target
        showCurrent(keepingView: canvas.viewState)
        window?.makeFirstResponder(canvas)
    }

    var isFolderPanelPinned: Bool { foldersPinned }

    /// P: закріпити або відкріпити панель папок.
    func toggleFolderPanel() {
        foldersPinned.toggle()
        foldersAutoShown = false
        UserDefaults.standard.set(foldersPinned, forKey: Self.foldersDefaultsKey)
        applyFolderPanelState(animated: true)
    }

    private func setFoldersAutoShown(_ shown: Bool) {
        guard !foldersPinned, foldersAutoShown != shown else { return }
        foldersAutoShown = shown
        applyFolderPanelState(animated: true)
    }

    private func applyFolderPanelState(animated: Bool) {
        let visible = foldersPinned || foldersAutoShown
        stageToLeftEdge.isActive = !foldersPinned
        stageToFolders.isActive = foldersPinned
        let offset: CGFloat = visible ? 0 : -FolderPanelView.width
        let alpha: CGFloat = visible ? 1 : 0
        guard animated, let container = window?.contentView else {
            folderLeading.constant = offset
            folderPanel.alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            folderLeading.animator().constant = offset
            folderPanel.animator().alphaValue = alpha
            container.layoutSubtreeIfNeeded()
        }
    }

    private func setAutoShown(_ shown: Bool) {
        guard !isPinned, autoShown != shown else { return }
        autoShown = shown
        applyPanelState(animated: true)
    }

    private func applyPanelState(animated: Bool) {
        let visible = isPinned || autoShown
        if visible || !animated { state.panelActive = visible }
        updateHistogram()
        canvasToEdge.isActive = !isPinned
        canvasToPanel.isActive = isPinned
        let offset: CGFloat = visible ? 0 : Self.panelSize
        let alpha: CGFloat = visible ? 1 : 0
        guard animated, let container = window?.contentView else {
            panelTrailing.constant = offset
            panel.alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            panelTrailing.animator().constant = offset
            panel.animator().alphaValue = alpha
            container.layoutSubtreeIfNeeded()
        } completionHandler: { [weak self] in
            guard let self, !self.isPinned, !self.autoShown else { return }
            self.state.panelActive = false
        }
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    func enterFullScreen() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.toggleFullScreen(nil)
    }

    func toggleActualSize() { canvas.toggleActualSize() }
    func fit() { canvas.fit() }
    func zoomIn() { canvas.zoomStep(1.25) }
    func zoomOut() { canvas.zoomStep(1 / 1.25) }

    // MARK: - Клавіатура (за кодами клавіш, тож працює і в українській розкладці)

    /// Стрілки, PageUp/PageDown і +/− — їх можна тримати.
    private static let repeatableKeys: Set<UInt16> = [123, 124, 125, 126, 116, 121, 24, 69, 27, 78]

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return false }
        // Утримання клавіші: повторюємо лише гортання і масштаб. Інакше Delete видаляв би фото
        // одне за одним, цифри вмикали й вимикали б оцінку, а Esc закривав би і порівняння, і програму.
        if event.isARepeat, !Self.repeatableKeys.contains(event.keyCode) { return true }

        switch event.keyCode {
        case 124, 125, 121: navigate(1)                 // → ↓ PageDown
        case 123, 126, 116: navigate(-1)                // ← ↑ PageUp
        case 51, 117: deleteCurrent()                   // Backspace / Delete — у Кошик
        case 49: toggleActualSize()                     // Пробіл — як Z: вписати ↔ 100%
        case 115: goTo(first: true)                     // Home
        case 119: goTo(first: false)                    // End
        case 36, 76, 3: toggleFullScreen()              // Enter, F
        case 53 where comparing:                        // Esc у порівнянні — закрити порівняння
            exitCompare()
        case 53:                                        // Esc — повністю закрити програму
            NSApp.terminate(nil)
        case 34, 48: togglePanel()                      // I, Tab
        case 35: toggleFolderPanel()                    // P — панель папок
        case 17:                                        // T — рядок зверху
            let on = !canvas.isOverlayEnabled
            stage.left.isOverlayEnabled = on
            stage.right.isOverlayEnabled = on
        case 0: toggleRawDevelop()                      // A — проявити RAW
        case 37: rotate(by: -1)                         // L — повернути проти годинникової
        case 15: rotate(by: 1)                          // R — повернути за годинниковою
        case 14: openInExternalEditor()                 // E — відкрити в іншій програмі
        case 42 where comparing: cycleCompareLayout()   // \\ — розкладка порівняння
        case 46: sendCurrent(.move)                     // M — перемістити у «Відсортовано»
        case 8: sendCurrent(.copy)                      // C — скопіювати у «Відсортовано»
        case 6: toggleActualSize()                      // Z (і Пробіл)
        case 18, 83: setRating(1)                       // 1–5 — зірки (і на цифровому блоці)
        case 19, 84: setRating(2)
        case 20, 85: setRating(3)
        case 21, 86: setRating(4)
        case 23, 87: setRating(5)
        case 22, 88: setLabel(.red)                     // 6–9 — кольорові мітки, як у Lightroom
        case 26, 89: setLabel(.yellow)
        case 28, 91: setLabel(.green)
        case 25, 92: setLabel(.blue)
        case 29: fit()                                  // 0
        case 24, 69: zoomIn()                           // = / +
        case 27, 78: zoomOut()                          // - (і на цифровому блоці)
        default: return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        histogramWork?.cancel()
        listingToken = UUID()
    }
}
