import AVKit
import MapKit
import Observation
import Photos
import SwiftUI
import UIKit
struct PhotoMapItem: Identifiable, Sendable, Equatable, Codable {
    let id: String
    let date: Date?
    let lat: Double
    let lng: Double
    let isVideo: Bool
    let duration: TimeInterval
    let modifiedAt: Date?
    var isFavorite: Bool? = nil
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0

    var galleryAspectRatio: CGFloat {
        guard pixelWidth > 0, pixelHeight > 0 else { return 1 }
        return CGFloat(pixelWidth) / CGFloat(pixelHeight)
    }

    var durationLabel: String? {
        guard isVideo, duration.isFinite, duration >= 0, duration < Double(Int.max) else { return nil }
        let seconds = Int(duration)
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }
}
extension PhotoMapItem {
    private enum CodingKeys: String, CodingKey {
        case id, date, lat, lng, isVideo, duration, modifiedAt, isFavorite, pixelWidth, pixelHeight
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        date = try values.decodeIfPresent(Date.self, forKey: .date)
        lat = try values.decode(Double.self, forKey: .lat)
        lng = try values.decode(Double.self, forKey: .lng)
        isVideo = try values.decode(Bool.self, forKey: .isVideo)
        duration = try values.decode(TimeInterval.self, forKey: .duration)
        modifiedAt = try values.decodeIfPresent(Date.self, forKey: .modifiedAt)
        isFavorite = try values.decodeIfPresent(Bool.self, forKey: .isFavorite)
        pixelWidth = try values.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 0
        pixelHeight = try values.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 0
    }
}

@MainActor
@Observable
final class PhotoLibraryMapModel {
    enum Phase: Equatable { case loading, denied, restricted, loaded }
    private(set) var phase: Phase = .loading
    private(set) var items: [PhotoMapItem] = []
    private(set) var refresh = 0
    private var authorization: PHAuthorizationStatus?
    let thumbnails = PhotoThumbnailCache()

    func requestAccessIfNeeded() {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            refresh += 1
        }
    }

    func load(requestAccess: Bool) async {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            guard requestAccess else { authorization = status; return }
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard !Task.isCancelled else { return }
        if authorization != status {
            items = []
            authorization = status
        }
        switch status {
        case .authorized, .limited: break
        case .denied, .notDetermined:
            phase = .denied
            return
        default:
            phase = .restricted
            return
        }
        let (changes, continuation) = AsyncStream.makeStream(of: PHChange.self)
        let observer = PhotoLibraryChangeObserver(continuation: continuation)
        let library = PHPhotoLibrary.shared()
        library.register(observer)
        defer {
            library.unregisterChangeObserver(observer)
            continuation.finish()
        }
        let index = PhotoLibraryIndex()
        let items = await index.load()
        guard !Task.isCancelled else { return }
        self.items = items
        phase = .loaded
        let preload = Task { await thumbnails.preload(items.prefix(24)) }
        defer { preload.cancel() }
        for await change in changes {
            let updated = await index.apply(change)
            guard !Task.isCancelled else { return }
            if let updated, updated != self.items { self.items = updated }
        }
    }

    func checkAuthorization() {
        guard let authorization,
              authorization != PHPhotoLibrary.authorizationStatus(for: .readWrite) else { return }
        items = []
        phase = .loading
        refresh += 1
    }
}

private actor PhotoLibraryIndex {
    private var result: PHFetchResult<PHAsset>?
    private var itemsByID: [String: PhotoMapItem] = [:]

    func load() -> [PhotoMapItem] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "(mediaType == %d OR mediaType == %d)",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.wantsIncrementalChangeDetails = true
        return rebuild(from: PHAsset.fetchAssets(with: options))
    }

    func apply(_ change: PHChange) -> [PhotoMapItem]? {
        guard let result, let details = change.changeDetails(for: result) else { return nil }
        guard details.hasIncrementalChanges else { return rebuild(from: details.fetchResultAfterChanges) }
        self.result = details.fetchResultAfterChanges
        var didChange = false
        for asset in details.removedObjects {
            if itemsByID.removeValue(forKey: asset.localIdentifier) != nil { didChange = true }
        }
        for asset in details.insertedObjects + details.changedObjects {
            let item = Self.item(for: asset)
            if itemsByID[asset.localIdentifier] != item {
                itemsByID[asset.localIdentifier] = item
                didChange = true
            }
        }
        return didChange ? sortedItems : nil
    }

    private func rebuild(from result: PHFetchResult<PHAsset>) -> [PhotoMapItem] {
        self.result = result
        itemsByID.removeAll(keepingCapacity: true)
        for index in 0..<result.count {
            guard !Task.isCancelled else { return [] }
            let asset = result.object(at: index)
            itemsByID[asset.localIdentifier] = Self.item(for: asset)
        }
        return sortedItems
    }

    private var sortedItems: [PhotoMapItem] {
        itemsByID.values.sorted {
            let left = $0.date ?? .distantPast
            let right = $1.date ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
    }

    private static func item(for asset: PHAsset) -> PhotoMapItem? {
        guard let location = asset.location?.coordinate, CLLocationCoordinate2DIsValid(location) else { return nil }
        let coordinate = photoMapCoordinate(lat: location.latitude, lng: location.longitude)
        return PhotoMapItem(
            id: asset.localIdentifier, date: asset.creationDate, lat: coordinate.lat, lng: coordinate.lng,
            isVideo: asset.mediaType == .video, duration: asset.duration, modifiedAt: asset.modificationDate,
            isFavorite: asset.isFavorite, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight)
    }
}

private final class PhotoLibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let continuation: AsyncStream<PHChange>.Continuation

    init(continuation: AsyncStream<PHChange>.Continuation) { self.continuation = continuation }

    func photoLibraryDidChange(_ changeInstance: PHChange) { continuation.yield(changeInstance) }
}

private func photoMapCoordinate(lat: Double, lng: Double) -> (lat: Double, lng: Double) {
    // Photos stores GPS in WGS-84; convert mainland-China coordinates to MapKit's GCJ-02 tiles.
    guard lng > 72.004, lng < 137.8347, lat > 0.8293, lat < 55.8271 else { return (lat, lng) }
    let a = 6_378_245.0
    let eccentricity = 0.006_693_421_622_965_943
    let x = lng - 105, y = lat - 35
    var dLat = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
    dLat += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
    dLat += (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
    dLat += (160 * sin(y / 12 * .pi) + 320 * sin(y * .pi / 30)) * 2 / 3
    var dLng = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
    dLng += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
    dLng += (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
    dLng += (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
    let radLat = lat / 180 * .pi
    let magic = 1 - eccentricity * sin(radLat) * sin(radLat)
    let sqrtMagic = sqrt(magic)
    dLat = dLat * 180 / ((a * (1 - eccentricity)) / (magic * sqrtMagic) * .pi)
    dLng = dLng * 180 / (a / sqrtMagic * cos(radLat) * .pi)
    return (lat + dLat, lng + dLng)
}

struct PhotoLibraryMapScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    let model: PhotoLibraryMapModel
    let wishes: [PlacePin]
    let wishFocus: MapFocus?
    let onSelectWish: (PlacePin) -> Void
    @State private var review = PhotoReviewStore()
    @State private var selectedItems: PhotoGallerySelection?
    @State private var showsReviewManager = false

    private var visibleItems: [PhotoMapItem] { model.items.filter { !review.isExcluded($0) && !review.deletedIDs.contains($0.id) } }

    var body: some View {
        PhotoLibraryMapView(items: visibleItems, wishes: wishes, wishFocus: wishFocus,
                            onSelectWish: onSelectWish) { items in
            selectedItems = PhotoGallerySelection(items: items)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .overlay {
            switch model.phase {
            case .denied where wishes.isEmpty, .restricted where wishes.isEmpty:
                permissionState
                    .padding(16)
                    .frame(maxWidth: 380)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                    .padding(.horizontal, 20)
            case .loaded where model.items.isEmpty && wishes.isEmpty:
                emptyMap
                    .padding(.horizontal, 20)
                    .allowsHitTesting(false)
            case .loading, .loaded, .denied, .restricted:
                EmptyView()
            }
        }
        .overlay(alignment: .bottomLeading) {
            Group {
                if model.phase == .loading {
                    HStack(spacing: 9) {
                        ProgressView()
                            .tint(BrandTheme.pine)
                            .accessibilityHidden(true)
                        Text("正在查找带位置的照片和视频…")
                    }
                    .accessibilityElement(children: .combine)
                } else if model.phase == .loaded, !model.items.isEmpty {
                    Label("\(visibleItems.count) 张照片和视频", systemImage: "location.fill")
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(BrandTheme.ink)
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .background {
                if model.phase == .loading || (model.phase == .loaded && !model.items.isEmpty) {
                    Capsule().fill(.regularMaterial)
                }
            }
            .padding(16)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            Button { showsReviewManager = true } label: {
                Label("整理 \(review.pending.count)", systemImage: "tray.full")
                    .font(.caption.weight(.semibold))
                    .padding(12)
                    .background(.regularMaterial, in: Capsule())
            }
            .tint(BrandTheme.pine)
            .padding(16)
            .accessibilityLabel("待删除与已剔除照片管理")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.checkAuthorization() }
        }
        .onChange(of: model.items) { _, items in review.reconcile(items) }
        .sheet(item: $selectedItems) { selection in
            PhotoGallerySheet(items: model.items.filter { selection.itemIDs.contains($0.id) },
                              review: review, thumbnailCache: model.thumbnails)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .task { await model.thumbnails.preload(selection.items.prefix(12)) }
        }
        .sheet(isPresented: $showsReviewManager) { PhotoReviewManager(store: review) }
        .alert("整理记录", isPresented: Binding(get: { review.storageError != nil }, set: { if !$0 { review.storageError = nil } })) {
            Button("知道了", role: .cancel) { review.storageError = nil }
        } message: { Text(review.storageError ?? "") }
    }

    private var emptyMap: some View {
        VStack(spacing: 12) {
            Image(systemName: "map")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(BrandTheme.pine)
            Text("还没有带位置的照片")
                .font(.system(.headline, design: .serif))
                .foregroundStyle(BrandTheme.ink)
            Text("照片和视频需要包含 GPS 位置信息，才会显示在地图上。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(22)
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder private var permissionState: some View {
        switch model.phase {
        case .denied:
            ContentUnavailableView {
                Label("需要相册访问权限", systemImage: "photo.badge.exclamationmark")
            } description: {
                Text("允许访问照片后，才能在地图上显示其中的拍摄位置。")
            } actions: {
                Button("打开系统设置") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    openURL(url)
                }
                .buttonStyle(.borderedProminent)
                .tint(BrandTheme.pine)
            }
        case .restricted:
            ContentUnavailableView("无法访问相册", systemImage: "photo.badge.exclamationmark",
                                   description: Text("相册访问受到系统限制。"))
        case .loading, .loaded:
            EmptyView()
        }
    }
}

private struct PhotoGallerySelection: Identifiable {
    let id = UUID()
    let items: [PhotoMapItem]
    let itemIDs: Set<String>

    init(items: [PhotoMapItem]) { self.items = items; itemIDs = Set(items.map(\.id)) }
}

private struct PhotoLibraryMapView: UIViewRepresentable {
    let items: [PhotoMapItem]
    let wishes: [PlacePin]
    let wishFocus: MapFocus?
    let onSelectWish: (PlacePin) -> Void
    let onSelect: ([PhotoMapItem]) -> Void

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = true
        map.register(PhotoMapAnnotationView.self,
                     forAnnotationViewWithReuseIdentifier: PhotoMapAnnotationView.reuseIdentifier)
        map.setRegion(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 35.5, longitude: 104),
            span: MKCoordinateSpan(latitudeDelta: 38, longitudeDelta: 66)), animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onSelect = onSelect
        let coordinator = context.coordinator
        coordinator.onSelectWish = onSelectWish
        if coordinator.wishes != wishes {
            coordinator.wishes = wishes
            map.removeAnnotations(map.annotations.compactMap { $0 as? WishMapAnnotation })
            map.addAnnotations(wishes.map(WishMapAnnotation.init))
        }
        if let wishFocus, coordinator.lastWishFocusID != wishFocus.id {
            coordinator.lastWishFocusID = wishFocus.id
            coordinator.didFit = true
            let coordinate = CLLocationCoordinate2D(latitude: wishFocus.place.lat, longitude: wishFocus.place.lng)
            map.setRegion(MKCoordinateRegion(center: coordinate, latitudinalMeters: 12_000,
                                             longitudinalMeters: 12_000), animated: true)
        }
        guard coordinator.items != items else { return }
        coordinator.items = items
        if !coordinator.didFit, !items.isEmpty {
            coordinator.didFit = true
            DispatchQueue.main.async {
                guard coordinator.items == items else { return }
                if coordinator.lastWishFocusID == nil { fit(map: map, items: items) }
                coordinator.updateClusters(on: map)
            }
        } else {
            coordinator.updateClusters(on: map)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        map.delegate = nil
        coordinator.cancelClusterUpdate()
    }

    private func fit(map: MKMapView, items: [PhotoMapItem]) {
        let latitudes = items.map(\.lat), longitudes = items.map(\.lng)
        let latRange = (latitudes.max() ?? 0) - (latitudes.min() ?? 0)
        let lngRange = (longitudes.max() ?? 0) - (longitudes.min() ?? 0)
        if latRange < 0.01, lngRange < 0.01, let first = items.first {
            map.setRegion(MKCoordinateRegion(center: first.coordinate,
                                             span: MKCoordinateSpan(latitudeDelta: 0.8, longitudeDelta: 0.8)),
                          animated: false)
            return
        }
        var rect = MKMapRect.null
        for item in items {
            let point = MKMapPoint(item.coordinate)
            rect = rect.union(MKMapRect(x: point.x - 0.5, y: point.y - 0.5, width: 1, height: 1))
        }
        map.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 112, left: 40, bottom: 80, right: 40),
                              animated: false)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onSelect: ([PhotoMapItem]) -> Void
        var onSelectWish: ((PlacePin) -> Void)?
        var wishes: [PlacePin] = []
        var lastWishFocusID: UUID?
        var didFit = false
        var items: [PhotoMapItem] = [] {
            didSet {
                mapPoints = items.map { MKMapPoint($0.coordinate) }
            }
        }
        private var mapPoints: [MKMapPoint] = []
        private var annotations: [String: PhotoMapAnnotation] = [:]
        private let imageManager = PHCachingImageManager()
        private let thumbnailCache: NSCache<NSString, UIImage> = {
            let cache = NSCache<NSString, UIImage>()
            cache.totalCostLimit = 16 * 1024 * 1024
            return cache
        }()
        private var clusterUpdate: Task<Void, Never>?
        private var isCameraMoving = false

        init(onSelect: @escaping ([PhotoMapItem]) -> Void) { self.onSelect = onSelect }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            isCameraMoving = true
            cancelClusterUpdate()
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            isCameraMoving = false
            updateClusters(on: mapView)
        }

        func cancelClusterUpdate() {
            clusterUpdate?.cancel()
        }

        func updateClusters(on map: MKMapView) {
            guard !map.bounds.isEmpty else { return }
            cancelClusterUpdate()
            if items.isEmpty {
                apply([], to: map)
                return
            }
            guard !isCameraMoving else { return }
            let radius: CGFloat = 58
            let visibleArea = map.bounds.insetBy(dx: -radius, dy: -radius)
            let rect = map.visibleMapRect
            let paddedRect = rect.insetBy(
                dx: -rect.width * Double(radius / map.bounds.width),
                dy: -rect.height * Double(radius / map.bounds.height))
            let canFilterByMapRect = map.camera.pitch == 0 && map.camera.heading == 0
            let worldWidth = MKMapRect.world.width
            let visibleItems = zip(items, mapPoints).compactMap { item, mapPoint -> ProjectedItem? in
                if canFilterByMapRect {
                    // Select the world copy nearest the camera when the viewport crosses the date line.
                    let offset = ((rect.midX - mapPoint.x) / worldWidth).rounded() * worldWidth
                    let wrapped = MKMapPoint(x: mapPoint.x + offset, y: mapPoint.y)
                    guard paddedRect.contains(wrapped) else { return nil }
                }
                let point = map.convert(item.coordinate, toPointTo: map)
                guard visibleArea.contains(point) else { return nil }
                return ProjectedItem(item: item, point: point)
            }
            clusterUpdate = Task { [weak self, weak map] in
                let worker = Task.detached(priority: .userInitiated) {
                    Self.group(visibleItems, radius: radius)
                }
                let groups = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, let map else { return }
                self?.apply(groups, to: map)
            }
        }

        private nonisolated static func group(_ visibleItems: [ProjectedItem], radius: CGFloat) -> [Cluster] {
            var groups: [Cluster] = []
            var anchors: [Cell: Int] = [:]

            // Use screen distance so zooming out merges thumbnails that would overlap.
            // Each group stays anchored at the location of its first photo.
            for entry in visibleItems {
                guard !Task.isCancelled else { return [] }
                let point = entry.point
                let cell = Cell(x: Int(floor(point.x / radius)), y: Int(floor(point.y / radius)))
                var nearest: Int?
                var nearestDistance = radius
                for x in (cell.x - 1)...(cell.x + 1) {
                    for y in (cell.y - 1)...(cell.y + 1) {
                        guard let index = anchors[Cell(x: x, y: y)] else { continue }
                        let dx = point.x - groups[index].anchor.x
                        let dy = point.y - groups[index].anchor.y
                        let distance = max(abs(dx), abs(dy))
                        if distance < nearestDistance {
                            nearest = index
                            nearestDistance = distance
                        }
                    }
                }
                if let nearest {
                    groups[nearest].items.append(entry.item)
                } else {
                    groups.append(Cluster(anchor: point, items: [entry.item]))
                    anchors[cell] = groups.count - 1
                }
            }
            return groups
        }

        private func apply(_ groups: [Cluster], to map: MKMapView) {
            var next: [String: PhotoMapAnnotation] = [:]
            var additions: [PhotoMapAnnotation] = []
            for group in groups {
                guard let cover = group.items.first else { continue }
                if let existing = annotations[cover.id], existing.cover == cover {
                    next[cover.id] = existing
                    if existing.items != group.items {
                        existing.items = group.items
                        (map.view(for: existing) as? PhotoMapAnnotationView)?
                            .updateLabels(photo: cover, count: group.items.count)
                    }
                } else {
                    let annotation = PhotoMapAnnotation(cover: cover, items: group.items)
                    next[cover.id] = annotation
                    additions.append(annotation)
                }
            }
            let removals = annotations.values.filter { next[$0.cover.id] !== $0 }
            annotations = next
            map.removeAnnotations(removals)
            map.addAnnotations(additions)
        }

        private struct Cell: Hashable {
            let x: Int
            let y: Int
        }

        private struct ProjectedItem: Sendable {
            let item: PhotoMapItem
            let point: CGPoint
        }

        private struct Cluster: Sendable {
            let anchor: CGPoint
            var items: [PhotoMapItem]
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let wish = annotation as? WishMapAnnotation {
                let identifier = "wish-map-pin"
                let marker = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: wish, reuseIdentifier: identifier)
                marker.annotation = wish
                marker.markerTintColor = UIColor(BrandTheme.cinnabar)
                marker.glyphImage = UIImage(systemName: "heart.fill")
                marker.displayPriority = .required
                marker.titleVisibility = .adaptive
                marker.accessibilityLabel = "\(wish.place.name)，想去"
                return marker
            }
            guard let annotation = annotation as? PhotoMapAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(
                withIdentifier: PhotoMapAnnotationView.reuseIdentifier, for: annotation) as! PhotoMapAnnotationView
            view.configure(photo: annotation.cover, count: annotation.items.count,
                           scale: mapView.traitCollection.displayScale, manager: imageManager, cache: thumbnailCache)
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let wish = view.annotation as? WishMapAnnotation {
                onSelectWish?(wish.place)
                mapView.deselectAnnotation(wish, animated: false)
                return
            }
            guard let annotation = view.annotation as? PhotoMapAnnotation else { return }
            onSelect(annotation.items)
            mapView.deselectAnnotation(annotation, animated: false)
        }
    }
}

private final class WishMapAnnotation: NSObject, MKAnnotation {
    let place: PlacePin
    var title: String? { place.name }
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: place.lat, longitude: place.lng)
    }

    init(_ place: PlacePin) { self.place = place }
}

