import SwiftUI
import UIKit

/// The create flow as a three-step wizard in one sheet: Details (Name,
/// optional Cover Art, Item Limit), then the Set picker full-screen, then a
/// Review page summarising everything about to be created. On Create, the
/// playlist is made on the server, tagged `jftv`, given its cover if one was
/// chosen, and its configuration saved on this device (ADR-0001) — then a
/// first Refresh fills it with items, so it never appears on the home screen
/// empty. All step state lives here, so going back to edit never loses work.
struct CreatePlaylistSheet: View {
    /// Called with the new playlist's id once it exists and is managed —
    /// after the first Refresh attempt, whether or not it succeeded. The
    /// home screen reloads on this so the new row shows right away.
    var onCreated: ((String) -> Void)?

    @Environment(SessionStore.self) private var session
    @Environment(ManagedPlaylistStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var coverJPEGData: Data?
    @State private var itemLimit = ManagedPlaylistConfig.defaultItemLimit
    @State private var removesUnwatched = ManagedPlaylistConfig.defaultRemovesUnwatched
    @State private var pickerModel = SetPickerModel()
    @State private var isCreating = false
    @State private var errorMessage: String?
    /// Set when the playlist was created but something about it needs a
    /// second try — a cover upload or a first Refresh that failed. Creation
    /// stands; only the noted part waits for a retry.
    @State private var creationNotes: [String] = []
    @State private var path: [Step] = []

    /// The wizard's pushed steps; the root of the stack is Details.
    private enum Step: Hashable {
        case sets
        case review
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var chosenDrafts: [SetDraft] { pickerModel.selectedDrafts() }

    var body: some View {
        NavigationStack(path: $path) {
            DetailsStep(
                name: $name,
                coverJPEGData: $coverJPEGData,
                itemLimit: $itemLimit,
                removesUnwatched: $removesUnwatched
            )
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        StepTitle(title: "New Managed Playlist", step: 1)
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .disabled(isCreating)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Next") { path.append(.sets) }
                            .disabled(trimmedName.isEmpty)
                    }
                }
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .sets:
                        // The same tabs, search, and multi-select the Sets
                        // tab presents as a sheet. The playlist doesn't
                        // exist yet, so nothing is excluded. Sets are
                        // optional — Review stays available with nothing
                        // ticked, and Sets can be added later.
                        SetPickerContent(
                            existingSetIDs: [],
                            excludingPlaylistID: nil,
                            model: pickerModel
                        )
                        .toolbar {
                            ToolbarItem(placement: .principal) {
                                StepTitle(title: "Choose Sets", step: 2)
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button(pickerModel.selection.isEmpty ? "Review" : "Review (\(pickerModel.selection.count))") {
                                    path.append(.review)
                                }
                            }
                        }
                    case .review:
                        ReviewStep(
                            name: trimmedName,
                            coverJPEGData: coverJPEGData,
                            itemLimit: itemLimit,
                            removesUnwatched: removesUnwatched,
                            drafts: chosenDrafts,
                            isCreating: isCreating
                        )
                            .toolbar {
                                ToolbarItem(placement: .principal) {
                                    StepTitle(title: "Review", step: 3)
                                }
                                ToolbarItem(placement: .confirmationAction) {
                                    if isCreating {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Button("Create") { Task { await create() } }
                                    }
                                }
                            }
                            .navigationBarBackButtonHidden(isCreating)
                    }
                }
        }
        // Swiping the sheet away mid-flow would lose the typed details and
        // ticked Sets (mirrors SetPickerSheet); never while creating.
        .interactiveDismissDisabled(isCreating || !trimmedName.isEmpty || !pickerModel.selection.isEmpty)
        .alert(
            "Couldn’t Create the Playlist",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert(
            "Playlist Created",
            isPresented: Binding(
                get: { !creationNotes.isEmpty },
                set: { if !$0 { creationNotes = [] } }
            )
        ) {
            Button("OK", role: .cancel) {
                creationNotes = []
                dismiss()
            }
        } message: {
            Text("“\(trimmedName)” is on your server.")
            ForEach(creationNotes, id: \.self) { note in
                Text(note)
            }
        }
    }

    private func create() async {
        guard let client = session.client, let user = session.currentUser else { return }
        isCreating = true
        defer { isCreating = false }

        // Creation proper: the server playlist and the device's record.
        // A failure here means nothing was created, so Create can be retried.
        let config: ManagedPlaylistConfig
        do {
            let playlistID = try await client.createManagedPlaylist(name: trimmedName)
            config = ManagedPlaylistConfig(
                playlistID: playlistID,
                serverID: user.serverId,
                userID: user.id,
                name: trimmedName,
                sets: pickerModel.selectedDrafts().map(\.reference),
                itemLimit: itemLimit,
                removesUnwatched: removesUnwatched
            )
            store.save(config)
        } catch {
            guard !error.isCancellation else { return }
            errorMessage = error.userFacingMessage
            return
        }

        // Everything after this point is finishing touches: the chosen cover
        // and the first Refresh. A failure in either never undoes the
        // creation — it only adds a note saying what waits for another try.
        var notes: [String] = []
        if let coverJPEGData {
            do {
                try await client.setPlaylistCoverArt(playlistID: config.playlistID, jpegData: coverJPEGData)
            } catch {
                if !error.isCancellation {
                    notes.append("JFTV couldn’t upload its cover: \(error.userFacingMessage) Try again from the playlist’s card on the home screen.")
                }
            }
        }
        if !config.sets.isEmpty {
            do {
                _ = try await PlaylistRefresher(client: client).refresh(config: config)
            } catch {
                if !error.isCancellation {
                    notes.append("JFTV couldn’t fill it with items: \(error.userFacingMessage) Try a Refresh from the home screen.")
                }
            }
        }

        onCreated?(config.playlistID)
        if notes.isEmpty {
            dismiss()
        } else {
            creationNotes = notes
        }
    }
}

