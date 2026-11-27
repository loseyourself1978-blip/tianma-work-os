import Foundation
import CryptoKit
import Darwin

// Fixed, licensed recordings only. No synthesis service, task text or network.
struct BundledVoicePack: Decodable {
    struct Clip: Decodable {
        let file: String
        let sha256: String
        let text: String
    }
    let schema: Int
    let voice_id: String
    let display_name: String
    let language: String
    let clips: [String:Clip]

    static func read(_ root: URL, language: String = "zh") throws -> BundledVoicePack {
        let file = root.appendingPathComponent("manifest.json")
        guard root.resolvingSymlinksInPath().standardizedFileURL.path == root.standardizedFileURL.path else { throw PreviewError.invalidManifest }
        let data = try readRegularFile(file, limit: 32_768)
        let pack = try JSONDecoder().decode(Self.self,from:data)
        let expected = language == "zh" ? ("ttsmaker:1413:default", "小田 / Tian") : ("tiny-voca:F2:en-US", "tiny-voca F2")
        let required = language == "zh" ? VoiceCue.originalRecordedCues : Set(VoiceCue.allCases)
        guard ["zh", "en"].contains(language), pack.schema == 1,
              pack.voice_id == expected.0, pack.language == language,
              pack.display_name == expected.1,
              Set(required.map(\.rawValue)).isSubset(of:Set(pack.clips.keys)),
              Set(pack.clips.keys).isSubset(of:Set(VoiceCue.allCases.map(\.rawValue))) else { throw PreviewError.invalidManifest }
        return pack
    }
    func data(_ cue: VoiceCue, root: URL) throws -> Data {
        guard let clip = clips[cue.rawValue], clip.file == cue.rawValue+".wav",
              clip.text == cue.phrase(language), clip.sha256.count == 64 else { throw PreviewError.invalidManifest }
        let file = root.appendingPathComponent(clip.file)
        guard root.resolvingSymlinksInPath().standardizedFileURL.path == root.standardizedFileURL.path else { throw PreviewError.invalidManifest }
        let data = try Self.readRegularFile(file, limit: 25 * 1024 * 1024)
        guard SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == clip.sha256 else { throw PreviewError.invalidManifest }
        return data
    }

    private static func readRegularFile(_ file: URL, limit: Int) throws -> Data {
        // Open the actual leaf without following a link. System aliases such as
        // /private/tmp and /tmp can name the same parent installation directory.
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw PreviewError.invalidManifest }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? reader.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size < limit,
              let data = try reader.read(upToCount: limit), data.count == Int(info.st_size) else {
            throw PreviewError.invalidManifest
        }
        return data
    }
}
