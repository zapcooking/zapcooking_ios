import Foundation

/// The shots of a Bite that isn't posted yet, in the app's own storage, one folder per account.
/// They are kept until the Bite is live or discarded, and stay out of the phone's backups.
///
/// A shot is recorded to `inProgress` and gets its number once it's finished. When the app was
/// closed between the two, the next `init` does it. So open them once, and never during a shot.
/// What `init` can't read stays in the folder until the cook says it may go.
nonisolated struct BiteShots: Sendable {
    /// In seconds, for all shots together. A chosen video has limits of its own.
    static let longest = 15.0
    static let shortest = 1.0

    struct Shot: Equatable, Sendable {
        let file: URL
        let seconds: Double
    }

    private let folder: URL
    private(set) var shots: [Shot] = []
    /// Found by `init`, but not readable now. It may be later.
    private(set) var unreadable: [URL] = []

    var seconds: Double { shots.reduce(0) { $0 + $1.seconds } }
    /// How long the next shot may be.
    var left: Double { max(0, Self.longest - seconds) }
    /// A file is a frame longer or shorter than what was asked for, so the end isn't exact.
    var isFull: Bool { left < 0.1 }
    var isLongEnough: Bool { seconds >= Self.shortest }
    /// Where each shot ends on the time bar, 0 to 1.
    var ends: [Double] {
        var sum = 0.0
        return shots.map { sum += $0.seconds; return min(1, sum / Self.longest) }
    }

    /// Where the camera records to. It isn't a shot until `keep`.
    var inProgress: URL { folder.appendingPathComponent(Self.recording) }
    private static let recording = "recording.mov"

    /// The shots put together. Made again each time, so an old or half a one is never used.
    var finished: URL { folder.appendingPathComponent("bite.mp4") }

    /// Whether something was recorded or written, and not posted. Doesn't open anything.
    static func isWaiting(in folder: URL) -> Bool {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return found.contains { number($0) != nil || $0.lastPathComponent == recording || $0.lastPathComponent == BiteDraft.name || chosenNames.contains($0.lastPathComponent) }
    }

    // MARK: - A chosen video, instead of shots

    private static let chosenNames = ["chosen.mp4", "chosen.mov"]

    static func chosen(in folder: URL) -> URL? {
        chosenNames.map(folder.appendingPathComponent).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Moves it there, over the one before.
    static func setChosen(_ file: URL, isQuickTime: Bool, in folder: URL) throws {
        // There may be no shots, so also no folder yet.
        try makeFolder(folder)
        deleteChosen(in: folder)
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent(isQuickTime ? "chosen.mov" : "chosen.mp4"))
    }

    static func deleteChosen(in folder: URL) {
        for name in chosenNames { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }

    // MARK: - The folder

    /// In the folder that `AppDataWipe` empties.
    static func folder(for pubkey: String, in root: URL = .applicationSupportDirectory.appendingPathComponent("wisp", isDirectory: true)) -> URL {
        root.appendingPathComponent("BiteShots", isDirectory: true).appendingPathComponent(pubkey, isDirectory: true)
    }

    /// When the account leaves this phone and others stay.
    static func forget(_ pubkey: String) { try? FileManager.default.removeItem(at: folder(for: pubkey)) }

    /// Everything in it goes, also the draft. The folder stays, so that the next shot has a place.
    static func empty(_ folder: URL) throws {
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: file) }
    }

    /// Makes the folder, or throws when the phone can't store anything there.
    /// `length` reads how long a file is, and gives nil for one that can't be played.
    init(folder: URL, length: (URL) async -> Double?) async throws {
        self.folder = folder
        try makeFolder()
        let files = FileManager.default
        let found = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for file in found.sorted(by: { (Self.number($0) ?? 0) < (Self.number($1) ?? 0) }) where Self.number(file) != nil {
            if let seconds = await length(file), seconds > 0 { shots.append(Shot(file: file, seconds: seconds)) } else { unreadable.append(file) }
        }
        // The app was closed before `keep`, or halfway through the shot.
        guard hasLeftover else { return }
        if let seconds = await length(inProgress), seconds > 0 { try keep(seconds: seconds) } else { unreadable.append(inProgress) }
    }

    var hasLeftover: Bool { FileManager.default.fileExists(atPath: inProgress.path) }

    /// The readable shots stay.
    mutating func deleteUnreadable() throws {
        while let file = unreadable.last {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            unreadable.removeLast()
        }
    }

    /// Before a shot, `inProgress` has to be free. What's left there becomes a shot, and only goes
    /// when it has no length: the cook was told that it didn't record. Throws if it can't be kept.
    mutating func clear(_ length: Double?) throws {
        try makeFolder()
        guard hasLeftover else { return }
        if let length, length > 0 { try keep(seconds: length) } else { try FileManager.default.removeItem(at: inProgress) }
    }

    private func makeFolder() throws { try Self.makeFolder(folder) }

    private static func makeFolder(_ folder: URL) throws {
        // Readable while the phone is locked: a call or the lock button ends a shot, and it's saved after that.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var place = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try place.setResourceValues(values)
    }

    private static func number(_ file: URL) -> Int? {
        file.pathExtension == "mov" ? Int(file.deletingPathExtension().lastPathComponent) : nil
    }

    /// The recording has ended: it becomes the last shot.
    mutating func keep(seconds: Double) throws {
        // Counted from what's in the folder, so that an unreadable shot is never written over.
        let last = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).compactMap(Self.number).max() ?? 0
        let file = folder.appendingPathComponent("\(last + 1).mov")
        try FileManager.default.moveItem(at: inProgress, to: file)
        shots.append(Shot(file: file, seconds: seconds))
    }

    mutating func deleteLast() throws {
        guard let last = shots.last else { return }
        try FileManager.default.removeItem(at: last.file)
        shots.removeLast()
    }

    /// Once the Bite is live or discarded. Takes the unreadable ones too.
    mutating func deleteAll() throws {
        try Self.empty(folder)
        shots = []
        unreadable = []
    }
}