/// Step 1: the playlist's Name, an optional Cover Art photo, its Item Limit,
/// and the Remove Unwatched setting.
private struct DetailsStep: View {
    @Binding var name: String
    @Binding var coverJPEGData: Data?
    @Binding var itemLimit: Int
    @Binding var removesUnwatched: Bool
    @FocusState private var isNameFocused: Bool

    var body: some View {
        Form {
            Section("Name") {
                TextField("Playlist name", text: $name)
                    .focused($isNameFocused)
            }
            Section {
                CoverArtPicker(currentArtworkURL: nil, jpegData: $coverJPEGData)
            } header: {
                Text("Cover Art")
            } footer: {
                Text("Optional. A photo from your library becomes the playlist’s poster on your Jellyfin server. You can change it later from the playlist’s card.")
            }
            Section {
                Stepper(value: $itemLimit, in: ManagedPlaylistConfig.minimumItemLimit...Int.max) {
                    HStack {
                        Text("Item Limit")
                        Spacer()
                        Text("\(itemLimit)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            } footer: {
                Text("The cap this playlist fills toward — one item per Set per Refresh. You can change it later.")
            }
            Section {
                Toggle("Remove Unwatched on Refresh", isOn: $removesUnwatched)
            } footer: {
                Text("On: every Refresh redraws the whole playlist from its Sets, so the list stays fresh. Off: unwatched items stay until watched. You can change it later.")
            }
        }
        .onAppear { isNameFocused = true }
    }
}

/// Step 3: everything about to be created, read-only — going back is how
/// you edit; Create commits it. While creating, a status row explains the
/// wait: the playlist is made, then filled by its first Refresh.
private struct ReviewStep: View {
    let name: String
    let coverJPEGData: Data?
    let itemLimit: Int
    let removesUnwatched: Bool
    let drafts: [SetDraft]
    let isCreating: Bool

    var body: some View {
        Form {
            if isCreating {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(drafts.isEmpty
                             ? "Creating the playlist…"
                             : "Creating the playlist and drawing its first items…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section("Name") {
                Text(name)
            }
            if let coverJPEGData, let image = UIImage(data: coverJPEGData) {
                Section("Cover Art") {
                    HStack(spacing: 10) {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 44, height: 66)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        Text("Your chosen photo")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                HStack {
                    Text("Item Limit")
                    Spacer()
                    Text("\(itemLimit)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } footer: {
                Text("The cap this playlist fills toward — one item per Set per Refresh.")
            }
            Section {
                HStack {
                    Text("Remove Unwatched on Refresh")
                    Spacer()
                    Text(removesUnwatched ? "On" : "Off")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                if drafts.isEmpty {
                    Text("No Sets yet — the playlist starts empty. Add Sets any time from its Sets tab.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(drafts) { draft in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(draft.name)
                                .lineLimit(1)
                            Text(draft.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text(drafts.isEmpty ? "Sets" : "\(drafts.count) Sets")
            } footer: {
                Text("Each Set contributes at most one unwatched item per Refresh.")
            }
        }
    }
}

/// The nav-bar title with a "Step x of 3" subtitle, so the wizard's
/// position is always visible.
private struct StepTitle: View {
    let title: String
    let step: Int

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.headline)
            Text("Step \(step) of 3")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}