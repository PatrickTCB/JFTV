import PhotosUI
import SwiftUI
import UIKit

/// Normalises a picked photo into the JPEG a playlist cover is uploaded as:
/// downscaled so neither side exceeds `maxDimension` (a poster is never shown
/// larger, and the server happily scales down from here), and re-encoded so
/// the upload's `image/jpeg` header always tells the truth — photo libraries
/// hand out HEIC and other formats that UIKit can read but the server
/// shouldn't have to.
@MainActor
func coverJPEG(from image: UIImage, maxDimension: CGFloat = 1200) -> Data? {
    let size = image.size
    guard size.width > 0, size.height > 0 else { return nil }
    let scale = min(1, maxDimension / max(size.width, size.height))
    let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: target))
    }
    return resized.jpegData(compressionQuality: 0.8)
}

/// Choosing a playlist's cover art: a portrait preview of what the cover will
/// become — the picked photo, or the playlist's current artwork while none is
/// — and the photo-library picker that sets it. The selection arrives as
/// `Data?`, normalised by ``coverJPEG(from:maxDimension:)``, ready to upload.
struct CoverArtPicker: View {
    /// The playlist's current artwork, shown until a new image is picked;
    /// the create flow has no playlist yet and passes nil.
    var currentArtworkURL: URL?
    @Binding var jpegData: Data?

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var isLoadingPhoto = false
    @State private var errorMessage: String?

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            preview
            VStack(alignment: .leading, spacing: 8) {
                PhotosPicker(
                    jpegData == nil ? "Choose Photo" : "Choose Another",
                    selection: $pickerItems,
                    matching: .images
                )
                .disabled(isLoadingPhoto)
                if isLoadingPhoto {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Reading the photo…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if jpegData != nil {
                    Button("Remove", role: .destructive) { jpegData = nil }
                }
            }
            Spacer(minLength: 0)
        }
        .onChange(of: pickerItems) { _, items in
            Task { await load(items) }
        }
        .alert(
            "Couldn’t Read the Photo",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    /// The 2:3 poster frame, filled by the picked image or the current
    /// artwork — same shape the home grid draws its posters in.
    @ViewBuilder
    private var preview: some View {
        if let picked = pickedImage {
            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(width: 88)
                .overlay {
                    Image(uiImage: picked)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            ArtworkView(artworkURL: currentArtworkURL, width: 88, cornerRadius: 4, placeholderFontSize: 24)
        }
    }

    /// The cover awaiting upload, decoded back for the preview. Only ever set
    /// from data that produced a `UIImage` in the first place.
    private var pickedImage: UIImage? {
        jpegData.flatMap { UIImage(data: $0) }
    }

    /// Turns the newest picked item into `jpegData`. Clearing `pickerItems`
    /// afterwards means choosing the same photo again still registers as a
    /// fresh change; a failed load says so rather than silently keeping the
    /// old cover.
    private func load(_ items: [PhotosPickerItem]) async {
        defer { pickerItems = [] }
        guard let item = items.last else { return }
        isLoadingPhoto = true
        defer { isLoadingPhoto = false }
        do {
            guard
                let data = try await item.loadTransferable(type: Data.self),
                let image = UIImage(data: data),
                let jpeg = coverJPEG(from: image)
            else {
                errorMessage = "That photo could not be read. Try another one."
                return
            }
            jpegData = jpeg
        } catch {
            guard !error.isCancellation else { return }
            errorMessage = error.userFacingMessage
        }
    }
}

/// The home-screen card's "Change Cover Art" flow: pick a photo and push it to
/// the server as the playlist's Primary image. Covers are server-side only —
/// nothing about them lives in the device's configuration — so one change is
/// visible to every device and every other Jellyfin client. Works for any
/// playlist, managed or not; a server that refuses the write (the user may see
/// the playlist but not edit it) surfaces as an alert.
struct CoverArtSheet: View {
    let playlistID: String
    let playlistName: String
    let currentArtworkURL: URL?
    /// Called once the new cover has landed on the server — the home screen
    /// reloads so the card picks up the fresh artwork.
    var onApplied: () -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var jpegData: Data?
    @State private var isUploading = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    CoverArtPicker(currentArtworkURL: currentArtworkURL, jpegData: $jpegData)
                } header: {
                    Text("Cover Art")
                } footer: {
                    Text("The playlist’s poster on your Jellyfin server. It follows the playlist, not this device.")
                }
            }
            .navigationTitle("Change Cover Art")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isUploading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isUploading {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Set Cover") { Task { await upload() } }
                            .disabled(jpegData == nil)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isUploading)
        .alert(
            "Couldn’t Set the Cover",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func upload() async {
        guard let client = session.client, let jpegData else { return }
        isUploading = true
        defer { isUploading = false }
        do {
            try await client.setPlaylistCoverArt(playlistID: playlistID, jpegData: jpegData)
        } catch {
            guard !error.isCancellation else { return }
            errorMessage = error.userFacingMessage
            return
        }
        onApplied()
        dismiss()
    }
}
