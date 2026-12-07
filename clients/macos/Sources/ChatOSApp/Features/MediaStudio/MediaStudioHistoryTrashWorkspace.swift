import AppKit
import SwiftUI

enum MediaStudioHistoryTab: Hashable {
    case records, trash
}

struct MediaStudioHistoryTrashConfirmation: Identifiable {
    var id = UUID()
    var ids: [String]
    var fileCount: Int
    var isEmptying = false
    var retainedStoryCount = 0
}

extension MediaStudioView {
    var historyTrashError: some View {
        HStack {
            Label(appModel.localized(
                "\(viewModel.historyTrashFailedCount) 项操作未完成，请重试。",
                english: "\(viewModel.historyTrashFailedCount) operations could not be completed. Please try again."
            ), systemImage: "exclamationmark.triangle")
            if !viewModel.canUpdateHistoryTrash && !viewModel.isUpdatingHistoryTrash {
                Button(appModel.localized("重新加载", english: "Reload")) {
                    viewModel.loadHistoryTrashIfNeeded()
                }
            }
        }
        .foregroundStyle(.orange)
    }

    var historyTrashContents: some View {
        let items = viewModel.historyTrashItems.values.sorted { $0.deletedAt > $1.deletedAt }
        let deletable = items.filter { !$0.kind.isStory }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if viewModel.isLoadingHistoryTrash || viewModel.isUpdatingHistoryTrash {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                }
                if items.isEmpty && viewModel.canUpdateHistoryTrash {
                    ContentUnavailableView(
                        appModel.localized("回收站为空", english: "Nothing Recently Deleted"),
                        systemImage: "trash"
                    )
                    .frame(maxWidth: .infinity, minHeight: 260)
                }
                if !deletable.isEmpty {
                    Button(role: .destructive) {
                        historyTrashConfirmation = .init(
                            ids: deletable.map(\.id),
                            fileCount: deletable.reduce(0) { $0 + $1.fileCount },
                            isEmptying: true,
                            retainedStoryCount: items.count - deletable.count
                        )
                    } label: {
                        Label(appModel.localized("清空回收站", english: "Empty Recently Deleted"), systemImage: "trash")
                    }
                    .disabled(!viewModel.canPurgeHistoryTrash)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                ForEach(items) { item in
                    historyTrashRow(item)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
    }

    private func historyTrashRow(_ item: MediaStudioHistoryTrashItem) -> some View {
        HStack(spacing: 14) {
            MediaStudioHistoryTrashThumbnail(
                item: item,
                load: { await viewModel.historyTrashPreview(id: item.id) }
            )
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title.isEmpty ? appModel.localized("无标题", english: "Untitled") : item.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                Text(item.deletedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if item.kind.isStory {
                    Text(appModel.localized(
                        "文件由剧情项目管理，可恢复到记录。",
                        english: "The story project manages this file. You can restore it to History."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if item.isPurging {
                    Text(appModel.localized("删除尚未完成，请重试。", english: "Deletion is incomplete. Try again."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            if !item.isPurging {
                Button(appModel.localized("恢复", english: "Restore")) {
                    Task { await viewModel.restoreHistoryItem(item.id) }
                }
                .disabled(!viewModel.canUpdateHistoryTrash)
            }
            if !item.kind.isStory {
                Button(appModel.localized("彻底删除", english: "Delete Permanently"), role: .destructive) {
                    historyTrashConfirmation = .init(ids: [item.id], fileCount: item.fileCount)
                }
                .disabled(!viewModel.canPurgeHistoryTrash)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    func historyTrashAlert(_ confirmation: MediaStudioHistoryTrashConfirmation) -> Alert {
        let message = appModel.localized(
            "将永久删除 \(confirmation.fileCount) 个本机图片或视频文件。此操作无法撤销。",
            english: "This permanently deletes \(confirmation.fileCount) local image or video files. You cannot undo it."
        )
        let storyMessage = confirmation.retainedStoryCount > 0 ? appModel.localized(
            "\n\(confirmation.retainedStoryCount) 条剧情素材会保留在回收站。",
            english: "\n\(confirmation.retainedStoryCount) story items will stay in Recently Deleted."
        ) : ""
        return Alert(
            title: Text(confirmation.isEmptying
                        ? appModel.localized("清空回收站", english: "Empty Recently Deleted")
                        : appModel.localized("彻底删除创作记录", english: "Permanently Delete Creation")),
            message: Text(message + storyMessage),
            primaryButton: .destructive(Text(appModel.localized("彻底删除", english: "Delete Permanently"))) {
                Task { await viewModel.purgeHistoryTrash(confirmation.ids) }
            },
            secondaryButton: .cancel(Text(appModel.localized("取消", english: "Cancel")))
        )
    }

    func historyTrashMenu(_ item: MediaStudioHistoryTrashItem) -> some View {
        Button {
            moveHistoryToTrash(item)
        } label: {
            Label(appModel.localized("移到回收站", english: "Move to Recently Deleted"), systemImage: "trash")
        }
        .disabled(!viewModel.canUpdateHistoryTrash)
    }

    func historyDragHandle(_ item: MediaStudioHistoryTrashItem) -> some View {
        MediaStudioHistoryDragHandle(
            itemID: item.id,
            isEnabled: viewModel.canUpdateHistoryTrash,
            started: { draggedHistoryItem = item },
            ended: {
                if draggedHistoryItem?.id == item.id { draggedHistoryItem = nil }
                historyTrashDropTargeted = false
            }
        )
        .frame(width: 20, height: 24)
        .help(appModel.localized("拖到回收站", english: "Drag to Recently Deleted"))
        .accessibilityHidden(true)
    }

    var historyTrashDropTarget: some View {
        Label(appModel.localized("拖到回收站", english: "Drop to Move to Recently Deleted"), systemImage: "trash")
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .background {
                if historyTrashDropTargeted {
                    RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(0.3))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14).strokeBorder(
                    historyTrashDropTargeted ? Color.accentColor : Color.secondary.opacity(0.4)
                )
            }
            .shadow(color: .black.opacity(0.17), radius: 12, y: 4)
            .contentShape(Rectangle())
            .overlay {
                MediaStudioHistoryNativeDropTarget(
                    accepts: { id in draggedHistoryItem?.id == id && viewModel.canUpdateHistoryTrash },
                    targeted: { historyTrashDropTargeted = $0 },
                    dropped: { id in
                        guard let item = draggedHistoryItem, item.id == id else { return false }
                        draggedHistoryItem = nil
                        moveHistoryToTrash(item)
                        return true
                    }
                )
                .accessibilityHidden(true)
            }
            .padding(.bottom, 18)
    }

    func historyUndoBanner(id: String) -> some View {
        HStack(spacing: 14) {
            Label(appModel.localized("已移到回收站", english: "Moved to Recently Deleted"), systemImage: "trash")
            Button(appModel.localized("撤销", english: "Undo")) {
                Task {
                    await viewModel.restoreHistoryItem(id)
                    if lastTrashedHistoryID == id { lastTrashedHistoryID = nil }
                }
            }
            .disabled(!viewModel.canUpdateHistoryTrash)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.3)) }
        .padding(.bottom, 18)
        .task(id: id) {
            do {
                try await Task.sleep(for: .seconds(6))
                if lastTrashedHistoryID == id { lastTrashedHistoryID = nil }
            } catch {}
        }
    }

    private func moveHistoryToTrash(_ item: MediaStudioHistoryTrashItem) {
        Task {
            if await viewModel.moveHistoryItemToTrash(item) {
                lastTrashedHistoryID = item.id
            }
        }
    }
}

private struct MediaStudioHistoryTrashThumbnail: View {
    let item: MediaStudioHistoryTrashItem
    let load: () async -> MediaStudioHistoryTrashPreview?
    @State private var preview: MediaStudioHistoryTrashPreview?

    var body: some View {
        Group {
            switch preview {
            case .image(let asset):
                GeneratedMediaAssetView(asset: asset, compact: true, historyThumbnail: true)
            case .video(let url):
                MediaStudioHistoryVideoPoster(url: url, showsPlayIcon: false)
            case nil:
                Image(systemName: item.kind == .image || item.kind == .storyImage ? "photo" : "film")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 84, height: 54)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: item.isPurging) {
            preview = nil
            guard !item.isPurging, !item.kind.isStory else { return }
            let loaded = await load()
            guard !Task.isCancelled else { return }
            preview = loaded
        }
    }
}

private struct MediaStudioHistoryDragHandle: NSViewRepresentable {
    static let pasteboardType = NSPasteboard.PasteboardType("com.chatos.media-studio.history-record")

    var itemID: String
    var isEnabled: Bool
    var started: () -> Void
    var ended: () -> Void

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        view.imageScaling = .scaleNone
        view.contentTintColor = .secondaryLabelColor
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.itemID = itemID
        view.isEnabled = isEnabled
        view.started = started
        view.ended = ended
    }

    final class DragView: NSImageView, NSDraggingSource {
        var itemID = ""
        var started: (() -> Void)?
        var ended: (() -> Void)?
        private var mouseOrigin: NSPoint?

        override func mouseDown(with event: NSEvent) {
            mouseOrigin = isEnabled ? event.locationInWindow : nil
        }

        override func mouseUp(with event: NSEvent) {
            mouseOrigin = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard isEnabled, let origin = mouseOrigin,
                  hypot(origin.x - event.locationInWindow.x, origin.y - event.locationInWindow.y) >= 4,
                  let image else { return }
            mouseOrigin = nil
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(itemID, forType: MediaStudioHistoryDragHandle.pasteboardType)
            let item = NSDraggingItem(pasteboardWriter: pasteboardItem)
            item.setDraggingFrame(bounds, contents: image)
            started?()
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            ended?()
        }
    }
}


private struct MediaStudioHistoryNativeDropTarget: NSViewRepresentable {
    var accepts: (String) -> Bool
    var targeted: (Bool) -> Void
    var dropped: (String) -> Bool

    func makeNSView(context: Context) -> DropView {
        let view = DropView()
        view.registerForDraggedTypes([MediaStudioHistoryDragHandle.pasteboardType])
        return view
    }

    func updateNSView(_ view: DropView, context: Context) {
        view.accepts = accepts
        view.targeted = targeted
        view.dropped = dropped
    }

    final class DropView: NSView {
        var accepts: ((String) -> Bool)?
        var targeted: ((Bool) -> Void)?
        var dropped: ((String) -> Bool)?

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let operation = draggingUpdated(sender)
            targeted?(!operation.isEmpty)
            return operation
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            prepareForDragOperation(sender) ? .move : []
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            targeted?(false)
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let id = acceptedID(sender) else { return false }
            return accepts?(id) == true
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let id = acceptedID(sender), accepts?(id) == true else { return false }
            return dropped?(id) == true
        }

        private func acceptedID(_ sender: any NSDraggingInfo) -> String? {
            guard let source = sender.draggingSource as? MediaStudioHistoryDragHandle.DragView,
                  let id = sender.draggingPasteboard.string(forType: MediaStudioHistoryDragHandle.pasteboardType),
                  id == source.itemID else { return nil }
            return id
        }
    }
}
