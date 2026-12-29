import SwiftUI
import Photos
import PhotosUI
import AVFoundation

// Store bookmarks only. PhotoKit owns the media and enforces limited access.
enum ShotIndex {
    private static let key = "campro.gallery.identifiers.1"
    static var saved: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func add(_ id: String) {
        DispatchQueue.main.async {
            var ids = saved
            ids.removeAll { $0 == id }
            ids.insert(id, at: 0)
            UserDefaults.standard.set(Array(ids.prefix(3000)), forKey: key)
            NotificationCenter.default.post(name: .camProSavedShot, object: nil)
        }
    }
}

private extension Notification.Name {
    static let camProSavedShot = Notification.Name("CamProSavedShot")
}

struct GalleryItem: Identifiable {
    let asset: PHAsset?
    let local: URL?
    var id: String { asset?.localIdentifier ?? local?.absoluteString ?? "" }
    var movie: Bool { asset?.mediaType == .video || local != nil }
    var live: Bool { asset?.mediaSubtypes.contains(.photoLive) == true }
    var title: String { local != nil ? "Last take" : (movie ? "Video" : (live ? "Live Photo" : "Photo")) }
}

private enum GalleryFilter: String, CaseIterable {
    case all = "All", photos = "Photos", video = "Video"
}

private struct GalleryQuery: Equatable {
    var owned: Bool
    var filter = GalleryFilter.all
    var limit = 90
    var revision = 0

    func fetch() -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit + 1
        switch filter {
        case .photos: options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        case .video: options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        case .all:
            options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        }
        let results: PHFetchResult<PHAsset>
        if owned {
            let ids = ShotIndex.saved
            guard !ids.isEmpty else { return [] }
            results = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        } else {
            results = PHAsset.fetchAssets(with: options)
        }
        let count = min(limit + 1, results.count)
        return results.objects(at: IndexSet(integersIn: 0..<count))
    }
}

struct CamProGallery: View {
    var lastClip: URL? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var query = GalleryQuery(owned: !ShotIndex.saved.isEmpty)
    @State private var assets: [PHAsset] = []
    @State private var busy = false
    @State private var more = false

