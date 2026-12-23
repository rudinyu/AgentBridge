import AgentBridgeCore
import AppKit
import UniformTypeIdentifiers

/// An image waiting in the composer, already encoded as the bytes that will
/// be sent.
struct PendingImageAttachment: Identifiable, Equatable {
    let id = UUID()
    let data: Data
    let thumbnail: NSImage

    static func == (lhs: PendingImageAttachment, rhs: PendingImageAttachment) -> Bool { lhs.id == rhs.id }
}

/// Turns pasted, dropped or picked images into PNG or JPEG bytes that fit the
/// per-image limit, shrinking large images the way chat apps do.
enum ImageAttachmentEncoder {
    /// Longer edges are scaled down to this; providers downscale beyond it anyway.
    static let maximumPixelEdge: CGFloat = 2_048

    static let readableTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .tiff, .bmp, .image]

    /// Images on a pasteboard: image files first (keeping their own bytes when
    /// possible), then raw image data such as a screenshot copied with ⌃⇧⌘4.
    static func attachments(from pasteboard: NSPasteboard) -> [PendingImageAttachment] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier]
        ]) as? [URL], !urls.isEmpty {
            return urls.compactMap(attachment(fromFile:))
        }
        if pasteboard.availableType(from: [.string]) == nil,
           let images = pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage], !images.isEmpty {
            return images.compactMap(attachment(from:))
        }
        return []
    }

    /// Image files always count. Raw image data counts only when there is no
    /// text: apps such as Pages and Keynote put a PDF rendering beside copied
    /// text, and pasting that text must stay text.
    static func pasteboardHasImages(_ pasteboard: NSPasteboard) -> Bool {
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier]
        ]) {
            return true
        }
        guard pasteboard.availableType(from: [.string]) == nil else { return false }
        return pasteboard.canReadObject(forClasses: [NSImage.self])
    }

    static func attachment(fromFile url: URL) -> PendingImageAttachment? {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              (values.fileSize ?? .max) <= 64 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url) else { return nil }
        // A file that is already a small, supported image is sent unchanged,
        // so an animated GIF stays animated.
        if data.count <= ChatImagePayload.maximumBytes,
           ChatImageMediaType.sniff(data) != nil,
           let image = NSImage(data: data),
           max(image.pixelSize.width, image.pixelSize.height) <= maximumPixelEdge {
            return PendingImageAttachment(data: data, thumbnail: thumbnail(for: image))
        }
        guard let image = NSImage(data: data) else { return nil }
        return attachment(from: image)
    }

    static func attachment(from image: NSImage) -> PendingImageAttachment? {
        guard let data = encode(image) else { return nil }
        return PendingImageAttachment(data: data, thumbnail: thumbnail(for: image))
    }

    /// PNG when it fits, otherwise JPEG at decreasing quality and size.
    static func encode(_ image: NSImage) -> Data? {
        guard var cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        cgImage = scaled(cgImage, maximumEdge: maximumPixelEdge) ?? cgImage
        let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        if let png, png.count <= ChatImagePayload.maximumBytes { return png }
        var edge = CGFloat(max(cgImage.width, cgImage.height))
        for quality in [0.85, 0.75, 0.6, 0.5] {
            if let jpeg = NSBitmapImageRep(cgImage: cgImage).representation(
                using: .jpeg,
                properties: [.compressionFactor: quality]
            ), jpeg.count <= ChatImagePayload.maximumBytes {
                return jpeg
            }
            edge *= 0.8
            cgImage = scaled(cgImage, maximumEdge: edge) ?? cgImage
        }
        return nil
    }

    private static func scaled(_ image: CGImage, maximumEdge: CGFloat) -> CGImage? {
        let longest = CGFloat(max(image.width, image.height))
        guard longest > maximumEdge else { return nil }
        let scale = maximumEdge / longest
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func thumbnail(for image: NSImage) -> NSImage {
        let size = image.size
        let longest = max(size.width, size.height, 1)
        let scale = min(1, 160 / longest)
        let target = NSSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
        return NSImage(size: target, flipped: false) { rect in
            image.draw(in: rect)
            return true
        }
    }
}

private extension NSImage {
    var pixelSize: CGSize {
        if let rep = representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        return size
    }
}
