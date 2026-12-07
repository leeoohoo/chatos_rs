import ChatOSCore
import Foundation

struct MediaStudioHistoryTrashItem: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case image, video, storyImage, storyVideo

        var isStory: Bool { self == .storyImage || self == .storyVideo }
    }

    var id: String
    var kind: Kind
    var title: String
    var fileCount: Int
    var deletedAt: Date = .now
    var isPurging = false
}

struct MediaStudioHistoryTrash: Codable, Sendable {
    var items: [String: MediaStudioHistoryTrashItem] = [:]
    // Video job recovery uses the original history ID even after its media is gone.
    var purgedVideoIDs: Set<String> = []
}


enum MediaStudioHistoryTrashPreview: Sendable {
    case image(GeneratedMediaAsset)
    case video(URL)
}
