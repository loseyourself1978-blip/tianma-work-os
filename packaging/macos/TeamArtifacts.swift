import Darwin
import Foundation

struct TeamWriteIntent: Codable {
  let path: String, temp: String, file: TeamOwnedFile
  let previous: TeamOwnedFile?
}
enum TeamArtifacts {
  // Verified local files travel independently of the model's text reply.
  static let stagedByteLimit = 8 * 1024 * 1024
  static func components(_ path: String) throws -> [String] {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard !parts.isEmpty, path.utf8.count < 1024,
      parts.allSatisfy({ s in
        !s.isEmpty && s.utf8.count <= 255 && !s.hasPrefix(".") && !s.contains("\\")
          && !s.contains(":")
          && !s.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      })
    else { throw TeamError.invalidReport }
    return parts
  }
  static func validate(_ files: [String: String]) throws {
    var keys = Set<String>()
    for n in files.keys {
      _ = try components(n)
      let k = n.precomposedStringWithCanonicalMapping.lowercased()
      guard keys.insert(k).inserted else { throw TeamError.fileConflict }
    }
    for k in keys {
      let parts = k.split(separator: "/")
      for i in 1..<parts.count where keys.contains(parts.prefix(i).joined(separator: "/")) {
        throw TeamError.fileConflict
      }
    }
  }
  static func containingFolder(_ folder: CodexDirectory, _ path: String, create: Bool) throws -> (
    Int32, String
  ) {
    let parts = try components(path)
    var fd = try TeamFiles.openFolder(folder)
    do {
      for name in parts.dropLast() {
        if create && mkdirat(fd, name, 0o755) != 0 && errno != EEXIST {
          throw TeamError.changedDirectory
        }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw TeamError.changedDirectory }
        close(fd)
        fd = child
      }
      return (fd, parts.last!)
    } catch {
      close(fd)
      throw error
    }
  }
  // Read-only preflight. A missing ancestor will be created by stage() only after
  // the owner confirms. Rewalk every component without following symlinks.
  static func conflicts(_ path: String, in folder: CodexDirectory, previous: TeamOwnedFile?) throws -> Bool {
    let parts = try components(path)
    var dir = try TeamFiles.openFolder(folder)
    defer { close(dir) }
    for component in parts.dropLast() {
      let next = openat(dir, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      if next < 0 { return errno != ENOENT || previous != nil }
      close(dir); dir = next
    }
    var st = stat()
    if fstatat(dir, parts.last!, &st, AT_SYMLINK_NOFOLLOW) != 0 {
      return errno != ENOENT || previous != nil
    }
    guard let previous, (st.st_mode & S_IFMT) == S_IFREG else { return true }
    return try identity(dir, parts.last!) != previous
  }

  private static func inspected(_ dir: Int32, _ name: String, maximum: Int = 8 * 1024 * 1024,
                                singleLink: Bool = false) throws -> (TeamOwnedFile, Data)? {
    let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw TeamError.fileConflict }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? h.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      !singleLink || info.st_nlink == 1 else { throw TeamError.fileConflict }
    guard info.st_size <= maximum else {
      throw singleLink ? TeamError.deliveryTooLarge : TeamError.fileConflict
    }
    guard let data = try h.read(upToCount: maximum + 1) ?? (info.st_size == 0 ? Data() : nil),
      data.count == info.st_size
    else { throw TeamError.fileConflict }
    var after = stat()
    guard fstat(fd, &after) == 0, info.st_size == after.st_size,
          info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          info.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
          info.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
          !singleLink || after.st_nlink == 1 else { throw TeamError.fileConflict }
    return (
      TeamOwnedFile(
        hash: NativeCodex.digest(data), device: UInt64(info.st_dev), inode: UInt64(info.st_ino)),
      data
    )
  }
  // Only a measured local workbook may enter the binary representation.
  // The tag lives in the JSON record, never in the published or staged file.
  private static let workbookPrefix = "\u{0}twos-xlsx/1:"
  static func workbook(_ path: String) -> Bool { (path as NSString).pathExtension.lowercased() == "xlsx" }
  private static func workbookBytes(_ data: Data) -> Bool {
    data.count <= stagedByteLimit && data.starts(with: [80,75,3,4])
      && data.range(of: Data("[Content_Types].xml".utf8)) != nil
      && data.range(of: Data("xl/workbook.xml".utf8)) != nil
      && data.range(of: Data("xl/worksheets/".utf8)) != nil
      && data.range(of: Data("vbaProject.bin".utf8)) == nil
      && data.suffix(65557).range(of: Data([80,75,5,6])) != nil
  }
  static func storedContents(_ bytes: Data, path: String) -> String? {
    if workbook(path) { return workbookBytes(bytes) ? workbookPrefix + bytes.base64EncodedString() : nil }
    return utf8FileText(bytes)
  }
  static func payload(_ value: String, path: String) throws -> Data {
    guard workbook(path), value.hasPrefix(workbookPrefix) else { return Data(value.utf8) }
    guard let data = Data(base64Encoded: String(value.dropFirst(workbookPrefix.count))),
          workbookBytes(data) else { throw TeamError.invalidReport }
    return data
  }
  // Text deliverables are UTF-8 files, not display strings. Preserve a leading signature
  // so reopening a local CSV or Markdown file in Safari uses the author's encoding.
  static func utf8FileText(_ bytes: Data) -> String? {
    let text = String(decoding: bytes, as: UTF8.self)
    return text.utf8.elementsEqual(bytes) ? text : nil
  }

  // Carry only known deliverable names from the interrupted member's private copy.
  // The next member turn still has to submit these bytes through the normal manifest.
  static func unfinishedEdits(to manifest: TeamDeliveryManifest, in folder: CodexDirectory) throws -> [String: String] {
    var changed: [String: String] = [:]
    var remaining = stagedByteLimit
    for (path, entry) in manifest.files {
      let (dir, name) = try containingFolder(folder, path, create: false)
      defer { close(dir) }
      guard let (file, bytes) = try inspected(dir, name, maximum: remaining, singleLink: true) else { continue }
      remaining -= bytes.count
      if file.hash != entry.sha256 {
        guard let text = storedContents(bytes, path: path) else { throw TeamError.invalidInput }
        changed[path] = text
      }
    }
    return changed
  }
  // The first build has no published manifest yet. Recover source and documents only
  // from that same member's bound scratch directory, into a fresh private turn.
  static func firstDraftSources(in folder: CodexDirectory) throws -> [String: String] {
    let extensions: Set<String> = ["swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "html", "css",
                                   "md", "txt", "csv", "xlsx", "svg", "toml", "sql", "sh", "rb", "go", "rs", "m", "mm", "b64",
                                   "c", "cpp", "h", "hpp", "java", "kt", "vue", "svelte"]
    let filenames: Set<String> = ["README", "LICENSE", "Makefile", "package.json", "package-lock.json", "tsconfig.json"]
    let ignored: Set<String> = ["node_modules", "vendor", "dist", "build", "target", "__pycache__", "venv"]
    var paths: [String] = []
    var visited = 0
    func collect(_ fd: Int32, prefix: String, depth: Int) throws {
      guard let directory = fdopendir(fd) else { close(fd); throw TeamError.changedDirectory }
      defer { closedir(directory) }
      while let entry = readdir(directory) {
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
          String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        if name.hasPrefix(".") || ignored.contains(name) { continue }
        visited += 1
        guard visited <= 4096 else { throw TeamError.deliveryTooLarge }
        let path = prefix + name
        guard (try? components(path)) != nil else { continue }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw TeamError.changedDirectory }
        if info.st_mode & S_IFMT == S_IFDIR, depth < 12 {
          let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard child >= 0 else { throw TeamError.changedDirectory }
          try collect(child, prefix: path + "/", depth: depth + 1)
        } else if info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  filenames.contains(name) || extensions.contains((name as NSString).pathExtension.lowercased()) {
          paths.append(path)
          guard paths.count <= 256 else { throw TeamError.deliveryTooLarge }
        }
      }
    }
    try collect(TeamFiles.openFolder(folder), prefix: "", depth: 0)
    return paths.isEmpty ? [:] : try stagedText(paths: paths.sorted(), in: folder)
  }
  static func stagedText(paths: [String], in folder: CodexDirectory, expected: [String:String]? = nil) throws -> [String: String] {
    guard !paths.isEmpty, paths.count <= 256, Set(paths).count == paths.count else { throw TeamError.invalidReport }
    try validate(Dictionary(uniqueKeysWithValues: paths.map { ($0, "") }))
    var remaining = stagedByteLimit
    var files: [String: String] = [:]
    for path in paths {
      let (dir, name) = try containingFolder(folder, path, create: false)
      defer { close(dir) }
      guard let (file, bytes) = try inspected(dir, name, maximum: remaining, singleLink: true),
            expected == nil || expected?[path] == file.hash, let text = storedContents(bytes, path: path)
      else { throw TeamError.fileConflict }
      remaining -= bytes.count
      files[path] = text
    }
    return files
  }
  static func stagedText(_ manifest: [String: String], in folder: CodexDirectory) throws -> [String: String] {
    try stagedText(paths: Array(manifest.keys), in: folder, expected: manifest)
  }
  // A builder can mistype a checksum when transcribing the final tool output.
  // Recover only a complete, successful checksum command from that same turn.
  // stagedText reopens the named files and verifies every byte against this receipt.
  static func recordedManifest(for paths: Set<String>, activity: [TeamActivity]) -> (hashes: [String:String], receipt: String)? {
    guard !paths.isEmpty, paths.count <= 256,
          paths.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_./-]*$"#, options: .regularExpression) != nil }) else { return nil }
    // Legacy clients returned either checksum utility lines or a JSON hash map.
    // Ignore warnings before a complete JSON object. Never interpret the command.
    for row in activity.reversed() where row.kind == "commandExecution" {
      if row.status == "completed", row.exitCode == 0,
         let divider = row.text.range(of: "\nexit 0\n"),
         let jsonStart = row.text[divider.upperBound...].split(separator: "\n", omittingEmptySubsequences: false)
           .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") })?.startIndex,
         let hashes = try? JSONDecoder().decode([String:String].self, from: Data(row.text[jsonStart...].utf8)),
         Set(hashes.keys) == paths, hashes.values.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) {
        return (hashes, row.key)
      }
      let lines = row.text.split(separator: "\n")
      guard var command = lines.first.map(String.init) else { continue }
      for wrapper in ["/bin/bash -c '", "/bin/bash -lc '", "/bin/zsh -c '", "/bin/zsh -lc '"] where command.hasPrefix(wrapper) && command.hasSuffix("'") {
        command = String(command.dropFirst(wrapper.count).dropLast())
        break
      }
      let args = command.split(separator: " ").map(String.init)
      guard let utility = args.first, ["sha256sum", "/usr/bin/sha256sum"].contains(utility),
            args.count == paths.count + 1, Set(args.dropFirst()) == paths else { continue }
      guard row.status == "completed", row.exitCode == 0, lines.count == paths.count + 2,
            lines[1] == "exit 0" else { return nil }
      var hashes: [String:String] = [:]
      for line in lines.dropFirst(2) {
        let columns = line.components(separatedBy: "  ")
        guard columns.count == 2, paths.contains(columns[1]), hashes[columns[1]] == nil,
              columns[0].range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else { return nil }
        hashes[columns[1]] = columns[0]
      }
      return (hashes, row.key)
    }
    return nil
  }
  static func identity(_ dir: Int32, _ name: String) throws -> TeamOwnedFile? {
    try inspected(dir, name)?.0
  }
  static func matches(_ manifest: TeamDeliveryManifest, in folder: CodexDirectory) throws -> Bool {
    for (path, entry) in manifest.files {
      let (fd, name) = try containingFolder(folder, path, create: false)
      defer { close(fd) }
      guard let (file, bytes) = try inspected(fd, name),
            file.hash == entry.sha256, bytes.count == entry.bytes else { return false }
    }
    return true
  }
  static func verifiedContents(_ path: String, owner: TeamOwnedFile, in folder: CodexDirectory)
    throws -> Data
  {
    let (fd, name) = try containingFolder(folder, path, create: false)
    defer { close(fd) }
    guard let (current, bytes) = try inspected(fd, name), current == owner else {
      throw TeamError.fileConflict
    }
    return bytes
  }
  static func stage(
    _ text: String, path: String, in folder: CodexDirectory, previous: TeamOwnedFile?
  ) throws -> TeamWriteIntent {
    let (dir, name) = try containingFolder(folder, path, create: true)
    defer { close(dir) }
    guard try identity(dir, name) == previous else { throw TeamError.fileConflict }
    let tmp = ".twos-write-" + UUID().uuidString
    let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw TeamError.storage }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try h.write(contentsOf: payload(text, path: path))
      try h.synchronize()
      try h.close()
      guard let file = try identity(dir, tmp) else { throw TeamError.storage }
      return TeamWriteIntent(path: path, temp: tmp, file: file, previous: previous)
    } catch {
      try? h.close()
      unlinkat(dir, tmp, 0)
      throw error
    }
  }
  // The intent is durable before publication. An interrupted swap can be
  // recognized by both inode and hash, without adopting another task's file.
  static func commit(_ intent: TeamWriteIntent, in folder: CodexDirectory) throws {
    guard intent.temp.hasPrefix(".twos-write-"),
      UUID(uuidString: String(intent.temp.dropFirst(12))) != nil
    else { throw TeamError.wrongVersion }
    let (dir, name) = try containingFolder(folder, intent.path, create: false)
    defer { close(dir) }
    let current = try identity(dir, name)
    let staged = try identity(dir, intent.temp)
    if current == intent.file {
      if let staged {
        guard staged == intent.previous else { throw TeamError.fileConflict }
        guard unlinkat(dir, intent.temp, 0) == 0 else { throw TeamError.storage }
      }
      return
    }
    guard current == intent.previous, staged == intent.file else { throw TeamError.fileConflict }
    let flag = UInt32(current == nil ? RENAME_EXCL : RENAME_SWAP)
    guard renameatx_np(dir, intent.temp, dir, name, flag) == 0 else { throw TeamError.fileConflict }
    if current != nil {
      guard try identity(dir, intent.temp) == current else {
        // A non-cooperating writer replaced the file between validation and
        // exchange. Never unlink its bytes. Restore only our own published inode.
        if try identity(dir, name) == intent.file {
          _ = renameatx_np(dir, intent.temp, dir, name, UInt32(RENAME_SWAP))
        }
        throw TeamError.fileConflict
      }
      guard unlinkat(dir, intent.temp, 0) == 0 else { throw TeamError.storage }
    }
    _ = fsync(dir)
  }
  static func visible(_ path: String, owner: TeamOwnedFile, in folder: CodexDirectory) throws -> URL
  {
    let (fd, n) = try containingFolder(folder, path, create: false)
    defer { close(fd) }
    guard try identity(fd, n) == owner else { throw TeamError.fileConflict }
    return URL(fileURLWithPath: folder.path).appendingPathComponent(path)
  }
}
