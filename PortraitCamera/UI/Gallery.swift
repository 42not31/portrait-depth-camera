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

// Keep one temporary review shortcut across mode switches. Photos owns the original.
@MainActor
enum RecentTake {
    private(set) static var url: URL?
    static func replace(with next: URL) {
        let old = url
        url = next
        if let old, old != next {
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: old) }
        }
    }
}

@MainActor
final class GalleryPicks: ObservableObject {
    static let shared = GalleryPicks()
    private static let key = "campro.gallery.picks"
    @Published private(set) var ids = Set(UserDefaults.standard.stringArray(forKey: "campro.gallery.picks") ?? [])
    func toggle(_ id: String) {
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        UserDefaults.standard.set(Array(ids), forKey: Self.key)
        CamTouch.play(.tap)
    }
}

struct GalleryItem: Identifiable, Hashable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    let asset: PHAsset?
    let local: URL?
    var id: String { asset?.localIdentifier ?? local?.absoluteString ?? "" }
    var movie: Bool { asset?.mediaType == .video || local != nil }
    var live: Bool { asset?.mediaSubtypes.contains(.photoLive) == true }
    var title: String { local != nil ? "Last take" : (movie ? "Video" : (live ? "Live Photo" : "Photo")) }
}

private enum GallerySource: String, CaseIterable {
    case camera = "CamPro", recent = "Recents", picks = "Picks"
}

private enum GalleryFilter: String, CaseIterable {
    case all = "All", photos = "Photos", video = "Video"
}

private struct GalleryQuery: Equatable {
    var source: GallerySource
    var filter = GalleryFilter.all
    var limit = 90
    var revision = 0

