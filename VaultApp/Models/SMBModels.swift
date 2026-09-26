import Foundation
import UniformTypeIdentifiers

struct SMBMount: Codable, Identifiable, Equatable, Hashable, Sendable {
    struct ParsedAddress: Equatable, Sendable {
        var server: String
        var share: String
        var rootPath: String
        var username: String?

        var suggestedDisplayName: String {
            rootPath.split(separator: "/").last.map(String.init) ?? share
        }
    }

    var id: UUID
    var displayName: String
    var server: String
    var share: String
    var rootPath: String
    var username: String
    var domain: String
    var requiresEncryption: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        displayName: String,
        server: String,
        share: String,
        rootPath: String = "",
        username: String,
        domain: String = "",
        requiresEncryption: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.server = Self.normalizedServer(server)
        self.share = share.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.rootPath = Self.normalizedPath(rootPath)
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.domain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requiresEncryption = requiresEncryption
        self.createdAt = createdAt
    }

    var serverURL: URL? {
        let raw = server.lowercased().hasPrefix("smb://") ? server : "smb://\(server)"
        return URL(string: raw)
    }

    var address: String {
        var components = URLComponents()
        components.scheme = "smb"
        if let serverURL {
            components.host = serverURL.host
            components.port = serverURL.port
        }
        components.path = "/\(share)" + (rootPath == "/" ? "" : rootPath)
        return components.string ?? "smb://\(server)/\(share)" + (rootPath == "/" ? "" : rootPath)
    }

    static func parseAddress(_ rawAddress: String) throws -> ParsedAddress {
        var raw = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("//") { raw = "smb:" + raw }
        else if !raw.lowercased().hasPrefix("smb://") { raw = "smb://" + raw }

        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "smb",
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil else {
            throw SMBMountError.invalidServer
        }
        let decodedComponents = components.percentEncodedPath
            .split(separator: "/")
            .compactMap { String($0).removingPercentEncoding }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        guard let share = decodedComponents.first else { throw SMBMountError.missingShare }
        let server: String
        if host.contains(":"), components.port == nil { server = "[\(host)]" }
        else { server = host + (components.port.map { ":\($0)" } ?? "") }
        let rootPath = normalizedPath(decodedComponents.dropFirst().joined(separator: "/"))
        return ParsedAddress(
            server: server,
            share: share,
            rootPath: rootPath,
            username: components.user?.removingPercentEncoding
        )
    }

    static func normalizedPath(_ path: String) -> String {
        let components = path
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    static func normalizedServer(_ server: String) -> String {
        var value = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("smb://") { value.removeFirst(6) }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

struct SMBRemoteItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp"]
    private static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "avi", "webm"]
    private static let remotelyPreviewableVideoExtensions: Set<String> = ["mp4", "m4v", "mov"]

    // Rendered rows re-evaluate these per item; compiling them per call
    // dominated list redraws, so the patterns are built once.
    nonisolated(unsafe) private static let qualityTagPatterns: [NSRegularExpression] = [
        #"\s*[\(\[]\s*\d{3,4}p(?:\s+(?:HD|UHD))?\s*[\)\]]\s*$"#,
        #"\s*[\(\[]\s*(?:HD|UHD|SD|HEVC|H\.?26[45]|x26[45]|AV1)\s*[\)\]]\s*$"#
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    nonisolated(unsafe) private static let resolutionPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:2160|1440|1080|720|480)p"#
    )

    var path: String
    var name: String
    var isDirectory: Bool
    var byteCount: Int64
    var modifiedAt: Date? = nil

    var id: String { path }
    var displaySize: String {
        isDirectory ? "Folder" : ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
    var contentType: UTType {
        guard !isDirectory else { return .folder }
        return UTType(filenameExtension: URL(fileURLWithPath: name).pathExtension) ?? .data
    }

    private var fileExtension: String {
        URL(fileURLWithPath: name).pathExtension.lowercased()
    }

    var isImageFile: Bool {
        !isDirectory && (contentType.conforms(to: .image) || Self.imageExtensions.contains(fileExtension))
    }

    var isVideoFile: Bool {
        !isDirectory && (contentType.conforms(to: .movie) || contentType.conforms(to: .video) || Self.videoExtensions.contains(fileExtension))
    }

    /// SMB previews are generated from the remote bytes. AVFoundation can
    /// seek the common MP4-family containers through the range-backed loader;
    /// formats such as MKV still use their normal media icon.
    var supportsRemotePreview: Bool {
        isImageFile || supportsRemoteVideoPreview
    }

    var supportsRemoteVideoPreview: Bool {
        isVideoFile && (Self.remotelyPreviewableVideoExtensions.contains(fileExtension) || contentType.conforms(to: .movie))
    }

    var systemImage: String {
        if isDirectory { return "folder.fill" }
        if isImageFile { return "photo" }
        if isVideoFile { return "play.rectangle" }
        if contentType.conforms(to: .audio) { return "waveform" }
        if contentType.conforms(to: .pdf) { return "doc.richtext" }
        if contentType.conforms(to: .archive) { return "archivebox" }
        return "doc"
    }

    var cleanDisplayName: String {
        guard !isDirectory else { return name }
        var value = (name as NSString).deletingPathExtension
        for pattern in Self.qualityTagPatterns {
            value = pattern.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..., in: value),
                withTemplate: ""
            )
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var resolutionLabel: String? {
        guard let match = Self.resolutionPattern.firstMatch(
            in: name,
            range: NSRange(name.startIndex..., in: name)
        ), let range = Range(match.range, in: name) else { return nil }
        return String(name[range]).lowercased()
    }

    var supportsEmbeddedEpisodeMetadata: Bool {
        ["mp4", "m4v", "mov"].contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }
}

