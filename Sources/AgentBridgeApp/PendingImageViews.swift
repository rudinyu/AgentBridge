import AgentBridgeCore
import AppKit
import SwiftUI

/// The images waiting to be sent, each with a button that removes it.
struct PendingImageStrip: View {
    let images: [PendingImageAttachment]
    let isLocked: Bool
    let onRemove: (PendingImageAttachment) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images) { image in
                    ZStack(alignment: .topTrailing) {
                        Image(nsImage: image.thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                        Button { onRemove(image) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .buttonStyle(.plain)
                        .padding(3)
                        .help("Remove image")
                        .accessibilityLabel("Remove image")
                        .disabled(isLocked)
                    }
                }
            }
            .padding([.top, .horizontal], 6)
        }
    }
}

/// The paperclip that chooses image files.
struct AttachImagesButton: View {
    let model: AppModel
    let attachedCount: Int
    let isLocked: Bool
    let onImages: ([PendingImageAttachment]) -> Void

    var body: some View {
        Button(action: chooseImages) {
            Image(systemName: "paperclip")
        }
        .buttonStyle(.borderless)
        .help("Attach images (you can also paste or drag them in)")
        .accessibilityLabel("Attach images (you can also paste or drag them in)")
        .disabled(isLocked || attachedCount >= ChatImagePayload.maximumImagesPerTurn)
    }

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ImageAttachmentEncoder.readableTypes
        guard panel.runModal() == .OK else { return }
        let images = panel.urls.compactMap(ImageAttachmentEncoder.attachment(fromFile:))
        if images.count < panel.urls.count {
            model.errorMessage = model.localized("Some images could not be read or made small enough to attach.")
        }
        onImages(images)
    }
}
