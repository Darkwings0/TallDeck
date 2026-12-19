import Foundation

enum MediaKind: String, Codable, Equatable, Sendable {
    case image = "IMAGE"
    case video = "VIDEO"
}

struct DeckSlide: Identifiable, Equatable, Sendable {
    let id: String
    let fileURL: URL
    let displayName: String
    let kind: MediaKind
    let width: Int
    let height: Int
    let sizeBytes: Int64
    let durationMs: Int64
    let mimeType: String

    init(
        id: String = UUID().uuidString,
        fileURL: URL,
        displayName: String,
        kind: MediaKind,
        width: Int = 0,
        height: Int = 0,
        sizeBytes: Int64 = 0,
        durationMs: Int64 = 0,
        mimeType: String = ""
    ) {
        self.id = id
        self.fileURL = fileURL
        self.displayName = displayName
        self.kind = kind
        self.width = width
        self.height = height
        self.sizeBytes = sizeBytes
        self.durationMs = durationMs
        self.mimeType = mimeType
    }

    var aspectRatioLabel: String {
        guard width > 0, height > 0 else { return "—" }
        let ratio = Double(width) / Double(height)
        switch ratio {
        case 0.52...0.60: return "9:16"
        case 0.76...0.84: return "4:5"
        case 0.96...1.04: return "1:1"
        case 1.72...1.83: return "16:9"
        default: return "\(width)×\(height)"
        }
    }

    var sizeMbLabel: String {
        guard sizeBytes > 0 else { return "—" }
        return String(format: "%.2f MB", Double(sizeBytes) / (1024.0 * 1024.0))
    }

    var durationLabel: String {
        guard durationMs > 0 else { return "" }
        return String(format: "%.1fs", Double(durationMs) / 1000.0)
    }

    func validationIssue(isCarousel: Bool) -> String? {
        if kind == .video && durationMs > 0 {
            let sec = Double(durationMs) / 1000.0
            if sec < 3.0 {
                return String(format: "Video is %.1fs (Instagram requires ≥ 3s)", sec)
            }
            let maxSec = isCarousel ? 60.0 : 900.0
            if sec > maxSec {
                return isCarousel
                    ? "Video is \(Int(sec))s (max 60s in carousels)"
                    : "Video exceeds 15 min Reel limit"
            }
        }
        return nil
    }
}

struct InstagramAccount: Codable, Equatable, Sendable {
    let id: String
    let username: String
}

enum LogLevel: String, Equatable, Sendable {
    case info
    case success
    case warn
    case error
}

struct PublishLogEntry: Identifiable, Equatable, Sendable {
    let id: String
    let timeLabel: String
    let message: String
    let level: LogLevel

    init(id: String = UUID().uuidString, timeLabel: String, message: String, level: LogLevel = .info) {
        self.id = id
        self.timeLabel = timeLabel
        self.message = message
        self.level = level
    }
}

enum PublishState: Equatable {
    case idle
    case running(
        stageTitle: String,
        detail: String,
        currentSlide: Int,
        totalSlides: Int,
        progress: Double,
        logs: [PublishLogEntry],
        isCancelling: Bool = false
    )
    case success(
        postId: String,
        username: String,
        slideCount: Int,
        postType: String,
        logs: [PublishLogEntry]
    )
    case failure(
        title: String,
        detail: String,
        logs: [PublishLogEntry]
    )
}

struct PublishHistoryItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let postId: String
    let username: String
    let caption: String
    let slideCount: Int
    let imageCount: Int
    let videoCount: Int
    let postType: String
    let timestampMs: Int64
    let hostSummary: String

    init(
        id: String = UUID().uuidString,
        postId: String,
        username: String,
        caption: String,
        slideCount: Int,
        imageCount: Int,
        videoCount: Int,
        postType: String,
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        hostSummary: String
    ) {
        self.id = id
        self.postId = postId
        self.username = username
        self.caption = caption
        self.slideCount = slideCount
        self.imageCount = imageCount
        self.videoCount = videoCount
        self.postType = postType
        self.timestampMs = timestampMs
        self.hostSummary = hostSummary
    }
}

struct VaultConfig: Equatable {
    static let defaultPreset = "#photography #vertical #9x16"

    var hasMetaToken: Bool = false
    var metaTokenPreview: String = ""
    var hasImgbbKey: Bool = false
    var imgbbKeyPreview: String = ""
    var connectedAccount: InstagramAccount? = nil
    var normalizeVideos: Bool = true
    var darkTheme: Bool = true
    var captionPreset: String = VaultConfig.defaultPreset
}

struct SetupActionBanner: Equatable {
    let isSuccess: Bool
    let message: String
}
