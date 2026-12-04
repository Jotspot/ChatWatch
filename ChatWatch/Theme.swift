import CryptoKit
import ImageIO
import SwiftUI
import UIKit

/// Google Chat's dark theme colors.
enum Theme {
    static let accent = Color(hex: 0xA8C7FA)         // Google blue, dark theme
    static let onAccent = Color(hex: 0x062E6F)       // text and glyphs on accent-filled buttons
    static let mine = Color(hex: 0x133453)           // your bubbles
    static let mineText = Color(hex: 0xE3E3E3)
    static let theirs = Color(hex: 0x333537)         // everyone else's bubbles
    static let theirsText = Color(hex: 0xE3E3E3)
    static let secondary = Color(hex: 0xC4C7C5)
    static let tertiary = Color(hex: 0x8E918F)
    /// Inside a reply's bubble: the card holding the quoted message, and its quote mark (Chat's lilac).
    static let quoteCard = Color.black.opacity(0.3)
    static let quoteMark = Color(hex: 0xD7AEFB)
    /// The reply bar, in Messages' greys.
    static let inputPlaceholder = Color(hex: 0x98989D)

    /// Letter-avatar backgrounds, picked by name so a person keeps the same color.
    private static let avatarColors: [Color] = [
        Color(hex: 0x5C6BC0), Color(hex: 0x26A69A), Color(hex: 0xEF6C00), Color(hex: 0x8E24AA),
        Color(hex: 0x00897B), Color(hex: 0xD81B60), Color(hex: 0x3949AB), Color(hex: 0x7CB342),
    ]

    static func avatarColor(for name: String) -> Color {
        let sum = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return avatarColors[sum % avatarColors.count]
    }
}

extension UIImage {
    /// Decodes image data straight to a bitmap whose longer side is at most `maxPixels`, never enlarged.
    /// ImageIO shrinks while decoding, so the full-size photo never sits in the watch's memory.
    /// (`preparingThumbnail(of:)` and `UIGraphicsImageRenderer` aren't available on watchOS.)
    static func downsampled(from data: Data, maxPixels: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,  // apply the photo's EXIF rotation
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

extension View {
    /// Liquid Glass on watchOS 26+, frosted material below that (the deployment target is watchOS 10).
    /// `tint` colors the glass (the reply pill turns red while recording).
    @ViewBuilder
    func glassBackground(_ shape: some Shape, tint: Color? = nil) -> some View {
        if #available(watchOS 26.0, *) {
            glassEffect(.regular.tint(tint).interactive(), in: shape)
        } else {
            background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(tint ?? .clear)
                }
            }
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// Profile photos, kept in memory for the session and on disk between launches, so lists and threads don't
/// download them again (AsyncImage refetched every time a row scrolled back into view).
@MainActor
enum PhotoCache {
    private static var memory: [URL: UIImage] = [:]
    /// Downloads in flight, so a photo shown in many rows at once is fetched once.
    private static var loading: [URL: Task<UIImage?, Never>] = [:]
    private static let folder = URL.cachesDirectory.appending(path: "Photos", directoryHint: .isDirectory)

    /// Already in memory: shown on the first frame, without flashing the initials.
    static func cached(_ url: URL) -> UIImage? { memory[url] }

    static func image(_ url: URL) async -> UIImage? {
        if let image = memory[url] { return image }
        if let task = loading[url] { return await task.value }
        // A new photo gets a new URL, so a file per URL never goes stale. (The system may clear Caches when space is low.)
        let folder = folder
        let file = folder.appending(path: Insecure.SHA1.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined())
        // Disk, network and decoding all off the main thread, so a list full of photos doesn't stall scrolling.
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            if let data = try? Data(contentsOf: file), let image = UIImage.downsampled(from: data, maxPixels: 96) {
                return image
            }
            // Only keep a real image: a saved error page would never decode, so that photo would never show.
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage.downsampled(from: data, maxPixels: 96) else { return nil }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file)
            return image
        }
        loading[url] = task
        let image = await task.value
        loading[url] = nil
        memory[url] = image
        return image
    }
}

/// A round profile photo, or colored initials until (or instead of) one.
struct Avatar: View {
    let name: String
    let photo: URL?
    var size: CGFloat = 32
    @State private var image: UIImage?

    init(name: String, photo: URL?, size: CGFloat = 32) {
        self.name = name
        self.photo = photo
        self.size = size
        _image = State(initialValue: photo.flatMap(PhotoCache.cached))
    }

    var body: some View {
        ZStack {
            Circle().fill(Theme.avatarColor(for: name))
            Text(initials)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: photo) {
            image = if let photo { await PhotoCache.image(photo) } else { nil }
        }
    }

    private var initials: String {
        let words = name.split(separator: " ").prefix(2)
        return words.compactMap(\.first).map(String.init).joined().uppercased()
    }
}
