import AppKit

/// Перенесення відібраних фото в папку «Відсортовано» (клавіші M / C і «Перемістити позначені…»).
enum Sorter {
    enum Mode { case move, copy }

    typealias Transfer = (original: URL, movedTo: URL)

    struct RollbackFailure: LocalizedError {
        let cause: Error?
        let failures: [(item: Transfer, error: Error)]

        var errorDescription: String? {
            let details = failures.map { "\($0.item.movedTo.path) — \($0.error.localizedDescription)" }
            return ([cause?.localizedDescription, L("Не вдалося скасувати операцію для файлів")].compactMap { $0 } + details)
                .joined(separator: "\n")
        }
    }

    static func rollback(_ items: [Transfer], mode: Mode) -> (restored: [URL], failures: [(item: Transfer, error: Error)]) {
        var restored: [URL] = []
        var failures: [(Transfer, Error)] = []
        for item in items {
            do {
                if mode == .move {
                    try FileManager.default.moveItem(at: item.movedTo, to: item.original)
                    restored.append(item.original)
                } else {
                    try FileManager.default.removeItem(at: item.movedTo)
                }
            } catch {
                failures.append((item, error))
            }
        }
        return (restored, failures)
    }

    private static let folderKey = "sortFolderPath"

    /// Обрана користувачем папка; nil — підпапка «Відсортовано» в поточній папці.
    static var customFolder: URL? {
        get { UserDefaults.standard.string(forKey: folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) } }
        set { UserDefaults.standard.set(newValue?.path, forKey: folderKey) }
    }

    /// Назви підпапки обома мовами інтерфейсу.
    private static let defaultNames = ["Відсортовано", "Sorted"]

    static func destination(for photo: URL) -> URL {
        let here = photo.deletingLastPathComponent()
        // Обрана папка — та сама, де фото: переносити нема куди, беремо підпапку
        if let custom = customFolder, custom.standardizedFileURL.path != here.standardizedFileURL.path {
            return custom
        }
        // Уже є підпапка, створена іншою мовою інтерфейсу, — складаємо туди ж, а не в нову
        for name in [L("Відсортовано")] + defaultNames {
            let url = here.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { return url }
        }
        return here.appendingPathComponent(L("Відсортовано"), isDirectory: true)
    }

    // Резервуємо спільне ім’я для всіх розширень, щоб не утворити чужу пару або прив’язку XMP.
    final class DestinationNames {
        private var occupied = Set<String>()
        private var indexedFolder: URL?
        func reserve(_ base: String, in folder: URL) throws -> Int {
            if indexedFolder != folder {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                occupied = Set(names.map { ($0 as NSString).deletingPathExtension.lowercased() })
                indexedFolder = folder
            }
            var n = 1
            while !occupied.insert(n == 1 ? base : "\(base) (\(n))").inserted { n += 1 }
            return n
        }
    }

    /// Переносить групу файлів одного кадру (фото, його пара, .xmp) в `folder`.
    /// Наявні файли не перезаписує: група отримує спільний номер «IMG_0001 (2).JPG», «IMG_0001 (2).CR3».
    /// Якщо щось не вдалося — уже перенесене повертається назад, і помилка йде далі.
    /// Повертає пари (звідки, куди).
    static func transfer(_ group: [URL], to folder: URL, mode: Mode, names: DestinationNames = DestinationNames()) throws -> [Transfer] {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        func target(_ url: URL, _ n: Int) -> URL {
            let base = url.deletingPathExtension().lastPathComponent
            let name = n == 1 ? base : "\(base) (\(n))"
            return folder.appendingPathComponent(name).appendingPathExtension(url.pathExtension)
        }
        guard let first = group.first else { return [] }
        let n = try names.reserve(first.deletingPathExtension().lastPathComponent.lowercased(), in: folder)

        var done: [Transfer] = []
        do {
            for url in group {
                let to = target(url, n)
                // Між дисками moveItem копіює і лише після успішного копіювання видаляє оригінал
                if mode == .move { try fm.moveItem(at: url, to: to) } else { try fm.copyItem(at: url, to: to) }
                done.append((url, to))
            }
        } catch {
            let failures = rollback(done.reversed(), mode: mode).failures
            if !failures.isEmpty { throw RollbackFailure(cause: error, failures: failures) }
            throw error
        }
        return done
    }
}

/// Ціль для списків у діалозі: будь-яка зміна — перерахувати.
final class PopUpActions: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func changed() { handler() }
}