    func fetch(picks: Set<String>) -> [PHAsset] {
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
        if source != .recent {
            let ids = source == .picks ? Array(picks) : ShotIndex.saved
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
    @State private var query = GalleryQuery(source: ShotIndex.saved.isEmpty ? .recent : .camera)
    @State private var selection: GalleryItem?
    @ObservedObject private var picks = GalleryPicks.shared
    @AppStorage("galleryCompact") private var compact = false
    @State private var cover: UIImage?
    private var take: URL? {
        guard let url = lastClip ?? RecentTake.url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
    @State private var assets: [PHAsset] = []
    @State private var busy = false
    @State private var more = false

    private var allowed: Bool { authorization == .limited || authorization == .authorized }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let url = take, query.filter != .photos, query.source != .picks {
                    Button { selection = GalleryItem(asset: nil, local: url) } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Color(white: 0.14)
                                if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                                Image(systemName: "play.fill").font(.headline).shadow(radius: 4)
                            }.frame(width: 72, height: 52).clipShape(RoundedRectangle(cornerRadius: 13))
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Last take").font(.headline)
                                Text("Review or edit video").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).padding(.trailing, 8)
                        }.padding(7).background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 20))
                    }.buttonStyle(CameraPressStyle()).padding(.horizontal, 12).padding(.vertical, 6)
                    .task(id: url) {
                        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                        generator.appliesPreferredTrackTransform = true
                        generator.maximumSize = CGSize(width: 240, height: 240)
                        if let frame = try? await generator.image(at: .zero), !Task.isCancelled {
                            cover = UIImage(cgImage: frame.image)
                        }
                    }
                }
                if allowed { library } else { access }
            }
            .background(Color.black)
            .navigationDestination(item: $selection) { item in
                StudioEditor(item: item).id(item.id)
            }
            .navigationTitle("Gallery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if allowed {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Picker("Source", selection: $query.source) {
                                ForEach(GallerySource.allCases, id: \.self) { source in
                                    Text(source.rawValue).tag(source)
                                }
                            }
                            Toggle("Compact grid", isOn: $compact)
                            Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                            if authorization == .limited {
                                Button("Manage access", systemImage: "hand.raised") { manage() }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(query.source.rawValue).font(.subheadline)
                                Image(systemName: "chevron.down").font(.caption2)
                            }
                        }.accessibilityLabel("Choose album")
                    }
                }
            }
        }
        .onChange(of: scene) { _, phase in if phase == .active { refresh() } }
        .onChange(of: selection) { _, item in if item != nil { CamTouch.play(.tap) } }
        .cameraTick(query.source)
        .cameraTick(compact)
        .onChange(of: picks.ids) { _, _ in if query.source == .picks { refresh() } }
        .onChange(of: query.source) { _, _ in query.limit = 90 }
        .onChange(of: query.filter) { _, _ in query.limit = 90 }
        .onReceive(NotificationCenter.default.publisher(for: .camProSavedShot)) { _ in refresh() }
        .task(id: query) {
            guard allowed else { assets = []; busy = false; return }
            let snapshot = query
            let picked = picks.ids
            busy = true
            let result = await Task.detached(priority: .userInitiated) { snapshot.fetch(picks: picked) }.value
            guard !Task.isCancelled, snapshot == query else { return }
            more = result.count > snapshot.limit
            assets = Array(result.prefix(snapshot.limit))
            busy = false
        }
        .preferredColorScheme(.dark).tint(.white)
    }

    private var library: some View {
        VStack(spacing: 8) {
            CameraRail(options: GalleryFilter.allCases, selected: $query.filter)
                .frame(maxWidth: 440).padding(.horizontal, 12).padding(.top, 4)
            if assets.isEmpty {
                if busy { Spacer(); ProgressView(); Spacer() }
                else {
                    ContentUnavailableView {
                        Label("No shots here", systemImage: "photo.on.rectangle")
                    } description: {
                        Text(query.source == .picks ? "Press and hold a shot to add it to Picks." : query.source == .camera ? "New CamPro shots appear here. Find older captures in Recents." :
                             "Try a different filter or check which photos you’ve shared.")
                    } actions: {
                        if query.source != .recent { Button("Browse Recents") { query.source = .recent; query.filter = .all } }
                        if authorization == .limited { Button("Manage access") { manage() } }
                    }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 78 : 109), spacing: 4)], spacing: 4) {
                        ForEach(assets, id: \.localIdentifier) { asset in
                            let selected = picks.ids.contains(asset.localIdentifier)
                            Button { selection = GalleryItem(asset: asset, local: nil) } label: {
                                GalleryThumbnail(asset: asset)
                                    .overlay(alignment: .topLeading) {
                                        if selected { Image(systemName: "heart.fill").font(.caption).shadow(radius: 2).padding(6) }
                                    }.clipShape(RoundedRectangle(cornerRadius: compact ? 7 : 11, style: .continuous))
                            }.buttonStyle(CameraPressStyle())
                            .contextMenu {
                                Button(selected ? "Remove from Picks" : "Add to Picks",
                                       systemImage: selected ? "heart.slash" : "heart") { picks.toggle(asset.localIdentifier) }
                            }
                        }
                    }
                    if more {
                        Button("Show more") { query.limit += 90 }
                            .disabled(busy).frame(minHeight: 48)
                    }
                    if authorization == .limited { Button("Manage shared photos") { manage() }.frame(minHeight: 44) }
                }.padding(.horizontal, 6)
                    .refreshable { refresh() }
                    .id("\(query.source.rawValue)-\(query.filter.rawValue)")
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
                    let seconds = asset.duration.isFinite ? Int(asset.duration.rounded()) : 0
                    Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                        .font(.caption.bold().monospacedDigit()).shadow(radius: 3).padding(6)
                } else if asset.mediaSubtypes.contains(.photoLive) {
                    Image(systemName: "livephoto").shadow(radius: 3).padding(6)
                }
            }
            .accessibilityLabel(asset.mediaType == .video ? "Video, \(asset.duration.isFinite ? Int(asset.duration) : 0) seconds" : "Photo")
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