struct SMBMediaMetadata: Codable, Equatable, Hashable, Sendable {
    var title: String?
    var show: String?
    var seasonNumber: Int?
    var episodeNumber: Int?
    var episodeID: String?
    var synopsis: String?
    var duration: TimeInterval?

    var episodeLabel: String? {
        if let seasonNumber, let episodeNumber { return "S\(seasonNumber) E\(episodeNumber)" }
        return episodeID?.replacingOccurrences(of: #"(?i)^S(\d+)E(\d+)$"#, with: "S$1 E$2", options: .regularExpression)
    }

    var durationLabel: String? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        let minutes = max(1, Int((duration / 60).rounded()))
        return "\(minutes) min"
    }
}

enum SMBMP4MetadataParser {
    private struct Atom {
        var type: UInt32
        var content: Range<Int>
        var fullRange: Range<Int>
    }

    private static let moov: UInt32 = 0x6D6F6F76
    private static let mvhd: UInt32 = 0x6D766864
    private static let udta: UInt32 = 0x75647461
    private static let meta: UInt32 = 0x6D657461
    private static let ilst: UInt32 = 0x696C7374
    private static let dataAtom: UInt32 = 0x64617461

    static func requiredPrefixLength(from header: Data, maximum: Int = 4 * 1_024 * 1_024) -> Int? {
        for index in 4..<(max(4, header.count - 4)) where readUInt32(header, at: index) == moov {
            let start = index - 4
            let size = Int(readUInt32(header, at: start) ?? 0)
            guard size >= 8, size <= maximum else { continue }
            return start + size
        }
        return nil
    }

    static func parse(_ bytes: Data) -> SMBMediaMetadata? {
        guard let moovAtom = findMoov(in: bytes) else { return nil }
        let moovChildren = atoms(in: bytes, range: moovAtom.content)
        let duration = moovChildren.first(where: { $0.type == mvhd }).flatMap { parseDuration(in: bytes, atom: $0) }
        guard let udtaAtom = moovChildren.first(where: { $0.type == udta }),
              let metaAtom = atoms(in: bytes, range: udtaAtom.content).first(where: { $0.type == meta }) else {
            return duration.map { SMBMediaMetadata(duration: $0) }
        }
        let metaChildrenRange = min(metaAtom.content.lowerBound + 4, metaAtom.content.upperBound)..<metaAtom.content.upperBound
        guard let list = atoms(in: bytes, range: metaChildrenRange).first(where: { $0.type == ilst }) else {
            return duration.map { SMBMediaMetadata(duration: $0) }
        }

        var result = SMBMediaMetadata(duration: duration)
        for item in atoms(in: bytes, range: list.content) {
            guard let payload = dataPayload(in: bytes, item: item) else { continue }
            switch item.type {
            case 0xA96E616D: result.title = text(payload)       // ©nam
            case 0x74767368: result.show = text(payload)        // tvsh
            case 0x7476736E: result.seasonNumber = integer(payload) // tvsn
            case 0x74766573: result.episodeNumber = integer(payload) // tves
            case 0x7476656E: result.episodeID = text(payload)    // tven
            case 0x64657363, 0x6C646573:                         // desc / ldes
                if result.synopsis == nil { result.synopsis = text(payload) }
            default: break
            }
        }
        let hasEpisodeData = result.title != nil || result.show != nil || result.episodeNumber != nil || result.episodeID != nil
        return hasEpisodeData || result.duration != nil ? result : nil
    }