private final class PhotoMapAnnotation: NSObject, MKAnnotation {
    let cover: PhotoMapItem
    var items: [PhotoMapItem]
    var coordinate: CLLocationCoordinate2D { cover.coordinate }

    init(cover: PhotoMapItem, items: [PhotoMapItem]) {
        self.cover = cover
        self.items = items
    }
}

private final class PhotoMapAnnotationView: MKAnnotationView {
    static let reuseIdentifier = "photo-map-annotation"
    private let glassFrame = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let frameEdge = CAGradientLayer()
    private let edgeMask = CAShapeLayer()
    private let darkEdge = CAShapeLayer()
    private let frameFill = CAGradientLayer()
    private let fillMask = CAShapeLayer()
    private let thumbnail = UIImageView()
    private let countBadge = UILabel()
    private let durationBadge = UILabel()
    private let playBadge = UIImageView(image: UIImage(systemName: "play.fill"))
    private var thumbnailRequest: UUID?
    private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private var imageManager: PHCachingImageManager?

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 56, height: 56)
        centerOffset = CGPoint(x: 0, y: -8)
        collisionMode = .circle
        canShowCallout = false
        backgroundColor = .clear
        glassFrame.frame = bounds
        glassFrame.alpha = 0.42
        glassFrame.layer.cornerRadius = 28
        glassFrame.clipsToBounds = true
        addSubview(glassFrame)

        frameFill.frame = bounds
        frameFill.colors = [UIColor.white.withAlphaComponent(0.40).cgColor,
                            UIColor.white.withAlphaComponent(0.40).cgColor]
        frameFill.startPoint = CGPoint(x: 0, y: 0)
        frameFill.endPoint = CGPoint(x: 1, y: 1)
        let fillPath = UIBezierPath(ovalIn: bounds)
        fillPath.append(UIBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)))
        fillMask.path = fillPath.cgPath
        fillMask.fillRule = .evenOdd
        frameFill.mask = fillMask
        layer.addSublayer(frameFill)

        thumbnail.frame = bounds.insetBy(dx: 4, dy: 4)
        thumbnail.contentMode = .scaleAspectFill
        thumbnail.clipsToBounds = true
        thumbnail.layer.cornerRadius = 24
        thumbnail.backgroundColor = UIColor(BrandTheme.pine).withAlphaComponent(0.2)
        addSubview(thumbnail)
        frameEdge.frame = bounds
        frameEdge.colors = [UIColor.white.cgColor,
                            UIColor.white.withAlphaComponent(0.16).cgColor,
                            UIColor.white.cgColor]
        frameEdge.startPoint = CGPoint(x: 0, y: 0)
        frameEdge.endPoint = CGPoint(x: 0, y: 1)
        edgeMask.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75)).cgPath
        edgeMask.fillColor = UIColor.clear.cgColor
        edgeMask.strokeColor = UIColor.white.cgColor
        edgeMask.lineWidth = 1.25
        frameEdge.mask = edgeMask
        layer.addSublayer(frameEdge)
        darkEdge.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.25, dy: 0.25)).cgPath
        darkEdge.fillColor = UIColor.clear.cgColor
        darkEdge.strokeColor = UIColor.black.withAlphaComponent(0.22).cgColor
        darkEdge.lineWidth = 0.5
        layer.addSublayer(darkEdge)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.1
        layer.shadowRadius = 2
        layer.shadowOffset = CGSize(width: 0, height: 1)

        playBadge.frame = CGRect(x: 16, y: 16, width: 22, height: 22)
        playBadge.tintColor = .white
        playBadge.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        playBadge.layer.cornerRadius = 11
        playBadge.contentMode = .center
        playBadge.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        playBadge.isHidden = true
        thumbnail.addSubview(playBadge)

        countBadge.frame = CGRect(x: 34, y: 0, width: 22, height: 18)
        countBadge.font = .systemFont(ofSize: 10, weight: .bold)
        countBadge.textColor = .white
        countBadge.textAlignment = .center
        countBadge.backgroundColor = UIColor(BrandTheme.cinnabar)
        countBadge.layer.cornerRadius = 9
        countBadge.clipsToBounds = true
        addSubview(countBadge)

        durationBadge.frame = CGRect(x: 4, y: 32, width: 40, height: 15)
        durationBadge.font = .monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
        durationBadge.textColor = .white
        durationBadge.textAlignment = .right
        durationBadge.adjustsFontSizeToFitWidth = true
        durationBadge.layer.shadowColor = UIColor.black.cgColor
        durationBadge.layer.shadowOpacity = 1
        durationBadge.layer.shadowRadius = 2
        durationBadge.layer.shadowOffset = .zero
        thumbnail.addSubview(durationBadge)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        if requestID != PHInvalidImageRequestID { imageManager?.cancelImageRequest(requestID) }
        imageManager = nil
        requestID = PHInvalidImageRequestID
        thumbnailRequest = nil
        thumbnail.image = nil
        countBadge.isHidden = true
        durationBadge.isHidden = true
        playBadge.isHidden = true
    }

    func updateLabels(photo: PhotoMapItem, count: Int) {
        countBadge.isHidden = count < 2
        countBadge.text = count > 99 ? "99+" : String(count)
        let badgeWidth = max(22, ceil(countBadge.intrinsicContentSize.width) + 8)
        countBadge.frame = CGRect(x: bounds.maxX - badgeWidth, y: 0, width: badgeWidth, height: 18)
        durationBadge.text = photo.durationLabel
        durationBadge.isHidden = photo.durationLabel == nil
        playBadge.isHidden = !photo.isVideo
        accessibilityLabel = count > 1
            ? "此位置有 \(count) 张照片和视频"
            : (photo.isVideo ? "视频" : "照片") + (photo.date.map { "，\($0.formatted(date: .abbreviated, time: .omitted))" } ?? "")
        accessibilityTraits = .button
    }

    func configure(photo: PhotoMapItem, count: Int, scale: CGFloat,
                   manager: PHCachingImageManager, cache: NSCache<NSString, UIImage>) {
        updateLabels(photo: photo, count: count)
        let pixels = ceil(bounds.width * max(2, scale))
        let key = "\(photo.id)/\(photo.modifiedAt?.timeIntervalSinceReferenceDate ?? 0)/\(pixels)" as NSString
        if let cached = cache.object(forKey: key) {
            thumbnail.image = cached
            return
        }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [photo.id], options: nil).firstObject else { return }
        let token = UUID()
        thumbnailRequest = token
        imageManager = manager
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        requestID = manager.requestImage(for: asset, targetSize: CGSize(width: pixels, height: pixels),
                                         contentMode: .aspectFill, options: options) { [weak self] image, info in
            guard let image else { return }
            let isPreview = info?[PHImageResultIsDegradedKey] as? Bool == true
            DispatchQueue.main.async {
                guard self?.thumbnailRequest == token else { return }
                if !isPreview {
                    self?.thumbnailRequest = nil
                    self?.requestID = PHInvalidImageRequestID
                    if let bitmap = image.cgImage {
                        cache.setObject(image, forKey: key, cost: bitmap.bytesPerRow * bitmap.height)
                    }
                }
                self?.thumbnail.image = image
            }
        }
    }
}

// Enabled by the -PhotoGalleryTrace launch argument in Debug builds.
@MainActor
private enum PhotoGalleryTrace {
    #if DEBUG
    private static let enabled = ProcessInfo.processInfo.arguments.contains("-PhotoGalleryTrace")
    private static let start = ProcessInfo.processInfo.systemUptime
    private static var windowEnd: TimeInterval = 0
    private static var lastSamples: [String: TimeInterval] = [:]
    private static var lines: [String] = []
    private static var flush: Task<Void, Never>?
    #endif

    static func record(_ event: String, _ details: @autoclosure () -> String = "",
                       sampled: Bool = false, duringZoom: Bool = false) {
        #if DEBUG
        guard enabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if event == "ready" || event == "pinch.start" || event == "zoom.request" { windowEnd = now + 2 }
        if duringZoom && now > windowEnd { return }
        if sampled {
            guard now - (lastSamples[event] ?? 0) >= 0.025 else { return }
            lastSamples[event] = now
        }
        lines.append(String(format: "%.3f", now - start) + " " + event + " " + details())
        if lines.count > 2000 { lines.removeFirst(lines.count - 2000) }
        guard flush == nil else { return }
        flush = Task {
            try? await Task.sleep(for: .milliseconds(650))
            let output = lines.joined(separator: "\n") + "\n"
            flush = nil
            let url = URL.cachesDirectory.appending(path: "photo-gallery-trace.log")
            Task.detached { try? output.write(to: url, atomically: true, encoding: .utf8) }
        }
        #endif
    }
}

