import Foundation
#if AIRQUICK_APP_PUBLIC_TRANSPORT && canImport(UIKit)
import UIKit
#endif
#if canImport(Darwin)
import Darwin
#endif

let AQAppDeviceNameDefaultsKey = "AirQuickApp.deviceName"
let AQTweakDeviceNameDefaultsKey = "QuickShareDeviceName"
let AQAppMediaSaveDestinationDefaultsKey = "AirQuickApp.mediaSaveDestination"
let AQAppGroupIdentifier = "group.com.yyyywaiwai.AirQuickApp"

func AQMigrateAppDefaults(from source: UserDefaults, to destination: UserDefaults) {
    guard source !== destination else { return }
    for key in [AQAppDeviceNameDefaultsKey, AQAppMediaSaveDestinationDefaultsKey] where destination.object(forKey: key) == nil {
        if let value = source.object(forKey: key) {
            destination.set(value, forKey: key)
        }
    }
}

let AQAppDefaults: UserDefaults = {
    guard let shared = UserDefaults(suiteName: AQAppGroupIdentifier) else { return .standard }
    AQMigrateAppDefaults(from: .standard, to: shared)
    return shared
}()

let AQDeviceNameDefaults: UserDefaults = {
    #if AIRQUICK_APP_PUBLIC_TRANSPORT
    return AQAppDefaults
    #else
    return UserDefaults(suiteName: "com.yyyywaiwai.airquick")!
    #endif
}()

func AQNormalizedDeviceName(_ value: String) -> String? {
    let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.utf8.count <= 100,
          !name.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else { return nil }
    return name
}

func AQCurrentDeviceType() -> RemoteDeviceInfo.DeviceType {
    #if AIRQUICK_APP_PUBLIC_TRANSPORT && canImport(UIKit)
    return UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone
    #else
    return .phone
    #endif
}

func AQCurrentHostName(defaults: UserDefaults = AQDeviceNameDefaults) -> String {
    #if AIRQUICK_APP_PUBLIC_TRANSPORT
    let key = AQAppDeviceNameDefaultsKey
    #else
    let key = AQTweakDeviceNameDefaultsKey
    #endif
    if let value = defaults.object(forKey: key) as? String, let name = AQNormalizedDeviceName(value) { return name }
    #if AIRQUICK_APP_PUBLIC_TRANSPORT && canImport(UIKit)
    // Sandboxed iOS gethostname returns localhost; the public device name avoids that alias.
    return "\(UIDevice.current.name) (AirQuickApp)"
    #elseif canImport(Darwin)
    // NSProcessInfo caches hostName for the process lifetime, including after a device rename.
    var bytes = [CChar](repeating: 0, count: 256)
    guard gethostname(&bytes, bytes.count - 1) == 0,
          let name = bytes.withUnsafeBufferPointer({ String(validatingUTF8: $0.baseAddress!) }),
          !name.isEmpty else { return "AirQuick" }
    return name
    #else
    return ProcessInfo.processInfo.hostName
    #endif
}

struct EndpointInfo{
	var name:String?
	let deviceType:RemoteDeviceInfo.DeviceType
	
	init(name: String, deviceType: RemoteDeviceInfo.DeviceType){
		self.name = name
		self.deviceType = deviceType
	}
	
	init?(data:Data){
		guard data.count>17 else {return nil}
		let hasName=(data[0] & 0x10)==0
		let deviceNameLength:Int
		let deviceName:String?
		if hasName{
			deviceNameLength=Int(data[17])
			guard data.count>=deviceNameLength+18 else {return nil}
			guard let _deviceName=String(data: data[18..<(18+deviceNameLength)], encoding: .utf8) else {return nil}
			deviceName=_deviceName
		}else{
			deviceNameLength=0
			deviceName=nil
		}
		let rawDeviceType:Int=Int(data[0] & 7) >> 1
		self.name=deviceName
		self.deviceType=RemoteDeviceInfo.DeviceType.fromRawValue(value: rawDeviceType)
		var offset=1+16
		if hasName{
			offset=offset+1+deviceNameLength
		}
		while offset < data.count { // read TLV records, if any
            guard data.count - offset >= 2 else { return nil }
			let length=Int(data[offset+1])
			offset=offset+2
			guard data.count-offset>=length else { return nil }
			offset=offset+length
		}
	}
	
	func serialize()->Data{
		// 1 byte: Version(3 bits)|Visibility(1 bit)|Device Type(3 bits)|Reserved(1 bits)
		// Device types: unknown=0, phone=1, tablet=2, laptop=3
		var endpointInfo:[UInt8]=[UInt8(deviceType.rawValue << 1)]
		// 16 bytes: unknown random bytes
		for _ in 0...15{
			endpointInfo.append(UInt8.random(in: 0...255))
		}
		// Nearby Connections limits the complete endpoint info to 131 bytes.
		var nameChars=[UInt8]((name ?? "").utf8.prefix(113))
        while String(bytes: nameChars, encoding: .utf8) == nil { nameChars.removeLast() }
		if nameChars.isEmpty { nameChars=Array("AirQuick".utf8) }
		endpointInfo.append(UInt8(nameChars.count))
		for ch in nameChars{
			endpointInfo.append(UInt8(ch))
		}
		return Data(endpointInfo)
	}
}

