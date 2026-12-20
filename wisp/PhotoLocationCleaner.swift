import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// Takes the location (and everything else that isn't the picture) out of a photo.
///
/// JPEG, PNG, WebP and GIF are copied piece by piece, and only the pieces needed
/// to draw the picture are kept: pixels, colour profile, rotation, animation. The
/// picture isn't re-encoded, so it can't change. Camera details, XMP, comments and
/// anything after the end of the picture are left out, which includes the extra
/// pictures and clips some phones add there (HDR gain maps, motion photos).
///
/// Anything else that shows one picture, such as HEIC, is redrawn as a JPEG or PNG.
/// A moving picture that can't be copied is refused, since redrawing would freeze it.
nonisolated enum PhotoLocationCleaner {
    struct Uncleanable: LocalizedError {
        /// For the person sending the photo.
        static let message =
            "We couldn't remove location data from this photo, so it wasn't uploaded. "
            + "Try another photo, or a screenshot of this one."
        var errorDescription: String? { Self.message }
    }

    struct Photo {
        let data: Data
        let mime: String
        let dim: CGSize
    }

    /// A cleaned copy of the photo. Throws rather than let a location through.
    static func clean(_ data: Data) throws -> Photo {
        guard let before = Facts(data) else { throw Uncleanable() }
        let bytes = [UInt8](data)
        if let (copy, mime) = copyPicture(bytes, orientation: before.orientation) {
            let out = Data(copy)
            if let after = Facts(out), !after.hasLocation, after.dim == before.dim,
               after.orientation == before.orientation,
               after.frames == before.frames || mime == "image/jpeg" {
                return Photo(data: out, mime: mime, dim: after.dim)
            }
        }
        return try redraw(data, bytes, frames: before.frames)
    }

    /// The same, off the main thread: a photo can be large.
    static func cleanInBackground(_ data: Data) async throws -> Photo {
        try await Task.detached(priority: .userInitiated) { try clean(data) }.value
    }

    private static func redraw(_ data: Data, _ bytes: [UInt8], frames: Int) throws -> Photo {
        // A HEIC can hold several pictures without moving (a spatial photo does).
        let isStill = frames == 1 || bytes.starts(with: [0xFF, 0xD8]) || isStillHeif(bytes)
        guard isStill, !isMeantToMove(bytes), let image = UIImage(data: data), let cg = image.cgImage else { throw Uncleanable() }
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(cg.alphaInfo)
        guard let out = hasAlpha ? image.pngData() : image.jpegData(compressionQuality: 0.9),
              let after = Facts(out), !after.hasLocation else { throw Uncleanable() }
        return Photo(data: out, mime: hasAlpha ? "image/png" : "image/jpeg", dim: after.dim)
    }

    /// What the file says about itself. Cut short, a moving picture can look like a
    /// still one. Every GIF counts, since a GIF doesn't say.
    static func isMeantToMove(_ bytes: [UInt8]) -> Bool {
        bytes.starts(with: Array("GIF8".utf8))
            || text(bytes, 12, 4) == "VP8X" && bytes.count > 20 && bytes[20] & 2 != 0
            || isAnimatedPng(bytes)
    }

    private static func isAnimatedPng(_ b: [UInt8]) -> Bool {
        guard b.starts(with: pngStart) else { return false }
        var at = 8
        while let length = int(b, at, 4), text(b, at + 4, 4) != "IDAT" {
            if text(b, at + 4, 4) == "acTL" { return true }
            at += 12 + length
        }
        return false
    }

    /// HEIC and AVIF say up front whether they hold a sequence.
    private static func isStillHeif(_ b: [UInt8]) -> Bool {
        guard b.count >= 16, text(b, 4, 4) == "ftyp", let size = int(b, 0, 4), size <= b.count else { return false }
        let brands = stride(from: 8, to: size - 3, by: 4).map { text(b, $0, 4) }
        return !brands.contains { ["msf1", "hevc", "hevx", "avis"].contains($0) }
    }

    /// What has to stay the same, and what has to be gone.
    private struct Facts {
        let frames: Int
        let dim: CGSize
        let orientation: UInt8
        let hasLocation: Bool

        init?(_ data: Data) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let index = CGImageSourceGetPrimaryImageIndex(source)
            frames = CGImageSourceGetCount(source)
            guard frames > 0,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
            dim = CGSize(width: width, height: height)
            let turn = props[kCGImagePropertyOrientation] as? Int ?? 1
            orientation = (1...8).contains(turn) ? UInt8(turn) : 1
            hasLocation = props[kCGImagePropertyGPSDictionary] != nil
                || props[kCGImagePropertyIPTCDictionary] != nil
        }
    }

    // MARK: - Copying only the picture

    /// Nil when the file isn't one of these four, or is damaged.
    private static func copyPicture(_ b: [UInt8], orientation: UInt8) -> ([UInt8], String)? {
        if b.starts(with: [0xFF, 0xD8]) { return copyJpeg(b, orientation).map { ($0, "image/jpeg") } }
        if b.starts(with: pngStart) { return copyPng(b, orientation).map { ($0, "image/png") } }
        if b.starts(with: Array("GIF8".utf8)) { return copyGif(b).map { ($0, "image/gif") } }
        if text(b, 0, 4) == "RIFF", text(b, 8, 4) == "WEBP" {
            return copyWebp(b, orientation).map { ($0, "image/webp") }
        }
        return nil
    }

    private static func copyJpeg(_ b: [UInt8], _ orientation: UInt8) -> [UInt8]? {
        var out: [UInt8] = [0xFF, 0xD8]
        out.reserveCapacity(b.count)
        var rotationPending = orientation != 1
        var at = 2
        while at + 1 < b.count {
            guard b[at] == 0xFF else { return nil }
            let marker = b[at + 1]
            if marker == 0xFF { at += 1; continue }
            if marker == 0xD9 { return out + [0xFF, 0xD9] }
            guard let length = int(b, at + 2, 2), length >= 2, at + 2 + length <= b.count else { return nil }
            var end = at + 2 + length
            let keep: Bool
            switch marker {
            case 0xC0...0xCF, 0xDA...0xDD: keep = true
            case 0xE0: keep = text(b, at + 4, 5) == "JFIF\0"
            case 0xE2: keep = text(b, at + 4, 12) == "ICC_PROFILE\0"
            case 0xEE: keep = text(b, at + 4, 5) == "Adobe"
            case 0xE1, 0xE3...0xED, 0xEF, 0xFE: keep = false
            default: return nil
            }
            if marker == 0xDA {
                // The pixels follow, up to the next marker that isn't part of them.
                while end + 1 < b.count,
                      b[end] != 0xFF || b[end + 1] == 0 || (0xD0...0xD7).contains(b[end + 1]) { end += 1 }
                guard end + 1 < b.count else { return nil }
            }
            if keep {
                if rotationPending, marker != 0xE0 {
                    let exif = Array("Exif\0\0".utf8) + rotationOnly(orientation)
                    out += [0xFF, 0xE1] + bytes(exif.count + 2, 2) + exif
                    rotationPending = false
                }
                out += b[at..<end]
            }
            at = end
        }
        return nil
    }

    private static let pngStart: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pngKeep: Set<String> = [
        "IHDR", "PLTE", "IDAT", "IEND", "tRNS", "cHRM", "gAMA", "iCCP", "sBIT", "sRGB",
        "cICP", "mDCV", "cLLI", "bKGD", "hIST", "pHYs", "sPLT", "acTL", "fcTL", "fdAT"
    ]

    private static func copyPng(_ b: [UInt8], _ orientation: UInt8) -> [UInt8]? {
        var out = pngStart
        out.reserveCapacity(b.count)
        var at = 8
        while let length = int(b, at, 4), at + 12 + length <= b.count {
            let type = text(b, at + 4, 4)
            if pngKeep.contains(type) { out += b[at..<(at + 12 + length)] }
            if type == "IHDR", orientation != 1 {
                let chunk = Array("eXIf".utf8) + rotationOnly(orientation)
                out += bytes(chunk.count - 4, 4) + chunk + bytes(crc32(chunk), 4)
            }
            if type == "IEND" { return out }
            at += 12 + length
        }
        return nil
    }

    private static func copyWebp(_ b: [UInt8], _ orientation: UInt8) -> [UInt8]? {
        guard let size = int(b, 4, 4, little: true), size + 8 <= b.count,
              var chunks = webpChunks(b, 12, size + 8, keep: ["VP8X", "ICCP", "ANIM", "ANMF", "ALPH", "VP8 ", "VP8L"])
        else { return nil }
        if text(chunks, 0, 4) == "VP8X" {
            chunks[8] &= ~0x0C // no EXIF, no XMP
            if orientation != 1 {
                chunks[8] |= 0x08
                let exif = rotationOnly(orientation)
                chunks += Array("EXIF".utf8) + bytes(exif.count, 4, little: true) + exif
            }
        }
        return Array("RIFF".utf8) + bytes(chunks.count + 4, 4, little: true) + Array("WEBP".utf8) + chunks
    }

    private static func webpChunks(_ b: [UInt8], _ start: Int, _ end: Int, keep: Set<String>) -> [UInt8]? {
        var out: [UInt8] = []
        var at = start
        while at < end {
            guard at + 8 <= end, let length = int(b, at + 4, 4, little: true), at + 8 + length <= end else { return nil }
            let type = text(b, at, 4)
            if type == "VP8X", length < 10 { return nil }
            if type == "ANMF", keep.contains(type) {
                // A frame: 16 bytes about it, then chunks of its own.
                guard length >= 16, let inner = webpChunks(b, at + 24, at + 8 + length, keep: ["ALPH", "VP8 ", "VP8L"])
                else { return nil }
                out += b[at..<(at + 4)] + bytes(16 + inner.count, 4, little: true) + b[(at + 8)..<(at + 24)] + inner
            } else if keep.contains(type) {
                out += b[at..<(at + 8 + length)]
                if length % 2 == 1 { out.append(0) }
            }
            at += 8 + length + length % 2
        }
        return out
    }

    private static func copyGif(_ b: [UInt8]) -> [UInt8]? {
        guard b.count > 13 else { return nil }
        func tableSize(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        /// The end of a run of data blocks, each with its length in front.
        func blocksEnd(_ start: Int) -> Int? {
            var at = start
            while at < b.count {
                if b[at] == 0 { return at + 1 }
                at += 1 + Int(b[at])
            }
            return nil
        }
        var at = 13 + tableSize(b[10])
        guard at <= b.count else { return nil }
        var out = Array(b[..<at])
        out.reserveCapacity(b.count)
        while at < b.count {
            switch b[at] {
            case 0x3B: return out + [0x3B]
            case 0: at += 1 // Some encoders leave a stray zero between blocks.
            case 0x2C:
                guard at + 10 < b.count, let end = blocksEnd(at + 11 + tableSize(b[at + 9])) else { return nil }
                out += b[at..<end]
                at = end
            case 0x21:
                guard at + 2 < b.count, let end = blocksEnd(at + 2) else { return nil }
                let app = b[at + 2] == 11 ? text(b, at + 3, 11) : ""
                // Timing, text drawn on the picture, looping and colour. Not comments or XMP.
                if [0xF9, 0x01].contains(b[at + 1])
                    || (b[at + 1] == 0xFF && ["NETSCAPE2.0", "ANIMEXTS1.0", "ICCRGBG1012"].contains(app)) {
                    out += b[at..<end]
                }
                at = end
            default: return nil
            }
        }
        // Players accept a GIF that stops without its last byte.
        return out + [0x3B]
    }

    // MARK: - Bytes

    /// Camera details with nothing in them but which way up the photo goes.
    private static func rotationOnly(_ orientation: UInt8) -> [UInt8] {
        [0x4D, 0x4D, 0, 0x2A, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0, 0, 0, 0, 0]
    }

    private static func int(_ b: [UInt8], _ at: Int, _ count: Int, little: Bool = false) -> Int? {
        guard at >= 0, at + count <= b.count else { return nil }
        let part = b[at..<(at + count)]
        return little ? part.reversed().reduce(0) { $0 << 8 | Int($1) } : part.reduce(0) { $0 << 8 | Int($1) }
    }

    private static func bytes(_ value: Int, _ count: Int, little: Bool = false) -> [UInt8] {
        let out = (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        return little ? out : out.reversed()
    }

    private static func text(_ b: [UInt8], _ at: Int, _ count: Int) -> String {
        guard at + count <= b.count else { return "" }
        return String(String.UnicodeScalarView(b[at..<(at + count)].map { Unicode.Scalar($0) }))
    }

    private static func crc32(_ b: [UInt8]) -> Int {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in b {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
        }
        return Int(~crc)
    }
}