struct PhotoGallerySheet: View {
    let items: [PhotoMapItem]
    let review: PhotoReviewStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("photoGalleryZoomPracticeStep") private var zoomPracticeStep = 0
    @AppStorage("photoGallerySwipePracticeStep") private var swipePracticeStep = 0
    @State private var zoomHintHandsApart = false
    @State private var zoomHintShowsHands = false
    @State private var preview: PhotoPreviewSelection?
    @State private var lastPreviewPhotoID: String?
    @State private var singlePhotoFileSizes: [String: Int64] = [:]
    @State private var unavailableSinglePhotoSizes = Set<String>()
    @State private var incomingSwipeBackdrop: PhotoMapItem?
    @State private var gridUndo: GridPhotoUndo?
    @State private var singleUndo: SinglePhotoUndo?
    @State private var rightSwipeHistory: [RightSwipeUndo] = []
    @State private var singleViewerIsBusy = false
    @State private var singlePhotoMotion: SinglePhotoMotion?
    @State private var singlePhotoOrigin: (id: String, top: CGFloat)?
    @State private var actions: PhotoActionSelection?
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var manager = false
    @State private var message: String?
    @State private var frames: [String: CGRect] = [:]
    @State private var compactionRevision = 0
    @State private var dragStart: Int?
    @State private var dragEnd: Int?
    @State private var baseline = Set<String>()
    @State private var dragAdds = true
    @State private var justLongPressedID: String?
    @State private var autoScrollDirection = 0
    @State private var scrollTarget: String?
    @State private var placeName: String?
    @State private var groups: [PhotoGalleryWeekGroup] = []
    @State private var dateRanges = PhotoGalleryDateRangeStore()
    @State private var editingGroup: PhotoGalleryWeekGroup?
    @State private var columnCount = 3
    @State private var displayedColumns: CGFloat = 3
    @State private var zoomStretch: CGFloat = 0
    @State private var zoomTask: Task<Void, Never>?
    @State private var grid = PhotoGalleryGeometry()
    @State private var contentTop: CGFloat = 0
    @State private var galleryToolbarHeight: CGFloat = 54
    @ScaledMetric(relativeTo: .subheadline) private var dateHeaderHeight: CGFloat = 46
    @State private var usesSquareGrid = false
    @State private var showsDisplayOptions = false
    let thumbnailCache: PhotoThumbnailCache
    @State private var videoIDs: Set<String> = []
    @State private var visibleVideoIDs: Set<String> = []
    @State private var thumbnailPrefetchIDs: [String] = []
    @State private var zoomFocus: ZoomFocus?
    @State private var zoomScroll = PhotoGalleryZoomScroll()
    @State private var gestureZoom: GestureZoom?
    @State private var suppressCellActionsUntil = ContinuousClock.now
    @State private var viewportSize: CGSize = .zero
    @GestureState
    private var pinch: MagnifyGesture.Value? = nil
    private var visible: [PhotoMapItem] {
        items.filter { !review.isExcluded($0) && !review.deletedIDs.contains($0.id) && !review.isPending($0.id) }
    }
    private var ordered: [PhotoMapItem] { groups.flatMap(\.items) }
    private var chosen: [PhotoMapItem] { ordered.filter { selection.contains($0.id) } }
    private var showsSinglePhoto: Bool { preview?.browsesBySwiping == true }
    private var undoIsAnimating: Bool { gridUndo != nil || singleUndo != nil }
    private var canUndoGallery: Bool {
        !undoIsAnimating && !singleViewerIsBusy && zoomTask == nil && gestureZoom == nil
            && !review.isDeleting && (review.canUndo || (showsSinglePhoto && !rightSwipeHistory.isEmpty))
    }
    private var showsZoomHint: Bool {
        zoomPracticeStep < 6 && !showsSwipePractice && !visible.isEmpty && !selecting && !showsDisplayOptions
            && scenePhase == .active && preview == nil && actions == nil && !manager && editingGroup == nil
    }
    private var showsSwipePractice: Bool {
        zoomPracticeStep < 2 && zoomTask == nil && swipePracticeStep == zoomPracticeStep && !visible.isEmpty
            && !selecting && scenePhase == .active && preview == nil && actions == nil && !manager
    }
    private var place: String {
        if let placeName { return placeName }
        guard let item = items.first else { return "所选拍摄地点" }
        return String(format: "拍摄地点 · %.4f, %.4f（地图坐标）", item.lat, item.lng)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { viewport in
                ScrollView {
                    galleryContent(width: viewport.size.width)
                }
                .contentMargins(.top, galleryToolbarHeight, for: .scrollContent)
                .contentMargins(.bottom, selecting ? 0 : 48, for: .scrollContent)
                .frame(width: viewport.size.width, height: viewport.size.height)
                .coordinateSpace(name: "photoGrid")
                .background {
                    GeometryReader { backdrop in
                        singlePhotoBackdrop(size: backdrop.size)
                    }
                    .ignoresSafeArea(.container, edges: .vertical)
                }
                .scrollDisabled(dragStart != nil || showsSinglePhoto || gridUndo != nil)
                .accessibilityHidden(showsSinglePhoto)
                .onChange(of: viewport.size, initial: true) { _, size in
                    let widthChanged = viewportSize.width != size.width
                    viewportSize = size
                    if widthChanged { rebuildGrid() }
                }
                .onChange(of: dateHeaderHeight) { rebuildGrid() }
                .onChange(of: usesSquareGrid) { rebuildGrid() }
                .onPreferenceChange(PhotoCellFrames.self) { newFrames in
                    frames = newFrames
                    PhotoGalleryTrace.record("layout.frames", traceFrames(newFrames), sampled: true, duringZoom: true)
                    if zoomFocus == nil { updateVisibleAssets(newFrames) }
                }
                .task(id: thumbnailPrefetchIDs) {
                    let byID = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
                    let nearby = thumbnailPrefetchIDs.compactMap { byID[$0] }
                    await thumbnailCache.preload(nearby[...], length: 1536)
                }
                .simultaneousGesture(DragGesture(minimumDistance: 16, coordinateSpace: .named("photoGrid"))
                    .onChanged { value in dragSelect(value, height: viewport.size.height) }
                    .onEnded { _ in dragStart = nil; dragEnd = nil; autoScrollDirection = 0; justLongPressedID = nil },
                    isEnabled: selecting)
                .simultaneousGesture(MagnifyGesture(minimumScaleDelta: 0.01)
                    .updating($pinch) { value, state, transaction in
                        guard dragStart == nil else { return }
                        transaction.animation = nil
                        state = value
                    }
                    .onChanged(updatePinch)
                    .onEnded { value in
                        guard gestureZoom != nil else { return }
                        updatePinch(value)
                        finishPinch(cancelled: false)
                    })
                .onChange(of: pinch == nil) { _, ended in
                    guard ended else { return }
                    suppressCellActionsUntil = .now + .milliseconds(300)
                    // SwiftUI resets GestureState for both completion and cancellation.
                    Task { @MainActor in
                        if pinch == nil, gestureZoom != nil { finishPinch(cancelled: true) }
                    }
                }
                .onChange(of: scrollTarget) { _, id in
                    if let id { scrollToPhoto(id, at: autoScrollDirection < 0 ? 0 : 1) }
                }
                .task(id: autoScrollDirection) {
                    guard autoScrollDirection != 0 else { return }
                    while !Task.isCancelled, let end = dragEnd, dragStart != nil {
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled, dragStart != nil else { return }
                        let next = min(max(end + autoScrollDirection * columnCount, 0), ordered.count - 1)
                        guard next != end, ordered.indices.contains(next) else { return }
                        dragEnd = next; updateRange(to: next); scrollTarget = ordered[next].id
                    }
                }
                .overlay { gridUndoLayer(size: viewport.size) }
                .overlay { singlePhotoLayer(size: viewport.size) }
                .task(id: gridUndo?.id) { await animateGridUndo() }
                .task(id: singleUndo?.id) { await animateSingleUndo() }
                .overlay(alignment: .bottom) {
                    if !selecting && !showsZoomHint && singleBackdropOpacity < 1 {
                        galleryBottomBackdrop.opacity(1 - singleBackdropOpacity)
                    }
                }
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        galleryHeader
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                galleryToolbarHeight = $0
                            }
                        pinnedMetadataRow
                    }
                    .frame(maxWidth: .infinity)
                    .background(alignment: .top) { galleryTopBackdrop }
                }
                .task(id: showsSinglePhoto ? singlePhotoHeaderItem?.id : nil) {
                    guard showsSinglePhoto, let item = singlePhotoHeaderItem,
                          singlePhotoFileSizes[item.id] == nil else { return }
                    let bytes = await PhotoAssetFileSize.bytes(for: item)
                    guard !Task.isCancelled else { return }
                    if let bytes { singlePhotoFileSizes[item.id] = bytes }
                    else { unavailableSinglePhotoSizes.insert(item.id) }
                }
            }
            .ignoresSafeArea(.container, edges: selecting ? [] : .bottom)
            .overlay {
                if showsZoomHint && zoomHintShowsHands && !reduceMotion {
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        let height = geometry.size.height
                        Text("👉")
                            .rotationEffect(.degrees(-40))
                            .position(x: zoomHintHandsApart ? width * 0.17 : width * 0.38,
                                      y: zoomHintHandsApart ? height * 0.78 : height * 0.60)
                        Text("👉")
                            .rotationEffect(.degrees(140))
                            .position(x: zoomHintHandsApart ? width * 0.83 : width * 0.62,
                                      y: zoomHintHandsApart ? height * 0.22 : height * 0.40)
                    }
                    .font(.system(size: 58))
                    .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
                    .opacity(singlePhotoMotion == nil ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .overlay {
                if showsZoomHint {
                    PhotoZoomPracticeTitle(
                        title: zoomPracticeStep < 3 ? "双指张开放大" : "双指捏合缩小",
                        handsApart: zoomHintHandsApart,
                        reduceMotion: reduceMotion)
                        .opacity(singlePhotoMotion == nil ? 1 : 0)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: showsSwipePractice) { _, showing in
                if showing, let scroll = zoomScroll.scrollView {
                    zoomScroll.move(to: -scroll.adjustedContentInset.top)
                }
            }
            .onChange(of: swipePracticeStep) { old, new in
                rebuildGrid()
                if new > old { compactionRevision += 1 }
            }
            .background(BrandTheme.rice)
            .overlay { if visible.isEmpty { ContentUnavailableView("这里没有可显示的照片", systemImage: "photo", description: Text("照片可能已删除或剔除，可在「整理」中恢复剔除项。")) } }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) {
                if selecting { selectionBar }
            }
            .overlay(alignment: .bottom) {
                if showsZoomHint && singlePhotoMotion == nil { zoomHintBar }
            }
            .task(id: showsZoomHint ? zoomPracticeStep : -1) {
                guard showsZoomHint else { return }
                await playZoomHint()
            }
            .fullScreenCover(item: Binding(get: {
                preview?.browsesBySwiping == false ? preview : nil
            }, set: { next in
                if next == nil { preview = nil }
            })) { start in
                LocalPhotoViewer(items: visible, start: start, place: place, review: review)
            }
            .sheet(item: $actions) { PhotoActionsScreen(selection: $0, store: review) }
            .sheet(isPresented: $manager) { PhotoReviewManager(store: review) }
            .sheet(item: $editingGroup) { group in
                PhotoGalleryDateRangeEditor(group: group, photos: visible, store: dateRanges)
            }
            .task {
                guard let first = items.first, let location = PhotoReviewLibrary.assets([first.id]).first?.location else { return }
                let coder = CLGeocoder()
                await withTaskCancellationHandler {
                    if let placemark = try? await coder.reverseGeocodeLocation(location).first {
                        guard !Task.isCancelled else { return }
                        let names = [placemark.locality, placemark.subLocality, placemark.name].compactMap { $0 }
                        let uniqueNames = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                        if !uniqueNames.isEmpty { placeName = uniqueNames.joined(separator: " · ") }
                    }
                } onCancel: { coder.cancelGeocode() }
            }
            .onChange(of: visible, initial: true) { old, items in
                groups = PhotoGalleryWeekGrouping.groups(from: items, customRanges: dateRanges.ranges)
                rebuildGrid()
                if items.count < old.count || (gridUndo != nil && items.count > old.count) {
                    compactionRevision += 1
                }
                videoIDs = Set(items.lazy.filter(\.isVideo).map(\.id))
                selection.formIntersection(items.map(\.id))
                dragStart = nil; autoScrollDirection = 0
            }
            .onChange(of: dateRanges.ranges) { _, ranges in
                groups = PhotoGalleryWeekGrouping.groups(from: visible, customRanges: ranges)
                rebuildGrid()
                dragStart = nil; autoScrollDirection = 0
            }
            .onAppear {
                if let error = dateRanges.storageError { message = error }
                if zoomPracticeStep < 6 {
                    let practiceColumns = [3, 2, 1, 1, 1, 2][zoomPracticeStep]
                    columnCount = practiceColumns
                    displayedColumns = CGFloat(practiceColumns)
                    rebuildGrid()
                }
            }
            .onDisappear {
                zoomTask?.cancel()
                zoomTask = nil
                zoomFocus = nil
                gestureZoom = nil
                singlePhotoMotion = nil
                gridUndo = nil
                singleUndo = nil
                rightSwipeHistory.removeAll()
                singleViewerIsBusy = false
                displayedColumns = CGFloat(columnCount)
                zoomStretch = 0
                autoScrollDirection = 0
                dragStart = nil
            }
            .alert("地点照片", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("知道了", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    private struct GridPhotoUndo {
        let id = UUID()
        let photos: [PhotoMapItem]
        var arrived = false
    }

    private struct SinglePhotoUndo {
        let id = UUID()
        let photo: PhotoMapItem
        let previous: PhotoMapItem?
        let fromLeft: Bool
        var showsIncomingBackdrop = false
        var fadesPrevious = false
        var arrived = false
    }

    private struct RightSwipeUndo {
        let photo: PhotoMapItem
        let pendingBatchID: UUID?
    }

    private func undoGallerySwipe() {
        guard canUndoGallery else { return }
        let previous = singlePhotoHeaderItem
        let visibleIDs = Set(visible.map(\.id))
        rightSwipeHistory.removeAll { !visibleIDs.contains($0.photo.id) }
        if showsSinglePhoto, let rightSwipe = rightSwipeHistory.last,
           !review.canUndo || rightSwipe.pendingBatchID == review.pendingUndoBatchID {
            rightSwipeHistory.removeLast()
            singleUndo = SinglePhotoUndo(photo: rightSwipe.photo, previous: previous, fromLeft: false)
            return
        }

        do {
            let restoredIDs = try review.undo()
            let photos = visible.filter { restoredIDs.contains($0.id) }
            guard let first = photos.first else { return }
            if showsSinglePhoto {
                singleUndo = SinglePhotoUndo(photo: first, previous: previous, fromLeft: true)
            } else if !reduceMotion {
                gridUndo = GridPhotoUndo(photos: photos)
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func animateGridUndo() async {
        guard let undo = gridUndo else { return }
        // Wait for the restored photos to have frames in the rebuilt grid.
        for _ in 0..<8 {
            if undo.photos.contains(where: { grid.frame(id: $0.id, columns: displayedColumns) != nil }) { break }
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
        }
        let viewport = CGRect(x: 0, y: galleryToolbarHeight + dateHeaderHeight, width: viewportSize.width,
                              height: max(0, viewportSize.height - galleryToolbarHeight - dateHeaderHeight))
        let frames = undo.photos.compactMap { photo in
            grid.frame(id: photo.id, columns: displayedColumns)
                .map { (photo.id, $0.offsetBy(dx: 0, dy: -contentTop)) }
        }
        if !frames.contains(where: { $0.1.intersects(viewport) }),
           let closest = frames.min(by: { abs($0.1.midY - viewport.midY) < abs($1.1.midY - viewport.midY) }) {
            scrollToPhoto(closest.0, at: 0.5)
            try? await Task.sleep(for: .milliseconds(40))
        }
        try? await Task.sleep(for: .milliseconds(16))
        guard !Task.isCancelled, gridUndo?.id == undo.id else { return }
        withAnimation(PhotoUndoArrival.animation) { gridUndo?.arrived = true }
        try? await Task.sleep(for: .milliseconds(360))
        if !Task.isCancelled, gridUndo?.id == undo.id { gridUndo = nil }
    }

    private func animateSingleUndo() async {
        guard let undo = singleUndo else { return }
        if reduceMotion {
            // Give the pager an update to receive the destination before clearing it.
            try? await Task.sleep(for: .milliseconds(16))
            if !Task.isCancelled, singleUndo?.id == undo.id { singleUndo = nil }
            return
        }
        withAnimation(.easeOut(duration: 0.14)) { singleUndo?.showsIncomingBackdrop = true }
        try? await Task.sleep(for: .milliseconds(45))
        guard !Task.isCancelled, singleUndo?.id == undo.id else { return }
        withAnimation(.easeOut(duration: 0.18)) { singleUndo?.fadesPrevious = true }
        try? await Task.sleep(for: .milliseconds(65))
        guard !Task.isCancelled, singleUndo?.id == undo.id else { return }
        withAnimation(PhotoUndoArrival.animation) { singleUndo?.arrived = true }
        try? await Task.sleep(for: .milliseconds(360))
        if !Task.isCancelled, singleUndo?.id == undo.id { singleUndo = nil }
    }

    private struct SinglePhotoMotion {
        let item: PhotoMapItem
        let gridFrame: CGRect
        let gridTop: CGFloat
        let returning: Bool
        var gaveThresholdFeedback = false
        var frame: CGRect
        var gap: CGFloat = 0
        var neighbors: CGFloat = 1
        var backdrop: CGFloat = 0
        func withFrame(_ frame: CGRect, gap: CGFloat, neighbors: CGFloat,
                       backdrop: CGFloat) -> Self {
            var next = self
            next.frame = frame
            next.gap = gap
            next.neighbors = neighbors
            next.backdrop = backdrop
            return next
        }

        func interpolated(to end: Self, progress: CGFloat) -> Self {
            func mix(_ start: CGFloat, _ end: CGFloat) -> CGFloat { start + (end - start) * progress }
            let rect = CGRect(x: mix(frame.minX, end.frame.minX), y: mix(frame.minY, end.frame.minY),
                              width: mix(frame.width, end.frame.width), height: mix(frame.height, end.frame.height))
            return withFrame(rect, gap: mix(gap, end.gap), neighbors: mix(neighbors, end.neighbors),
                             backdrop: mix(backdrop, end.backdrop))
        }

        func position(of rect: CGRect) -> CGRect {
            let anchorY = gridTop + gridFrame.midY
            let scale = frame.width / max(1, gridFrame.width)
            let side: CGFloat = rect.midY < anchorY ? -1 : 1
            return CGRect(x: frame.midX + (rect.minX - gridFrame.midX) * scale,
                          y: gridTop + frame.midY + (rect.minY - anchorY) * scale + side * gap,
                          width: rect.width * scale, height: rect.height * scale)
        }
    }

    private var centeredPhotoID: String? {
        let center = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        return nearestPhoto(at: center)?.key ?? ordered.first?.id
    }

    private func makeSinglePhotoMotion(id: String, returning: Bool) -> SinglePhotoMotion? {
        guard let item = visible.first(where: { $0.id == id }),
              let rect = grid.frame(id: id, columns: 1) else { return nil }
        var top = contentTop
        if returning, let scroll = zoomScroll.scrollView {
            let requestedTop = singlePhotoOrigin?.id == id ? singlePhotoOrigin?.top :
                rect.minY - galleryToolbarHeight - dateHeaderHeight
            let maximum = max(minimumContentTop, grid.height(columns: 1)
                              - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            top = min(maximum, max(minimumContentTop, requestedTop ?? contentTop))
        }
        let frame = rect.offsetBy(dx: 0, dy: -top)
        let motion = SinglePhotoMotion(item: item, gridFrame: frame, gridTop: top,
                                      returning: returning, frame: frame)
        return returning ? singlePhotoEndpoint(motion) : motion
    }

    private func singlePhotoEndpoint(_ motion: SinglePhotoMotion) -> SinglePhotoMotion {
        let card = GallerySinglePhotoLayout.frame(for: motion.item, in: viewportSize)
        return motion.withFrame(card, gap: viewportSize.height * 0.4, neighbors: 0, backdrop: 1)
    }

    private func updateSinglePhotoPinch(id: String, scale: CGFloat, ended: Bool, cancelled: Bool) {
        guard zoomTask == nil else { return }
        if cancelled {
            if let motion = singlePhotoMotion { settleSinglePhoto(motion, toSingle: true, advancesPractice: false) }
            return
        }
        guard scale < 1 || singlePhotoMotion != nil,
              var motion = singlePhotoMotion ?? makeSinglePhotoMotion(id: id, returning: true) else { return }
        let crossedThreshold = scale <= GallerySinglePhotoLayout.returnThreshold
        if crossedThreshold && !motion.gaveThresholdFeedback {
            motion.gaveThresholdFeedback = true
            UISelectionFeedbackGenerator().selectionChanged()
        }
        let progress = min(1, max(0, (1 - scale) / 0.30))
        let card = GallerySinglePhotoLayout.frame(for: motion.item, in: viewportSize)
        let shrink = 0.19 * progress
        let frame = card.insetBy(dx: card.width * shrink / 2, dy: card.height * shrink / 2)
            .offsetBy(dx: 0, dy: -viewportSize.height * 0.065 * progress)
        motion = motion.withFrame(frame, gap: viewportSize.height * (0.4 - 0.31 * progress),
                                  neighbors: min(1, progress * 2), backdrop: 1)
        singlePhotoMotion = motion
        if ended {
            settleSinglePhoto(motion, toSingle: !crossedThreshold, advancesPractice: crossedThreshold)
        }
    }

    private func closeSinglePhoto(_ id: String, then completion: (() -> Void)? = nil) {
        guard zoomTask == nil, singlePhotoMotion == nil, singleUndo == nil else { return }
        guard let motion = makeSinglePhotoMotion(id: id, returning: true) else {
            preview = nil
            lastPreviewPhotoID = nil
            singlePhotoOrigin = nil
            rightSwipeHistory.removeAll()
            completion?()
            return
        }
        singlePhotoMotion = motion
        settleSinglePhoto(motion, toSingle: false, advancesPractice: false, completion: completion)
    }

    private func settleSinglePhoto(_ motion: SinglePhotoMotion, toSingle: Bool, advancesPractice: Bool,
                                   completion: (() -> Void)? = nil) {
        let end = toSingle ? singlePhotoEndpoint(motion) :
            motion.withFrame(motion.gridFrame, gap: 0, neighbors: 1, backdrop: 0)
        zoomTask = Task { @MainActor in
            let clock = ContinuousClock()
            let began = clock.now
            let duration = toSingle && !motion.returning ? 0.38 : 0.32
            if !reduceMotion {
                while !Task.isCancelled {
                    let elapsed = began.duration(to: clock.now)
                    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                    let progress = min(1, seconds / duration)
                    let remaining = 1 - progress
                    singlePhotoMotion = motion.interpolated(to: end, progress: 1 - remaining * remaining * remaining)
                    if progress >= 1 { break }
                    try? await Task.sleep(for: .milliseconds(8))
                }
            }
            guard !Task.isCancelled else { return }
            singlePhotoMotion = end
            if motion.returning && !toSingle {
                // Keep drawing at the destination while the scroll view catches up.
                for _ in 0..<8 {
                    guard let scroll = zoomScroll.scrollView else { break }
                    zoomScroll.move(to: scroll.contentOffset.y + motion.gridTop - contentTop)
                    if abs(contentTop - motion.gridTop) < 0.75 { break }
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled else { return }
                }
            }
            if !motion.returning && toSingle {
                singlePhotoOrigin = (motion.item.id, motion.gridTop)
                lastPreviewPhotoID = motion.item.id
                preview = PhotoPreviewSelection(startID: motion.item.id, batchIDs: [], browsesBySwiping: true)
                if advancesPractice { completeZoomPractice(from: 2, to: 3) }
            } else if motion.returning && !toSingle {
                preview = nil
                lastPreviewPhotoID = nil
                singlePhotoOrigin = nil
                rightSwipeHistory.removeAll()
                if advancesPractice { completeZoomPractice(from: 3, to: 4) }
            }
            singlePhotoMotion = nil
            zoomTask = nil
            suppressCellActionsUntil = .now + .milliseconds(300)
            completion?()
        }
    }

    private var singleBackdropOpacity: CGFloat {
        singlePhotoMotion?.backdrop ?? (showsSinglePhoto ? 1 : 0)
    }

    private var singlePhotoHeaderItem: PhotoMapItem? {
        if let undo = singleUndo { return undo.photo }
        if let motion = singlePhotoMotion { return motion.item }
        guard showsSinglePhoto, let id = lastPreviewPhotoID ?? preview?.startID else { return nil }
        return visible.first { $0.id == id }
    }

    @ViewBuilder
    private func singlePhotoBackdrop(size: CGSize) -> some View {
        if let item = singleUndo?.previous ?? singlePhotoHeaderItem {
            ZStack {
                singlePhotoWash(for: item, size: size)
                if let undo = singleUndo {
                    singlePhotoWash(for: undo.photo, size: size)
                        .opacity(undo.showsIncomingBackdrop ? 1 : 0)
                } else if let incomingSwipeBackdrop, singlePhotoMotion == nil {
                    singlePhotoWash(for: incomingSwipeBackdrop, size: size)
                        .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .opacity(singleBackdropOpacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func singlePhotoWash(for item: PhotoMapItem, size: CGSize) -> some View {
        ZStack {
            reduceTransparency ? BrandTheme.rice : Color(white: 0.97)
            if !reduceTransparency,
               let thumbnail = thumbnailCache[PhotoThumbnailCache.key(for: item, ratio: item.galleryAspectRatio)] {
                Image(uiImage: thumbnail.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .blur(radius: 23, opaque: true)
                    .saturation(0.92)
                    .opacity(0.46)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func singlePhotoLayer(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            if let start = preview, start.browsesBySwiping {
                LocalPhotoViewer(items: ordered, start: start, place: place, review: review,
                                 practicesZoomOut: zoomPracticeStep == 3,
                                 thumbnailCache: thumbnailCache, hasPinchTransition: singlePhotoMotion != nil,
                                 undoDestination: singleUndo?.photo,
                                 undoPhotos: { AnyView(singleUndoPhotos(size: $0)) },
                                 onClose: { closeSinglePhoto($0) }, onPinch: updateSinglePhotoPinch,
                                 onSwipeBusyChange: { singleViewerIsBusy = $0 },
                                 onRightSwipe: { photo in
                                     rightSwipeHistory.append(RightSwipeUndo(
                                         photo: photo, pendingBatchID: review.pendingUndoBatchID))
                                 },
                                 onSwipeBackdropChange: { incomingSwipeBackdrop = $0 }) { id in
                    lastPreviewPhotoID = id
                }
                .frame(width: size.width, height: size.height)
            }
            if let motion = singlePhotoMotion {
                let rect = motion.frame
                PhotoAssetThumbnail(item: motion.item, aspectRatio: motion.item.galleryAspectRatio,
                                    cache: thumbnailCache, galleryColumns: 1, galleryViewport: size)
                    .aspectRatio(motion.item.galleryAspectRatio, contentMode: .fill)
                    .frame(width: max(1, rect.width), height: max(1, rect.height))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .allowsHitTesting(showsSinglePhoto)
    }

    private func singleUndoPhotos(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            if let undo = singleUndo, !reduceMotion {
                if let previous = undo.previous, previous.id != undo.photo.id {
                    let rect = GallerySinglePhotoLayout.frame(for: previous, in: size)
                    undoPoster(previous, rect: rect, aspectRatio: previous.galleryAspectRatio)
                        .position(x: rect.midX, y: rect.midY)
                        .opacity(undo.fadesPrevious ? 0 : 1)
                }
                let rect = GallerySinglePhotoLayout.frame(for: undo.photo, in: size)
                undoPoster(undo.photo, rect: rect, aspectRatio: undo.photo.galleryAspectRatio)
                    .modifier(PhotoUndoArrival(rect: rect, viewportWidth: size.width,
                                               fromLeft: undo.fromLeft, arrived: undo.arrived))
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func gridUndoLayer(size: CGSize) -> some View {
        if let undo = gridUndo {
            ZStack(alignment: .topLeading) {
                ForEach(undo.photos) { photo in
                    if let frame = grid.frame(id: photo.id, columns: displayedColumns) {
                        let rect = frame.offsetBy(dx: 0, dy: -contentTop)
                        if rect.maxY >= galleryToolbarHeight, rect.minY < size.height {
                            undoPoster(photo, rect: rect, aspectRatio: usesSquareGrid ? 1 : photo.galleryAspectRatio)
                                .modifier(PhotoUndoArrival(rect: rect, viewportWidth: size.width,
                                                           fromLeft: true, arrived: undo.arrived))
                        }
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func undoPoster(_ item: PhotoMapItem, rect: CGRect, aspectRatio: CGFloat) -> some View {
        PhotoAssetThumbnail(item: item, aspectRatio: aspectRatio, cache: thumbnailCache)
            .frame(width: rect.width, height: rect.height)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var zoomHintBar: some View {
        HStack {
            Spacer()
            Button {
                zoomPracticeStep = 6
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭缩放手势演示")
        }
        .padding(.trailing, 8)
    }

    private func playZoomHint() async {
        let step = zoomPracticeStep
        guard !reduceMotion else { return }
        while !Task.isCancelled && zoomPracticeStep == step {
            zoomHintShowsHands = true
            zoomHintHandsApart = step >= 3
            do {
                try await Task.sleep(for: .milliseconds(300))
                withAnimation(.easeInOut(duration: 0.75)) { zoomHintHandsApart.toggle() }
                try await Task.sleep(for: .milliseconds(1050))
            } catch { break }
        }
        if zoomPracticeStep == step { zoomHintShowsHands = false }
    }

    private func completeZoomPractice(from step: Int, to next: Int) {
        guard zoomPracticeStep == step else { return }
        zoomPracticeStep = next
    }

    private var galleryHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                Button { showsDisplayOptions = true } label: {
                    PhotoToolbarIcon(.displayOptions)
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .accessibilityLabel("显示选项")
                .accessibilityValue(showsSinglePhoto ? "单张照片" : "\(columnCount) 列")
                .popover(isPresented: $showsDisplayOptions, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    displayOptions
                        .presentationCompactAdaptation(.popover)
                }

                Button {
                    toggleGallerySelection()
                } label: {
                    PhotoToolbarIcon(.selection(isActive: selecting))
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .accessibilityLabel(selecting ? "退出多选" : "选择照片和视频")
                .accessibilityAddTraits(selecting ? .isSelected : [])
            }
            Text(selecting ? "已选 \(selection.count) 项" : "\(visible.count) 张照片和视频")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(BrandTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 0) {
                Button {
                    undoGallerySwipe()
                } label: {
                    PhotoToolbarIcon(.undo, isEnabled: canUndoGallery)
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .disabled(!canUndoGallery)
                .accessibilityLabel("撤销上次操作")
                Button { manager = true } label: {
                    PhotoToolbarIcon(.trash, isEnabled: canUseTrash)
                        .overlay(alignment: .topTrailing) {
                            if !review.pending.isEmpty {
                                Text(review.pending.count > 99 ? "99+" : "\(review.pending.count)")
                                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .frame(minWidth: 18, minHeight: 18)
                                    .background(Color(red: 1, green: 0.22, blue: 0.24), in: Capsule())
                            }
                        }
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .disabled(!canUseTrash)
                .accessibilityLabel("待删除 \(review.pending.count) 项")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func toggleGallerySelection() {
        if let preview, preview.browsesBySwiping {
            closeSinglePhoto(lastPreviewPhotoID ?? preview.startID) { selecting = true }
        } else {
            selecting.toggle()
            if !selecting { selection.removeAll(); dragStart = nil; autoScrollDirection = 0 }
        }
    }

    private var galleryTopBackdrop: some View {
        GeometryReader { header in
            if reduceTransparency {
                BrandTheme.rice
            } else {
                let toolbarEdge = min(1, galleryToolbarHeight / max(1, header.size.height))
                Rectangle()
                    .fill(.thinMaterial)
                    .frame(height: header.size.height)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.86), location: 0),
                                .init(color: .black.opacity(0.66), location: toolbarEdge * 0.40),
                                .init(color: .black.opacity(0.34), location: toolbarEdge * 0.78),
                                .init(color: .black.opacity(0.22), location: toolbarEdge * 0.97),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var galleryBottomBackdrop: some View {
        Rectangle()
            .fill(.thinMaterial)
            .frame(height: 44)
            .mask {
                LinearGradient(colors: [.clear, .black.opacity(0.80)], startPoint: .top, endPoint: .bottom)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var canUseTrash: Bool {
        !review.pending.isEmpty && !review.isDeleting
    }

    private var displayOptions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showsDisplayOptions = false
            } label: {
                HStack {
                    Text("显示选项")
                    Spacer()
                    Image(systemName: "chevron.up")
                        .accessibilityHidden(true)
                }
                .font(.subheadline.weight(.semibold))
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起显示选项")
            Divider()
            if !showsSinglePhoto {
                displayOption(columnCount == 1 ? "进入单张照片" : "放大", symbol: "plus.magnifyingglass", hint: "双指张开") {
                    changeZoom(by: -1)
                }
            }
            displayOption(showsSinglePhoto ? "返回单列" : "缩小", symbol: "minus.magnifyingglass", hint: "双指捏合") {
                changeZoom(by: 1)
            }
            .disabled(columnCount == 3)
            displayOption(
                usesSquareGrid ? "原始比例网格" : "正方形照片网格",
                symbol: usesSquareGrid ? "aspectratio" : "square.grid.2x2"
            ) {
                usesSquareGrid.toggle()
            }
        }
        .frame(minWidth: 224)
        .padding(8)
    }

    private func displayOption(_ title: String, symbol: String, hint: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(title)
                Spacer(minLength: 12)
                if let hint {
                    Text(hint).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
    }

    private struct ZoomFocus {
        let id: String
        let fraction: CGFloat
        let initialPhotoPoint: CGFloat
        let initialScrollY: CGFloat
        let initialContentTop: CGFloat
        let screenPoint: CGPoint
    }

    private struct GestureZoom {
        let start: Int
        private(set) var displacement: CGFloat = 0
        private var rawDisplacement: CGFloat = 0
        var gaveThresholdFeedback = false
        let singlePhotoID: String?

        init(start: Int, singlePhotoID: String?) {
            self.start = start
            self.singlePhotoID = singlePhotoID
        }

        mutating func update(scale: CGFloat) {
            let distanceChange = 1 - scale
            let fullTravel: CGFloat = distanceChange < 0 ? 0.60 : 0.40
            rawDisplacement = distanceChange / fullTravel
            // Keep the current layout until the fingers move outside a small tolerance.
            let tolerance: CGFloat = 0.018
            displacement = min(max(displacement, rawDisplacement - tolerance), rawDisplacement + tolerance)
        }

        var layoutColumns: CGFloat {
            let lower = CGFloat(max(1, start - 1))
            let upper = CGFloat(min(3, start + 1))
            return min(upper, max(lower, CGFloat(start) + displacement))
        }

        var stretch: CGFloat {
            let extra = CGFloat(start) + displacement - layoutColumns
            if extra > 0 {
                // Pinching has a shorter physical travel, so give it a stronger response.
                return 0.86 * (exp(-1.60 * asinh(extra)) - 1)
            }
            return exp(-0.72 * asinh(extra)) - 1
        }

        var releaseStep: Int {
            guard abs(rawDisplacement) >= 0.5 else { return 0 }
            let step = rawDisplacement < 0 ? -1 : 1
            return (0...3).contains(start + step) ? step : 0
        }
    }

    private func updatePinch(_ value: MagnifyGesture.Value) {
        guard dragStart == nil, zoomTask == nil, preview == nil, !showsSwipePractice, !undoIsAnimating else { return }
        suppressCellActionsUntil = .now + .milliseconds(300)
        if gestureZoom == nil {
            gestureZoom = GestureZoom(start: columnCount, singlePhotoID: columnCount == 1 ? centeredPhotoID : nil)
            zoomFocus = captureFocus(at: value.startLocation)
            PhotoGalleryTrace.record("pinch.start", "columns=\(columnCount) anchorIndex=\(traceIndex(zoomFocus?.id)) point=\(value.startLocation)")
        }
        guard var gesture = gestureZoom else { return }
        gesture.update(scale: value.magnification)
        if gesture.releaseStep != 0, !gesture.gaveThresholdFeedback,
           gesture.start + gesture.releaseStep != 0 || gesture.singlePhotoID != nil {
            gesture.gaveThresholdFeedback = true
            UISelectionFeedbackGenerator().selectionChanged()
            PhotoGalleryTrace.record("pinch.threshold", "from=\(gesture.start) step=\(gesture.releaseStep) scale=\(value.magnification)")
        }
        gestureZoom = gesture
        displayedColumns = gesture.layoutColumns
        if gesture.start == 1, gesture.displacement < 0,
           let id = gesture.singlePhotoID,
           let motion = singlePhotoMotion ?? makeSinglePhotoMotion(id: id, returning: false) {
            zoomStretch = 0
            let progress = min(1, -gesture.displacement)
            let scale = 1 + 0.34 * progress
            var frame = motion.gridFrame.insetBy(dx: -motion.gridFrame.width * (scale - 1) / 2,
                                                  dy: -motion.gridFrame.height * (scale - 1) / 2)
            frame.origin.y += (viewportSize.height / 2 - frame.midY) * progress * 0.25
            singlePhotoMotion = motion.withFrame(frame, gap: 96 * progress,
                                                 neighbors: 1 - 0.6 * progress,
                                                 backdrop: min(1, progress * 2))
        } else {
            singlePhotoMotion = nil
            zoomStretch = gesture.stretch
        }
        PhotoGalleryTrace.record("pinch.scale", "scale=\(value.magnification) display=\(displayedColumns) stretch=\(zoomStretch)", sampled: true, duringZoom: true)
    }

    private func finishPinch(cancelled: Bool) {
        guard let gesture = gestureZoom else { return }
        gestureZoom = nil
        suppressCellActionsUntil = .now + .milliseconds(300)
        let step = cancelled ? 0 : gesture.releaseStep
        let target = min(3, max(1, gesture.start + step))
        PhotoGalleryTrace.record("pinch.end", "from=\(gesture.start) to=\(target) display=\(displayedColumns) cancelled=\(cancelled)")
        if let motion = singlePhotoMotion {
            zoomFocus = nil
            zoomStretch = 0
            if step == -1 {
                settleSinglePhoto(motion, toSingle: true, advancesPractice: true)
            } else {
                settleSinglePhoto(motion, toSingle: false, advancesPractice: false)
            }
        } else {
            settleZoom(at: target, feedback: false)
            if target != gesture.start {
                let expected = [3, 2, 1, 0, 1, 2, 3]
                let current = zoomPracticeStep
                if current < 6, gesture.start == expected[current], target == expected[current + 1] {
                    completeZoomPractice(from: current, to: current + 1)
                }
            }
        }
    }

    private func changeZoom(by step: Int) {
        guard gestureZoom == nil, zoomTask == nil, !undoIsAnimating else { return }
        if let preview, preview.browsesBySwiping {
            guard step > 0 else { return }
            showsDisplayOptions = false
            closeSinglePhoto(lastPreviewPhotoID ?? preview.startID)
            return
        }
        let point = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        if columnCount == 1 && step < 0 {
            if let id = centeredPhotoID, let motion = makeSinglePhotoMotion(id: id, returning: false) {
                UISelectionFeedbackGenerator().selectionChanged()
                singlePhotoMotion = motion
                settleSinglePhoto(motion, toSingle: true, advancesPractice: false)
            }
            return
        }
        let target = min(3, max(1, columnCount + step))
        guard target != columnCount else { return }
        PhotoGalleryTrace.record("zoom.request", "from=\(columnCount) to=\(target)")
        zoomFocus = captureFocus(at: point)
        settleZoom(at: target, feedback: true)
    }

    private func captureFocus(at point: CGPoint) -> ZoomFocus? {
        guard let cell = nearestPhoto(at: point), cell.value.height > 0,
              let rect = grid.frame(id: cell.key, columns: displayedColumns),
              let scroll = zoomScroll.scrollView else { return nil }
        let fraction = min(1, max(0, (point.y - cell.value.minY) / cell.value.height))
        return ZoomFocus(id: cell.key, fraction: fraction,
                         initialPhotoPoint: rect.minY + rect.height * fraction,
                         initialScrollY: scroll.contentOffset.y,
                         initialContentTop: rect.minY - cell.value.minY,
                         screenPoint: CGPoint(x: point.x, y: cell.value.minY + rect.height * fraction))
    }

    private func settleZoom(at target: Int, feedback: Bool) {
        let destination = CGFloat(target)
        let start = displayedColumns
        let initialStretch = zoomStretch
        if target != columnCount, feedback { UISelectionFeedbackGenerator().selectionChanged() }
        let needsAnimation = !reduceMotion && (start != destination || initialStretch != 0)
        zoomTask = Task { @MainActor in
            if needsAnimation {
                let clock = ContinuousClock()
                let began = clock.now
                let duration: CGFloat = initialStretch == 0 ? 0.22 : 0.52
                while !Task.isCancelled {
                    let elapsed = began.duration(to: clock.now).components
                    let seconds = CGFloat(elapsed.seconds) + CGFloat(elapsed.attoseconds) / 1e18
                    let progress = min(1, seconds / duration)
                    let eased = progress * progress * (3 - 2 * progress)
                    displayedColumns = start + (destination - start) * eased
                    zoomStretch = initialStretch * (1 - eased)
                    if progress >= 1 { break }
                    try? await Task.sleep(for: .milliseconds(8))
                }
            }
            guard !Task.isCancelled else { return }
            displayedColumns = destination
            zoomStretch = 0
            columnCount = target
            await alignScrollAtZoomEnd()
            guard !Task.isCancelled else { return }
            completeZoom()
        }
    }

    private func alignScrollAtZoomEnd() async {
        guard let focus = zoomFocus, let delta = galleryZoomDelta,
              let scroll = zoomScroll.scrollView else { return }
        // Keep the drawing correction active until the final layout and scroll offset agree.
        let desiredTop = viewportTop(for: delta)
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else { return }
            zoomScroll.move(to: focus.initialScrollY + delta)
            let actualTop = focus.initialContentTop + scroll.contentOffset.y - focus.initialScrollY
            if abs(actualTop - desiredTop) < 0.75, abs(contentTop - actualTop) < 0.75 {
                return
            }
        }
        PhotoGalleryTrace.record("zoom.scrollHandoff", "expected=\(desiredTop) measured=\(contentTop)")
    }

    private func completeZoom() {
        if let focus = zoomFocus {
            let error = frames[focus.id].map {
                $0.minY + $0.height * focus.fraction - (focus.initialPhotoPoint - focus.initialContentTop)
            }
            PhotoGalleryTrace.record("zoom.animationEnd", "\(traceFrames(frames)) errorY=\(String(describing: error))")
        }
        zoomFocus = nil
        zoomTask = nil
        updateVisibleAssets(frames)
    }

    private func viewportTop(for delta: CGFloat) -> CGFloat {
        guard let focus = zoomFocus, let scroll = zoomScroll.scrollView else { return contentTop }
        let maximum = max(minimumContentTop, grid.height(columns: displayedColumns)
                          - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let y = min(maximum, max(minimumContentTop, focus.initialScrollY + delta))
        return focus.initialContentTop + y - focus.initialScrollY
    }

    private var minimumContentTop: CGFloat {
        // Safe-area insets are part of UIScrollView's scrollable coordinate system.
        -(zoomScroll.scrollView?.adjustedContentInset.top ?? 0)
    }

    private func rebuildGrid() {
        zoomTask?.cancel()
        zoomTask = nil
        gestureZoom = nil
        singlePhotoMotion = nil
        zoomFocus = nil
        displayedColumns = CGFloat(columnCount)
        zoomStretch = 0
        var layoutGroups = groups
        if zoomPracticeStep < 2, swipePracticeStep < 2, !groups.isEmpty {
            layoutGroups.insert(practiceGroup(items: Array(swipeExamples.dropFirst(swipePracticeStep))), at: 0)
        }
        var placementGroups = PhotoGalleryWeekGrouping.groups(from: items, customRanges: dateRanges.ranges)
        if zoomPracticeStep < 2, swipePracticeStep < 2, !placementGroups.isEmpty {
            placementGroups.insert(practiceGroup(items: swipeExamples), at: 0)
        }
        grid = PhotoGalleryGeometry(groups: layoutGroups, placementGroups: placementGroups, width: viewportSize.width,
                                    headerHeight: dateHeaderHeight, square: usesSquareGrid)
        PhotoGalleryTrace.record("ready", "viewport=\(viewportSize) groups=\(groups.count) height=\(grid.height(columns: displayedColumns))")
    }

    private func scrollToPhoto(_ id: String, at anchor: CGFloat) {
        guard let rect = grid.frame(id: id, columns: displayedColumns),
              let scroll = zoomScroll.scrollView else { return }
        let screenY = (scroll.bounds.height - rect.height) * anchor
        zoomScroll.move(to: scroll.contentOffset.y + rect.minY - contentTop - screenY)
    }

    private func traceIndex(_ id: String?) -> Int {
        guard let id else { return -1 }
        return ordered.firstIndex(where: { $0.id == id }) ?? -1
    }

    private func traceFrames(_ cellFrames: [String: CGRect]) -> String {
        let bounds = CGRect(origin: .zero, size: viewportSize)
        let onScreen = cellFrames.filter { $0.value.intersects(bounds) }
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        let center = onScreen.first(where: { $0.value.contains(middle) })?.key
        return "columns=\(columnCount) anchorIndex=\(traceIndex(zoomFocus?.id)) anchorFrame=\(String(describing: zoomFocus.flatMap { cellFrames[$0.id] })) visible=\(onScreen.count) centerIndex=\(traceIndex(center))"
    }

    private func nearestPhoto(at point: CGPoint) -> (key: String, value: CGRect)? {
        frames.filter { $0.value.intersects(CGRect(origin: .zero, size: viewportSize)) }
            .min { lhs, rhs in
                func distance(_ frame: CGRect) -> CGFloat {
                    let x = max(frame.minX - point.x, point.x - frame.maxX, 0)
                    let y = max(frame.minY - point.y, point.y - frame.maxY, 0)
                    return x * x + y * y
                }
                return distance(lhs.value) < distance(rhs.value)
            }
    }

    private func updateVisibleAssets(_ cellFrames: [String: CGRect]) {
        let bounds = CGRect(origin: .zero, size: viewportSize)
        let nearby = bounds.insetBy(dx: 0, dy: -bounds.height)
        let nearest = cellFrames
            .filter { $0.value.intersects(nearby) }
            .sorted {
                let first = abs($0.value.midY - bounds.midY)
                let second = abs($1.value.midY - bounds.midY)
                return first == second ? $0.key < $1.key : first < second
            }
            .prefix(12).map(\.key)
        if nearest != thumbnailPrefetchIDs { thumbnailPrefetchIDs = nearest }
        let visibleVideos = cellFrames
            .filter { id, frame in
                guard videoIDs.contains(id), frame.height > 0 else { return false }
                let visibleHeight = frame.intersection(bounds).height
                return visibleHeight >= min(frame.height * 0.5, bounds.height * 0.5)
            }
            .sorted { lhs, rhs in
                let left = abs(lhs.value.midY - bounds.midY)
                let right = abs(rhs.value.midY - bounds.midY)
                return left == right ? lhs.key < rhs.key : left < right
            }
        visibleVideoIDs = Set(visibleVideos.prefix(6).map(\.key))
    }

    private func playsInline(_ item: PhotoMapItem) -> Bool {
        visibleVideoIDs.contains(item.id) && scenePhase == .active && !reduceMotion && !selecting
            && preview == nil && singlePhotoMotion == nil && actions == nil && !manager && editingGroup == nil
    }

    private var galleryZoomDelta: CGFloat? {
        zoomFocus.flatMap { focus in
            grid.frame(id: focus.id, columns: displayedColumns).map {
                $0.minY + $0.height * focus.fraction - focus.initialPhotoPoint
            }
        }
    }

    private var pinnedDateGroup: PhotoGalleryWeekGroup? {
        let top = singlePhotoMotion?.gridTop ?? galleryZoomDelta.map(viewportTop(for:)) ?? contentTop
        return grid.group(at: top + galleryToolbarHeight, columns: displayedColumns)
    }

    private func galleryContent(width: CGFloat) -> some View {
        let height = grid.height(columns: displayedColumns)
        let delta = galleryZoomDelta
        let target = delta.flatMap { change in zoomFocus.map { $0.initialScrollY + change } }
        let motion = singlePhotoMotion
        let top = motion?.gridTop ?? delta.map(viewportTop(for:)) ?? contentTop
        let drawingIsLocked = delta != nil || motion != nil
        let neighbors = motion?.neighbors ?? (preview?.browsesBySwiping == true ? 0 : 1)
        let returningIDs = Set(gridUndo?.photos.map(\.id) ?? [])
        let scale = 1 + zoomStretch
        let pivot = CGPoint(x: zoomFocus?.screenPoint.x ?? width / 2,
                            y: top + (zoomFocus?.screenPoint.y ?? viewportSize.height / 2))
        let buffer = max(400, viewportSize.height)
        // A smaller grid brings more photos into view. Find them in unscaled coordinates.
        let unscaledTop = pivot.y + (top - pivot.y) / scale
        let unscaledBottom = pivot.y + (top + viewportSize.height - pivot.y) / scale
        let pinnedID = grid.group(at: top + galleryToolbarHeight, columns: displayedColumns)?.id
        let visibleGroups = grid.visibleGroups(columns: displayedColumns,
                                              from: min(top, unscaledTop) - buffer,
                                              to: max(top + viewportSize.height, unscaledBottom) + buffer)
        return ZStack(alignment: .topLeading) {
            ForEach(visibleGroups) { group in
                ForEach(group.cells) { cell in
                    let rect = motion?.position(of: cell.rect) ?? cell.rect
                    let size = CGSize(width: rect.width * scale, height: rect.height * scale)
                    galleryCell(cell.item, size: size)
                        .frame(width: size.width, height: size.height)
                        .offset(x: pivot.x + (rect.minX - pivot.x) * scale,
                                y: pivot.y + (rect.minY - pivot.y) * scale)
                        .opacity(cell.id == motion?.item.id || returningIDs.contains(cell.id) ? 0 : neighbors)
                        .animation(reduceMotion ? nil : (gridUndo != nil ? PhotoUndoArrival.animation :
                            .spring(response: 0.55, dampingFraction: 0.84)),
                                   value: compactionRevision)
                }
            }
            ForEach(visibleGroups) { group in
                dateHeader(group.group)
                    .frame(width: max(0, width - 8), height: dateHeaderHeight)
                    .offset(x: 4, y: group.top)
                    .opacity(group.id == pinnedID ? 0 : 1 - singleBackdropOpacity)
                    .allowsHitTesting(group.id != pinnedID)
                    .accessibilityHidden(group.id == pinnedID)
                    .animation(gridUndo != nil ? PhotoUndoArrival.animation : nil, value: compactionRevision)
                    .zIndex(1)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .visualEffect { content, geometry in
            // Draw at the desired viewport before UIKit delivers the scroll offset.
            let actualTop = -geometry.frame(in: .named("photoGrid")).minY
            return content.offset(y: drawingIsLocked ? actualTop - top : 0)
        }
        .background { PhotoGalleryZoomScrollProbe(target: target, scroll: zoomScroll) }
        .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named("photoGrid")).minY } action: { top in
            contentTop = top
        }
    }

    @ViewBuilder
    private var pinnedMetadataRow: some View {
        if pinnedDateGroup != nil || singlePhotoHeaderItem != nil {
            ZStack {
                if let group = pinnedDateGroup, singleBackdropOpacity < 1 {
                    dateHeader(group)
                        .opacity(1 - singleBackdropOpacity)
                        .allowsHitTesting(singlePhotoMotion == nil)
                        .accessibilityHidden(singlePhotoMotion != nil)
                }
                if let item = singlePhotoHeaderItem {
                    let date = item.date?.formatted(
                        .dateTime.year().month().day().hour().minute()
                            .locale(Locale(identifier: "zh_CN"))) ?? "拍摄时间未知"
                    let size = singlePhotoFileSizes[item.id].map {
                        ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
                    } ?? (unavailableSinglePhotoSizes.contains(item.id) ? "大小未知" : "正在读取大小")
                    metadataRow(title: date, detail: size)
                        .opacity(singleBackdropOpacity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(singleBackdropOpacity < 1)
                }
            }
            .frame(height: dateHeaderHeight)
            .padding(.horizontal, 4)
        }
    }

    private func dateHeader(_ group: PhotoGalleryWeekGroup) -> some View {
        Button {
            guard pinch == nil, gestureZoom == nil, zoomTask == nil,
                  ContinuousClock.now >= suppressCellActionsUntil else { return }
            editingGroup = group
        } label: {
            metadataRow(title: group.label, detail: "\(group.items.count) 项",
                        showsCustom: group.isCustom, showsChevron: group.start != nil)
        }
        .buttonStyle(PhotoGalleryStableButtonStyle())
        .disabled(group.start == nil)
        .accessibilityHint(group.start == nil ? "" : "调整此分组的开始和结束日期")
    }

    private func metadataRow(title: String, detail: String, showsCustom: Bool = false,
                             showsChevron: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            if showsCustom {
                Text("自定义").font(.caption2.weight(.medium)).foregroundStyle(BrandTheme.pine)
            }
            Spacer(minLength: 4)
            Text(detail)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .accessibilityHidden(true)
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(BrandTheme.ink)
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var swipeExamples: [PhotoMapItem] {
        (0..<2).map { index in
            PhotoMapItem(id: "swipe-practice-photo-\(index)", date: nil, lat: 0, lng: 0, isVideo: false,
                         duration: 0, modifiedAt: nil, pixelWidth: 1086, pixelHeight: 1448)
        }
    }

    private func practiceGroup(items: [PhotoMapItem]) -> PhotoGalleryWeekGroup {
        PhotoGalleryWeekGroup(id: "swipe-practice", label: "手势练习", items: items)
    }

    @ViewBuilder
    private func galleryCell(_ item: PhotoMapItem, size: CGSize) -> some View {
        let shortSide = min(size.width, size.height)
        let playScale = min(1, shortSide / 96)
        let durationScale = min(1, size.width / 116, size.height / 76)
        let durationOpacity = min(1, max(0, (durationScale - 0.50) / 0.16))
        if let exampleIndex = swipeExamples.firstIndex(where: { $0.id == item.id }) {
            let imageName = ["SwipePracticeThree", "SwipePracticeTwo"][exampleIndex]
            if showsSwipePractice && exampleIndex == zoomPracticeStep {
                PhotoSwipePracticeCard(imageName: imageName,
                                       size: size, direction: exampleIndex == 1 ? 1 : -1) {
                    swipePracticeStep = exampleIndex + 1
                }
            } else {
                Image(imageName)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        } else {
        PhotoSwipeSurface(size: size,
                                 isEnabled: !selecting && gestureZoom == nil && zoomTask == nil && pinch == nil && !undoIsAnimating,
                                 onInteraction: { suppressCellActionsUntil = .now + .milliseconds(300) },
                                 onLeft: {
            do { try review.stage([item]); return true }
            catch { message = error.localizedDescription; return false }
        }) {
            Button {
            let blocked = gestureZoom != nil || zoomTask != nil || pinch != nil || undoIsAnimating
                || ContinuousClock.now < suppressCellActionsUntil
            PhotoGalleryTrace.record("cell.tap", "index=\(traceIndex(item.id)) blocked=\(blocked) pinchActive=\(pinch != nil) selecting=\(selecting)")
            guard !blocked else { return }
            if selecting { toggle(item.id) }
            else { preview = PhotoPreviewSelection(startID: item.id, batchIDs: []) }
        } label: {
            PhotoAssetThumbnail(
                item: item,
                aspectRatio: usesSquareGrid ? 1 : item.galleryAspectRatio,
                cache: thumbnailCache,
                preloadsNearViewportOnly: true,
                galleryColumns: columnCount,
                galleryViewport: viewportSize
            )
                .overlay {
                    if item.isVideo {
                        Image(systemName: "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.6), in: Circle())
                            .scaleEffect(playScale)
                            .opacity(min(1, max(0, (shortSide - 16) / 12)))
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    if playsInline(item) {
                        PhotoGridVideoPreview(id: item.id)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let duration = item.durationLabel {
                        Text(duration)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                            .padding(5)
                            .scaleEffect(durationScale, anchor: .bottomTrailing)
                            .opacity(durationOpacity)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if review.isPending(item.id) {
                        Text("待删除").font(.caption2.bold()).padding(4)
                            .foregroundStyle(.white).background(BrandTheme.cinnabar)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if selecting {
                        Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(.white, BrandTheme.pine).font(.title3).padding(6)
                    }
                }
                .overlay {
                    if selection.contains(item.id) {
                        RoundedRectangle(cornerRadius: 10).strokeBorder(BrandTheme.pine, lineWidth: 3)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(PhotoGalleryStableButtonStyle())
        .id(item.id)
        .background(GeometryReader { geometry in
            Color.clear.preference(key: PhotoCellFrames.self, value: [item.id: geometry.frame(in: .named("photoGrid"))])
        })
        .highPriorityGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
            guard gestureZoom == nil, zoomTask == nil, pinch == nil, ContinuousClock.now >= suppressCellActionsUntil else { return }
            selecting = true; selection.insert(item.id); justLongPressedID = item.id
        })
        }
        .accessibilityLabel(item.isVideo ? "视频" : "照片")
        .accessibilityValue(item.durationLabel ?? "")
        .accessibilityAddTraits(selection.contains(item.id) ? .isSelected : [])
        .accessibilityAction(named: "选择") { selecting = true; selection.insert(item.id) }
        .accessibilityAction(named: "预览") { preview = PhotoPreviewSelection(startID: item.id, batchIDs: []) }
        .accessibilityAction(named: "加入待删除") {
            do { try review.stage([item]) }
            catch { message = error.localizedDescription }
        }
    }
    }

    private var selectionBar: some View {
        VStack(spacing: 10) {
            HStack {
                Button("全选") { selection = Set(visible.map(\.id)) }
                Spacer()
                Button("预览所选") {
                    if let item = chosen.first { preview = PhotoPreviewSelection(startID: item.id, batchIDs: selection) }
                }.disabled(selection.isEmpty)
            }
            HStack {
                Button(role: .destructive) { stageSelection() } label: { Label("左滑待删除", systemImage: "arrow.left") }
                Spacer()
                Button { openActions() } label: { Label("右滑照片操作", systemImage: "arrow.right") }
            }
            .disabled(selection.isEmpty)
            .padding(10).background(BrandTheme.rice, in: RoundedRectangle(cornerRadius: 10))
            .gesture(DragGesture(minimumDistance: 30).onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.4, abs(value.translation.width) > 70 else { return }
                if value.translation.width < 0 { stageSelection() } else { openActions() }
            })
            Text("在照片上横向拖动连续选取；在此操作条上左滑或右滑处理所选项。")
                .font(.caption2).foregroundStyle(.secondary)
        }.padding(12).background(.regularMaterial).tint(BrandTheme.pine)
    }

    private func toggle(_ id: String) { if !selection.insert(id).inserted { selection.remove(id) } }
    private func openActions() { if !chosen.isEmpty { actions = PhotoActionSelection(items: chosen, place: place) } }
    private func stageSelection() {
        guard !chosen.isEmpty else { return }
        do { try review.stage(chosen); message = "已暂存 \(chosen.count) 项，请在「整理」中复核后删除。" }
        catch { message = error.localizedDescription }
    }

    private func dragSelect(_ value: DragGesture.Value, height: CGFloat) {
        guard selecting, gestureZoom == nil, zoomTask == nil, pinch == nil else { return }
        if dragStart == nil {
            guard abs(value.translation.width) > abs(value.translation.height) * 1.3,
                  let first = ordered.firstIndex(where: { frames[$0.id]?.contains(value.startLocation) == true }) else { return }
            dragStart = first; baseline = selection
            dragAdds = justLongPressedID == ordered[first].id || !selection.contains(ordered[first].id)
        }
        if let index = ordered.firstIndex(where: { frames[$0.id]?.contains(value.location) == true }) {
            dragEnd = index; updateRange(to: index)
        }
        autoScrollDirection = value.location.y < 55 ? -1 : (value.location.y > height - 55 ? 1 : 0)
    }

    private func updateRange(to end: Int) {
        guard let start = dragStart, ordered.indices.contains(start), ordered.indices.contains(end) else { return }
        selection = PhotoSelectionRange.applying(ids: ordered.map(\.id), from: start, to: end, baseline: baseline, adding: dragAdds)
    }
}

private struct PhotoUndoArrival: ViewModifier {
    static let animation = Animation.timingCurve(0.18, 0.78, 0.24, 1, duration: 0.35)

    let rect: CGRect
    let viewportWidth: CGFloat
    let fromLeft: Bool
    let arrived: Bool

    func body(content: Content) -> some View {
        let clearance = rect.height * 0.15 + 12
        let horizontal = fromLeft ? -(rect.maxX + clearance) : viewportWidth - rect.minX + clearance
        content
            .rotationEffect(.degrees(arrived ? 0 : (fromLeft ? -11 : 11)))
            .position(x: rect.midX, y: rect.midY)
            .offset(x: arrived ? 0 : horizontal, y: arrived ? 0 : min(44, rect.height * 0.24))
    }
}

private struct PhotoGalleryStableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct PhotoCellFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue(), uniquingKeysWith: { _, new in new }) }
}

@MainActor
private final class PhotoGalleryZoomScroll {
    weak var scrollView: UIScrollView?

    func move(to desired: CGFloat) {
        guard let scrollView else { return }
        let insets = scrollView.adjustedContentInset
        let minimum = -insets.top
        let maximum = max(minimum, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        let target = min(max(minimum, desired), maximum)
        if abs(scrollView.contentOffset.y - target) > 0.25 {
            UIView.performWithoutAnimation {
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target), animated: false)
            }
        }
        PhotoGalleryTrace.record("scroll.frame", "desired=\(desired) target=\(target) actual=\(scrollView.contentOffset.y)",
                                 sampled: true, duringZoom: true)
    }
}

private struct PhotoGalleryZoomScrollProbe: UIViewRepresentable {
    let target: CGFloat?
    let scroll: PhotoGalleryZoomScroll

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.scroll = scroll
        view.target = target
        view.scheduleUpdate()
    }

    final class ProbeView: UIView {
        var scroll: PhotoGalleryZoomScroll?
        var target: CGFloat?
        private var updateScheduled = false

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            scheduleUpdate()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleUpdate()
        }

        func scheduleUpdate() {
            guard !updateScheduled else { return }
            updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                updateScheduled = false
                var ancestor = superview
                while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
                guard let view = ancestor as? UIScrollView else { return }
                if scroll?.scrollView !== view {
                    view.panGestureRecognizer.maximumNumberOfTouches = 1
                }
                scroll?.scrollView = view
                if let target { scroll?.move(to: target) }
            }
        }
    }
}

// All sections and cells share fixed content coordinates at each of the three endpoints.
// Off-screen views can be discarded without changing the total height or any cell's position.
private struct PhotoGalleryGeometry {
    struct Cell: Identifiable {
        let item: PhotoMapItem
        let rect: CGRect
        var id: String { item.id }
    }

    struct VisibleGroup: Identifiable {
        let group: PhotoGalleryWeekGroup
        let top: CGFloat
        let cells: [Cell]
        var id: String { group.id }
    }

    private struct SectionGeometry {
        let top: CGFloat
        let bottom: CGFloat
        let frames: [CGRect]
    }

    private var groups: [PhotoGalleryWeekGroup] = []
    private var sections: [[SectionGeometry]] = []
    private var locations: [String: (section: Int, item: Int)] = [:]

    init() {}

    init(groups: [PhotoGalleryWeekGroup], placementGroups: [PhotoGalleryWeekGroup],
         width: CGFloat, headerHeight: CGFloat, square: Bool) {
        guard width > 20 else { return }
        self.groups = groups
        for (section, group) in groups.enumerated() {
            for (item, photo) in group.items.enumerated() { locations[photo.id] = (section, item) }
        }
        sections = (1...3).map { count in
            let cellWidth = (width - 8 - 6 * CGFloat(count - 1)) / CGFloat(count)
            let placementItems = Dictionary(uniqueKeysWithValues: placementGroups.map { ($0.id, $0.items) })
            var top: CGFloat = 4
            return groups.map { group in
                var nextY = Array(repeating: top + headerHeight, count: count)
                var originalY = Array(repeating: CGFloat.zero, count: count)
                var columnsByID: [String: Int] = [:]
                let originalItems = placementItems[group.id] ?? group.items
                for (index, photo) in originalItems.enumerated() {
                    let column: Int
                    if group.id == "swipe-practice" {
                        column = index % count
                    } else {
                        column = square ? index % count : originalY.indices.min { originalY[$0] < originalY[$1] } ?? 0
                    }
                    columnsByID[photo.id] = column
                    originalY[column] += (square ? cellWidth : cellWidth / photo.galleryAspectRatio) + 6
                }
                if group.id == "swipe-practice" {
                    for (index, photo) in group.items.enumerated() {
                        columnsByID[photo.id] = index % count
                    }
                }
                if group.id != "swipe-practice" {
                    let visibleIDs = Set(group.items.map(\.id))
                    for (index, removed) in originalItems.enumerated() where !visibleIDs.contains(removed.id) {
                        var vacancyIndex = index
                        var vacancyColumn = columnsByID[removed.id] ?? 0
                        while true {
                            let later = originalItems.indices.dropFirst(vacancyIndex + 1)
                            if later.contains(where: {
                                visibleIDs.contains(originalItems[$0].id) && columnsByID[originalItems[$0].id] == vacancyColumn
                            }) { break }
                            guard let replacement = later.first(where: {
                                visibleIDs.contains(originalItems[$0].id) && (columnsByID[originalItems[$0].id] ?? 0) > vacancyColumn
                            }) else { break }
                            let replacementID = originalItems[replacement].id
                            let nextVacancyColumn = columnsByID[replacementID] ?? vacancyColumn
                            columnsByID[replacementID] = vacancyColumn
                            vacancyIndex = replacement
                            vacancyColumn = nextVacancyColumn
                        }
                    }
                }
                let frames = group.items.map { photo in
                    let column = columnsByID[photo.id] ?? 0
                    let height = square ? cellWidth : cellWidth / photo.galleryAspectRatio
                    let rect = CGRect(x: 4 + CGFloat(column) * (cellWidth + 6), y: nextY[column],
                                      width: cellWidth, height: height)
                    nextY[column] = rect.maxY + 6
                    return rect
                }
                let bottom = (nextY.max() ?? top + headerHeight) - 6 + 18
                defer { top = bottom }
                return SectionGeometry(top: top, bottom: bottom, frames: frames)
            }
        }
    }

    func frame(id: String, columns: CGFloat) -> CGRect? {
        guard let whereAt = locations[id] else { return nil }
        let blend = blend(for: columns)
        let first = sections[blend.lower][whereAt.section].frames[whereAt.item]
        let second = sections[blend.upper][whereAt.section].frames[whereAt.item]
        return interpolate(first, second, blend.part)
    }

    func height(columns: CGFloat) -> CGFloat {
        guard !groups.isEmpty else { return 0 }
        let blend = blend(for: columns)
        let last = groups.count - 1
        return mix(sections[blend.lower][last].bottom, sections[blend.upper][last].bottom, blend.part) + 4
    }

    func group(at y: CGFloat, columns: CGFloat) -> PhotoGalleryWeekGroup? {
        let blend = blend(for: columns)
        // Section starts stay ordered as the grid moves between column counts.
        var first = 0
        var last = groups.count
        while first < last {
            let middle = (first + last) / 2
            let top = mix(sections[blend.lower][middle].top,
                          sections[blend.upper][middle].top, blend.part)
            if top <= y { first = middle + 1 }
            else { last = middle }
        }
        return first > 0 ? groups[first - 1] : nil
    }

    func visibleGroups(columns: CGFloat, from start: CGFloat, to end: CGFloat) -> [VisibleGroup] {
        guard !groups.isEmpty else { return [] }
        let blend = blend(for: columns)
        return groups.indices.compactMap { index in
            let first = sections[blend.lower][index]
            let second = sections[blend.upper][index]
            let top = mix(first.top, second.top, blend.part)
            let bottom = mix(first.bottom, second.bottom, blend.part)
            guard bottom >= start, top <= end else { return nil }
            let group = groups[index]
            let cells = group.items.indices.compactMap { item -> Cell? in
                let rect = interpolate(first.frames[item], second.frames[item], blend.part)
                guard rect.maxY >= start, rect.minY <= end else { return nil }
                return Cell(item: group.items[item], rect: rect)
            }
            return VisibleGroup(group: group, top: top, cells: cells)
        }
    }

    private func blend(for columns: CGFloat) -> (lower: Int, upper: Int, part: CGFloat) {
        let value = min(3, max(1, columns)) - 1
        let lower = Int(value)
        return (lower, min(lower + 1, 2), value - CGFloat(lower))
    }

    private func mix(_ first: CGFloat, _ second: CGFloat, _ part: CGFloat) -> CGFloat {
        first + (second - first) * part
    }

    private func interpolate(_ first: CGRect, _ second: CGRect, _ part: CGFloat) -> CGRect {
        CGRect(x: mix(first.minX, second.minX, part), y: mix(first.minY, second.minY, part),
               width: mix(first.width, second.width, part), height: mix(first.height, second.height, part))
    }
}

struct PhotoPreviewSelection: Identifiable {
    let id = UUID()
    let startID: String
    let batchIDs: Set<String>
    var browsesBySwiping = false
}

private struct PhotoGalleryWeekGroup: Identifiable {
    let id: String
    let label: String
    let items: [PhotoMapItem]
    let start: Date?
    let end: Date?
    let rangeID: UUID?
    var isCustom: Bool { rangeID != nil }

    init(id: String, label: String, items: [PhotoMapItem], start: Date? = nil, end: Date? = nil, rangeID: UUID? = nil) {
        self.id = id
        self.label = label
        self.items = items
        self.start = start
        self.end = end
        self.rangeID = rangeID
    }
}

private struct PhotoGalleryDateRange: Codable, Equatable, Identifiable {
    let id: UUID
    let start: Date
    let end: Date
}

@MainActor
@Observable
private final class PhotoGalleryDateRangeStore {
    private(set) var ranges: [PhotoGalleryDateRange] = []
    private(set) var storageError: String?
    private let fileURL: URL
    private var writable = true

    init() {
        let directory = URL.applicationSupportDirectory.appending(path: "PhotoGalleryDateRanges", directoryHint: .isDirectory)
        fileURL = directory.appending(path: "ranges.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                ranges = try JSONDecoder().decode([PhotoGalleryDateRange].self, from: Data(contentsOf: fileURL))
            }
        } catch {
            writable = false
            storageError = "无法读取自定义日期范围，原记录不会被覆盖。\n\(error.localizedDescription)"
        }
    }

    func save(id: UUID?, start: Date, end: Date) throws {
        let calendar = PhotoGalleryCalendar.value
        let start = calendar.startOfDay(for: start)
        let end = calendar.startOfDay(for: end)
        guard start <= end else { throw PhotoReviewError.message("结束日期不能早于开始日期。") }
        guard !ranges.contains(where: { range in
            range.id != id && start <= range.end && range.start <= end
        }) else { throw PhotoReviewError.message("这段日期与另一段自定义范围重叠，请调整后重试。") }
        var next = ranges.filter { $0.id != id }
        next.append(PhotoGalleryDateRange(id: id ?? UUID(), start: start, end: end))
        try commit(next.sorted { $0.start > $1.start })
    }

    func remove(_ id: UUID) throws {
        try commit(ranges.filter { $0.id != id })
    }

    private func commit(_ next: [PhotoGalleryDateRange]) throws {
        guard writable else { throw PhotoReviewError.message(storageError ?? "日期范围记录暂不可写。") }
        try JSONEncoder().encode(next).write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        ranges = next
    }
}

private struct PhotoGalleryDateRangeEditor: View {
    let group: PhotoGalleryWeekGroup
    let photos: [PhotoMapItem]
    let store: PhotoGalleryDateRangeStore
    @Environment(\.dismiss) private var dismiss
    @State private var start: Date
    @State private var end: Date
    @State private var errorMessage: String?

    init(group: PhotoGalleryWeekGroup, photos: [PhotoMapItem], store: PhotoGalleryDateRangeStore) {
        self.group = group
        self.photos = photos
        self.store = store
        _start = State(initialValue: group.start ?? Date())
        _end = State(initialValue: group.end ?? Date())
    }

    private var includedCount: Int {
        photos.filter { photo in
            photo.date.map { PhotoGalleryCalendar.contains($0, start: PhotoGalleryCalendar.value.startOfDay(for: start), end: PhotoGalleryCalendar.value.startOfDay(for: end)) } ?? false
        }.count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("开始日期", selection: $start, displayedComponents: .date)
                    DatePicker("结束日期", selection: $end, displayedComponents: .date)
                } header: {
                    Text("照片时间范围")
                } footer: {
                    Text("\(PhotoGalleryCalendar.label(start: start, end: end)) · 当前地点预计包含 \(includedCount) 项")
                }
                Section {
                    Text("保存后，该日期内的照片会移入这个分组；不在范围内的照片回到默认按周分组。新加入相册的照片也会按拍摄日期归组。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let rangeID = group.rangeID {
                    Section {
                        Button("恢复按周分组") {
                            do { try store.remove(rangeID); dismiss() }
                            catch { errorMessage = error.localizedDescription }
                        }
                    }
                }
            }
            .environment(\.calendar, PhotoGalleryCalendar.value)
            .environment(\.timeZone, PhotoGalleryCalendar.value.timeZone)
            .navigationTitle("调整日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try store.save(id: group.rangeID, start: start, end: end); dismiss() }
                        catch { errorMessage = error.localizedDescription }
                    }
                    .disabled(start > end || includedCount == 0)
                }
            }
            .alert("无法保存日期范围", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("知道了", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }
}

private enum PhotoGalleryCalendar {
    static var value: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        calendar.firstWeekday = 2
        return calendar
    }

    static func label(start: Date, end: Date) -> String {
        let calendar = value
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy年M月d日"
        let first = formatter.string(from: start)
        if calendar.isDate(start, inSameDayAs: end) { return first }
        if calendar.isDate(start, equalTo: end, toGranularity: .month) {
            formatter.dateFormat = "d日"
        } else if calendar.isDate(start, equalTo: end, toGranularity: .year) {
            formatter.dateFormat = "M月d日"
        }
        return "\(first)–\(formatter.string(from: end))"
    }

    static func contains(_ date: Date, start: Date, end: Date) -> Bool {
        guard let afterEnd = value.date(byAdding: .day, value: 1, to: end) else { return false }
        return date >= start && date < afterEnd
    }
}

private enum PhotoGalleryWeekGrouping {
    private struct DatedItem {
        let item: PhotoMapItem
        let date: Date
        let weekStart: Date
    }

    static func groups(from items: [PhotoMapItem], customRanges: [PhotoGalleryDateRange]) -> [PhotoGalleryWeekGroup] {
        let calendar = PhotoGalleryCalendar.value

        let datedItems = items.compactMap { item -> DatedItem? in
            guard let date = item.date,
                  let week = calendar.dateInterval(of: .weekOfYear, for: date) else { return nil }
            return DatedItem(item: item, date: date, weekStart: week.start)
        }

        func sortedPhotos(_ entries: [DatedItem]) -> [PhotoMapItem] {
            entries.sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.item.id < $1.item.id
            }.map(\.item)
        }

        var remaining = datedItems
        var groups: [PhotoGalleryWeekGroup] = []
        for range in customRanges.sorted(by: { $0.start > $1.start }) {
            let matches = remaining.filter { PhotoGalleryCalendar.contains($0.date, start: range.start, end: range.end) }
            guard !matches.isEmpty else { continue }
            groups.append(PhotoGalleryWeekGroup(
                id: "custom-\(range.id.uuidString)",
                label: PhotoGalleryCalendar.label(start: range.start, end: range.end),
                items: sortedPhotos(matches), start: range.start, end: range.end, rangeID: range.id))
            let claimed = Set(matches.map { $0.item.id })
            remaining.removeAll { claimed.contains($0.item.id) }
        }

        groups += Dictionary(grouping: remaining, by: \.weekStart)
            .sorted { $0.key > $1.key }
            .map { weekStart, entries in
                let weekEnd = calendar.date(byAdding: .day, value: 6, to: weekStart) ?? weekStart
                return PhotoGalleryWeekGroup(
                    id: "week-\(weekStart.timeIntervalSince1970)",
                    label: PhotoGalleryCalendar.label(start: weekStart, end: weekEnd),
                    items: sortedPhotos(entries), start: weekStart, end: weekEnd)
            }

        groups.sort {
            let left = $0.items.first?.date ?? .distantPast
            let right = $1.items.first?.date ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }

        let unknown = items.filter { $0.date == nil }.sorted { $0.id < $1.id }
        if !unknown.isEmpty {
            groups.append(PhotoGalleryWeekGroup(id: "unknown", label: "日期未知", items: unknown))
        }
        return groups
    }
}

@MainActor
@Observable
final class PhotoThumbnailCache {
    static func key(for item: PhotoMapItem, ratio: CGFloat) -> String {
        "\(item.id)/\(item.modifiedAt?.timeIntervalSinceReferenceDate ?? 0)/\(ratio)"
    }

    static func targetSize(length: CGFloat, ratio: CGFloat) -> CGSize {
        CGSize(width: ceil(min(length, length * ratio)), height: ceil(min(length, length / ratio)))
    }

    final class Thumbnail {
        let image: UIImage
        let pixelLength: CGFloat

        init(image: UIImage, pixelLength: CGFloat) {
            self.image = image
            self.pixelLength = pixelLength
        }
    }

    @ObservationIgnored private let images = NSCache<NSString, Thumbnail>()
    private(set) var revision = 0

    init() {
        images.totalCostLimit = 160 * 1024 * 1024
    }

    subscript(key: String) -> Thumbnail? {
        _ = revision
        return images.object(forKey: key as NSString)
    }

    func insert(_ thumbnail: Thumbnail, for key: String) {
        guard (self[key]?.pixelLength ?? 0) < thumbnail.pixelLength else { return }
        let bitmap = thumbnail.image.cgImage
        let cost = bitmap.map { $0.bytesPerRow * $0.height } ?? 0
        images.setObject(thumbnail, forKey: key as NSString, cost: cost)
        revision &+= 1
    }

    @MainActor
    func preload(_ items: ArraySlice<PhotoMapItem>, length: CGFloat = 768) async {
        for item in items {
            guard !Task.isCancelled else { return }
            let ratio = item.galleryAspectRatio
            let key = Self.key(for: item, ratio: ratio)
            guard (self[key]?.pixelLength ?? 0) < length,
                  let image = await PhotoLibraryImages.image(
                    id: item.id, targetSize: Self.targetSize(length: length, ratio: ratio), allowsNetwork: false
                  ), !Task.isCancelled else { continue }
            insert(Thumbnail(image: image, pixelLength: length), for: key)
        }
    }
}

struct PhotoAssetThumbnail: View {
    let item: PhotoMapItem
    var aspectRatio: CGFloat = 1
    var cache: PhotoThumbnailCache? = nil
    var preloadsNearViewportOnly = false
    var galleryColumns: Int? = nil
    var galleryViewport: CGSize = .zero
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var imageItemID: String?
    @State private var isNearViewport = false

    private var thumbnailKey: String {
        PhotoThumbnailCache.key(for: item, ratio: aspectRatio)
    }

    var body: some View {
        BrandTheme.pine.opacity(0.12)
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    let width = ceil(geometry.size.width * displayScale)
                    let height = ceil(geometry.size.height * displayScale)
                    let pixelLength = max(width, height)
                    let targetLength = galleryColumns.flatMap { columns -> CGFloat? in
                        guard galleryViewport.width > 0 else { return nil }
                        let cellWidth = max(1, (galleryViewport.width - 8 - CGFloat(columns - 1) * 6) / CGFloat(columns))
                        return max(cellWidth, cellWidth / aspectRatio) * displayScale
                    } ?? pixelLength
                    let requestLength = cache == nil ? targetLength : min(2048, max(768, ceil(targetLength / 128) * 128))
                    let cached = cache?[thumbnailKey]
                    let loadsImage = !preloadsNearViewportOnly || isNearViewport
                    Group {
                        if let thumbnail = cached?.image ?? (imageItemID == item.id ? image : nil) {
                            Image(uiImage: thumbnail).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo").foregroundStyle(BrandTheme.pine.opacity(0.65))
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .onGeometryChange(for: Bool.self) { proxy in
                        guard preloadsNearViewportOnly else { return true }
                        guard galleryViewport.height > 0 else { return true }
                        let frame = proxy.frame(in: .named("photoGrid"))
                        let viewportHeight = galleryViewport.height
                        return frame.height > 0 && frame.maxY > -viewportHeight && frame.minY < viewportHeight * 2
                    } action: { isNearViewport = $0 }
                    .task(id: "\(thumbnailKey)/\(requestLength)/\(loadsImage)") {
                        guard loadsImage, width > 0, height > 0 else { return }
                        if let cache {
                            if let cached = cache[thumbnailKey] {
                                image = cached.image
                                imageItemID = item.id
                            }
                            guard !Task.isCancelled, (cache[thumbnailKey]?.pixelLength ?? 0) < requestLength else { return }
                        }
                        let size = PhotoThumbnailCache.targetSize(length: requestLength, ratio: aspectRatio)
                        var loaded: UIImage?
                        for attempt in 0..<2 {
                            loaded = await PhotoLibraryImages.image(id: item.id, targetSize: size)
                            guard !Task.isCancelled else { return }
                            if loaded != nil { break }
                            if attempt == 0 { try? await Task.sleep(for: .milliseconds(400)) }
                        }
                        guard let loaded else {
                            if galleryColumns != nil {
                                PhotoGalleryTrace.record("thumbnail.failed", "target=\(requestLength)", duringZoom: true)
                            }
                            return
                        }
                        if galleryColumns != nil {
                            PhotoGalleryTrace.record("thumbnail.loaded", "target=\(requestLength) pixels=\(loaded.cgImage?.width ?? 0)x\(loaded.cgImage?.height ?? 0)", duringZoom: true)
                        }
                        cache?.insert(.init(image: loaded, pixelLength: requestLength), for: thumbnailKey)
                        image = loaded
                        imageItemID = item.id
                    }
                }
            }
    }
}

private struct PhotoGridVideoPreview: UIViewRepresentable {
    let id: String

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.preview(id: id)
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.stop()
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var loadTask: Task<Void, Never>?
        private var looper: AVPlayerLooper?
        private var currentID: String?

        func preview(id: String) {
            guard currentID != id else { return }
            stop()
            currentID = id
            loadTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled,
                      let item = await PhotoLibraryImages.playerItem(id: id, allowsNetwork: false),
                      !Task.isCancelled, let self else { return }
                let player = AVQueuePlayer()
                player.isMuted = true
                looper = AVPlayerLooper(player: player, templateItem: item)
                playerLayer.player = player
                player.play()
            }
        }

        func stop() {
            loadTask?.cancel()
            loadTask = nil
            playerLayer.player?.pause()
            looper?.disableLooping()
            playerLayer.player = nil
            looper = nil
            currentID = nil
        }
    }
}

private struct PhotoZoomPracticeTitle: View {
    let title: String
    let handsApart: Bool
    let reduceMotion: Bool

    var body: some View {
        Text(title)
            .font(.custom("NotoSerifSC-Medium", size: 25, relativeTo: .title2))
            .foregroundStyle(BrandTheme.rice)
            .shadow(color: BrandTheme.cinnabar, radius: 0, x: -1.5)
            .shadow(color: BrandTheme.cinnabar, radius: 0, x: 1.5)
            .shadow(color: BrandTheme.cinnabar, radius: 0, y: -1.5)
            .shadow(color: BrandTheme.cinnabar, radius: 0, y: 1.5)
            .shadow(color: BrandTheme.ink.opacity(0.85), radius: 9, y: 3)
            .scaleEffect(reduceMotion ? 1 : (handsApart ? 1.14 : 0.88))
            .padding(.horizontal, 24)
            .accessibilityLabel(title)
    }
}

private struct PhotoSwipeTint: View {
    let isLeft: Bool
    let progress: CGFloat

    var body: some View {
        LinearGradient(
            colors: isLeft ? [BrandTheme.cinnabar.opacity(0.72), .clear] :
                [.clear, BrandTheme.pine.opacity(0.65)],
            startPoint: .leading, endPoint: .trailing)
            .blur(radius: 12)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .opacity(progress * 0.78)
            .allowsHitTesting(false)
    }
}

private struct PhotoSwipeActions: View {
    let width: CGFloat
    let offset: CGFloat
    let progress: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack {
            actionIcon("arrow.right", color: BrandTheme.pine)
                .opacity(offset > 12 ? progress : 0)
        }
        .padding(.horizontal, min(12, width * 0.08))
        .frame(width: width, alignment: .leading)
        .overlay(alignment: .trailing) {
            deleteGlass.padding(.trailing, min(12, width * 0.08))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var deleteGlass: some View {
        let inset = min(12, width * 0.08)
        let exposed = max(0, min(width - 2 * inset, -offset - inset))
        let height = min(42, width * 0.34, exposed)
        return Image(systemName: "trash")
            .font(.system(size: min(20, width * 0.17), weight: .semibold))
            .foregroundStyle(BrandTheme.cinnabar.opacity(0.82))
            .scaleEffect(0.3 + progress * 0.7)
            .frame(width: exposed, height: height)
            .background { deleteGlassShell }
            .opacity(offset < 0 ? min(1, exposed / 18) * progress : 0)
    }

    @ViewBuilder
    private var deleteGlassShell: some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            Capsule().fill(.clear)
                .glassEffect(.clear, in: Capsule())
        } else {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay { Capsule().fill(BrandTheme.rice.opacity(reduceTransparency ? 1 : 0.22)) }
                .overlay { Capsule().strokeBorder(.white.opacity(0.65), lineWidth: 0.75) }
        }
    }

    private func actionIcon(_ symbol: String, color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: min(20, width * 0.17), weight: .semibold))
            .foregroundStyle(color)
            .frame(width: min(42, width * 0.34), height: min(42, width * 0.34))
            .background(BrandTheme.rice, in: Circle())
            .scaleEffect(0.3 + progress * 0.7)
    }
}

private struct PhotoSwipeSurface<Content: View>: View {
    let size: CGSize
    let isEnabled: Bool
    let demonstrationOffset: CGFloat
    let onInteraction: () -> Void
    let onLeft: () -> Bool
    let onRight: () -> Bool
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag = CGSize.zero
    @State private var flightY: CGFloat = 0
    @State private var isFlying = false
    @State private var opacity: Double = 1

    init(size: CGSize, isEnabled: Bool = true, demonstrationOffset: CGFloat = 0,
         onInteraction: @escaping () -> Void = {},
         onLeft: @escaping () -> Bool,
         onRight: @escaping () -> Bool = { false },
         @ViewBuilder content: () -> Content) {
        self.size = size
        self.isEnabled = isEnabled
        self.demonstrationOffset = demonstrationOffset
        self.onInteraction = onInteraction
        self.onLeft = onLeft
        self.onRight = onRight
        self.content = content()
    }

    private var threshold: CGFloat { max(36, min(88, size.width * 0.28)) }
    private var displayOffset: CGFloat { drag == .zero && !isFlying ? demonstrationOffset : drag.width }
    private var progress: CGFloat { min(1, abs(displayOffset) / threshold) }
    private var isLeft: Bool { displayOffset < 0 }

    var body: some View {
        ZStack {
            PhotoSwipeActions(width: size.width, offset: displayOffset, progress: progress)
            content
                .overlay {
                    PhotoSwipeTint(isLeft: isLeft, progress: progress)
                }
                .rotationEffect(.degrees(reduceMotion ? 0 : Double(max(-1, min(1, displayOffset / max(1, size.width)))) * 9
                    + (isFlying ? (isLeft ? -8 : 8) : 0)),
                    anchor: isLeft ? .bottomTrailing : .bottomLeading)
                .offset(x: displayOffset, y: drag.height * 0.1 + flightY)
                .opacity(opacity)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .modifier(PhotoHorizontalDrag(isEnabled: isEnabled && !isFlying, update: updateDrag))
        .onChange(of: isEnabled) { _, enabled in
            if !enabled && !isFlying { reset() }
        }
    }

    private func updateDrag(_ translation: CGSize, state: UIGestureRecognizer.State) {
        guard !isFlying else { return }
        switch state {
        case .began, .changed:
            guard isEnabled else { return }
            onInteraction()
            drag = translation
        case .ended:
            guard isEnabled, drag != .zero, abs(translation.width) >= threshold,
                  abs(translation.width) > abs(translation.height) * 1.2 else { reset(); return }
            onInteraction()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            isFlying = true
            let left = translation.width < 0
            withAnimation(.easeIn(duration: 0.28)) {
                drag.width = left ? -(size.width + 150) : size.width + 150
                flightY = size.height * 0.35
            } completion: {
                if left ? onLeft() : onRight() { return }
                opacity = 0
                drag = .zero
                flightY = 0
                isFlying = false
                withAnimation(.easeOut(duration: 0.18)) { opacity = 1 }
            }
        case .cancelled, .failed:
            reset()
        default:
            break
        }
    }

    private func reset() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            drag = .zero
            flightY = 0
        }
    }
}

private struct PhotoHorizontalDrag: ViewModifier {
    let isEnabled: Bool
    var allowsVerticalScrollSimultaneously = true
    let update: (CGSize, UIGestureRecognizer.State) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.gesture(PhotoHorizontalPan(isEnabled: isEnabled,
                                               allowsVerticalScrollSimultaneously: allowsVerticalScrollSimultaneously,
                                               update: update))
        } else if allowsVerticalScrollSimultaneously {
            content.simultaneousGesture(horizontalDrag)
        } else {
            content.gesture(horizontalDrag)
        }
    }

    private var horizontalDrag: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .global)
            .onChanged { value in
                guard isEnabled, abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
                update(value.translation, .changed)
            }
            .onEnded { value in update(value.translation, .ended) }
    }
}

@available(iOS 18, *)
private struct PhotoHorizontalPan: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let allowsVerticalScrollSimultaneously: Bool
    let update: (CGSize, UIGestureRecognizer.State) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(allowsVerticalScrollSimultaneously: allowsVerticalScrollSimultaneously)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
        context.coordinator.allowsVerticalScrollSimultaneously = allowsVerticalScrollSimultaneously
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let offset = recognizer.translation(in: recognizer.view?.window)
        update(CGSize(width: offset.x, height: offset.y), recognizer.state)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var allowsVerticalScrollSimultaneously: Bool

        init(allowsVerticalScrollSimultaneously: Bool) {
            self.allowsVerticalScrollSimultaneously = allowsVerticalScrollSimultaneously
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view?.window)
            return abs(velocity.x) > abs(velocity.y) * 1.2
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            allowsVerticalScrollSimultaneously && other.view is UIScrollView && other is UIPanGestureRecognizer
        }
    }
}

private struct PhotoSwipePracticeCard: View {
    let imageName: String
    let size: CGSize
    var direction: CGFloat = -1
    let onSwipe: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var demonstrationOffset: CGFloat = 0
    @State private var userIsDragging = false

    var body: some View {
        PhotoSwipeSurface(size: size, demonstrationOffset: userIsDragging ? 0 : demonstrationOffset,
                          onInteraction: {
            userIsDragging = true
            demonstrationOffset = 0
        }, onLeft: {
            guard direction < 0 else { return false }
            onSwipe(); return true
        }, onRight: {
            guard direction > 0 else { return false }
            onSwipe(); return true
        }) {
            Image(imageName)
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .overlay {
            if !reduceMotion && !userIsDragging {
                VStack(spacing: max(2, min(6, size.height * 0.04))) {
                    Text(direction < 0 ? "👈" : "👉")
                        .font(.system(size: min(54, size.width * 0.34)))
                        .scaleEffect(0.8 + abs(demonstrationOffset) / max(1, size.width) * 0.65)
                    Text(direction < 0 ? "左滑删除" : "右滑修图")
                        .font(.system(size: min(15, max(10, size.width * 0.12)), weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                    .foregroundStyle(.white)
                    .position(x: size.width * 0.52 + demonstrationOffset,
                              y: size.height * 0.53)
                    .shadow(color: .black.opacity(0.8), radius: 5, y: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                if userIsDragging {
                    do { try await Task.sleep(for: .seconds(2)) }
                    catch { break }
                    userIsDragging = false
                }
                demonstrationOffset = 0
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    guard !userIsDragging else { continue }
                    withAnimation(.easeInOut(duration: 0.85)) {
                        demonstrationOffset = direction * min(74, size.width * 0.32)
                    }
                    try await Task.sleep(for: .milliseconds(1100))
                    guard !userIsDragging else { continue }
                    withAnimation(.easeOut(duration: 0.45)) { demonstrationOffset = 0 }
                    try await Task.sleep(for: .milliseconds(600))
                } catch { break }
            }
        }
        .accessibilityLabel("练习照片")
        .accessibilityAction(named: direction < 0 ? "左滑删除" : "右滑修图") { onSwipe() }
    }
}

private enum GallerySinglePhotoLayout {
    static let returnThreshold: CGFloat = 0.85
    static let incomingScale: CGFloat = 0.96

    static func frame(for item: PhotoMapItem, in size: CGSize) -> CGRect {
        let ratio = item.galleryAspectRatio
        let width = min(size.width * 0.91, size.height * 0.72 * ratio)
        let height = width / ratio
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }

    static func destination(in photos: [PhotoMapItem], after index: Int, swipingLeft: Bool) -> PhotoMapItem? {
        if photos.indices.contains(index + 1) { return photos[index + 1] }
        if swipingLeft, photos.indices.contains(index - 1) { return photos[index - 1] }
        return nil
    }
}

private struct LocalPhotoViewer: View {
    let items: [PhotoMapItem]
    let start: PhotoPreviewSelection
    let place: String
    let review: PhotoReviewStore
    let practicesZoomOut: Bool
    let thumbnailCache: PhotoThumbnailCache?
    let hasPinchTransition: Bool
    let undoDestination: PhotoMapItem?
    let undoPhotos: ((CGSize) -> AnyView)?
    let onClose: ((String) -> Void)?
    let onPinch: ((String, CGFloat, Bool, Bool) -> Void)?
    let onSwipeBackdropChange: (PhotoMapItem?) -> Void
    let onSwipeBusyChange: (Bool) -> Void
    let onRightSwipe: (PhotoMapItem) -> Void
    let onCurrentItemChange: (String) -> Void
    @Environment(AccountSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentID: String
    @State private var pageID: String?
    @State private var translation = CGSize.zero
    @State private var singleSwipeDrag = CGSize.zero
    @State private var isSingleSwipeFlying = false
    @State private var singleSwipeHandoff: PhotoMapItem?
    @State private var actions: PhotoActionSelection?
    @State private var showsInfo = false
    @State private var manager = false
    @State private var message: String?
    @State private var feedback: String?
    @GestureState private var pinchInProgress = false
    @State private var practiceHandsApart = true
    @State private var showsComments = false
    @State private var shareFile: PhotoShareFile?
    @State private var sharedURL: URL?
    @State private var isPreparingShare = false

    init(items: [PhotoMapItem], start: PhotoPreviewSelection, place: String,
         review: PhotoReviewStore, practicesZoomOut: Bool = false,
         thumbnailCache: PhotoThumbnailCache? = nil, hasPinchTransition: Bool = false,
         undoDestination: PhotoMapItem? = nil,
         undoPhotos: ((CGSize) -> AnyView)? = nil,
         onClose: ((String) -> Void)? = nil,
         onPinch: ((String, CGFloat, Bool, Bool) -> Void)? = nil,
         onSwipeBusyChange: @escaping (Bool) -> Void = { _ in },
         onRightSwipe: @escaping (PhotoMapItem) -> Void = { _ in },
         onSwipeBackdropChange: @escaping (PhotoMapItem?) -> Void = { _ in },
         onCurrentItemChange: @escaping (String) -> Void = { _ in }) {
        self.items = items
        self.start = start
        self.place = place
        self.review = review
        self.practicesZoomOut = practicesZoomOut
        self.thumbnailCache = thumbnailCache
        self.hasPinchTransition = hasPinchTransition
        self.undoDestination = undoDestination
        self.undoPhotos = undoPhotos
        self.onClose = onClose
        self.onPinch = onPinch
        self.onSwipeBusyChange = onSwipeBusyChange
        self.onRightSwipe = onRightSwipe
        self.onSwipeBackdropChange = onSwipeBackdropChange
        self.onCurrentItemChange = onCurrentItemChange
        _currentID = State(initialValue: start.startID)
        _pageID = State(initialValue: start.browsesBySwiping ? start.startID : nil)
    }

    private var visible: [PhotoMapItem] {
        items.filter { !review.deletedIDs.contains($0.id) && !review.isExcluded($0) && !review.isPending($0.id) }
    }
    private func close() {
        if let onClose { onClose(currentID) }
        else { dismiss() }
    }
    private var browsing: [PhotoMapItem] { start.batchIDs.isEmpty ? visible : visible.filter { start.batchIDs.contains($0.id) } }
    private var item: PhotoMapItem? { browsing.first { $0.id == currentID } }
    private var targets: [PhotoMapItem] { start.batchIDs.isEmpty ? item.map { [$0] } ?? [] : browsing }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if start.browsesBySwiping { Color.clear.contentShape(Rectangle()) }
                else { Color.black.ignoresSafeArea() }
                if start.browsesBySwiping {
                    singlePhotoContent(size: geometry.size)
                } else if let item {
                    PhotoSwipeSurface(size: geometry.size, isEnabled: !pinchInProgress, onLeft: {
                        do { try review.stage(targets); return true }
                        catch { message = error.localizedDescription; return false }
                    }) {
                    PhotoReviewMedia(item: item, active: actions == nil && !showsInfo && !manager)
                        .padding(.top, 60).padding(.bottom, 150)
                        .simultaneousGesture(DragGesture(minimumDistance: 20).onChanged { value in
                            guard !pinchInProgress else { return }
                            guard value.startLocation.y > 60, value.startLocation.y < geometry.size.height - (item.isVideo ? 205 : 150) else { return }
                            guard abs(value.translation.height) > abs(value.translation.width) * 1.3 else { return }
                            translation = value.translation
                        }.onEnded { value in
                            guard !pinchInProgress else { translation = .zero; return }
                            guard translation != .zero else { return }
                            let delta = value.translation
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { translation = .zero }
                            switch PhotoPreviewGesture.action(translation: delta, width: geometry.size.width) {
                            case .stage, .actions: break
                            case .info: showsInfo = true
                            case .close: close()
                            case nil: break
                            }
                        })
                    }
                } else {
                    ContentUnavailableView("照片已移除或从地点剔除", systemImage: "photo.badge.exclamationmark", description: Text("返回地图可继续浏览；剔除项可在「整理」中恢复。"))
                        .foregroundStyle(.white)
                }
                if !start.browsesBySwiping {
                    VStack {
                        HStack {
                            Button { close() } label: { Image(systemName: "xmark") }.accessibilityLabel("关闭预览")
                            Spacer()
                            Text(item?.date?.formatted(date: .abbreviated, time: .omitted) ?? "地点照片").font(.subheadline)
                            Spacer()
                            Button { manager = true } label: { Label("\(review.pending.count)", systemImage: "tray.full") }.accessibilityLabel("查看待删除清单")
                        }
                        Spacer()
                        controls
                    }.padding(16).foregroundStyle(.white).buttonStyle(.bordered)
                }
            }
        }
        .simultaneousGesture(MagnifyGesture(minimumScaleDelta: 0.01)
            .updating($pinchInProgress) { _, active, _ in active = true }
            .onChanged { value in
                onPinch?(currentID, value.magnification, false, false)
            }
            .onEnded { value in
                onPinch?(currentID, value.magnification, true, false)
            }, isEnabled: start.browsesBySwiping && !isSingleSwipeFlying && singleSwipeHandoff == nil && undoDestination == nil)
        .onChange(of: pinchInProgress) { _, active in
            if active { singleSwipeDrag = .zero }
            guard !active else { return }
            Task { @MainActor in
                if !pinchInProgress { onPinch?(currentID, 1, false, true) }
            }
        }
        .onAppear { onCurrentItemChange(currentID) }
        .onChange(of: isSingleSwipeFlying || singleSwipeHandoff != nil || pinchInProgress || singleSwipeDrag != .zero) { _, busy in
            onSwipeBusyChange(busy)
        }
        .onChange(of: undoDestination?.id) { _, _ in
            guard let undoDestination else { return }
            alignSinglePhotoPager(to: undoDestination)
        }
        .onDisappear {
            if isSingleSwipeFlying { onSwipeBackdropChange(nil) }
            isSingleSwipeFlying = false
            singleSwipeDrag = .zero
            singleSwipeHandoff = nil
            onSwipeBusyChange(false)
        }
        .task(id: practicesZoomOut) {
            guard practicesZoomOut, !reduceMotion else { return }
            while !Task.isCancelled {
                practiceHandsApart = true
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    withAnimation(.easeInOut(duration: 0.75)) { practiceHandsApart = false }
                    try await Task.sleep(for: .milliseconds(1050))
                } catch { break }
            }
        }
        .onChange(of: pageID) { _, id in
            if let id, id != currentID, !pinchInProgress, !hasPinchTransition,
               !isSingleSwipeFlying, undoDestination == nil {
                singleSwipeDrag = .zero
                showPhoto(id)
            }
        }
        .statusBarHidden(!start.browsesBySwiping)
        .sheet(item: $actions) { PhotoActionsScreen(selection: $0, store: review) }
        .sheet(isPresented: $manager) { PhotoReviewManager(store: review) }
        .sheet(isPresented: $showsComments) {
            if let item {
                PhotoCommentsSheet(itemID: item.id, store: review)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(item: $shareFile, onDismiss: {
            if let sharedURL { try? FileManager.default.removeItem(at: sharedURL) }
            sharedURL = nil
        }) { file in
            PhotoShareSheet(url: file.url)
        }
        .sheet(isPresented: $showsInfo) {
            NavigationStack {
                Form {
                    Text(place)
                    if let item {
                        LabeledContent("类型", value: item.isVideo ? "视频" : "照片")
                        LabeledContent("拍摄时间", value: item.date?.formatted() ?? "未知")
                        if let duration = item.durationLabel { LabeledContent("时长", value: duration) }
                        Text(start.browsesBySwiping
                             ? "左滑暂存删除 · 右滑下一张\n上滑下一张 · 下滑上一张 · 双指捏合返回单列"
                             : "上滑查看信息 · 下滑关闭预览\n左滑暂存删除 · 右滑打开照片操作")
                            .font(.caption)
                    }
                }.navigationTitle("照片信息").toolbar { Button("完成") { showsInfo = false } }
            }.presentationDetents([.medium, .large])
        }
        .onChange(of: browsing) { old, new in
            guard !isSingleSwipeFlying, undoDestination == nil,
                  !new.contains(where: { $0.id == currentID }) else { return }
            let index = old.firstIndex { $0.id == currentID } ?? 0
            singleSwipeDrag = .zero
            alignSinglePhotoPager(to: new.isEmpty ? nil : new[min(index, new.count - 1)])
        }
        .alert("地点照片", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("知道了", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }

    private func singlePhotoContent(size: CGSize) -> some View {
        ZStack {
            singlePhotoPager(size: size)
                .opacity(hasPinchTransition || (undoDestination != nil && !reduceMotion) ? 0 : 1)
                .allowsHitTesting(undoDestination == nil)
                .accessibilityHidden(hasPinchTransition || undoDestination != nil)
            if undoDestination != nil { undoPhotos?(size) }
            singlePhotoChrome
                .opacity(hasPinchTransition ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hasPinchTransition)
                .allowsHitTesting(!hasPinchTransition)
                .accessibilityHidden(hasPinchTransition)
            if practicesZoomOut && !hasPinchTransition && undoDestination == nil {
                PhotoZoomPracticeTitle(title: "双指捏合返回单列",
                                       handsApart: practiceHandsApart,
                                       reduceMotion: reduceMotion)
                    .allowsHitTesting(false)
                if !reduceMotion {
                    GeometryReader { geometry in
                        Text("👉")
                            .position(x: practiceHandsApart ? geometry.size.width * 0.17 : geometry.size.width * 0.38,
                                      y: practiceHandsApart ? geometry.size.height * 0.78 : geometry.size.height * 0.60)
                        Text("👉")
                            .rotationEffect(.degrees(180))
                            .position(x: practiceHandsApart ? geometry.size.width * 0.83 : geometry.size.width * 0.62,
                                      y: practiceHandsApart ? geometry.size.height * 0.22 : geometry.size.height * 0.40)
                    }
                    .font(.system(size: 58))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAction(.escape) { close() }
    }

    private func singlePhotoPager(size: CGSize) -> some View {
        let photos = browsing
        let currentIndex = photos.firstIndex { $0.id == currentID }
        let incoming = currentIndex.flatMap {
            GallerySinglePhotoLayout.destination(in: photos, after: $0, swipingLeft: singleSwipeDrag.width < 0)
        }
        let handoffID = singleSwipeHandoff?.id
        let loadedHandoffID = photos.contains(where: { $0.id == handoffID }) ? handoffID : nil
        return ScrollViewReader { scroll in
            ZStack {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(photos) { photo in
                            let awaitsHandoff = loadedHandoffID == photo.id
                            singlePhotoPage(photo, incoming: photo.id == currentID ? incoming : nil, size: size)
                                .frame(width: size.width, height: size.height)
                                .onGeometryChange(for: Bool.self) { geometry in
                                    awaitsHandoff && abs(geometry.frame(in: .named("singlePhotoPager")).minY) < 1
                                } action: { centered in
                                    if centered && singleSwipeHandoff?.id == photo.id { singleSwipeHandoff = nil }
                                }
                                .id(photo.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .frame(width: size.width, height: size.height)
                .coordinateSpace(name: "singlePhotoPager")
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: Binding(get: { pageID }, set: { id in
                    if !isSingleSwipeFlying && singleSwipeHandoff == nil && undoDestination == nil { pageID = id }
                }), anchor: .top)
                .opacity(singleSwipeHandoff == nil ? 1 : 0)
                .allowsHitTesting(!isSingleSwipeFlying && singleSwipeHandoff == nil)
                .accessibilityHidden(singleSwipeHandoff != nil)

                if let handoff = singleSwipeHandoff {
                    singlePhotoPoster(handoff, size: size)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .task(id: loadedHandoffID) {
                guard let id = loadedHandoffID else { return }
                // Insertion can change the lazy stack's estimated offset. Keep the poster
                // visible until the destination page reports that it fills the viewport.
                while !Task.isCancelled, singleSwipeHandoff?.id == id {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { scroll.scrollTo(id, anchor: .top) }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
    }

    private func singlePhotoPage(_ photo: PhotoMapItem, incoming: PhotoMapItem?, size: CGSize) -> some View {
        let isCurrent = photo.id == currentID
        let drag = isCurrent ? singleSwipeDrag : .zero
        let flying = isCurrent && isSingleSwipeFlying
        let rect = GallerySinglePhotoLayout.frame(for: photo, in: size)
        let progress = min(1, abs(drag.width) / max(1, size.width * 0.55))
        let feedbackProgress = flying ? 0 : min(1, abs(drag.width) / singleSwipeThreshold(for: rect.width))
        let tilt = reduceMotion ? 0 : 10 * progress * (drag.width < 0 ? -1 : 1)
        return ZStack {
            if let incoming {
                singlePhotoPoster(incoming, size: size)
                    .scaleEffect(flying || reduceMotion ? 1 : GallerySinglePhotoLayout.incomingScale)
                    .opacity(flying ? 1 : progress * 0.55)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            PhotoSwipeActions(width: rect.width, offset: drag.width, progress: feedbackProgress)
            PhotoReviewMedia(
                item: photo,
                active: (!photo.isVideo || isCurrent)
                    && actions == nil && !showsInfo && !manager && !showsComments && shareFile == nil,
                showsVideoPoster: true,
                posterCache: thumbnailCache
            )
            .frame(width: rect.width, height: rect.height)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay { PhotoSwipeTint(isLeft: drag.width < 0, progress: feedbackProgress) }
            .rotationEffect(.degrees(tilt))
            .offset(drag)
            .opacity(flying && reduceMotion ? 0 : 1)
            .contentShape(Rectangle())
            .modifier(PhotoHorizontalDrag(
                isEnabled: isCurrent && !pinchInProgress && !hasPinchTransition && !flying && undoDestination == nil,
                allowsVerticalScrollSimultaneously: false,
                update: { updateSingleSwipe($0, state: $1, photo: photo, size: size) }
            ))
        }
    }

    private func singlePhotoPoster(_ photo: PhotoMapItem, size: CGSize) -> some View {
        let rect = GallerySinglePhotoLayout.frame(for: photo, in: size)
        return PhotoAssetThumbnail(item: photo, aspectRatio: photo.galleryAspectRatio, cache: thumbnailCache)
            .frame(width: rect.width, height: rect.height)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func singleSwipeThreshold(for width: CGFloat) -> CGFloat {
        max(36, min(88, width * 0.28))
    }

    private func updateSingleSwipe(_ translation: CGSize, state: UIGestureRecognizer.State,
                                   photo: PhotoMapItem, size: CGSize) {
        guard photo.id == currentID, !isSingleSwipeFlying, !pinchInProgress, !hasPinchTransition,
              undoDestination == nil else { return }
        switch state {
        case .began, .changed:
            singleSwipeDrag = CGSize(width: translation.width, height: translation.height * 0.1)
        case .ended:
            let rect = GallerySinglePhotoLayout.frame(for: photo, in: size)
            guard singleSwipeDrag != .zero, abs(translation.width) >= singleSwipeThreshold(for: rect.width) else {
                resetSingleSwipe()
                return
            }
            let photos = browsing
            guard let index = photos.firstIndex(where: { $0.id == photo.id }) else {
                resetSingleSwipe()
                return
            }
            let left = translation.width < 0
            let incoming = GallerySinglePhotoLayout.destination(in: photos, after: index, swipingLeft: left)
            guard left || incoming != nil else {
                resetSingleSwipe()
                return
            }

            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.easeOut(duration: 0.17), completionCriteria: .removed) {
                isSingleSwipeFlying = true
                onSwipeBackdropChange(incoming)
                if !reduceMotion {
                    let edge = size.width / 2 + rect.width / 2 + rect.height * 0.09 + 2
                    singleSwipeDrag.width = left ? -edge : edge
                    singleSwipeDrag.height += size.height * 0.025
                }
            } completion: {
                finishSingleSwipe(photo, incoming: incoming, index: index, left: left)
            }
        case .cancelled, .failed:
            resetSingleSwipe()
        default:
            break
        }
    }

    private func finishSingleSwipe(_ photo: PhotoMapItem, incoming: PhotoMapItem?, index: Int, left: Bool) {
        guard isSingleSwipeFlying else { return }
        do {
            if left { try review.stage([photo]) }
        } catch {
            resetSingleSwipe()
            message = error.localizedDescription
            return
        }

        let photos = browsing
        let destination = incoming.flatMap { candidate in photos.first { $0.id == candidate.id } }
            ?? (photos.isEmpty ? nil : photos[min(index, photos.count - 1)])
        if !left, let destination, destination.id != photo.id { onRightSwipe(photo) }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            alignSinglePhotoPager(to: destination)
            onSwipeBackdropChange(nil)
            isSingleSwipeFlying = false
            singleSwipeDrag = .zero
        }
    }

    private func resetSingleSwipe() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) {
            onSwipeBackdropChange(nil)
            isSingleSwipeFlying = false
            singleSwipeDrag = .zero
        }
    }

    private func showPhoto(_ id: String) {
        currentID = id
        if start.browsesBySwiping { pageID = id.isEmpty ? nil : id }
        onCurrentItemChange(id)
    }

    private func alignSinglePhotoPager(to photo: PhotoMapItem?) {
        if start.browsesBySwiping { singleSwipeHandoff = photo }
        showPhoto(photo?.id ?? "")
    }

    private var singlePhotoChrome: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 20)
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(session.user?.nickname ?? "我")
                        .font(.system(size: 18, weight: .bold))
                    Text(place)
                        .font(.system(size: 14))
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
                socialRail
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.65), radius: 5, y: 2)
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.top, 8)
        .padding(.bottom, 115)
    }

    private var socialRail: some View {
        VStack(spacing: 12) {
            accountAvatar
                .frame(width: 54, height: 54)
                .accessibilityLabel("\(session.user?.nickname ?? "我的")头像")
            socialButton(symbol: "heart.fill", title: review.isLiked(currentID) ? "已赞" : "点赞",
                         color: review.isLiked(currentID) ? .red : .white) {
                do { try review.toggleLike(currentID) }
                catch { message = error.localizedDescription }
            }
            socialButton(symbol: "ellipsis.bubble.fill", title: "\(review.comments(for: currentID).count)") {
                showsComments = true
            }
            socialButton(symbol: "star.fill", title: review.isSaved(currentID) ? "已收藏" : "收藏",
                         color: review.isSaved(currentID) ? .yellow : .white) {
                do { try review.toggleSaved(currentID) }
                catch { message = error.localizedDescription }
            }
            if isPreparingShare {
                VStack(spacing: 7) {
                    ProgressView().tint(.white).frame(width: 48, height: 40)
                    Text("准备中").font(.system(size: 11, weight: .semibold))
                }
                .frame(width: 58, height: 56)
            } else {
                socialButton(symbol: "arrowshape.turn.up.right.fill", title: "分享") {
                    shareCurrentPhoto()
                }
            }
        }
        .frame(width: 58)
        .padding(.bottom, 25)
    }

    private var accountAvatar: some View {
        Group {
            if let value = session.user?.avatarUrl,
               let url = URL(string: value, relativeTo: APIClient.baseURL)?.absoluteURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        RegistrationAvatar(seed: session.user?.avatarSeed ?? session.user?.nickname ?? "我", photo: nil)
                    }
                }
            } else {
                RegistrationAvatar(seed: session.user?.avatarSeed ?? session.user?.nickname ?? "我", photo: nil)
            }
        }
        .clipShape(Circle())
        .overlay(Circle().stroke(.white, lineWidth: 2))
    }

    private func socialButton(symbol: String, title: String, color: Color = .white,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 34, weight: .regular))
                    .foregroundStyle(color)
                    .frame(width: 48, height: 40)
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(width: 58, height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title == "0" ? "评论" : title)
    }

    private func shareCurrentPhoto() {
        guard let item, !isPreparingShare else { return }
        isPreparingShare = true
        Task {
            do {
                let url = try await PhotoShareExport.file(for: item)
                sharedURL = url
                shareFile = PhotoShareFile(url: url)
            } catch {
                message = "分享准备失败：\(error.localizedDescription)"
            }
            isPreparingShare = false
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if let feedback { Text(feedback).font(.caption).foregroundStyle(.orange).accessibilityAddTraits(.updatesFrequently) }
            if !start.batchIDs.isEmpty { Text("批量操作 \(targets.count) 项 · 返回后保留原选择").font(.caption) }
            if let item, review.isPending(item.id) { Text("已加入待删除，系统原片仍保留").font(.caption).foregroundStyle(.orange) }
            HStack {
                Button { move(-1) } label: { Image(systemName: "chevron.left") }.disabled(index == 0).accessibilityLabel("上一张")
                Spacer()
                Button(role: .destructive) { stage() } label: { Label("待删除", systemImage: "trash") }.disabled(targets.isEmpty || review.isDeleting)
                Button { openActions() } label: { Label("操作", systemImage: "slider.horizontal.3") }.disabled(targets.isEmpty)
                Spacer()
                Button { move(1) } label: { Image(systemName: "chevron.right") }.disabled(index >= browsing.count - 1).accessibilityLabel("下一张")
            }
            HStack {
                Button("撤销上次标记") { do { try review.undo() } catch { message = error.localizedDescription } }.disabled(!review.canUndo)
                Spacer()
                Button("照片信息") { showsInfo = true }.disabled(item == nil)
            }.font(.caption)
        }
    }

    private var index: Int { browsing.firstIndex { $0.id == currentID } ?? 0 }
    private func move(_ delta: Int) {
        let next = index + delta
        if browsing.indices.contains(next) {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
                showPhoto(browsing[next].id)
            }
        }
    }
    private func openActions() {
        if !targets.isEmpty { actions = PhotoActionSelection(items: targets, place: place) }
    }
    private func stage() {
        do {
            let count = targets.count
            try review.stage(targets)
            feedback = "已暂存 \(count) 项，系统原片仍保留；可撤销或在清单复核。"
        } catch { message = error.localizedDescription }
    }
}

private struct PhotoCommentsSheet: View {
    let itemID: String
    let store: PhotoReviewStore
    @Environment(AccountSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var message: String?

    private var comments: [PhotoLocalComment] { store.comments(for: itemID) }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Text("评论仅保存在这台设备上，其他用户不会看到。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if comments.isEmpty {
                        ContentUnavailableView("还没有评论", systemImage: "text.bubble",
                                               description: Text("写下你对这张照片的想法"))
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(comments) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Text(String((entry.authorName ?? "我").prefix(1)))
                                .font(.subheadline.bold())
                                .frame(width: 36, height: 36)
                                .background(BrandTheme.pine.opacity(0.14), in: Circle())
                            VStack(alignment: .leading, spacing: 5) {
                                Text(entry.authorName ?? "本机用户")
                                    .font(.subheadline.weight(.semibold))
                                Text(entry.text)
                                    .font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle("\(comments.count) 条评论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 10) {
                    TextField("写评论…", text: $draft, axis: .vertical)
                        .lineLimit(1...4)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                    Button {
                        do {
                            try store.addComment(draft, id: itemID, authorName: session.user?.nickname)
                            draft = ""
                        } catch { message = error.localizedDescription }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 32))
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("发布本机评论")
                }
                .padding(12)
                .background(.regularMaterial)
            }
            .alert("评论保存失败", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("知道了", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }
        .tint(BrandTheme.pine)
    }
}

private struct PhotoShareFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct PhotoShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
