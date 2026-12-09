import Foundation

struct MeetingTask: Codable, Identifiable {
    var id: String
    var title: String
    var owner: String
    var status: String
    var dueDate: String?
    var evidence: String?
    enum CodingKeys: String, CodingKey {
        case id, title, owner, status, evidence
        case dueDate = "due_date"
    }
}

struct NotionState: Codable {
    var url: String?
    var syncedAt: String?
    enum CodingKeys: String, CodingKey { case url; case syncedAt = "synced_at" }
}

struct MeetingNote: Codable, Identifiable {
    var id: String
    var title: String
    var kind: String
    var createdAt: String
    var updatedAt: String
    var notes: String
    var transcript: String
    var summary: [String]
    var decisions: [String]
    var tasks: [MeetingTask]
    var enhancedNotes: String
    var state: String
    var error: String?
    var audioPath: String?
    var markdownPath: String
    var notion: NotionState
    /// Written before the meeting: who's coming, the invite, and earlier notes with them.
    var prep: String? = nil
    /// Web background on the guests, saved by ChatGPT, Claude or OpenAI web search.
    var research: String? = nil
    var researchBy: String? = nil
    var calendar: NoteEvent? = nil
    enum CodingKeys: String, CodingKey {
        case id, title, kind, notes, transcript, summary, decisions, tasks, state, error, notion, prep, research, calendar
        case researchBy = "research_by"
        case createdAt = "created_at", updatedAt = "updated_at", enhancedNotes = "enhanced_notes"
        case audioPath = "audio_path", markdownPath = "markdown_path"
    }
}

struct NoteEvent: Codable {
    var eventID: String?
    var title: String?
    var start: String?
    enum CodingKeys: String, CodingKey { case title, start; case eventID = "event_id" }
}

struct AppStatus: Decodable {
    var directory: String
    var envPath: String
    var offline: Bool
    var transcription: String
    var llm: String
    var ffmpeg: Bool
    var whisper: Bool
    var whisperModel: Bool
    var notionConfigured: Bool
    var agentWrites: Bool
    var openAIConfigured: Bool?
    var groqConfigured: Bool?
    var llmReady: Bool?
    enum CodingKeys: String, CodingKey {
        case directory, offline, transcription, llm, ffmpeg, whisper
        case envPath = "env_path", whisperModel = "whisper_model", notionConfigured = "notion_configured"
        case agentWrites = "agent_writes"
        case openAIConfigured = "openai_configured", groqConfigured = "groq_configured", llmReady = "llm_ready"
    }
}

struct Backend {
    static let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MeetingNotes")
    static var envURL: URL {
        if let override = ProcessInfo.processInfo.environment["MEETING_NOTES_ENV"] {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return support.appendingPathComponent(".env")
    }

    static func prepareConfig() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: envURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: envURL.path), let template = Bundle.main.url(forResource: "env", withExtension: "example") {
            try fm.copyItem(at: template, to: envURL)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: envURL.path)
        }
    }

    static func call<T: Decodable>(_ command: String, _ args: [String: Any] = [:], as type: T.Type = T.self) async throws -> T {
        let input = try JSONSerialization.data(withJSONObject: args)
        let output: Data = try await Task.detached(priority: .userInitiated) {
            guard let script = Bundle.main.url(forResource: "meeting_notes", withExtension: "py", subdirectory: "backend") else {
                throw CaptureError(message: "Backend is missing from the app bundle. Run scripts/build.sh.")
            }
            let candidates = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            guard let python = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw CaptureError(message: "Install Python 3 with Homebrew: brew install python.")
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [script.path, command, "--env", envURL.path]
            var environment = ProcessInfo.processInfo.environment
            environment["PYTHONDONTWRITEBYTECODE"] = "1"
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            process.environment = environment
            let stdin = Pipe(), stdout = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            // Providers never log content/keys; Python errors are returned as JSON.
            process.standardError = FileHandle.nullDevice
            try process.run()
            // Write large notepads off this thread so full pipes cannot deadlock stdout.
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }.value
        guard let envelope = try JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            throw CaptureError(message: "Backend returned an invalid response.")
        }
        guard envelope["ok"] as? Bool == true, let result = envelope["result"] else {
            throw CaptureError(message: envelope["error"] as? String ?? "Processing failed. Check your Python installation and Settings.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: JSONSerialization.data(withJSONObject: result))
    }
}
