import Foundation

func AQMakeTextMetadata(_ payload: AQOutgoingTextPayload, id: Int64) -> Sharing_Nearby_TextMetadata {
    var metadata = Sharing_Nearby_TextMetadata()
    metadata.type = payload.kind == .plain ? .text : .url
    metadata.textTitle = payload.title
    metadata.size = Int64(payload.bytes.count)
    metadata.id = id
    metadata.payloadID = id
    return metadata
}
