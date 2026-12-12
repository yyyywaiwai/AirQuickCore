import Foundation

struct RemoteDeviceInfo {
    enum DeviceType: Int32 {
        case unknown = 0, phone, tablet, computer
        static func fromRawValue(value: Int) -> DeviceType { DeviceType(rawValue: Int32(value)) ?? .unknown }
    }
}

@main struct EndpointInfoTests {
    static func main() {
        assert(!AQCurrentHostName().isEmpty)
        for name in ["iPhone 12mini", "yyyywaiwaiのiPhone", "名前 📱", " "] {
            let bytes = EndpointInfo(name: name, deviceType: .phone).serialize()
            assert(EndpointInfo(data: bytes)?.name == name)
            assert(bytes[17] == name.utf8.count && bytes.count == 18 + name.utf8.count)
        }
        let bytes = EndpointInfo(name: "Android 📱", deviceType: .phone).serialize()
        let decoded = EndpointInfo(data: bytes)
        assert(decoded?.name == "Android 📱" && decoded?.deviceType == .phone)
        assert(bytes[0] == 0x02 && decoded?.qrValues.isEmpty == true)
        let qrToken = Data(repeating: 0x42, count: 16)
        let qr = EndpointInfo(name: "iPad", deviceType: .tablet).serialize(qrToken: qrToken)
        assert(qr[0] == 0x24 && EndpointInfo(data: qr)?.deviceType == .tablet)
        assert(qr.suffix(18) == Data([1, 16]) + qrToken)
        assert(EndpointInfo(data: qr)?.qrValues == [qrToken])
        var unknownType = bytes
        unknownType[0] = 0x0a  // 3-bit device type 5, not 1.
        assert(EndpointInfo(data: unknownType)?.deviceType == .unknown)
        assert(EndpointInfo(data: bytes + Data([1, 3, 42])) == nil)
        assert(EndpointInfo(data: bytes + Data([1])) == nil)
        assert(EndpointInfo(data: bytes + Data([1, 0]))?.name == decoded?.name)
        assert(EndpointInfo(data: bytes + Data([99, 1, 42]))?.name == decoded?.name)
        var invalidUTF8 = bytes
        invalidUTF8[18] = 0xff
        assert(EndpointInfo(data: invalidUTF8) == nil)
        assert(EndpointInfo(data: bytes.dropLast()) == nil)
        for count in [113, 114] {
            let name = String(repeating: "a", count: count)
            let encoded = EndpointInfo(name: name, deviceType: .phone).serialize()
            assert(encoded.count == 131 && encoded[17] == 113)
            assert(EndpointInfo(data: encoded)?.name == String(repeating: "a", count: 113))
        }
        let exactUnicode = String(repeating: "あ", count: 37) + "ab"
        let exactBytes = EndpointInfo(name: exactUnicode, deviceType: .phone).serialize()
        assert(exactBytes.count == 131 && EndpointInfo(data: exactBytes)?.name == exactUnicode)
        let long = EndpointInfo(name: String(repeating: "あ", count: 100), deviceType: .tablet).serialize()
        assert(long[17] == 111 && EndpointInfo(data: long)?.name == String(repeating: "あ", count: 37))
        let split = EndpointInfo(name: String(repeating: "あ", count: 37) + "📱", deviceType: .computer).serialize()
        assert(split[17] == 111 && EndpointInfo(data: split)?.name == String(repeating: "あ", count: 37))
        var empty = EndpointInfo(name: "", deviceType: .phone)
        assert(EndpointInfo(data: empty.serialize())?.name == "AirQuick")
        empty.name = nil
        assert(EndpointInfo(data: empty.serialize())?.name == "AirQuick")
        print("EndpointInfo tests passed")
    }
}
