import MapKit
import SwiftUI

struct MapScreen: View {
    @AppStorage private var savedWishData: Data
    @State private var showWishes = false
    @State private var showWishPins = true
    @State private var journeyFocus: MapFocus?
    @State private var wishNotice: WishNotice?
    @State private var pendingJourneyPlace: PlacePin?

    init(accountID: String?) {
        _savedWishData = AppStorage(
            wrappedValue: Data(), accountID.map { "wishPlaces.\($0)" } ?? "wishPlaces.unavailable")
        canSaveWishes = accountID != nil
    }

    private let canSaveWishes: Bool

    private var wishes: [PlacePin] {
        guard canSaveWishes else { return [] }
        return (try? JSONDecoder().decode([PlacePin].self, from: savedWishData)) ?? []
    }

    @State private var layer: MapLayer = .knowledge
    @State private var hasOpenedPhotoMap = false
    @State private var photoLibrary = PhotoLibraryMapModel()
    @State private var places: [PlacePin] = []
    @State private var selection: MapSelection?
    @State private var showKnowledgeSearch = false
    @State private var showWelcome = false
    @State private var pendingSearchPlace: PlacePin?
    @State private var mapFocus: MapFocus?
    @State private var loadState: MapLoadState = .idle

    private var visiblePlaces: [PlacePin] {
        places.filter { $0.linkCount > 0 }
    }

