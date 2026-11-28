import Foundation
import Combine

// Check the public generic type before reading its value buffer; unrelated sends may be smaller than a UUID.
@_cdecl("AQCopyUUIDSubjectValue")
public func AQCopyUUIDSubjectValue(_ subject: UnsafeRawPointer?, _ value: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard let subject, let value else { return nil }
    let object = Unmanaged<AnyObject>.fromOpaque(subject).takeUnretainedValue()
    guard object is PassthroughSubject<UUID, Error> else { return nil }
    return Unmanaged.passRetained(value.load(as: UUID.self) as NSUUID).toOpaque()
}