    private static func findMoov(in data: Data) -> Atom? {
        if let direct = atoms(in: data, range: 0..<data.count).first(where: { $0.type == moov }) { return direct }
        guard data.count >= 8 else { return nil }
        for index in 4..<(data.count - 4) where readUInt32(data, at: index) == moov {
            let start = index - 4
            let size = Int(readUInt32(data, at: start) ?? 0)
            guard size >= 8, start + size <= data.count else { continue }
            return Atom(type: moov, content: (start + 8)..<(start + size), fullRange: start..<(start + size))
        }
        return nil
    }

    private static func atoms(in data: Data, range: Range<Int>) -> [Atom] {
        var result: [Atom] = []
        var offset = max(0, range.lowerBound)
        let upper = min(data.count, range.upperBound)
        while offset + 8 <= upper {
            let rawSize = readUInt32(data, at: offset) ?? 0
            let type = readUInt32(data, at: offset + 4) ?? 0
            var headerSize = 8
            var size = Int(rawSize)
            if rawSize == 1 {
                guard let large = readUInt64(data, at: offset + 8), large <= UInt64(Int.max) else { break }
                headerSize = 16
                size = Int(large)
            } else if rawSize == 0 {
                size = upper - offset
            }
            guard size >= headerSize, offset + size <= upper else { break }
            result.append(Atom(type: type, content: (offset + headerSize)..<(offset + size), fullRange: offset..<(offset + size)))
            offset += size
        }
        return result
    }

    private static func dataPayload(in bytes: Data, item: Atom) -> Data? {
        guard let child = atoms(in: bytes, range: item.content).first(where: { $0.type == dataAtom }) else { return nil }
        let start = child.content.lowerBound + 8 // type flags + locale
        guard start <= child.content.upperBound else { return nil }
        return bytes.subdata(in: start..<child.content.upperBound)
    }

    private static func parseDuration(in bytes: Data, atom: Atom) -> TimeInterval? {
        let start = atom.content.lowerBound
        guard start < bytes.count else { return nil }
        if bytes[start] == 1 {
            guard let scale = readUInt32(bytes, at: start + 20), scale > 0,
                  let duration = readUInt64(bytes, at: start + 24) else { return nil }
            return Double(duration) / Double(scale)
        }
        guard let scale = readUInt32(bytes, at: start + 12), scale > 0,
              let duration = readUInt32(bytes, at: start + 16) else { return nil }
        return Double(duration) / Double(scale)
    }

    private static func text(_ data: Data) -> String? {
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines)),
              !value.isEmpty else { return nil }
        return value
    }

    private static func integer(_ data: Data) -> Int? {
        if data.count >= 4 { return Int(readUInt32(data, at: data.count - 4) ?? 0) }
        return data.reduce(0) { ($0 << 8) | Int($1) }
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        return data[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
}

enum SMBMountError: LocalizedError, Equatable {
    case invalidServer
    case missingShare
    case missingRequiredField
    case missingCredentials
    case connectionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidServer: "Enter an SMB address like smb://server/share or smb://server/share/folder."
        case .missingShare: "The SMB address must include the shared-folder name after the server, such as smb://server/Files."
        case .missingRequiredField: "An SMB address is required."
        case .missingCredentials: "The saved SMB password is missing. Edit the connection and save it again."
        case .connectionFailed(let message): "SMB connection failed: \(message)"
        }
    }
}
