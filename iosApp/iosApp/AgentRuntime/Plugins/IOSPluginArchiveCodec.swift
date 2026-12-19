import Foundation

// MARK: - amber.plugin.archive.v1

private struct IOSPluginArchiveFile: Codable, Equatable {
    let path: String
    let dataBase64: String
}

private struct IOSPluginArchiveEnvelope: Codable, Equatable {
    let schema: String
    let files: [IOSPluginArchiveFile]
}

enum IOSPluginArchiveCodec {
    static let schema = "amber.plugin.archive.v1"

    static func decode(_ data: Data) throws -> [String: Data] {
        guard data.count <= IOSPluginLimits.maxPackageBytes * 2 else {
            throw IOSPluginFileStoreError.archiveInvalid("归档超过大小上限。")
        }
        let envelope: IOSPluginArchiveEnvelope
        do { envelope = try JSONDecoder().decode(IOSPluginArchiveEnvelope.self, from: data) }
        catch { throw IOSPluginFileStoreError.archiveInvalid("归档 JSON 无效。") }
        guard envelope.schema == schema, !envelope.files.isEmpty,
              envelope.files.count <= IOSPluginLimits.maxFiles else {
            throw IOSPluginFileStoreError.archiveInvalid("归档 schema 或文件数量无效。")
        }
        var files: [String: Data] = [:]
        for member in envelope.files {
            guard IOSPluginValidator.isCanonicalPackagePath(member.path), files[member.path] == nil,
                  let bytes = Data(base64Encoded: member.dataBase64),
                  bytes.count <= IOSPluginLimits.maxFileBytes else {
                throw IOSPluginFileStoreError.archiveInvalid("归档包含重复、不安全或无效文件。")
            }
            files[member.path] = bytes
        }
        guard files.values.reduce(0, { $0 + $1.count }) <= IOSPluginLimits.maxPackageBytes else {
            throw IOSPluginFileStoreError.fileBudgetExceeded
        }
        return files
    }

    static func encode(files: [String: Data]) throws -> Data {
        let members = try files.keys.sorted().map { path -> IOSPluginArchiveFile in
            guard IOSPluginValidator.isCanonicalPackagePath(path), let data = files[path] else {
                throw IOSPluginFileStoreError.invalidPath(path)
            }
            return IOSPluginArchiveFile(path: path, dataBase64: data.base64EncodedString())
        }
        let envelope = IOSPluginArchiveEnvelope(schema: schema, files: members)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }
}
