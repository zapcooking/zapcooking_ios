import Foundation

/// Takes the location (and everything else that isn't picture or sound) out of
/// an MP4 or MOV, without re-encoding.
///
/// A port of the website's `src/lib/video/cleanMp4.ts`. Keep the two the same.
///
/// Nothing is moved: what goes is overwritten with zeros and, where it was a
/// box, renamed to `free`, which players skip. So every offset in the file
/// still holds, and length and quality can't change.
///
///   removed   `udta`, `meta` and `uuid` boxes at any level (Android `©xyz`,
///             3GPP `loci`, Apple `com.apple.quicktime.location.*`, XMP),
///             every track that isn't video or sound, with its samples,
///             every box we don't know, at any level,
///             leftover bytes no remaining track uses
///   refused   anything this can't read in full or can't account for,
///             fragmented files, and files where the check afterwards still
///             finds a location
///
/// Not covered: data a camera hides inside the encoded picture or sound itself.
nonisolated enum VideoLocationCleaner {
    struct Uncleanable: Error {
        let why: String
        /// For the person sending the video.
        static let message =
            "We couldn't remove location data from this video, so it wasn't uploaded. Try another video."
    }

    /// A cleaned copy of the file. Throws rather than let a location through.
    static func clean(_ data: Data) throws -> Data {
        var file = MP4File(bytes: [UInt8](data))
        try file.clean()
        return Data(file.bytes)
    }

    /// The same, off the main thread: a video can be large.
    static func cleanInBackground(_ data: Data) async throws -> Data {
        try await Task.detached(priority: .userInitiated) { try clean(data) }.value
    }
}

private nonisolated struct Box {
    let type: String
    let start: Int
    /// Where its contents start.
    let body: Int
    let end: Int
    var isFree: Bool { type == "free" || type == "skip" }
}

private nonisolated struct Track {
    let box: Box
    let id: Int
    let handler: String
    let samples: [Range<Int>]
}

/// A table with a version/flags word and a count.
private nonisolated struct Table {
    let count: Int
    let first: Int
    let width: Int
    func at(_ i: Int) -> Int { first + i * width }
}

private nonisolated func fail(_ why: String) -> VideoLocationCleaner.Uncleanable {
    VideoLocationCleaner.Uncleanable(why: why)
}

private nonisolated func names(_ list: String) -> Set<String> {
    Set(list.split(separator: " ").map(String.init))
}

/// What stays, by the box it's in ("" is the file itself). Everything else goes:
/// any box can hold a location, so one we don't know can't be left in.
private nonisolated let keptBoxes: [String: Set<String>] = [
    "": names("ftyp moov mdat"),
    "moov": names("mvhd iods trak"),
    "trak": names("tkhd tapt edts tref mdia"),
    "tapt": names("clef prof enof"),
    "edts": names("elst"),
    "mdia": names("mdhd hdlr elng minf"),
    "minf": names("vmhd smhd hdlr dinf stbl"),
    "dinf": names("dref"),
    "stbl": names(
        "stsd stts ctts cslg stss stps stsz stsc stco co64 sdtp sbgp sgpd csgp subs saiz saio padb stdp"
    ),
]
private nonisolated let keptTracks: Set<String> = ["vide", "soun"]

/// Uncompressed sound, with the bits per channel where the type settles it.
private nonisolated let pcm: [String: Int?] = [
    "raw ": nil, "twos": nil, "sowt": nil, "lpcm": nil,
    "in24": 24, "in32": 32, "fl32": 32, "fl64": 64, "ulaw": 8, "alaw": 8,
]

/// Text that only a location would put in a video. Looked for everywhere.
private nonisolated let locationText = [
    "com.apple.quicktime.location", "GPSLatitude", "GPSLongitude", "GPSCoordinates",
    "$GPGGA", "$GPRMC", "$GNGGA", "$GNRMC",
]
/// Too short to look for inside picture data: they turn up by chance.
private nonisolated let locationCodes = ["\u{a9}xyz", "loci", "GPS5", "GPS9", "GPSU"]

