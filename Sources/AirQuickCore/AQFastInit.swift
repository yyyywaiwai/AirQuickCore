import Foundation
import os
#if os(iOS) && canImport(CoreBluetooth)
import CoreBluetooth
#endif

protocol AQFastInitControlling: AnyObject {
    func start()
    func stop()
}

/// Broadcasts the Nearby Sharing Fast Initiation (`FE2C`) wake beacon while
/// discovery is active so sleeping/screen-on Android receivers enter active
/// connectable BLE advertising.
final class AQFastInit: NSObject, AQFastInitControlling {
    static let serviceUUID = "FE2C"
    // GMS's compiled sharing_adjusted_tx_power_v2 default is 66; override with a measured dBm reference.
    static let defaultMeasuredPower = -66
    #if os(iOS) && canImport(CoreBluetooth)
    private static let log = OSLog(subsystem: "dev.airquick.core", category: "p2p")
    #endif

    static func packet(measuredPower: Int = AQFastInit.defaultMeasuredPower) -> Data? {
        guard (-127 ... -1).contains(measuredPower) else { return nil }
        return Data([0xFC, 0x12, 0x8E, 0x04, UInt8(-measuredPower)])
    }

    static func localName(measuredPower: Int = AQFastInit.defaultMeasuredPower) -> String? {
        guard let packet = packet(measuredPower: measuredPower) else { return nil }
        // A 23-character name replaces iOS's stale Nearby scan-response name.
        return (packet + Data(repeating: 0, count: 12)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private let advertisementName: String
    #if os(iOS) && canImport(CoreBluetooth)
    private var peripheral: CBPeripheralManager?
    private var desired = false
    private var starting = false
    #endif

    init(measuredPower: Int = AQFastInit.defaultMeasuredPower) {
        guard let name = AQFastInit.localName(measuredPower: measuredPower) else {
            preconditionFailure("FastInit measured power must be -127...-1 dBm; zero is not a calibrated reference")
        }
        advertisementName = name
        super.init()
    }

    func start() {
        #if os(iOS) && canImport(CoreBluetooth)
        precondition(Thread.isMainThread)
        desired = true
        if let peripheral {
            advertiseIfReady(peripheral)
        } else {
            peripheral = CBPeripheralManager(delegate: self, queue: .main,
                options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        }
        #endif
    }

    func stop() {
        #if os(iOS) && canImport(CoreBluetooth)
        precondition(Thread.isMainThread)
        desired = false
        starting = false
        if let peripheral, peripheral.state == .poweredOn {
            peripheral.stopAdvertising()
        }
        #endif
    }

    deinit {
        #if os(iOS) && canImport(CoreBluetooth)
        guard let peripheral else { return }
        let teardown = {
            peripheral.delegate = nil
            if peripheral.state == .poweredOn {
                peripheral.stopAdvertising()
            }
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.async(execute: teardown)
        }
        #endif
    }

    #if os(iOS) && canImport(CoreBluetooth)
    private func advertiseIfReady(_ peripheral: CBPeripheralManager) {
        guard desired, peripheral.state == .poweredOn, !starting, !peripheral.isAdvertising else { return }
        starting = true
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: Self.serviceUUID)],
            CBAdvertisementDataLocalNameKey: advertisementName
        ])
    }
    #endif
}

#if os(iOS) && canImport(CoreBluetooth)
extension AQFastInit: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        starting = false
        if peripheral.state == .poweredOn {
            advertiseIfReady(peripheral)
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        starting = false
        guard desired else {
            if peripheral.state == .poweredOn { peripheral.stopAdvertising() }
            return
        }
        os_log(
            "AirQuick: FastInit advertising_started=%d code=%ld",
            log: Self.log,
            type: error == nil ? .default : .error,
            error == nil ? 1 : 0,
            (error as NSError?)?.code ?? 0
        )
    }
}
#endif
