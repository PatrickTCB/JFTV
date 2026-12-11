import SwiftUI

/// The one portrait-poster artwork view, at either scale. A 2:3 shape sizes
/// the view — the column's width for a home poster, or an explicit `width`
/// for a list thumbnail — and the image is overlaid into it, with a
/// television glyph in the accent colour while it loads or when the server
/// has none.
///
/// The shape sizes the view, not the image: an image sized with `.fill`
/// reports the *filled* size, which for any source that is not already 2:3
/// is wider than the column, and that width then decides the cell's, so the
/// poster spills over its neighbours and off the screen.
///
/// Internal, not private: the cover-art picker previews a playlist's current
/// artwork at poster scale while the user chooses a new one.
struct ArtworkView: View {
    let artworkURL: URL?
    var width: CGFloat? = nil
    var cornerRadius: CGFloat = 8
    var placeholderFontSize: CGFloat = 36

    var body: some View {
        let shape = Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
        Group {
            if let width {
                shape.frame(width: width)
            } else {
                shape
            }
        }
        .overlay { artwork }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    @ViewBuilder
    private var artwork: some View {
        if let artworkURL {
            AsyncImage(url: artworkURL) { image in
                image.resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                placeholder
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        Image(systemName: "tv")
            .font(.system(size: placeholderFontSize))
            .foregroundStyle(.tint)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.4))
    }
}

/// A playlist's artwork as a full-width portrait poster for the
/// home-screen grid: the column's width, height following from the ratio.
struct PosterArtwork: View {
    let artworkURL: URL?

    var body: some View {
        ArtworkView(artworkURL: artworkURL)
    }
}

/// A small poster thumbnail for list rows — Sets, playlist items, picker
/// rows. Same artwork, list-sized.
struct ThumbnailArtwork: View {
    let artworkURL: URL?

    var body: some View {
        ArtworkView(artworkURL: artworkURL, width: 44, cornerRadius: 4, placeholderFontSize: 16)
    }
}
