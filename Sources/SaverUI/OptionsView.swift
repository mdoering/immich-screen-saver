import ImmichKit
import SaverCore
import SwiftUI

/// The Options form. `onClose` ends the sheet or closes the window, after a successful save or on cancel.
public struct OptionsView: View {
    @Bindable var model: OptionsModel
    let onClose: @MainActor () -> Void

    @State private var albumFilter = ""
    @State private var homeQuery = ""
    @State private var homeResults: [HomeLocation] = []
    @State private var homeSearched = false
    @State private var isSearchingHome = false
    @State private var homeLatitude = ""
    @State private var homeLongitude = ""
    @State private var coordinateError: String?

    public init(model: OptionsModel, onClose: @escaping @MainActor () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                serverSection
                photosSection
                displaySection
                cacheSection
            }
            .formStyle(.grouped)
            Divider()
            buttonBar
        }
        .frame(width: 520, height: 640)
        .task {
            await model.refreshCacheUsage()
            // Loads the album names for an already configured server.
            if model.canTest { await model.testConnection() }
        }
    }

    // MARK: Server

    private var serverSection: some View {
        Section("Server") {
            TextField("Address", text: $model.serverURLText, prompt: Text("https://immich.example.com"))
                .textContentType(.URL)
                .autocorrectionDisabled()
            TextField("Fallback address", text: $model.fallbackURLText, prompt: Text("Optional, for example a local address"))
                .autocorrectionDisabled()
            SecureField("API key", text: $model.apiKey)
            HStack {
                Button("Test Connection") { Task { await model.testConnection() } }
                    .disabled(!model.canTest || model.isTesting)
                if model.isTesting { ProgressView().controlSize(.small) }
                connectionStatus
            }
        }
    }

    @ViewBuilder private var connectionStatus: some View {
        switch model.connectionResult {
        case .ok(let version, let count, let note)?:
            VStack(alignment: .leading, spacing: 2) {
                if let count {
                    Label("Connected to Immich \(version.description) · ^[\(count) album](inflect: true)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Connected to Immich \(version.description)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                if let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        case .failed(let message)?:
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case nil:
            EmptyView()
        }
    }

    // MARK: Photos

    private var photosSection: some View {
        Section("Photos") {
            Picker("Show", selection: $model.useAlbums) {
                Text("Whole library").tag(false)
                Text("Selected albums").tag(true)
            }
            .pickerStyle(.radioGroup)
            if model.useAlbums { albumList }
            Toggle("Favorites only", isOn: $model.settings.favoritesOnly)
        }
    }

    private var filteredAlbums: [Album] {
        let filter = albumFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty else { return model.albums }
        return model.albums.filter { $0.albumName.localizedCaseInsensitiveContains(filter) }
    }

    @ViewBuilder private var albumList: some View {
        if model.albums.isEmpty {
            Text("Test the connection to load your albums.")
                .foregroundStyle(.secondary)
        } else {
            TextField("Search albums", text: $albumFilter)
            List(filteredAlbums) { album in
                Toggle(
                    isOn: Binding(
                        get: { model.isSelected(albumID: album.id) },
                        set: { model.setSelected(albumID: album.id, $0) })
                ) {
                    HStack {
                        Text(album.albumName)
                        if album.shared {
                            Text("Shared")
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .background(.quaternary, in: Capsule())
                        }
                        Spacer()
                        Text("\(album.assetCount)").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(height: 150)
            Text("\(model.selectedAlbumCount) selected")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Display

    private var displaySection: some View {
        Section("Display") {
            Stepper(
                "Seconds per photo: \(Int(model.settings.secondsPerPhoto))",
                value: $model.settings.secondsPerPhoto, in: SaverSettings.secondsPerPhotoRange, step: 5)
            Toggle("Show info line", isOn: $model.settings.showInfoLine)
            Toggle("Show mini map", isOn: $model.settings.showMiniMap)
                .disabled(!model.settings.showInfoLine)
            homeLocation
        }
    }

    @ViewBuilder private var homeLocation: some View {
        if let home = model.settings.home {
            LabeledContent("Home location") {
                HStack {
                    Text(home.label)
                    Button("Clear") { model.settings.home = nil }
                }
            }
        } else {
            TextField("Home location", text: $homeQuery, prompt: Text("Search for a place"))
                .onSubmit { searchHome() }
            if isSearchingHome { ProgressView().controlSize(.small) }
            ForEach(Array(homeResults.enumerated()), id: \.offset) { _, place in
                Button(place.label) {
                    model.settings.home = place
                    homeResults = []
                    homeQuery = ""
                    homeSearched = false
                }
                .buttonStyle(.link)
            }
            if homeSearched, homeResults.isEmpty, !isSearchingHome {
                Text("No places found.").foregroundStyle(.secondary)
            }
            LabeledContent("Or enter coordinates") {
                HStack {
                    TextField("Latitude", text: $homeLatitude, prompt: Text("Latitude"))
                        .labelsHidden()
                    TextField("Longitude", text: $homeLongitude, prompt: Text("Longitude"))
                        .labelsHidden()
                    Button("Set") {
                        coordinateError = model.setHomeCoordinates(latitude: homeLatitude, longitude: homeLongitude)
                        if coordinateError == nil {
                            homeLatitude = ""
                            homeLongitude = ""
                        }
                    }
                    .disabled(homeLatitude.isEmpty || homeLongitude.isEmpty)
                }
            }
            if let coordinateError {
                Text(coordinateError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func searchHome() {
        isSearchingHome = true
        Task {
            homeResults = await model.searchHome(homeQuery)
            homeSearched = true
            isSearchingHome = false
        }
    }

    // MARK: Cache

    private var cacheSection: some View {
        Section("Cache") {
            Picker("Limit", selection: $model.settings.cacheLimitBytes) {
                ForEach(model.cacheLimitOptions, id: \.self) { bytes in
                    Text(OptionsModel.sizeText(bytes)).tag(bytes)
                }
            }
            LabeledContent("Used", value: model.cacheUsageText)
            HStack {
                Button("Clear Cache") { Task { await model.clearCache() } }
                    .disabled(model.isClearingCache)
                if model.isClearingCache { ProgressView().controlSize(.small) }
            }
            if let error = model.cacheError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
        }
    }

    // MARK: Buttons

    private var buttonBar: some View {
        HStack {
            if let error = model.validationError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
            Spacer()
            Button("Cancel") { onClose() }
                .keyboardShortcut(.cancelAction)
            Button("Save") {
                if model.save() { onClose() }
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding()
    }
}
