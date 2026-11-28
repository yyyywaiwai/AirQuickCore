import Foundation

struct AQIncomingURLPayload {
    let id: Int64
    let size: Int

    init?(_ metadata: Sharing_Nearby_TextMetadata) {
        guard metadata.hasType, metadata.type == .url, metadata.hasPayloadID, metadata.hasSize,
              metadata.size > 0, metadata.size <= 4 * 1024 * 1024 else { return nil }
        id = metadata.payloadID
        size = Int(metadata.size)
    }

    func validatedURL(_ data: Data) -> URL? {
        guard data.count == size, let text = String(data: data, encoding: .utf8),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