    var body: some View {
        ZStack(alignment: .top) {
            if hasOpenedPhotoMap {
                PhotoLibraryMapScreen(
                    model: photoLibrary,
                    wishes: showWishPins ? wishes : [],
                    wishFocus: journeyFocus,
                    onSelectWish: { selection = .wish($0) }
                )
                    .opacity(layer == .journey ? 1 : 0)
                    .allowsHitTesting(layer == .journey)
                    .accessibilityHidden(layer != .journey)
            }
            if layer == .knowledge {
                PlaceMap(places: visiblePlaces, layer: layer, focus: mapFocus) { selection in
                    mapFocus = nil
                    self.selection = selection
                }
                .ignoresSafeArea()
            }

            if layer == .knowledge {
                HStack {
                    Menu {
                        Button("重看欢迎页", systemImage: "play.rectangle") {
                            UserDefaults.standard.removeObject(forKey: WelcomeFlowPersistence.pageKey)
                            withAnimation(.easeInOut(duration: 0.38)) {
                                showWelcome = true
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(BrandTheme.pine)
                            .frame(width: 48, height: 48)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().stroke(.white.opacity(0.7)))
                            .shadow(color: BrandTheme.ink.opacity(0.15), radius: 12, y: 5)
                    }
                    .accessibilityLabel("更多选项")
                    Spacer()
                    Button { showKnowledgeSearch = true } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(BrandTheme.pine)
                            .frame(width: 48, height: 48)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().stroke(.white.opacity(0.7)))
                            .shadow(color: BrandTheme.ink.opacity(0.15), radius: 12, y: 5)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("搜索地点")
                }
                .padding(.top, 12)
                .padding(.horizontal, 16)
            }

            if case let .failed(message) = loadState, layer == .knowledge {
                VStack(spacing: 10) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.title2)
                    Text(message).multilineTextAlignment(.center)
                    Button("再试一次") { Task { await loadPlaces() } }
                        .buttonStyle(.borderedProminent)
                        .tint(BrandTheme.pine)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(22)
                .frame(maxWidth: 300)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
                .frame(maxHeight: .infinity)
            }

            if loadState.isLoading, layer == .knowledge {
                ProgressView("正在加载地点…")
                    .tint(BrandTheme.pine)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(.regularMaterial, in: Capsule())
                    .frame(maxHeight: .infinity)
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    layerButton(.knowledge, symbol: "play.rectangle.fill", title: "知", accessibilityTitle: "知，视频地图")
                    layerButton(.journey, symbol: "figure.walk", title: "行", accessibilityTitle: "行，相册照片地图")
                }
                .fixedSize()
                .padding(5)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.7)))
                .shadow(color: BrandTheme.ink.opacity(0.15), radius: 12, y: 5)
                if layer == .journey {
                    Button { showWishes = true } label: {
                        Label("想去 · \(wishes.count)", systemImage: "heart.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(BrandTheme.cinnabar)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 12)
        }
        .overlay(alignment: .bottom) {
            wishFeedback { focusJourney($0) }
                .padding(.bottom, 68)
        }
        .task(id: wishNotice?.id) {
            guard let id = wishNotice?.id else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if wishNotice?.id == id { wishNotice = nil }
        }
        .overlay {
            if showWelcome {
                WelcomeVideoFeed {
                    showWelcome = false
                }
                .ignoresSafeArea()
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .task(id: photoLibrary.refresh) {
            await photoLibrary.load(requestAccess: hasOpenedPhotoMap)
        }
        .onChange(of: hasOpenedPhotoMap) { _, opened in
            if opened { photoLibrary.requestAccessIfNeeded() }
        }
        .task {
            await loadPlaces()
        }
        .sheet(item: $selection, onDismiss: openPendingJourneyPlace) { selection in
            Group {
                switch selection {
                case let .place(place):
                    PlaceVideosSheet(place: place, wishButton: wishButton(for: place))
                        .safeAreaInset(edge: .bottom) {
                            wishFeedback { place in
                                pendingJourneyPlace = place
                                self.selection = nil
                            }
                        }
                case let .wish(place):
                    NavigationStack {
                        List {
                            if let parent = parentName(for: place) { Text(parent) }
                            if place.linkCount > 0 {
                                NavigationLink("看相关视频") {
                                    PlaceVideosSheet(place: place, wishButton: wishButton(for: place))
                                }
                            }
                            Button("移除想去", role: .destructive) {
                                toggleWish(place)
                                self.selection = nil
                            }
                        }
                        .navigationTitle(place.name)
                        .navigationBarTitleDisplayMode(.inline)
                    }
                case let .nearbyPlaces(places):
                    NearbyPlacesSheet(places: places) { place in
                        self.selection = .place(place)
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showKnowledgeSearch, onDismiss: {
            openPendingJourneyPlace()
            openSearchResult()
        }) {
            KnowledgePlaceSearch(places: places, wishButton: wishButton(for:)) { place in
                pendingSearchPlace = place
                showKnowledgeSearch = false
            }
            .safeAreaInset(edge: .bottom) {
                wishFeedback { place in
                    pendingJourneyPlace = place
                    showKnowledgeSearch = false
                }
            }
        }
        .sheet(isPresented: $showWishes, onDismiss: openPendingJourneyPlace) {
            NavigationStack {
                List {
                    Toggle("在地图上显示", isOn: $showWishPins)
                    if wishes.isEmpty {
                        ContentUnavailableView("还没有想去的地点", systemImage: "heart",
                                               description: Text("在「知」看视频或搜索地点时，点一下「想去」。"))
                    }
                    ForEach(wishes) { place in
                        Button {
                            pendingJourneyPlace = place
                            showWishes = false
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(place.name)
                                    if let parent = parentName(for: place) {
                                        Text(parent).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } icon: {
                                Image(systemName: "heart.fill").foregroundStyle(BrandTheme.cinnabar)
                            }
                        }
                    }
                }
                .navigationTitle("想去")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showWishes = false } }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func parentName(for place: PlacePin) -> String? {
        places.first { $0.id == place.parentId }?.name
    }

    private func wishButton(for place: PlacePin) -> WishPlaceButton {
        WishPlaceButton(placeName: place.name, isSaved: wishes.contains { $0.id == place.id }) {
            toggleWish(place)
        }
    }

    private func toggleWish(_ place: PlacePin) {
        guard canSaveWishes else { return }
        var updated = wishes
        let removedIndex = updated.firstIndex { $0.id == place.id }
        if let removedIndex {
            updated.remove(at: removedIndex)
        } else {
            updated.insert(place, at: 0)
        }
        guard let data = try? JSONEncoder().encode(updated) else { return }
        savedWishData = data
        wishNotice = WishNotice(place: place, removedIndex: removedIndex)
    }

    @ViewBuilder
    private func wishFeedback(onLocate: @escaping (PlacePin) -> Void) -> some View {
        if let notice = wishNotice {
            HStack(spacing: 12) {
                Text(notice.removedIndex == nil ? "已加入想去" : "已移除想去")
                if let index = notice.removedIndex {
                    Button("撤销") {
                        var updated = wishes
                        guard !updated.contains(where: { $0.id == notice.place.id }) else { return }
                        updated.insert(notice.place, at: min(index, updated.count))
                        if let data = try? JSONEncoder().encode(updated) { savedWishData = data }
                        wishNotice = nil
                    }
                } else {
                    Button("去地图看") {
                        wishNotice = nil
                        onLocate(notice.place)
                    }
                }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(.regularMaterial, in: Capsule())
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private func openPendingJourneyPlace() {
        guard let place = pendingJourneyPlace else { return }
        pendingJourneyPlace = nil
        focusJourney(place)
    }

    private func focusJourney(_ place: PlacePin) {
        showWishPins = true
        hasOpenedPhotoMap = true
        layer = .journey
        journeyFocus = MapFocus(place: place)
    }

    @MainActor
    private func loadPlaces() async {
        guard !loadState.isLoading else { return }
        loadState = .loading
        do {
            let allPlaces: [PlacePin] = try await APIClient.get("/places/pins")
            places = allPlaces
            loadState = .loaded
        } catch {
            loadState = .failed(error.localizedDescription)
        }
    }

    private func openSearchResult() {
        guard layer == .knowledge, let place = pendingSearchPlace else {
            pendingSearchPlace = nil
            return
        }
        pendingSearchPlace = nil
        let focus = MapFocus(place: place)
        mapFocus = focus
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard layer == .knowledge, mapFocus?.id == focus.id else { return }
            selection = .place(place)
        }
    }

    private func layerButton(_ value: MapLayer, symbol: String, title: String, accessibilityTitle: String) -> some View {
        Button {
            selection = nil
            if value == .journey { hasOpenedPhotoMap = true }
            layer = value
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 18, weight: .semibold, design: .serif))
            }
            .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(layer == value ? .white : BrandTheme.pine)
            .frame(width: 64, height: 44)
                .background(layer == value ? BrandTheme.pine : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(layer == value ? .isSelected : [])
    }
}
private enum MapLayer { case knowledge, journey }

struct MapFocus {
    let id = UUID()
    let place: PlacePin
}

private enum MapSelection: Identifiable {
    case place(PlacePin)
    case wish(PlacePin)
    case nearbyPlaces([PlacePin])

    var id: String {
        switch self {
        case let .place(place): "place:\(place.id)"
        case let .wish(place): "wish:\(place.id)"
        case .nearbyPlaces: "nearbyPlaces"
        }
    }
}

private enum MapLoadState {
    case idle
    case loading
    case loaded
    case failed(String)

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

private struct PlaceMap: UIViewRepresentable {
    let places: [PlacePin]
    let layer: MapLayer
    let focus: MapFocus?
    let onSelect: (MapSelection) -> Void

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false
        map.showsScale = false
        let compass = MKCompassButton(mapView: map)
        compass.compassVisibility = .adaptive
        compass.translatesAutoresizingMaskIntoConstraints = false
        map.addSubview(compass)
        let scale = MKScaleView(mapView: map)
        scale.scaleVisibility = .adaptive
        scale.legendAlignment = .leading
        scale.translatesAutoresizingMaskIntoConstraints = false
        map.addSubview(scale)
        NSLayoutConstraint.activate([
            compass.trailingAnchor.constraint(equalTo: map.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            compass.topAnchor.constraint(equalTo: map.topAnchor, constant: 150),
            scale.leadingAnchor.constraint(equalTo: map.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            scale.bottomAnchor.constraint(equalTo: map.safeAreaLayoutGuide.bottomAnchor, constant: -42)
        ])
        map.register(GlassPlaceAnnotationView.self,
                     forAnnotationViewWithReuseIdentifier: GlassPlaceAnnotationView.reuseIdentifier)
        map.register(MKMarkerAnnotationView.self,
                     forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
        map.register(VideoClusterAnnotationView.self,
                     forAnnotationViewWithReuseIdentifier: VideoClusterAnnotationView.reuseIdentifier)
        map.setRegion(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 35.5, longitude: 104.0),
            span: MKCoordinateSpan(latitudeDelta: 38, longitudeDelta: 66)
        ), animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.layer = layer
        let current = map.annotations.compactMap { $0 as? PlaceAnnotation }
        let currentIDs = Set(current.map(\.place.id))
        let newIDs = Set(places.map(\.id))
        if currentIDs != newIDs || context.coordinator.renderedLayer != layer {
            context.coordinator.renderedLayer = layer
            context.coordinator.zoomingTo = []
            map.removeAnnotations(current)
            map.addAnnotations(places.map(PlaceAnnotation.init))
        }
        if let focus, context.coordinator.renderedFocusID != focus.id {
            context.coordinator.renderedFocusID = focus.id
            let delta = focus.place.level == "POI" ? 0.04 : 0.3
            // Keep the selected pin in the upper quarter, above the medium video sheet.
            let centerLatitude = focus.place.lat - delta * 0.25
            map.setRegion(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: centerLatitude, longitude: focus.place.lng),
                span: MKCoordinateSpan(latitudeDelta: delta, longitudeDelta: delta)
            ), animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect, layer: layer) }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onSelect: (MapSelection) -> Void
        var layer: MapLayer
        var renderedLayer: MapLayer?
        var renderedFocusID: UUID?
        var zoomingTo: [PlaceAnnotation] = []

        init(onSelect: @escaping (MapSelection) -> Void, layer: MapLayer) {
            self.onSelect = onSelect
            self.layer = layer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let cluster = annotation as? MKClusterAnnotation {
                if layer == .knowledge {
                    let view = mapView.dequeueReusableAnnotationView(
                        withIdentifier: VideoClusterAnnotationView.reuseIdentifier,
                        for: cluster
                    ) as! VideoClusterAnnotationView
                    view.setPlaceCount(cluster.memberAnnotations.count)
                    return view
                }
                let view = mapView.dequeueReusableAnnotationView(
                    withIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier,
                    for: cluster
                ) as! MKMarkerAnnotationView
                view.markerTintColor = UIColor(BrandTheme.cinnabar)
                view.glyphText = "\(cluster.memberAnnotations.count)"
                return view
            }
            guard let annotation = annotation as? PlaceAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(
                withIdentifier: GlassPlaceAnnotationView.reuseIdentifier,
                for: annotation
            ) as! GlassPlaceAnnotationView
            view.canShowCallout = false
            view.clusteringIdentifier = layer == .knowledge ? "videos" : "footprints"
            view.accessibilityLabel = layer == .knowledge ? "\(annotation.place.name)，视频" : "\(annotation.place.name)，我的足迹"
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            defer { mapView.deselectAnnotation(view.annotation, animated: false) }
            zoomingTo = []
            if let annotation = view.annotation as? PlaceAnnotation {
                onSelect(.place(annotation.place))
            } else if layer == .knowledge, let cluster = view.annotation as? MKClusterAnnotation {
                zoom(to: cluster, on: mapView)
            }
        }

        private func zoom(to cluster: MKClusterAnnotation, on mapView: MKMapView) {
            let members = cluster.memberAnnotations.compactMap { $0 as? PlaceAnnotation }
            guard members.count > 1 else { return }

            let bounds = members.reduce(MKMapRect.null) { bounds, member in
                let point = MKMapPoint(member.coordinate)
                return bounds.union(MKMapRect(origin: point, size: MKMapSize(width: 0, height: 0)))
            }
            // Give coincident pins a street-level zoom target.
            let minimumSpan = 160 * MKMapPointsPerMeterAtLatitude(cluster.coordinate.latitude)
            let width = max(bounds.width, minimumSpan)
            let height = max(bounds.height, minimumSpan)
            let target = MKMapRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                   width: width, height: height)
            let padding = UIEdgeInsets(top: 96, left: 48, bottom: 72, right: 48)
            let fitted = mapView.mapRectThatFits(target, edgePadding: padding)

            guard fitted.width < mapView.visibleMapRect.width * 0.95 else {
                onSelect(.nearbyPlaces(members.map(\.place)))
                return
            }
            zoomingTo = members
            mapView.setVisibleMapRect(target, edgePadding: padding, animated: true)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let members = zoomingTo
            zoomingTo = []
            guard !members.isEmpty, layer == .knowledge, animated else { return }

            // Check screen positions because MapKit can update its cluster views after this callback.
            let points = members.map { mapView.convert($0.coordinate, toPointTo: mapView) }
            let bounds = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            let minimumTapSpacing: CGFloat = 44
            if bounds.width < minimumTapSpacing, bounds.height < minimumTapSpacing, mapView.bounds.contains(bounds) {
                onSelect(.nearbyPlaces(members.map(\.place)))
            }
        }
    }
}

final class GlassCountBadgeView: UILabel {
    private let digitSheen = CAGradientLayer()
    private let digitMask = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .monospacedDigitSystemFont(ofSize: 15, weight: .heavy)
        textColor = UIColor.white.withAlphaComponent(0.35)
        textAlignment = .center
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.65
        layer.shadowRadius = 2
        layer.shadowOffset = CGSize(width: 0, height: 1)
        digitSheen.colors = [UIColor.white.withAlphaComponent(0.98).cgColor,
                             UIColor.white.withAlphaComponent(0.35).cgColor,
                             UIColor.white.withAlphaComponent(0.9).cgColor]
        digitSheen.locations = [0, 0.58, 1]
        digitMask.font = font
        digitMask.textAlignment = .center
        digitSheen.mask = digitMask.layer
        layer.addSublayer(digitSheen)
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var text: String? {
        didSet { digitMask.text = text }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        digitSheen.frame = bounds
        digitMask.frame = bounds
    }

    var textWidth: CGFloat { intrinsicContentSize.width }
}

private final class WaterDropImageView: UIImageView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        image = UIImage(named: "MapWaterDrops")
        contentMode = .scaleAspectFit
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class GlassPlaceAnnotationView: MKAnnotationView {
    static let reuseIdentifier = "GlassPlace"

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 48, height: 48)
        centerOffset = CGPoint(x: 0, y: -8)
        collisionMode = .circle
        addSubview(WaterDropImageView(frame: bounds))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class VideoClusterAnnotationView: MKAnnotationView {
    static let reuseIdentifier = "VideoCluster"

    private let countBadge = UILabel()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        // MapKit draws a count inside native cluster markers even when a glyph is set.
        frame = CGRect(x: 0, y: 0, width: 48, height: 48)
        addSubview(WaterDropImageView(frame: bounds))
        centerOffset = CGPoint(x: 0, y: -16)
        collisionMode = .circle
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "轻点放大地图或选择地点"
        clipsToBounds = false

        countBadge.font = .monospacedDigitSystemFont(ofSize: 9, weight: .heavy)
        countBadge.textColor = UIColor(BrandTheme.cinnabar)
        countBadge.textAlignment = .center
        countBadge.adjustsFontSizeToFitWidth = true
        countBadge.minimumScaleFactor = 0.7
        countBadge.isAccessibilityElement = false
        addSubview(countBadge)
    }

    required init?(coder: NSCoder) {
        fatalError("VideoClusterAnnotationView is created programmatically")
    }

    func setPlaceCount(_ count: Int) {
        countBadge.text = count > 99 ? "99+" : String(count)
        accessibilityLabel = "\(count) 个视频地点"
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        countBadge.frame = CGRect(x: 30, y: 3, width: 14, height: 12)
        bringSubviewToFront(countBadge)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || countBadge.frame.contains(point)
    }

}

private final class PlaceAnnotation: NSObject, MKAnnotation {
    let place: PlacePin
    let coordinate: CLLocationCoordinate2D
    let title: String?

    init(place: PlacePin) {
        self.place = place
        self.coordinate = CLLocationCoordinate2D(latitude: place.lat, longitude: place.lng)
        self.title = place.name
    }
}

private struct KnowledgePlaceSearch: View {
    let places: [PlacePin]
    let wishButton: (PlacePin) -> WishPlaceButton
    let onPick: (PlacePin) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @State private var query = ""

    private let aliases: [String: [String]] = [
        "江之岛": ["江ノ島", "江の島", "Enoshima"],
        "甲斐駒ヶ岳": ["甲斐驹岳", "甲斐駒岳", "Kaikomagatake", "Mount Kaikoma"]
    ]

    private var results: [PlacePin] {
        let term = normalized(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !term.isEmpty else { return [] }
        return places.filter { place in
            CLLocationCoordinate2DIsValid(.init(latitude: place.lat, longitude: place.lng)) &&
            ([place.name] + (aliases[place.name] ?? [])).contains {
                normalized($0).contains(term)
            }
        }
        .sorted { lhs, rhs in
            let left = normalized(lhs.name)
            let right = normalized(rhs.name)
            let leftRank = left == term ? 0 : left.hasPrefix(term) ? 1 : 2
            let rightRank = right == term ? 0 : right.hasPrefix(term) ? 1 : 2
            return leftRank == rightRank
                ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                : leftRank < rightRank
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(BrandTheme.pine)
                    TextField("搜索地点", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 15))
                .padding(.horizontal, 16)
                .padding(.top, 12)

                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView("寻找地点", systemImage: "mappin.and.ellipse")
                        .frame(maxHeight: .infinity)
                } else if results.isEmpty {
                    ContentUnavailableView("没有找到地点", systemImage: "magnifyingglass",
                                           description: Text("地点库暂未收录匹配的地点"))
                        .frame(maxHeight: .infinity)
                } else {
                    List(results) { place in
                        HStack {
                            Button { onPick(place) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: place.linkCount > 0 ? "play.rectangle.fill" : "mappin.and.ellipse")
                                        .font(.title3)
                                        .foregroundStyle(BrandTheme.cinnabar)
                                        .frame(width: 32)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(place.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(BrandTheme.ink)
                                        Text(resultSubtitle(for: place))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            wishButton(place)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(BrandTheme.rice.ignoresSafeArea())
            .navigationTitle("搜索地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
            .task { searchFocused = true }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "江ノ島", with: "江之岛")
            .replacingOccurrences(of: "江の島", with: "江之岛")
            .replacingOccurrences(of: "島", with: "岛")
            .replacingOccurrences(of: "駒", with: "驹")
    }

    private func resultSubtitle(for place: PlacePin) -> String {
        let count = place.linkCount > 0 ? "\(place.linkCount) 个视频" : "暂无视频"
        guard let parentId = place.parentId,
              let parent = places.first(where: { $0.id == parentId }) else { return count }
        return "\(parent.name) · \(count)"
    }
}

private struct NearbyPlacesSheet: View {
    let places: [PlacePin]
    let onSelect: (PlacePin) -> Void

    var body: some View {
        NavigationStack {
            List(places.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { place in
                Button {
                    onSelect(place)
                } label: {
                    HStack {
                        Label(place.name, systemImage: "play.rectangle.fill")
                            .foregroundStyle(BrandTheme.ink)
                        Spacer()
                        Text("\(place.linkCount) 个视频")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(BrandTheme.rice)
            .navigationTitle("这附近的 \(places.count) 个地点")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}


struct WishPlaceButton: View {
    let placeName: String
    let isSaved: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(isSaved ? "已想去" : "想去", systemImage: isSaved ? "heart.fill" : "heart")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSaved ? BrandTheme.cinnabar : BrandTheme.pine)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(placeName)，\(isSaved ? "已想去" : "想去")")
        .accessibilityHint(isSaved ? "从想去清单移除" : "添加到想去清单")
    }
}

private struct WishNotice {
    let id = UUID()
    let place: PlacePin
    let removedIndex: Int?
}