    private var allowed: Bool { authorization == .limited || authorization == .authorized }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let lastClip {
                    NavigationLink {
                        StudioEditor(item: GalleryItem(asset: nil, local: lastClip))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "play.circle.fill").font(.title)
                            Text("Review last take").font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }.padding(.horizontal, 18).frame(minHeight: 54)
                    }.buttonStyle(.plain)
                }
                if allowed { library } else { access }
            }
            .background(Color.black)
            .navigationTitle("Gallery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if allowed {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Picker("Source", selection: $query.owned) {
                                Text("CamPro").tag(true)
                                Text("Recents").tag(false)
                            }
                            Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                            if authorization == .limited {
                                Button("Manage access", systemImage: "hand.raised") { manage() }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(query.owned ? "CamPro" : "Recents").font(.subheadline)
                                Image(systemName: "chevron.down").font(.caption2)
                            }
                        }.accessibilityLabel("Choose album")
                    }
                }
            }
        }
        .onChange(of: scene) { _, phase in if phase == .active { refresh() } }
        .onChange(of: query.owned) { _, _ in query.limit = 90 }
        .onChange(of: query.filter) { _, _ in query.limit = 90 }
        .onReceive(NotificationCenter.default.publisher(for: .camProSavedShot)) { _ in refresh() }
        .task(id: query) {
            guard allowed else { assets = []; busy = false; return }
            let snapshot = query
            busy = true
            let result = await Task.detached(priority: .userInitiated) { snapshot.fetch() }.value
            guard !Task.isCancelled, snapshot == query else { return }
            more = result.count > snapshot.limit
            assets = Array(result.prefix(snapshot.limit))
            busy = false
        }
        .preferredColorScheme(.dark).tint(.white)
    }

    private var library: some View {
        VStack(spacing: 8) {
            Picker("Show", selection: $query.filter) {
                ForEach(GalleryFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).padding(.horizontal).padding(.top, 4)
            if assets.isEmpty {
                if busy { Spacer(); ProgressView(); Spacer() }
                else {
                    ContentUnavailableView {
                        Label("No shots here", systemImage: "photo.on.rectangle")
                    } description: {
                        Text(query.owned ? "New CamPro shots appear here. Find older captures in Recents." :
                             "Try a different filter or check which photos you’ve shared.")
                    } actions: {
                        if query.owned { Button("Browse Recents") { query.owned = false; query.filter = .all } }
                        if authorization == .limited { Button("Manage access") { manage() } }
                    }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 106), spacing: 2)], spacing: 2) {
                        ForEach(assets, id: \.localIdentifier) { asset in
                            NavigationLink {
                                StudioEditor(item: GalleryItem(asset: asset, local: nil))
                            } label: { GalleryThumbnail(asset: asset) }
                            .buttonStyle(.plain)
                        }
                    }
                    if more {
                        Button("Show more") { query.limit += 90 }
                            .disabled(busy).frame(minHeight: 48)
                    }
                    if authorization == .limited { Button("Manage shared photos") { manage() }.frame(minHeight: 44) }
                }.id("\(query.owned)-\(query.filter.rawValue)")
            }
        }
    }

    private var access: some View {
        ContentUnavailableView {
            Label("Your gallery", systemImage: "photo.stack")
        } description: {
            Text("Choose photos and videos to view and edit here. Originals stay in Photos. You can keep shooting without giving the gallery access.")
        } actions: {
            if authorization == .notDetermined {
                Button("Choose access") {
                    PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
                        DispatchQueue.main.async { refresh() }
                    }
                }.buttonStyle(.bordered)
            } else { Button("Open Settings") { manage() }.buttonStyle(.bordered) }
        }
    }

    private func refresh() {
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        query.revision += 1
    }

    private func manage() {
        if authorization == .limited,
           let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
              .first(where: { $0.activationState == .foregroundActive }),
           var host = windowScene.windows.first(where: \.isKeyWindow)?.rootViewController {
            while let next = host.presentedViewController { host = next }
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: host) { _ in
                DispatchQueue.main.async { refresh() }
            }
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

private struct GalleryThumbnail: View {
    let asset: PHAsset
    @State private var bitmap: UIImage?
    @State private var request: PHImageRequestID?
    @State private var token = UUID()
    @State private var remote = false

    var body: some View {
        Color(white: 0.085).aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    if let bitmap {
                        Image(uiImage: bitmap).resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                    } else {
                        Image(systemName: remote ? "icloud" : "photo").foregroundStyle(.secondary)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    let seconds = Int(asset.duration.rounded())
                    Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                        .font(.caption.bold().monospacedDigit()).shadow(radius: 3).padding(6)
                } else if asset.mediaSubtypes.contains(.photoLive) {
                    Image(systemName: "livephoto").shadow(radius: 3).padding(6)
                }
            }
            .accessibilityLabel(asset.mediaType == .video ? "Video, \(Int(asset.duration)) seconds" : "Photo")
            .accessibilityValue(asset.creationDate?.formatted() ?? "")
            .onAppear {
                let id = UUID()
                token = id
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = false
                request = PHImageManager.default().requestImage(for: asset,
                    targetSize: CGSize(width: 360, height: 360), contentMode: .aspectFill, options: options) { image, info in
                    DispatchQueue.main.async {
                        guard token == id else { return }
                        if let image { bitmap = image }
                        remote = info?[PHImageResultIsInCloudKey] as? Bool == true
                    }
                }
            }
            .onDisappear {
                token = UUID()
                if let request { PHImageManager.default().cancelImageRequest(request) }
                request = nil
                bitmap = nil
            }
    }
}
