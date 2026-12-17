import CryptoKit
import DictationEngine
import Foundation
import LocalMeetingEngine

enum MeetingCloudError: Error, Equatable {
    case disabled
    case notConfigured
    case http(Int, String)
    case invalidResponse
}

/// Thread-safe bridge between the app shell's Pro entitlement + "Transcribe on this Mac only"
/// setting and `LocalMeetingEngine`'s cloud meeting transcription endpoints.
final class MeetingCloudClient: MeetingCloudTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var _isProEntitled = false
    private var _transcribeOnMacOnly = false
    private let auth: AuthService
    private let session: URLSession

    init(auth: AuthService, session: URLSession? = nil) {
        self.auth = auth
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 280
            config.timeoutIntervalForResource = 300
            self.session = URLSession(configuration: config)
        }
    }

    var isCloudEnabled: Bool {
        lock.withLock { _isProEntitled && !_transcribeOnMacOnly }
    }

    func updateMode(isProEntitled: Bool, transcribeOnMacOnly: Bool) {
        lock.withLock {
            _isProEntitled = isProEntitled
            _transcribeOnMacOnly = transcribeOnMacOnly
        }
    }

    private struct SessionResponse: Decodable {
        var session_id: String
    }

    private struct TranscribeResponse: Decodable {
        struct Line: Decodable {
            var start_seconds: Double
            var end_seconds: Double
            var text: String
            var speaker_index: Int?
        }
        var model: String
        var languages: [String]
        var audio_duration_seconds: Double?
        var lines: [Line]
    }

    func createSession(localSessionID: UUID) async throws -> String {
        guard isCloudEnabled else { throw MeetingCloudError.disabled }
        let body = try JSONSerialization.data(withJSONObject: ["local_session_id": localSessionID.uuidString])
        let data = try await send(
            method: "POST",
            path: "api/meetings/sessions",
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: 30
        )
        let decoded = try JSONDecoder().decode(SessionResponse.self, from: data)
        guard !decoded.session_id.isEmpty else { throw MeetingCloudError.invalidResponse }
        return decoded.session_id
    }

    func uploadChunk(
        serverSessionID: String,
        source: MeetingAudioSource,
        chunkIndex: Int,
        data: Data,
        contentType: String
    ) async throws {
        guard isCloudEnabled else { throw MeetingCloudError.disabled }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        _ = try await send(
            method: "PUT",
            path: "api/meetings/sessions/\(serverSessionID)/chunks/\(chunkIndex)",
            headers: [
                "Content-Type": "application/octet-stream",
                "X-Audio-Source": source.rawValue,
                "X-Chunk-SHA256": digest,
                "X-Audio-Content-Type": contentType,
            ],
            body: data,
            timeout: 90
        )
    }

    func transcribeTrack(
        serverSessionID: String,
        source: MeetingAudioSource,
        durationSeconds: Double
    ) async throws -> MeetingCloudTrackResult {
        guard isCloudEnabled else { throw MeetingCloudError.disabled }
        let body = try JSONSerialization.data(withJSONObject: [
            "source": source.rawValue,
            "duration_seconds": durationSeconds,
        ])
        let data = try await send(
            method: "POST",
            path: "api/meetings/sessions/\(serverSessionID)/transcribe",
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: 280
        )
        let decoded = try JSONDecoder().decode(TranscribeResponse.self, from: data)
        return MeetingCloudTrackResult(
            lines: decoded.lines.map {
                MeetingCloudTimedText(
                    startSeconds: $0.start_seconds,
                    endSeconds: $0.end_seconds,
                    text: $0.text,
                    speakerIndex: $0.speaker_index
                )
            },
            languages: decoded.languages,
            model: decoded.model,
            audioDurationSeconds: decoded.audio_duration_seconds
        )
    }

    func deleteSession(serverSessionID: String) async {
        _ = try? await send(
            method: "DELETE",
            path: "api/meetings/sessions/\(serverSessionID)",
            headers: [:],
            body: nil,
            timeout: 15
        )
    }

    private func send(
        method: String,
        path: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        retried: Bool = false
    ) async throws -> Data {
        let (base, accessToken): (URL, String) = try await MainActor.run {
            guard let base = auth.baseURL else { throw MeetingCloudError.notConfigured }
            guard auth.isSignedIn else { throw AuthError.signedOut }
            return (base, "")
        }
        let token = try await auth.accessToken()
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(AppVersion.header, forHTTPHeaderField: AppVersion.headerName)
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 && !retried {
            await auth.invalidateAccessToken(token)
            return try await send(method: method, path: path, headers: headers, body: body, timeout: timeout, retried: true)
        }
        if status == 428 {
            await auth.consentReviewRequired()
        }
        guard (200..<300).contains(status) else {
            let code = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
            throw MeetingCloudError.http(status, code ?? "error")
        }
        return data
    }
}
