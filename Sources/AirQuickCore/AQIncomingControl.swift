import Foundation

// These legacy auxiliary frames are ignored only after paired-key result and before introduction.
func AQIsOptionalPreIntroductionControl(_ frame: Sharing_Nearby_Frame) -> Bool {
    guard frame.hasVersion, frame.version == .v1, frame.hasV1, frame.v1.hasType else { return false }
    return frame.v1.type == .certificateInfo || frame.v1.type == .progressUpdate
}

func AQIsExpectedIntroductionControl(_ frame: Sharing_Nearby_Frame) -> Bool {
    frame.hasVersion && frame.version == .v1 && frame.hasV1 && frame.v1.hasType && frame.v1.type == .introduction
}
