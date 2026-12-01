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
    @State private var review = PhotoReviewStore()
    @State private var selectedItems: PhotoGallerySelection?
    @State private var showsReviewManager = false

    private var visibleItems: [PhotoMapItem] { model.items.filter { !review.isExcluded($0) && !review.deletedIDs.contains($0.id) } }

    var body: some View {
        PhotoLibraryMapView(items: visibleItems) { items in
            selectedItems = PhotoGallerySelection(items: items)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .overlay {
            switch model.phase {
            case .denied, .restricted:
                permissionState
                    .padding(16)
                    .frame(maxWidth: 380)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                    .padding(.horizontal, 20)
            case .loaded where model.items.isEmpty:
                emptyMap
                    .padding(.horizontal, 20)
                    .allowsHitTesting(false)
            case .loading, .loaded:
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
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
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
        guard coordinator.items != items else { return }
        coordinator.items = items
        if !coordinator.didFit, !items.isEmpty {
            coordinator.didFit = true
            DispatchQueue.main.async {
                guard coordinator.items == items else { return }
                fit(map: map, items: items)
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
            guard let annotation = annotation as? PhotoMapAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(
                withIdentifier: PhotoMapAnnotationView.reuseIdentifier, for: annotation) as! PhotoMapAnnotationView
            view.configure(photo: annotation.cover, count: annotation.items.count,
                           scale: mapView.traitCollection.displayScale, manager: imageManager, cache: thumbnailCache)
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let annotation = view.annotation as? PhotoMapAnnotation else { return }
            onSelect(annotation.items)
            mapView.deselectAnnotation(annotation, animated: false)
        }
    }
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
    private let thumbnail = UIImageView()
    private let countBadge = UILabel()
    private let durationBadge = UILabel()
    private let playBadge = UIImageView(image: UIImage(systemName: "play.fill"))
    private var thumbnailRequest: UUID?
    private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private var imageManager: PHCachingImageManager?

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 50, height: 50)
        centerOffset = CGPoint(x: 0, y: -8)
        canShowCallout = false
        backgroundColor = .clear
        thumbnail.frame = bounds.insetBy(dx: 2, dy: 2)
        thumbnail.contentMode = .scaleAspectFill
        thumbnail.clipsToBounds = true
        thumbnail.layer.cornerRadius = 23
        thumbnail.layer.borderWidth = 2
        thumbnail.layer.borderColor = UIColor.white.cgColor
        thumbnail.backgroundColor = UIColor(BrandTheme.pine).withAlphaComponent(0.2)
        addSubview(thumbnail)

        playBadge.frame = CGRect(x: 12, y: 12, width: 22, height: 22)
        playBadge.tintColor = .white
        playBadge.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        playBadge.layer.cornerRadius = 11
        playBadge.contentMode = .center
        playBadge.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        playBadge.isHidden = true
        thumbnail.addSubview(playBadge)

        countBadge.frame = CGRect(x: 28, y: 0, width: 22, height: 18)
        countBadge.font = .systemFont(ofSize: 10, weight: .bold)
        countBadge.textColor = .white
        countBadge.textAlignment = .center
        countBadge.backgroundColor = UIColor(BrandTheme.cinnabar)
        countBadge.layer.cornerRadius = 9
        countBadge.clipsToBounds = true
        addSubview(countBadge)

        durationBadge.frame = CGRect(x: 4, y: 32, width: 42, height: 15)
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
    @AppStorage("hasSeenPhotoGalleryZoomDemo") private var hasSeenZoomHint = false
    @State private var zoomHintHandsApart = false
    @State private var zoomHintShowsPinch = false
    @State private var zoomHintShowsHands = false
    @State private var preview: PhotoPreviewSelection?
    @State private var returnPhotoID: String?
    @State private var lastPreviewPhotoID: String?
    @State private var actions: PhotoActionSelection?
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var manager = false
    @State private var message: String?
    @State private var frames: [String: CGRect] = [:]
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
    @State private var videoCandidates: [String] = []
    @State private var thermalState = ProcessInfo.processInfo.thermalState
    @State private var zoomFocus: ZoomFocus?
    @State private var zoomScroll = PhotoGalleryZoomScroll()
    @State private var gestureZoom: GestureZoom?
    @State private var suppressCellActionsUntil = ContinuousClock.now
    @State private var viewportSize: CGSize = .zero
    @GestureState
    private var pinch: MagnifyGesture.Value? = nil
    private var visible: [PhotoMapItem] {
        items.filter { !review.isExcluded($0) && !review.deletedIDs.contains($0.id) }
    }
    private var ordered: [PhotoMapItem] { groups.flatMap(\.items) }
    private var chosen: [PhotoMapItem] { ordered.filter { selection.contains($0.id) } }
    private var showsZoomHint: Bool {
        !hasSeenZoomHint && !visible.isEmpty && !selecting && !showsDisplayOptions
            && scenePhase == .active && preview == nil && actions == nil && !manager && editingGroup == nil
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
                .contentMargins(.bottom, selecting || showsZoomHint ? 0 : 48, for: .scrollContent)
                .frame(width: viewport.size.width, height: viewport.size.height)
                .coordinateSpace(name: "photoGrid")
                .overlay(alignment: .bottom) {
                    if !selecting && !showsZoomHint { galleryBottomBackdrop }
                }
                .overlay(alignment: .top) {
                    VStack(spacing: 0) {
                        galleryHeader
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                galleryToolbarHeight = $0
                            }
                        if let group = pinnedDateGroup {
                            dateHeader(group)
                                .frame(height: dateHeaderHeight)
                                .padding(.horizontal, 4)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .background(alignment: .top) { galleryTopBackdrop }
                }
                .scrollDisabled(dragStart != nil)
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
                .task(id: inlinePlaybackAllowed ? videoCandidates : []) {
                    guard inlinePlaybackAllowed else {
                        visibleVideoIDs = []
                        return
                    }
                    visibleVideoIDs.formIntersection(videoCandidates)
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    visibleVideoIDs = Set(videoCandidates.prefix(inlineVideoLimit))
                }
                .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                    thermalState = ProcessInfo.processInfo.thermalState
                }
                .onChange(of: thermalState) { updateVisibleAssets(frames) }
                .simultaneousGesture(DragGesture(minimumDistance: 16, coordinateSpace: .named("photoGrid"))
                    .onChanged { value in dragSelect(value, height: viewport.size.height) }
                    .onEnded { _ in dragStart = nil; dragEnd = nil; autoScrollDirection = 0; justLongPressedID = nil })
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
                .onChange(of: returnPhotoID) { _, id in
                    if let id { scrollToPhoto(id, at: 0.5) }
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
            }
            .ignoresSafeArea(.container, edges: selecting || showsZoomHint ? [] : .bottom)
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
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .background(BrandTheme.rice)
            .overlay { if visible.isEmpty { ContentUnavailableView("这里没有可显示的照片", systemImage: "photo", description: Text("照片可能已删除或剔除，可在「整理」中恢复剔除项。")) } }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) {
                if selecting { selectionBar }
                else if showsZoomHint { zoomHintBar }
            }
            .task(id: showsZoomHint) {
                guard showsZoomHint else { return }
                await playZoomHint()
            }
            .fullScreenCover(item: $preview, onDismiss: {
                if let id = lastPreviewPhotoID {
                    returnPhotoID = id
                    lastPreviewPhotoID = nil
                }
            }) { start in
                LocalPhotoViewer(items: visible, start: start, place: place, review: review) { id in
                    if start.browsesBySwiping { lastPreviewPhotoID = id }
                }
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
            .onChange(of: visible, initial: true) { _, items in
                groups = PhotoGalleryWeekGrouping.groups(from: items, customRanges: dateRanges.ranges)
                rebuildGrid()
                videoIDs = Set(items.lazy.filter(\.isVideo).map(\.id))
                selection.formIntersection(items.map(\.id))
                dragStart = nil; autoScrollDirection = 0
            }
            .onChange(of: dateRanges.ranges) { _, ranges in
                groups = PhotoGalleryWeekGrouping.groups(from: visible, customRanges: ranges)
                rebuildGrid()
                dragStart = nil; autoScrollDirection = 0
            }
            .onAppear { if let error = dateRanges.storageError { message = error } }
            .onDisappear {
                zoomTask?.cancel()
                zoomTask = nil
                zoomFocus = nil
                gestureZoom = nil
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

    private var zoomHintBar: some View {
        HStack(spacing: 8) {
            Text(reduceMotion ? "双指张开放大 · 捏合缩小" :
                 zoomHintShowsPinch ? "双指捏合，缩小照片网格" : "双指张开，放大照片网格")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(BrandTheme.ink)
                .frame(maxWidth: .infinity)
                .accessibilityLabel("双指张开放大，双指捏合缩小")
            Button {
                hasSeenZoomHint = true
                changeZoom(by: 3 - columnCount, isDemonstration: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭缩放手势演示")
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .background(.regularMaterial)
    }

    private func playZoomHint() async {
        zoomHintShowsHands = false
        zoomHintShowsPinch = false
        do {
            if reduceMotion {
                try await Task.sleep(for: .seconds(5))
            } else {
                changeZoom(by: 3 - columnCount, isDemonstration: true)
                try await Task.sleep(for: .milliseconds(650))
                for step in [-1, -1, 1, 1] {
                    zoomHintShowsPinch = step > 0
                    zoomHintHandsApart = step > 0
                    zoomHintShowsHands = true
                    try await Task.sleep(for: .milliseconds(250))
                    withAnimation(.easeInOut(duration: 0.65)) { zoomHintHandsApart.toggle() }
                    try await Task.sleep(for: .milliseconds(270))
                    changeZoom(by: step, isDemonstration: true)
                    try await Task.sleep(for: .milliseconds(680))
                    zoomHintShowsHands = false
                    try await Task.sleep(for: .milliseconds(180))
                }
            }
            hasSeenZoomHint = true
        } catch {
            zoomHintShowsHands = false
        }
    }

    private var galleryHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                Button { showsDisplayOptions = true } label: {
                    PhotoToolbarIcon(.displayOptions)
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .accessibilityLabel("显示选项")
                .accessibilityValue("\(columnCount) 列")
                .popover(isPresented: $showsDisplayOptions, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    displayOptions
                        .presentationCompactAdaptation(.popover)
                }

                Button {
                    selecting.toggle()
                    if !selecting { selection.removeAll(); dragStart = nil; autoScrollDirection = 0 }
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
                    do { try review.undo() }
                    catch { message = error.localizedDescription }
                } label: {
                    PhotoToolbarIcon(.undo, isEnabled: review.canUndo)
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .disabled(!review.canUndo)
                .accessibilityLabel("撤销上次待删除")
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
            displayOption(columnCount == 1 ? "进入单张照片" : "放大", symbol: "plus.magnifyingglass", hint: "双指张开") {
                changeZoom(by: -1)
            }
            displayOption("缩小", symbol: "minus.magnifyingglass", hint: "双指捏合") {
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

        init(start: Int) { self.start = start }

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
        guard dragStart == nil, zoomTask == nil else { return }
        suppressCellActionsUntil = .now + .milliseconds(300)
        if gestureZoom == nil {
            hasSeenZoomHint = true
            gestureZoom = GestureZoom(start: columnCount)
            zoomFocus = captureFocus(at: value.startLocation)
            PhotoGalleryTrace.record("pinch.start", "columns=\(columnCount) anchorIndex=\(traceIndex(zoomFocus?.id)) point=\(value.startLocation)")
        }
        guard var gesture = gestureZoom else { return }
        gesture.update(scale: value.magnification)
        if gesture.releaseStep != 0, !gesture.gaveThresholdFeedback,
           gesture.start + gesture.releaseStep != 0 || zoomFocus != nil {
            gesture.gaveThresholdFeedback = true
            UISelectionFeedbackGenerator().selectionChanged()
            PhotoGalleryTrace.record("pinch.threshold", "from=\(gesture.start) step=\(gesture.releaseStep) scale=\(value.magnification)")
        }
        gestureZoom = gesture
        displayedColumns = gesture.layoutColumns
        zoomStretch = gesture.stretch
        PhotoGalleryTrace.record("pinch.scale", "scale=\(value.magnification) display=\(displayedColumns) stretch=\(zoomStretch)", sampled: true, duringZoom: true)
    }

    private func finishPinch(cancelled: Bool) {
        guard let gesture = gestureZoom else { return }
        gestureZoom = nil
        suppressCellActionsUntil = .now + .milliseconds(300)
        let step = cancelled ? 0 : gesture.releaseStep
        let target = min(3, max(1, gesture.start + step))
        PhotoGalleryTrace.record("pinch.end", "from=\(gesture.start) to=\(target) display=\(displayedColumns) cancelled=\(cancelled)")
        if !cancelled, gesture.start == 1, step == -1, let id = zoomFocus?.id {
            zoomFocus = nil
            zoomStretch = 0
            openSinglePhoto(id, feedback: false)
        } else {
            settleZoom(at: target, feedback: false)
        }
    }

    private func changeZoom(by step: Int, isDemonstration: Bool = false) {
        guard gestureZoom == nil, zoomTask == nil else { return }
        let point = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        if columnCount == 1 && step < 0 && !isDemonstration {
            if let id = nearestPhoto(at: point)?.key ?? ordered.first?.id { openSinglePhoto(id) }
            return
        }
        let target = min(3, max(1, columnCount + step))
        guard target != columnCount else { return }
        if !isDemonstration { hasSeenZoomHint = true }
        PhotoGalleryTrace.record("zoom.request", "from=\(columnCount) to=\(target) demo=\(isDemonstration)")
        zoomFocus = captureFocus(at: point)
        settleZoom(at: target, feedback: !isDemonstration)
    }

    private func openSinglePhoto(_ id: String, feedback: Bool = true) {
        hasSeenZoomHint = true
        returnPhotoID = nil
        PhotoGalleryTrace.record("preview.zoom", "index=\(traceIndex(id))")
        preview = PhotoPreviewSelection(startID: id, batchIDs: [], browsesBySwiping: true)
        if feedback { UISelectionFeedbackGenerator().selectionChanged() }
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
        zoomFocus = nil
        displayedColumns = CGFloat(columnCount)
        zoomStretch = 0
        grid = PhotoGalleryGeometry(groups: groups, width: viewportSize.width,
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
        let candidates = visibleVideos.prefix(inlineVideoLimit).map(\.key)
        if candidates != videoCandidates { videoCandidates = candidates }
    }

    private var inlineVideoLimit: Int {
        switch thermalState {
        case .nominal: 2
        case .fair: 1
        default: 0
        }
    }

    private var inlinePlaybackAllowed: Bool {
        inlineVideoLimit > 0 && scenePhase == .active && !reduceMotion && !selecting
            && gestureZoom == nil && zoomTask == nil
            && preview == nil && actions == nil && !manager && editingGroup == nil
    }

    private func playsInline(_ item: PhotoMapItem) -> Bool {
        inlinePlaybackAllowed && visibleVideoIDs.contains(item.id)
    }

    private var galleryZoomDelta: CGFloat? {
        zoomFocus.flatMap { focus in
            grid.frame(id: focus.id, columns: displayedColumns).map {
                $0.minY + $0.height * focus.fraction - focus.initialPhotoPoint
            }
        }
    }

    private var pinnedDateGroup: PhotoGalleryWeekGroup? {
        let top = galleryZoomDelta.map(viewportTop(for:)) ?? contentTop
        return grid.group(at: top + galleryToolbarHeight, columns: displayedColumns)
    }

    private func galleryContent(width: CGFloat) -> some View {
        let height = grid.height(columns: displayedColumns)
        let delta = galleryZoomDelta
        let target = delta.flatMap { change in zoomFocus.map { $0.initialScrollY + change } }
        let top = delta.map(viewportTop(for:)) ?? contentTop
        let drawingIsLocked = delta != nil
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
                    let rect = cell.rect
                    let size = CGSize(width: rect.width * scale, height: rect.height * scale)
                    galleryCell(cell.item, size: size)
                        .frame(width: size.width, height: size.height)
                        .offset(x: pivot.x + (rect.minX - pivot.x) * scale,
                                y: pivot.y + (rect.minY - pivot.y) * scale)
                }
            }
            ForEach(visibleGroups) { group in
                dateHeader(group.group)
                    .frame(width: max(0, width - 8), height: dateHeaderHeight)
                    .offset(x: 4, y: group.top)
                    .opacity(group.id == pinnedID ? 0 : 1)
                    .allowsHitTesting(group.id != pinnedID)
                    .accessibilityHidden(group.id == pinnedID)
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

    private func dateHeader(_ group: PhotoGalleryWeekGroup) -> some View {
        Button {
            guard pinch == nil, gestureZoom == nil, zoomTask == nil,
                  ContinuousClock.now >= suppressCellActionsUntil else { return }
            editingGroup = group
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(group.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BrandTheme.ink)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                if group.isCustom {
                    Text("自定义").font(.caption2.weight(.medium)).foregroundStyle(BrandTheme.pine)
                }
                Spacer(minLength: 4)
                Text("\(group.items.count) 项").font(.caption.monospacedDigit())
                    .foregroundStyle(BrandTheme.ink.opacity(0.58))
                if group.start != nil {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .foregroundStyle(BrandTheme.ink.opacity(0.5))
                }
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .buttonStyle(PhotoGalleryStableButtonStyle())
        .disabled(group.start == nil)
        .accessibilityHint(group.start == nil ? "" : "调整此分组的开始和结束日期")
    }

    private func galleryCell(_ item: PhotoMapItem, size: CGSize) -> some View {
        let shortSide = min(size.width, size.height)
        let playScale = min(1, shortSide / 96)
        let durationScale = min(1, size.width / 116, size.height / 76)
        let durationOpacity = min(1, max(0, (durationScale - 0.50) / 0.16))
        return Button {
            let blocked = gestureZoom != nil || zoomTask != nil || pinch != nil || ContinuousClock.now < suppressCellActionsUntil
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
        .accessibilityLabel(item.isVideo ? "视频" : "照片")
        .accessibilityValue(item.durationLabel ?? "")
        .accessibilityAddTraits(selection.contains(item.id) ? .isSelected : [])
        .accessibilityAction(named: "选择") { selecting = true; selection.insert(item.id) }
        .accessibilityAction(named: "预览") { preview = PhotoPreviewSelection(startID: item.id, batchIDs: []) }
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

    init(groups: [PhotoGalleryWeekGroup], width: CGFloat, headerHeight: CGFloat, square: Bool) {
        guard width > 20 else { return }
        self.groups = groups
        for (section, group) in groups.enumerated() {
            for (item, photo) in group.items.enumerated() { locations[photo.id] = (section, item) }
        }
        sections = (1...3).map { count in
            let cellWidth = (width - 8 - 6 * CGFloat(count - 1)) / CGFloat(count)
            var top: CGFloat = 4
            return groups.map { group in
                var nextY = Array(repeating: top + headerHeight, count: count)
                let frames = group.items.enumerated().map { index, photo in
                    let column = square ? index % count : nextY.indices.min { nextY[$0] < nextY[$1] } ?? 0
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
final class PhotoThumbnailCache {
    static func key(for item: PhotoMapItem, ratio: CGFloat) -> String {
        "\(item.id)/\(item.modifiedAt?.timeIntervalSinceReferenceDate ?? 0)/\(ratio)"
    }

    static func targetSize(length: CGFloat, ratio: CGFloat) -> CGSize {
        CGSize(width: ceil(min(length, length * ratio)), height: ceil(min(length, length / ratio)))
    }

    final class Thumbnail: Sendable {
        let image: UIImage
        let pixelLength: CGFloat

        init(image: UIImage, pixelLength: CGFloat) {
            self.image = image
            self.pixelLength = pixelLength
        }
    }

    private struct Request: Hashable {
        let key: String
        let length: CGFloat
    }

    private let images = NSCache<NSString, Thumbnail>()
    private var jobs: [Request: Task<Void, Never>] = [:]
    private var queue: [Request] = []
    private var items: [Request: (PhotoMapItem, CGFloat)] = [:]
    private var waiters: [Request: [UUID: CheckedContinuation<Thumbnail?, Never>]] = [:]

    init() {
        images.totalCostLimit = 96 * 1024 * 1024
    }

    subscript(key: String) -> Thumbnail? { images.object(forKey: key as NSString) }

    func load(_ item: PhotoMapItem, ratio: CGFloat, length: CGFloat) async -> Thumbnail? {
        let request = Request(key: Self.key(for: item, ratio: ratio), length: length)
        if let cached = self[request.key], cached.pixelLength >= length { return cached }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                waiters[request, default: [:]][id] = continuation
                guard jobs[request] == nil, items[request] == nil else { return }
                items[request] = (item, ratio)
                queue.append(request)
                startQueuedRequests()
            }
        } onCancel: {
            Task { @MainActor in
                waiters[request]?.removeValue(forKey: id)?.resume(returning: nil)
                if waiters[request]?.isEmpty == true {
                    waiters.removeValue(forKey: request)
                    if let job = jobs[request] {
                        job.cancel()
                    } else {
                        queue.removeAll { $0 == request }
                        items.removeValue(forKey: request)
                    }
                }
            }
        }
    }

    private func startQueuedRequests() {
        while jobs.count < 3, !queue.isEmpty {
            let request = queue.removeFirst()
            guard let (item, ratio) = items.removeValue(forKey: request) else { continue }
            jobs[request] = Task {
                let size = Self.targetSize(length: request.length, ratio: ratio)
                let image = await PhotoLibraryImages.thumbnail(id: item.id, targetSize: size, isVideo: item.isVideo)
                let thumbnail = image.map { Thumbnail(image: $0, pixelLength: request.length) }
                if let thumbnail, (self[request.key]?.pixelLength ?? 0) < request.length {
                    let bitmap = thumbnail.image.cgImage
                    let cost = bitmap.map { $0.bytesPerRow * $0.height } ?? 0
                    images.setObject(thumbnail, forKey: request.key as NSString, cost: cost)
                }
                jobs.removeValue(forKey: request)
                if let listeners = waiters.removeValue(forKey: request) {
                    // A new view may have joined while a cancelled request was finishing.
                    if Task.isCancelled {
                        waiters[request] = listeners
                        items[request] = (item, ratio)
                        queue.append(request)
                    } else {
                        let result = self[request.key].flatMap { $0.pixelLength >= request.length ? $0 : nil } ?? thumbnail
                        for listener in listeners.values { listener.resume(returning: result) }
                    }
                }
                startQueuedRequests()
            }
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
    @Environment(\.scenePhase) private var scenePhase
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
                    .task(id: "\(thumbnailKey)/\(requestLength)/\(loadsImage)/\(scenePhase == .active)") {
                        guard loadsImage, requestLength > 0 else { return }
                        if let cached = cache?[thumbnailKey] {
                            image = cached.image
                            imageItemID = item.id
                            if cached.pixelLength >= requestLength { return }
                        }
                        guard scenePhase == .active else { return }
                        let size = PhotoThumbnailCache.targetSize(length: requestLength, ratio: aspectRatio)
                        var loaded: UIImage?
                        for attempt in 0..<3 {
                            guard !Task.isCancelled else { return }
                            if let cache {
                                loaded = await cache.load(item, ratio: aspectRatio, length: requestLength)?.image
                            } else {
                                loaded = await PhotoLibraryImages.thumbnail(id: item.id, targetSize: size, isVideo: item.isVideo)
                            }
                            guard !Task.isCancelled else { return }
                            if loaded != nil { break }
                            if attempt < 2 { try? await Task.sleep(for: .milliseconds(attempt == 0 ? 500 : 1500)) }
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

private struct LocalPhotoViewer: View {
    let items: [PhotoMapItem]
    let start: PhotoPreviewSelection
    let place: String
    let review: PhotoReviewStore
    let onCurrentItemChange: (String) -> Void
    @Environment(AccountSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentID: String
    @State private var pageID: String?
    @State private var translation = CGSize.zero
    @State private var actions: PhotoActionSelection?
    @State private var showsInfo = false
    @State private var manager = false
    @State private var message: String?
    @State private var feedback: String?
    @State private var pinchInProgress = false
    @State private var showsComments = false
    @State private var shareFile: PhotoShareFile?
    @State private var sharedURL: URL?
    @State private var isPreparingShare = false
    @State private var fileSizes: [String: Int64] = [:]
    @State private var unavailableFileSizes = Set<String>()

    init(items: [PhotoMapItem], start: PhotoPreviewSelection, place: String,
         review: PhotoReviewStore, onCurrentItemChange: @escaping (String) -> Void) {
        self.items = items
        self.start = start
        self.place = place
        self.review = review
        self.onCurrentItemChange = onCurrentItemChange
        _currentID = State(initialValue: start.startID)
        _pageID = State(initialValue: start.browsesBySwiping ? start.startID : nil)
    }

    private var visible: [PhotoMapItem] {
        items.filter { !review.deletedIDs.contains($0.id) && !review.isExcluded($0) }
    }
    private var browsing: [PhotoMapItem] { start.batchIDs.isEmpty ? visible : visible.filter { start.batchIDs.contains($0.id) } }
    private var item: PhotoMapItem? { browsing.first { $0.id == currentID } }
    private var targets: [PhotoMapItem] { start.batchIDs.isEmpty ? item.map { [$0] } ?? [] : browsing }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()
                if start.browsesBySwiping {
                    singlePhotoPager(size: geometry.size)
                    LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 300)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                } else if let item {
                    PhotoReviewMedia(item: item, active: actions == nil && !showsInfo && !manager)
                        .padding(.top, 60).padding(.bottom, 150)
                        .offset(x: translation.width * 0.3, y: translation.height * 0.15)
                        .overlay(alignment: .center) {
                            if abs(translation.width) > 25 {
                                Label(translation.width < 0 ? "加入待删除" : "照片操作",
                                      systemImage: translation.width < 0 ? "trash" : "slider.horizontal.3")
                                    .font(.title3.bold()).padding(18)
                                    .background(translation.width < 0 ? BrandTheme.cinnabar : BrandTheme.pine, in: Capsule())
                                    .foregroundStyle(.white).allowsHitTesting(false)
                            }
                        }
                        .simultaneousGesture(DragGesture(minimumDistance: 20).onChanged { value in
                            guard !pinchInProgress else { return }
                            guard value.startLocation.y > 60, value.startLocation.y < geometry.size.height - (item.isVideo ? 205 : 150) else { return }
                            translation = value.translation
                        }.onEnded { value in
                            guard !pinchInProgress else { translation = .zero; return }
                            guard translation != .zero else { return }
                            let delta = value.translation
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { translation = .zero }
                            switch PhotoPreviewGesture.action(translation: delta, width: geometry.size.width) {
                            case .stage: stage()
                            case .actions: openActions()
                            case .info: showsInfo = true
                            case .close: dismiss()
                            case nil: break
                            }
                        })
                } else {
                    ContentUnavailableView("照片已移除或从地点剔除", systemImage: "photo.badge.exclamationmark", description: Text("返回地图可继续浏览；剔除项可在「整理」中恢复。"))
                        .foregroundStyle(.white)
                }
                if start.browsesBySwiping {
                    singlePhotoChrome
                } else {
                    VStack {
                        HStack {
                            Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("关闭预览")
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
        .simultaneousGesture(MagnifyGesture()
            .onChanged { value in
                guard start.browsesBySwiping else { return }
                pinchInProgress = true
                translation = .zero
                if value.magnification <= 0.85 { dismiss() }
            }
            .onEnded { _ in
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    pinchInProgress = false
                }
            })
        .onAppear { onCurrentItemChange(currentID) }
        .onChange(of: pageID) { _, id in
            if let id, id != currentID { currentID = id }
        }
        .onChange(of: currentID) { _, id in
            if !id.isEmpty {
                onCurrentItemChange(id)
                if start.browsesBySwiping && pageID != id { pageID = id }
            }
        }
        .task(id: currentID) {
            guard start.browsesBySwiping, let item, fileSizes[item.id] == nil else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let bytes = await PhotoAssetFileSize.bytes(for: item)
            guard !Task.isCancelled else { return }
            if let bytes { fileSizes[item.id] = bytes }
            else { unavailableFileSizes.insert(item.id) }
        }
        .statusBarHidden()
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
                             ? "上滑下一张 · 下滑上一张 · 双指捏合返回单列"
                             : "上滑查看信息 · 下滑关闭预览\n左滑暂存删除 · 右滑打开照片操作")
                            .font(.caption)
                    }
                }.navigationTitle("照片信息").toolbar { Button("完成") { showsInfo = false } }
            }.presentationDetents([.medium, .large])
        }
        .onChange(of: browsing) { old, new in
            guard !new.contains(where: { $0.id == currentID }) else { return }
            let index = old.firstIndex { $0.id == currentID } ?? 0
            currentID = new.isEmpty ? "" : new[min(index, new.count - 1)].id
        }
        .alert("地点照片", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("知道了", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }

    private func singlePhotoPager(size: CGSize) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(browsing) { photo in
                    PhotoReviewMedia(
                        item: photo,
                        active: (!photo.isVideo || currentID == photo.id)
                            && actions == nil && !showsInfo && !manager && !showsComments && shareFile == nil,
                        showsVideoPoster: true
                    )
                    .frame(width: size.width, height: size.height)
                    .id(photo.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $pageID)
    }

    private var singlePhotoChrome: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .bold))
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.38), in: Circle())
            }
            .accessibilityLabel("返回单列照片")
            Spacer(minLength: 20)
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(session.user?.nickname ?? "我")
                        .font(.system(size: 18, weight: .bold))
                    HStack(spacing: 5) {
                        Text(item?.date?.formatted(
                            .dateTime.year().month().day().hour().minute()
                                .locale(Locale(identifier: "zh_CN"))) ?? "拍摄时间未知")
                        Text("·")
                        Text(fileSizeLabel)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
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

    private var fileSizeLabel: String {
        guard let item else { return "大小未知" }
        if let bytes = fileSizes[item.id] {
            return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return unavailableFileSizes.contains(item.id) ? "大小暂不可用" : "计算大小中…"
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
                currentID = browsing[next].id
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
            if start.batchIDs.isEmpty { move(1) }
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
