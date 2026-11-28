import Foundation

struct AQPayloadBuffer {
    private var buffers: [Int64: (size: Int, data: Data)] = [:]
    private let maxSize: Int
    init(maxSize: Int) { self.maxSize = maxSize }

    mutating func append(id: Int64, size: Int64, offset: Int64, bytes: Data, final: Bool) throws -> Data? {
        guard size >= 0, size <= maxSize else { throw NearbyError.protocolError("Invalid payload size") }
        if buffers[id] == nil {
            guard buffers.count < 8 else { throw NearbyError.protocolError("Too many concurrent payloads") }
            buffers[id] = (Int(size), Data())
        }
        var buffer = buffers[id]!
        guard buffer.size == size, offset == buffer.data.count,
              bytes.count <= buffer.size - buffer.data.count else { throw NearbyError.protocolError("Invalid payload chunk") }
        buffer.data.append(bytes)
        if final {
            guard buffer.data.count == buffer.size else { throw NearbyError.protocolError("Truncated payload") }
            buffers.removeValue(forKey: id)
            return buffer.data
        }
        buffers[id] = buffer
        return nil
    }
}
