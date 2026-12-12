import Foundation
import Darwin

// Paths are relative to the selection, never to the sender's sandbox.
@objc(AQFolderTransfer) public final class AQFolderTransfer: NSObject {
    struct File {
        let url: URL
        let parentFolder: String
        let size: Int64
    }
    enum Failure: Error { case invalidPath, fileCount, fileSize, noSpace, changed }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.count <= 255 &&
            !value.utf8.contains(where: { $0 == 0 || $0 == 47 || $0 == 92 })
    }

    static func normalized(_ folder: String) -> String? {
        guard folder.utf8.count <= 768, folder.utf8.first != 47 else { return nil }
        let parts = folder.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }
        guard parts.count <= 64, parts.allSatisfy(validName),
              parts.first?.utf8.dropFirst().first != 58 else { return nil }
        return parts.joined(separator: "/")
    }

    // Used by the LAN receiver and for re-opening a selected tree. Never
    // follow a symlink in an intermediate component, including on EEXIST.
    static func openParent(_ folder: String, under root: URL, create: Bool) throws -> Int32 {
        guard root.isFileURL, normalized(folder) == folder else { throw Failure.invalidPath }
        let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(root.path, flags)
        guard fd >= 0 else { throw Failure.invalidPath }
        for component in folder.utf8.split(separator: 47) {
            let name = String(decoding: component, as: UTF8.self)
            if create && mkdirat(fd, name, 0o700) != 0 && errno != EEXIST {
                close(fd); throw Failure.invalidPath
            }
            let next = openat(fd, name, flags)
            close(fd)
            guard next >= 0 else { throw Failure.invalidPath }
            fd = next
        }
        return fd
    }

    static func expand(_ urls: [URL], maxFiles: Int = 1024, maxBytes: Int64 = 4 << 30) throws -> [File] {
        var result: [File] = []
        var remaining = maxBytes
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        func visit(_ url: URL, parent: String) throws {
            guard url.isFileURL, validName(url.lastPathComponent) else { throw Failure.invalidPath }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false else { throw Failure.invalidPath }
            if values.isDirectory == true {
                let path = parent.isEmpty ? url.lastPathComponent : parent + "/" + url.lastPathComponent
                guard normalized(path) == path else { throw Failure.invalidPath }
                let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    try visit(child, parent: path)
                }
            } else {
                guard values.isRegularFile == true, let size = values.fileSize, size >= 0 else { throw Failure.invalidPath }
                guard result.count < maxFiles else { throw Failure.fileCount }
                guard Int64(size) <= remaining else { throw Failure.fileSize }
                remaining -= Int64(size)
                result.append(File(url: url, parentFolder: parent, size: Int64(size)))
            }
        }
        for url in urls {
            let before = result.count
            try visit(url, parent: "")
            guard result.count > before else { throw Failure.fileCount }
        }
        return result
    }

    // Providers can revoke access as soon as their callback returns. Copy only
    // enumerated regular files into a private batch owned by the caller.
    @objc(stageFolder:to:maxFiles:maxBytes:error:)
    public static func stage(_ source: URL, to destination: URL, maxFiles: Int, maxBytes: Int64) throws -> [String: NSNumber] {
        let files = try expand([source], maxFiles: maxFiles, maxBytes: maxBytes)
        let size = files.reduce(Int64(0)) { $0 + $1.size }
        guard let available = try destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              Int64(available) >= size + (64 << 20) else { throw Failure.noSpace }
        guard validName(destination.lastPathComponent), mkdir(destination.path, 0o700) == 0 else { throw Failure.invalidPath }
        for file in files {
            let relative = String(file.parentFolder.dropFirst(source.lastPathComponent.count).dropFirst())
            let inputDir = try openParent(relative, under: source, create: false)
            defer { close(inputDir) }
            let outputDir = try openParent(relative, under: destination, create: true)
            defer { close(outputDir) }
            let name = file.url.lastPathComponent
            let input = openat(inputDir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard input >= 0 else { throw Failure.invalidPath }
            defer { close(input) }
            var info = stat()
            guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == file.size else { throw Failure.changed }
            let output = openat(outputDir, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw Failure.invalidPath }
            let copied = fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA))
            let closed = close(output)
            var after = stat()
            guard copied == 0, closed == 0, fstat(input, &after) == 0, after.st_size == info.st_size,
                  after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw Failure.changed }
            #if os(iOS)
            let target = destination.appendingPathComponent(relative).appendingPathComponent(name)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: target.path)
            #endif
        }
        return ["count": NSNumber(value: files.count), "size": NSNumber(value: size)]
    }
}