private nonisolated struct MP4File {
    var bytes: [UInt8]

    // MARK: - Reading. Swift stops the app on a read past the end, so every one is checked.

    func u8(_ at: Int) throws -> Int {
        guard at >= 0, at < bytes.count else { throw fail("read past the end") }
        return Int(bytes[at])
    }

    func u16(_ at: Int) throws -> Int { try u8(at) << 8 | u8(at + 1) }

    func u32(_ at: Int) throws -> Int { try u16(at) << 16 | u16(at + 2) }

    func u64(_ at: Int) throws -> Int {
        let high = try u32(at)
        // Larger than any file, and the limit the website has.
        guard high < 1 << 21 else { throw fail("size out of range") }
        return high << 32 | (try u32(at + 4))
    }

    /// Four characters, one per byte.
    func type(_ at: Int) throws -> String {
        var text = ""
        for i in 0..<4 { text.unicodeScalars.append(UnicodeScalar(UInt8(try u8(at + i)))) }
        return text
    }

    private static func product(_ a: Int, _ b: Int) throws -> Int {
        let (value, overflow) = a.multipliedReportingOverflow(by: b)
        guard !overflow else { throw fail("size out of range") }
        return value
    }

    private static func sum(_ a: Int, _ b: Int) throws -> Int {
        let (value, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw fail("size out of range") }
        return value
    }

    /// The boxes between two offsets, which they must fill exactly.
    func boxes(_ from: Int, _ to: Int) throws -> [Box] {
        var found: [Box] = []
        var at = from
        while at < to {
            // QuickTime ends some lists with four zero bytes.
            if to - at < 8 {
                if isEmpty(at..<to) { break }
                throw fail("cut short")
            }
            let type = try type(at + 4)
            var size = try u32(at)
            var body = at + 8
            if size == 1 {
                if to - at < 16 { throw fail("cut short") }
                size = try u64(at + 8)
                body = at + 16
            } else if size == 0 {
                size = to - at
            }
            if size < body - at || size > to - at { throw fail("bad size for \(type)") }
            found.append(Box(type: type, start: at, body: body, end: at + size))
            at += size
        }
        return found
    }

    func boxes(in box: Box) throws -> [Box] { try boxes(box.body, box.end) }

    func table(_ box: Box?, width: Int) throws -> Table {
        guard let box else { throw fail("missing table") }
        if box.end - box.body < 8 { throw fail("short table") }
        let count = try u32(box.body + 4)
        if box.body + 8 + count * width > box.end { throw fail("short table") }
        return Table(count: count, first: box.body + 8, width: width)
    }

    func readTrack(_ box: Box) throws -> Track {
        let inTrack = try boxes(in: box)
        guard let tkhd = inTrack.first("tkhd") else { throw fail("no tkhd") }
        guard let mdia = inTrack.first("mdia") else { throw fail("no mdia") }
        let inMedia = try boxes(in: mdia)
        guard let hdlr = inMedia.first("hdlr") else { throw fail("no hdlr") }
        if hdlr.end - hdlr.body < 12 { throw fail("short hdlr") }
        guard let minf = inMedia.first("minf") else { throw fail("no minf") }
        guard let stbl = try boxes(in: minf).first("stbl") else { throw fail("no stbl") }
        let tables = try boxes(in: stbl)

        let long = try u8(tkhd.body) == 1
        if tkhd.end - tkhd.body < (long ? 96 : 84) { throw fail("short tkhd") }
        let handler = try type(hdlr.body + 8)
        return Track(
            box: box,
            id: try u32(tkhd.body + (long ? 20 : 12)),
            handler: handler,
            samples: try samples(tables, handler: handler)
        )
    }

    /// The bytes a run of sound samples takes, when the size table gives one
    /// size for all. QuickTime often writes 1 there, whatever the real size is,
    /// and puts that in the sound's description. Guessing wrong would leave
    /// other data in or cut the sound, so if the two don't add up the file is
    /// refused.
    func soundBytes(_ entries: [Box], description: Int, count: Int, same: Int) throws -> Int {
        guard description >= 1, description <= entries.count else {
            throw fail("no such sound description")
        }
        let entry = entries[description - 1]
        let body = entry.body
        let version = try u16(body + 8)
        let isPCM = pcm.keys.contains(entry.type)
        var frames = 1
        var size = 0
        if version == 2, entry.end - body >= 64 {
            size = try u32(body + 56)
            frames = try u32(body + 60)
        } else if version == 1, entry.end - body >= 44 {
            frames = try u32(body + 28)
            size = try u32(body + 36)
        }
        var whole = true
        if isPCM, version < 2, frames == 0 || size == 0 {
            frames = 1
            let known = pcm[entry.type] ?? nil
            let bits = try u16(body + 16) * (known ?? u16(body + 18))
            whole = bits % 8 == 0
            size = bits / 8
        }
        let described = frames > 0 && size > 0 && whole
        if same != 1, !isPCM || !described { return try Self.product(count, same) }
        if !described { throw fail("sound of unknown size") }
        if same != 1, try Self.product(same, frames) != size { throw fail("sound of unknown size") }
        if count % frames != 0 { throw fail("sound of unknown size") }
        return try Self.product(count / frames, size)
    }

    /// Where a track's samples are in the file.
    func samples(_ tables: [Box], handler: String) throws -> [Range<Int>] {
        guard let stsz = tables.first("stsz") else { throw fail("no stsz") }
        if stsz.end - stsz.body < 12 { throw fail("short stsz") }
        let same = try u32(stsz.body + 4)
        let count = try u32(stsz.body + 8)
        if same == 0, stsz.body + 12 + count * 4 > stsz.end { throw fail("short stsz") }
        var sounds: [Box]?
        if handler == "soun", same != 0, count != 0 {
            guard let stsd = tables.first("stsd") else { throw fail("no stsd") }
            sounds = try boxes(stsd.body + 8, stsd.end)
        }

        let co64 = tables.first("co64")
        let chunks = try table(co64 ?? tables.first("stco"), width: co64 == nil ? 4 : 8)
        let runs = try table(tables.first("stsc"), width: 12)
        var found: [Range<Int>] = []
        var sample = 0
        for run in 0..<runs.count {
            let first = try u32(runs.at(run))
            let perChunk = try u32(runs.at(run) + 4)
            let next = run + 1 < runs.count ? try u32(runs.at(run + 1)) : chunks.count + 1
            if first == 0 || next < first || next > chunks.count + 1 { throw fail("bad stsc") }
            var chunk = first
            while chunk < next, sample < count {
                let at = chunks.at(chunk - 1)
                let start = co64 == nil ? try u32(at) : try u64(at)
                let here = min(perChunk, count - sample)
                var size = 0
                if let sounds {
                    let description = try u32(runs.at(run) + 8)
                    size = try soundBytes(sounds, description: description, count: here, same: same)
                } else if same != 0 {
                    size = try Self.product(here, same)
                } else {
                    for i in sample..<(sample + here) { size += try u32(stsz.body + 12 + i * 4) }
                }
                sample += here
                found.append(start..<(try Self.sum(start, size)))
                chunk += 1
            }
        }
        if sample != count { throw fail("samples missing") }
        return found
    }

    /// Every box, at any level we look into, and whether it may stay.
    func walk(_ tracks: Set<Int>) throws -> [(box: Box, keep: Bool)] {
        var found: [(box: Box, keep: Bool)] = []
        func look(_ parent: String, _ boxes: [Box]) throws {
            for box in boxes {
                // In `tref` the type says what the link is for. It may only list tracks.
                let keep = parent == "tref"
                    ? try linksOnly(box, tracks)
                    : keptBoxes[parent]?.contains(box.type) == true
                found.append((box, keep))
                if keep, parent != "tref", keptBoxes[box.type] != nil || box.type == "tref" {
                    try look(box.type, self.boxes(in: box))
                }
            }
        }
        try look("", boxes(0, bytes.count))
        return found
    }

    func linksOnly(_ link: Box, _ tracks: Set<Int>) throws -> Bool {
        if (link.end - link.body) % 4 != 0 { return false }
        for at in stride(from: link.body, to: link.end, by: 4) {
            if !tracks.contains(try u32(at)) { return false }
        }
        return true
    }

    func isEmpty(_ range: Range<Int>) -> Bool { bytes[range].allSatisfy { $0 == 0 } }

    func contains(_ text: String, in range: Range<Int>) -> Bool {
        let codes = text.unicodeScalars.map { UInt8($0.value) }
        return bytes.withUnsafeBytes { all in
            let part = all[range]
            guard !part.isEmpty else { return false }
            return memmem(all.baseAddress! + range.lowerBound, range.count, codes, codes.count) != nil
        }
    }

    /// Coordinates as phones write them: +40.6892-074.0445
    func hasCoordinates(in range: Range<Int>) -> Bool {
        let text = String(decoding: bytes[range].map { $0 < 128 ? $0 : 0 }, as: UTF8.self)
        return text.range(
            of: #"[+-][0-9]{2,6}\.[0-9]{2,}[+-][0-9]{3,7}\.[0-9]{2,}"#, options: .regularExpression
        ) != nil
    }

    // MARK: - Cleaning

    mutating func zero(_ range: Range<Int>) {
        for i in range { bytes[i] = 0 }
    }

    mutating func blank(_ box: Box) {
        bytes.replaceSubrange((box.start + 4)..<(box.start + 8), with: Array("free".utf8))
        zero(box.body..<box.end)
    }

    mutating func clean() throws {
        let top = try boxes(0, bytes.count)
        if top.contains(where: { $0.type == "moof" }) { throw fail("fragmented") }
        let movies = top.filter { $0.type == "moov" }
        guard movies.count == 1, let moov = movies.first else { throw fail("needs one moov") }
        let media = top.filter { $0.type == "mdat" }
        let inMovie = try boxes(in: moov)
        let tracks = try inMovie.filter { $0.type == "trak" }.map(readTrack)
        let kept = tracks.filter { keptTracks.contains($0.handler) }
        guard kept.contains(where: { $0.handler == "vide" }) else { throw fail("no picture") }

        let used = joined(kept.flatMap(\.samples))
        let unwanted = tracks.filter { !keptTracks.contains($0.handler) }
        let unwantedSamples = joined(unwanted.flatMap(\.samples))
        guard (used + unwantedSamples).allSatisfy({ within($0, media) }) else {
            throw fail("samples outside the media data")
        }
        for range in unwantedSamples {
            if used.contains(where: { $0.overlaps(range) }) { throw fail("tracks share data") }
            zero(range)
        }
        for box in media {
            for gap in gaps(box, used) { zero(gap) }
        }

        guard let mvhd = inMovie.first("mvhd") else { throw fail("no mvhd") }
        let long = try u8(mvhd.body) == 1
        if mvhd.end - mvhd.body < (long ? 32 : 20) { throw fail("short mvhd") }
        // The website reads the length here, and refuses one that can't be right.
        if long { _ = try u64(mvhd.body + 24) }

        for track in unwanted { blank(track.box) }
        for (box, keep) in try walk(Set(kept.map(\.id))) where !keep { blank(box) }
        try check()
    }

    /// Read the cleaned file from scratch and refuse it if anything is left.
    func check() throws {
        let top = try boxes(0, bytes.count)
        let media = top.filter { $0.type == "mdat" }
        guard let moov = top.first("moov") else { throw fail("no moov") }
        let tracks = try boxes(in: moov).filter { $0.type == "trak" }.map(readTrack)
        guard tracks.allSatisfy({ keptTracks.contains($0.handler) }) else {
            throw fail("a data track is still there")
        }
        for (box, keep) in try walk(Set(tracks.map(\.id))) {
            if box.isFree {
                if !isEmpty(box.body..<box.end) { throw fail("free space is not empty") }
            } else if !keep {
                throw fail("\(box.type) is still there")
            }
        }
        let used = joined(tracks.flatMap(\.samples))
        for box in media where !gaps(box, used).allSatisfy(isEmpty) {
            throw fail("media data no track uses")
        }
        for text in locationText where contains(text, in: 0..<bytes.count) {
            throw fail("found \(text)")
        }
        var at = 0
        for (start, end) in media.map({ ($0.start, $0.end) }) + [(bytes.count, bytes.count)] {
            let headers = at..<start
            for code in locationCodes where contains(code, in: headers) { throw fail("found \(code)") }
            if hasCoordinates(in: headers) { throw fail("found coordinates") }
            at = end
        }
    }
}

// MARK: - Ranges

/// Sorted, with overlaps and neighbours joined.
private nonisolated func joined(_ ranges: [Range<Int>]) -> [Range<Int>] {
    var out: [Range<Int>] = []
    for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
        if let last = out.last, range.lowerBound <= last.upperBound {
            out[out.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
        } else if !range.isEmpty {
            out.append(range)
        }
    }
    return out
}

private nonisolated func within(_ range: Range<Int>, _ boxes: [Box]) -> Bool {
    boxes.contains { range.lowerBound >= $0.body && range.upperBound <= $0.end }
}

/// What's between `ranges` inside a box.
private nonisolated func gaps(_ box: Box, _ ranges: [Range<Int>]) -> [Range<Int>] {
    var out: [Range<Int>] = []
    var at = box.body
    for range in ranges where range.upperBound > box.body && range.lowerBound < box.end {
        if range.lowerBound > at { out.append(at..<range.lowerBound) }
        at = max(at, range.upperBound)
    }
    if at < box.end { out.append(at..<box.end) }
    return out
}

private extension Array where Element == Box {
    nonisolated func first(_ type: String) -> Box? { first { $0.type == type } }
}
