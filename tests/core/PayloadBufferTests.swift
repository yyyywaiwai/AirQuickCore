import Foundation

enum NearbyError: Error { case protocolError(String) }

@main struct PayloadBufferTests {
    static func main() throws {
        func mustThrow(_ body: () throws -> Void) {
            do { try body(); assertionFailure("Expected malformed payload to fail") }
            catch { }
        }
        var buffer = AQPayloadBuffer(maxSize: 5)
        let initial = try buffer.append(id: 1, size: 3, offset: 0, bytes: Data([1, 2]), final: false)
        assert(initial == nil)
        mustThrow { _ = try buffer.append(id: 1, size: 2, offset: 2, bytes: Data(), final: true) }
        mustThrow { _ = try buffer.append(id: 1, size: 3, offset: 0, bytes: Data([3]), final: true) }
        mustThrow { _ = try buffer.append(id: 1, size: 3, offset: 2, bytes: Data([3, 4]), final: true) }
        mustThrow { _ = try buffer.append(id: 1, size: 3, offset: 2, bytes: Data(), final: true) }
        let completed = try buffer.append(id: 1, size: 3, offset: 2, bytes: Data([3]), final: true)
        assert(completed == Data([1, 2, 3]))
        mustThrow { _ = try buffer.append(id: 2, size: -1, offset: 0, bytes: Data(), final: true) }
        mustThrow { _ = try buffer.append(id: 2, size: 6, offset: 0, bytes: Data(), final: true) }
        for id in 0..<8 { _ = try buffer.append(id: Int64(id), size: 1, offset: 0, bytes: Data(), final: false) }
        mustThrow { _ = try buffer.append(id: 99, size: 1, offset: 0, bytes: Data(), final: false) }
        print("Payload buffer tests passed")
    }
}
