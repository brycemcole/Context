import Foundation
import UniformTypeIdentifiers

enum SharedContentSniffer {
    static func prepareInboxFile(at url: URL, declaredType: UTType, suggestedName: String) throws -> (data: Data?, type: UTType) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 8 * 1024 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            let type = infer(data: Data(data.prefix(64_000)), declaredType: declaredType, suggestedName: suggestedName)
            return (nil, type)
        }
        if let unwrapped = unwrapArchivedMedia(data) {
            return (unwrapped.data, unwrapped.type)
        }
        return (data, infer(data: data, declaredType: declaredType, suggestedName: suggestedName))
    }

    static func unwrapArchivedMedia(_ data: Data) -> (data: Data, type: UTType)? {
        guard data.starts(with: Data("bplist00".utf8)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any],
              let objects = dictionary["$objects"] as? [Any] else { return nil }
        for object in objects {
            guard let embedded = object as? Data else { continue }
            let type = infer(data: embedded, declaredType: .data)
            if type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video) {
                return (embedded, type)
            }
        }
        return nil
    }

    static func infer(data: Data, declaredType: UTType, suggestedName: String? = nil) -> UTType {
        if textURL(in: data) != nil { return .url }
        if let suggestedName,
           let filenameType = UTType(filenameExtension: URL(fileURLWithPath: suggestedName).pathExtension),
           filenameType != .data {
            return filenameType
        }
        let bytes = [UInt8](data.prefix(16))
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if bytes.starts(with: Array("GIF8".utf8)) { return .gif }
        if bytes.count >= 12,
           String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
           String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP" {
            return UTType.webP
        }
        if bytes.count >= 12, String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp" {
            let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand) { return .heic }
            if ["avif", "avis"].contains(brand) { return UTType("public.avif") ?? .image }
            if brand == "qt  " { return .quickTimeMovie }
            return .mpeg4Movie
        }
        return declaredType
    }

    static func textURL(in data: Data) -> URL? {
        guard data.count < 64_000 else { return nil }
        if let string = String(data: data, encoding: .utf8) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidates = [trimmed] + trimmed.components(separatedBy: .newlines).compactMap { line -> String? in
                let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.lowercased().hasPrefix("url=") { return String(clean.dropFirst(4)) }
                if clean.lowercased().hasPrefix("url:") { return String(clean.dropFirst(4)) }
                return nil
            }
            for candidate in candidates {
                if let url = validWebURL(candidate) { return url }
            }
        }
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let url = findWebURL(in: plist) { return url }
        if let json = try? JSONSerialization.jsonObject(with: data),
           let url = findWebURL(in: json) { return url }
        return nil
    }

    private static func validWebURL(_ string: String) -> URL? {
        let decoded = string
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let url = URL(string: decoded),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static func findWebURL(in value: Any) -> URL? {
        if let string = value as? String, let url = validWebURL(string) { return url }
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary {
                if key.lowercased().contains("url"), let string = child as? String,
                   let url = validWebURL(string) { return url }
                if let url = findWebURL(in: child) { return url }
            }
        }
        if let array = value as? [Any] {
            for child in array { if let url = findWebURL(in: child) { return url } }
        }
        return nil
    }
}
