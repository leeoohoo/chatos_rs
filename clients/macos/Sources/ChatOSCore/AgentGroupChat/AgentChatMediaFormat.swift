import Foundation

/// The MIME type is persisted on the existing attachment record. Only raster
/// images go through the thumbnail worker. SVG is displayed in image mode.
public enum AgentChatMediaFormat: String, Sendable, CaseIterable {
    case png = "image/png"
    case jpeg = "image/jpeg"
    case webp = "image/webp"
    case gif = "image/gif"
    case svg = "image/svg+xml"
    case html = "text/html"
    case mermaid = "text/vnd.mermaid"
    case mp4 = "video/mp4"
    case mov = "video/quicktime"

    public static let maximumMessageMiB = 20
    public static let maximumMessageBytes = maximumMessageMiB * 1_024 * 1_024
    public static let maximumRunBytes = 3 * maximumMessageBytes
    public static let maximumDiagramBytes = 48_000

    public var maximumBytes: Int {
        switch self {
        case .mermaid: Self.maximumDiagramBytes
        case .svg, .html: AgentCommunicationPolicy.standard.maximumDocumentBytes
        default: Self.maximumMessageBytes
        }
    }

    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .webp: "webp"
        case .gif: "gif"
        case .svg: "svg"
        case .html: "html"
        case .mermaid: "mmd"
        case .mp4: "mp4"
        case .mov: "mov"
        }
    }

    public var attachmentKind: ConversationAttachmentKind {
        switch self {
        case .png, .jpeg, .webp, .gif: .image
        default: .file
        }
    }
}
