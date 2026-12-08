import Foundation

/// The meeting audio exchange with a paired device (sync step 7c). The record sync does not carry audio: this runs after it.
extension IronPetClient: MeetingAudioPeer {
    public static let audioTotalHeader = "X-IronPet-Audio-Total"

    public func meetingAudio(ref: String, offset: Int64, length: Int) async throws -> MeetingAudioSlice? {
        let query = [URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "length", value: String(length))]
        do {
            let (data, response) = try await performWithResponse(request("GET", APIPath.syncMeetingAudio(ref), query: query, headers: nodeHeaders))
            guard let total = response.value(forHTTPHeaderField: Self.audioTotalHeader).flatMap({ Int64($0) }) else { throw ClientError.invalidResponse }
            return MeetingAudioSlice(data: data, total: total)
        } catch ClientError.api(status: 404, _, _) {
            return nil
        }
    }

    public func meetingAudioProgress(ref: String) async throws -> MeetingAudioProgress? {
        do {
            return try decode(MeetingAudioProgress.self, from: try await perform(request("GET", APIPath.syncMeetingAudioState(ref), headers: nodeHeaders)))
        } catch ClientError.api(status: 404, _, _) {
            return nil
        }
    }

    public func sendMeetingAudio(ref: String, offset: Int64, total: Int64, data: Data) async throws -> MeetingAudioProgress {
        let query = [URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "total", value: String(total))]
        var headers = nodeHeaders
        headers["Content-Type"] = "application/octet-stream"
        return try decode(MeetingAudioProgress.self, from: try await perform(request("PUT", APIPath.syncMeetingAudio(ref), query: query, body: data, headers: headers)))
    }
}
