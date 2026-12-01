import AVKit
import Observation
import Photos
import SwiftUI
import UIKit

struct PhotoLocalComment: Codable, Identifiable {
    let id: UUID
    let text: String
    let date: Date
    var authorName: String? = nil
}

struct PhotoExclusion: Codable {
    let item: PhotoMapItem
    let place: String

    func matches(_ current: PhotoMapItem) -> Bool {
        current.id == item.id && abs(current.lat - item.lat) < 0.0001 && abs(current.lng - item.lng) < 0.0001
    }
}

@MainActor
@Observable
final class PhotoReviewStore {
    private struct Records: Codable {
        var pending: [PhotoMapItem] = []
        var exclusions: [PhotoExclusion] = []
        var comments: [String: [PhotoLocalComment]] = [:]
        var drafts: [String: String] = [:]
        var likedIDs: Set<String> = []
        var savedIDs: Set<String> = []

        private enum CodingKeys: String, CodingKey {
            case pending, exclusions, comments, drafts, likedIDs, savedIDs
        }

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            pending = try values.decodeIfPresent([PhotoMapItem].self, forKey: .pending) ?? []
            exclusions = try values.decodeIfPresent([PhotoExclusion].self, forKey: .exclusions) ?? []
            comments = try values.decodeIfPresent([String: [PhotoLocalComment]].self, forKey: .comments) ?? [:]
            drafts = try values.decodeIfPresent([String: String].self, forKey: .drafts) ?? [:]
            likedIDs = try values.decodeIfPresent(Set<String>.self, forKey: .likedIDs) ?? []
            savedIDs = try values.decodeIfPresent(Set<String>.self, forKey: .savedIDs) ?? []
        }
    }

    private var records = Records()
    private var pendingIDs = Set<String>()
    private var exclusionsByID: [String: PhotoExclusion] = [:]
    private var writable = true
    private let fileURL: URL
    private var undoBatches: [[String]] = []
    private(set) var deletedIDs = Set<String>()
    private(set) var isDeleting = false
    private(set) var libraryRevision = 0
    var storageError: String?

    var pending: [PhotoMapItem] { records.pending }
    var exclusions: [PhotoExclusion] { records.exclusions }
    var canUndo: Bool {
        !isDeleting && undoBatches.contains { batch in batch.contains { pendingIDs.contains($0) } }
    }

    init(directory: URL? = nil) {
        let directory = directory ?? URL.applicationSupportDirectory.appending(path: "PhotoReview", directoryHint: .isDirectory)
        fileURL = directory.appending(path: "records.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                apply(try JSONDecoder().decode(Records.self, from: Data(contentsOf: fileURL)))
            }
        } catch {
            writable = false
            storageError = "无法读取整理记录，请检查可用空间。原记录未被覆盖。\n\(error.localizedDescription)"
        }
    }

    private func commit(_ next: Records) throws {
        guard writable else { throw PhotoReviewError.message("整理记录无法读取，已暂停写入以保护原记录。请检查存储空间后重新打开应用。") }
        let data = try JSONEncoder().encode(next)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        apply(next)
    }

    private func apply(_ next: Records) {
        records = next
        pendingIDs = Set(next.pending.map(\.id))
        exclusionsByID = Dictionary(next.exclusions.map { ($0.item.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    func isPending(_ id: String) -> Bool { pendingIDs.contains(id) }
    func isExcluded(_ item: PhotoMapItem) -> Bool { exclusionsByID[item.id]?.matches(item) == true }

    func reconcile(_ items: [PhotoMapItem]) {
        // Remove transient tombstones once the live index confirms removal; restored assets can reappear.
        deletedIDs.formIntersection(items.map(\.id))
        libraryRevision += 1
    }

    func stage(_ items: [PhotoMapItem]) throws {
        guard !isDeleting else { throw PhotoReviewError.message("正在删除，请等待系统操作完成。") }
        var next = records
        var ids = Set(next.pending.map(\.id))
        let added = items.filter { !deletedIDs.contains($0.id) && ids.insert($0.id).inserted }
        next.pending.append(contentsOf: added)
        try commit(next)
        if !added.isEmpty { undoBatches.append(added.map(\.id)) }
    }

    func unstage(_ ids: Set<String>) throws {
        guard !isDeleting else { throw PhotoReviewError.message("正在删除，请等待系统操作完成。") }
        var next = records
        next.pending.removeAll { ids.contains($0.id) }
        try commit(next)
    }

    func undo() throws {
        guard let index = undoBatches.lastIndex(where: { batch in batch.contains { pendingIDs.contains($0) } }) else { return }
        try unstage(Set(undoBatches[index]))
        undoBatches.removeSubrange(index...)
    }

    func exclude(_ items: [PhotoMapItem], place: String) throws {
        var next = records
        for item in items where !next.exclusions.contains(where: { $0.matches(item) }) {
            next.exclusions.removeAll { $0.item.id == item.id }
            next.exclusions.append(PhotoExclusion(item: item, place: place))
        }
        try commit(next)
    }

    func restore(_ id: String) throws {
        var next = records
        next.exclusions.removeAll { $0.item.id == id }
        try commit(next)
    }

    func comments(for id: String) -> [PhotoLocalComment] { records.comments[id] ?? [] }
    func isLiked(_ id: String) -> Bool { records.likedIDs.contains(id) }
    func isSaved(_ id: String) -> Bool { records.savedIDs.contains(id) }

    func toggleLike(_ id: String) throws {
        var next = records
        if !next.likedIDs.insert(id).inserted { next.likedIDs.remove(id) }
        try commit(next)
    }

    func toggleSaved(_ id: String) throws {
        var next = records
        if !next.savedIDs.insert(id).inserted { next.savedIDs.remove(id) }
        try commit(next)
    }

    func addComment(_ text: String, id: String, authorName: String? = nil) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var next = records
        next.comments[id, default: []].append(PhotoLocalComment(id: UUID(), text: text, date: Date(), authorName: authorName))
        try commit(next)
    }

    func draft(for key: String) -> String { records.drafts[key] ?? "" }
    func saveDraft(_ text: String, key: String) throws {
        var next = records
        next.drafts[key] = text
        try commit(next)
    }

    // One PhotoKit transaction is atomic; failures retain the entire selection for review.
    func delete(_ ids: Set<String>) async throws -> String {
        guard !isDeleting, !ids.isEmpty else { return "请选择要删除的项目。" }
        guard writable else { throw PhotoReviewError.message("整理记录暂不可写，无法开始删除。") }
        guard ids.isSubset(of: Set(records.pending.map(\.id))) else { throw PhotoReviewError.message("清单已变化，请重新选择要删除的项目。") }
        guard PhotoReviewLibrary.canAccess else { throw PhotoReviewError.message("相册权限已改变，请先在系统设置中恢复照片访问。") }
        let assets = PhotoReviewLibrary.assets(ids)
        guard assets.count == ids.count else {
            throw PhotoReviewError.message("有项目已从图库移除或不在授权范围内。请刷新清单，移出不可访问项目后重试。")
        }
        guard assets.allSatisfy({ $0.canPerform(.delete) }) else {
            throw PhotoReviewError.message("选择中包含系统不允许删除的项目，请取消这些项目后重试。")
        }
        isDeleting = true
        defer { isDeleting = false }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets as NSArray) }
        deletedIDs.formUnion(ids)
        var next = records
        next.pending.removeAll { ids.contains($0.id) }
        next.exclusions.removeAll { ids.contains($0.item.id) }
        undoBatches.removeAll()
        do { try commit(next) }
        catch {
            apply(next)
            storageError = "系统删除已成功，但整理记录保存失败。重新打开后请刷新清单。"
        }
        return "已从系统图库删除 \(assets.count) 项，可在系统照片的「最近删除」中查看。"
    }
}

enum PhotoReviewError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case let .message(message): message } }
}

enum PhotoSelectionRange {
    static func applying(ids: [String], from start: Int, to end: Int, baseline: Set<String>, adding: Bool) -> Set<String> {
        guard ids.indices.contains(start), ids.indices.contains(end) else { return baseline }
        let range = Set(ids[min(start, end)...max(start, end)])
        return adding ? baseline.union(range) : baseline.subtracting(range)
    }
}

enum PhotoPreviewGesture: Equatable {
    case stage, actions, info, close

    static func action(translation: CGSize, width: CGFloat) -> Self? {
        if abs(translation.width) > abs(translation.height) * 1.3, abs(translation.width) > max(70, width * 0.22) {
            return translation.width < 0 ? .stage : .actions
        }
        if abs(translation.height) > abs(translation.width) * 1.3, abs(translation.height) > 85 {
            return translation.height < 0 ? .info : .close
        }
        return nil
    }
}

@MainActor
enum PhotoReviewLibrary {
    static var canAccess: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func assets(_ ids: Set<String>) -> [PHAsset] {
        guard canAccess else { return [] }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        return (0..<result.count).map { result.object(at: $0) }
    }

    static func favorite(_ id: String) -> Bool? { assets([id]).first?.isFavorite }

    static func setFavorite(_ favorite: Bool, id: String) async throws {
        guard let asset = assets([id]).first else { throw PhotoReviewError.message("照片已移除或无法访问，请检查相册权限。") }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).isFavorite = favorite }
    }
}

struct PhotoReviewManager: View {
    let store: PhotoReviewStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = 0
    @State private var selected = Set<String>()
    @State private var available = Set<String>()
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("管理内容", selection: $tab) {
                    Text("待删除 \(store.pending.count)").tag(0)
                    Text("已剔除 \(store.exclusions.count)").tag(1)
                }
                .pickerStyle(.segmented).padding()
                if tab == 0 { pendingList } else { exclusionsList }
            }
            .background(BrandTheme.rice)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                reviewHeader
            }
            .interactiveDismissDisabled(store.isDeleting)
            .task { selected = Set(store.pending.map(\.id)); refresh() }
            .onChange(of: store.pending) { _, items in
                selected.formIntersection(items.map(\.id)); refresh()
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
            .onChange(of: store.libraryRevision) { _, _ in refresh() }
            .alert("照片整理", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("知道了", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }
        .tint(BrandTheme.pine)
    }

    private var reviewHeader: some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                PhotoToolbarText("完成", isEnabled: !store.isDeleting)
            }
            .buttonStyle(PhotoToolbarButtonStyle())
            .disabled(store.isDeleting)

            Spacer(minLength: 4)

            Text("\(store.pending.count.formatted()) 张照片和视频")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(BrandTheme.ink)
                .lineLimit(1)

            Spacer(minLength: 4)

            HStack(spacing: 0) {
                Button {
                    do { try store.undo() }
                    catch { message = error.localizedDescription }
                } label: {
                    PhotoToolbarIcon(.undo, isEnabled: store.canUndo)
                }
                .buttonStyle(PhotoToolbarButtonStyle())
                .disabled(!store.canUndo || store.isDeleting)
                .accessibilityLabel("撤销上次待删除")

                Button { requestDelete() } label: {
                    PhotoToolbarIcon(.trash, isEnabled: canUseTrash)
                        .overlay(alignment: .topTrailing) {
                            if !store.pending.isEmpty {
                                Text(store.pending.count > 99 ? "99+" : "\(store.pending.count)")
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
                .accessibilityLabel("待删除 \(store.pending.count) 项")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(BrandTheme.rice)
    }

    private var canUseTrash: Bool {
        !selected.isEmpty && !store.isDeleting && selected.isSubset(of: available)
    }

    private var pendingList: some View {
        VStack(spacing: 12) {
            Text("左滑只做本机暂存。取消勾选则保留；确认删除后才请求系统相册删除。")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            if store.pending.isEmpty {
                ContentUnavailableView("没有待删除项目", systemImage: "tray", description: Text("地点照片中左滑的项目会出现在这里。"))
            } else {
                HStack {
                    Text("已选 \(selected.count) 项")
                    Spacer()
                    Button(selected.isEmpty ? "全选可访问项" : "取消全选") {
                        selected = selected.isEmpty ? available : []
                    }
                }.font(.subheadline).padding(.horizontal)
                List(store.pending) { item in
                    HStack {
                        Button { if available.contains(item.id) || selected.contains(item.id) { toggle(item.id) } } label: {
                            HStack {
                                PhotoAssetThumbnail(item: item).frame(width: 60, height: 60).clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading) {
                                    Text(item.isVideo ? "视频" : "照片")
                                    Text(item.date?.formatted(date: .abbreviated, time: .omitted) ?? "日期未知").font(.caption)
                                    if !available.contains(item.id) { Text("已移除或未获授权").font(.caption).foregroundStyle(.red) }
                                }
                                Spacer()
                                Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            }
                        }.buttonStyle(.plain).accessibilityLabel("\(selected.contains(item.id) ? "取消选择" : "选择")\(item.isVideo ? "视频" : "照片")")
                        Button("移出") { perform { try store.unstage([item.id]) } }.font(.caption).buttonStyle(.borderless)
                    }
                }.listStyle(.plain)
                Button(role: .destructive) {
                    requestDelete()
                } label: {
                    HStack { if store.isDeleting { ProgressView() }; Text(store.isDeleting ? "等待系统确认…" : "请求系统删除 \(selected.count) 项") }
                        .frame(maxWidth: .infinity).padding(8)
                }
                .buttonStyle(.borderedProminent).tint(BrandTheme.cinnabar)
                .disabled(store.isDeleting || selected.isEmpty || !selected.isSubset(of: available))
                .padding(.horizontal)
                if selected.isEmpty {
                    Button("全部保留并移出待删除") { perform { try store.unstage(Set(store.pending.map(\.id))) } }
                }
                Text("删除后进入系统「最近删除」，通常可在 30 天内恢复。容量以系统最终回收为准。")
                    .font(.caption2).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom)
            }
        }.disabled(store.isDeleting)
    }

    private var exclusionsList: some View {
        Group {
            if store.exclusions.isEmpty {
                ContentUnavailableView("没有已剔除的照片", systemImage: "eye.slash", description: Text("剔除仅从拍摄地点隐藏，不会删除系统照片。"))
            } else {
                List(store.exclusions, id: \.item.id) { exclusion in
                    HStack {
                        PhotoAssetThumbnail(item: exclusion.item).frame(width: 64, height: 64)
                        VStack(alignment: .leading) {
                            Text(exclusion.place).lineLimit(2)
                            Text("仅隐藏地点，未请求系统删除").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复") { perform { try store.restore(exclusion.item.id) } }
                    }
                }.listStyle(.plain)
            }
        }
    }

    private func toggle(_ id: String) { if !selected.insert(id).inserted { selected.remove(id) } }
    private func refresh() { available = Set(PhotoReviewLibrary.assets(Set(store.pending.map(\.id))).map(\.localIdentifier)) }
    private func perform(_ operation: () throws -> Void) { do { try operation() } catch { message = error.localizedDescription } }

    private func requestDelete() {
        Task {
            do { message = try await store.delete(selected) }
            catch { message = "删除未完成，项目仍保留在清单中。\n\(error.localizedDescription)" }
            refresh()
        }
    }
}

struct PhotoToolbarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct PhotoToolbarText: View {
    let title: String
    let isEnabled: Bool

    init(_ title: String, isEnabled: Bool) {
        self.title = title
        self.isEnabled = isEnabled
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(isEnabled ? Color.black : Color(white: 0.58))
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .modifier(PhotoToolbarGlass(shape: Capsule()))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

struct PhotoToolbarIcon: View {
    enum Kind {
        case displayOptions
        case selection(isActive: Bool)
        case undo
        case trash

        var symbol: String {
            switch self {
            case .displayOptions: "line.3.horizontal.decrease"
            case .selection(let isActive): isActive ? "checkmark.circle.fill" : "checkmark.circle"
            case .undo: "arrow.uturn.backward"
            case .trash: "trash.fill"
            }
        }
    }

    let kind: Kind
    let isEnabled: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(_ kind: Kind, isEnabled: Bool = true) {
        self.kind = kind
        self.isEnabled = isEnabled
    }

    private var iconColor: Color {
        switch kind {
        case .displayOptions, .selection: .black
        case .undo, .trash: isEnabled ? .black : .black.opacity(0.46)
        }
    }

    var body: some View {
        icon
            .frame(width: 32, height: 32)
            .background {
                Circle()
                    .fill(.ultraThinMaterial)
                    .opacity(reduceTransparency ? 0 : 0.42)
                    .overlay {
                        Circle().fill(.white.opacity(reduceTransparency ? (isEnabled ? 1 : 0.66) : (isEnabled ? 0.40 : 0.13)))
                    }
                    .overlay {
                        Circle().strokeBorder(.black.opacity(0.17), lineWidth: 0.5)
                    }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var icon: some View {
        let symbol = Image(systemName: kind.symbol)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 16, weight: .semibold))

        return symbol.foregroundStyle(iconColor)
            .overlay {
                if case .selection(isActive: false) = kind {
                    // Keep the original symbol's outline and recolor its center checkmark.
                    Color(white: 0.58)
                        .mask { Circle().frame(width: 10, height: 10) }
                        .mask { symbol }
                }
            }
    }
}

private struct PhotoToolbarGlass<GlassShape: InsettableShape>: ViewModifier {
    let shape: GlassShape

    func body(content: Content) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                content.glassEffect(.clear.interactive(), in: shape)
            } else {
                content
            }
        }
        .overlay { glassRim.allowsHitTesting(false) }
    }

    private var glassRim: some View {
        shape
            .strokeBorder(.black.opacity(0.22), lineWidth: 0.5)
            .overlay {
                shape.inset(by: 0.5).strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white.opacity(0.16), location: 0.5),
                            .init(color: .white, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.25
                )
            }
    }
}

struct PhotoActionSelection: Identifiable {
    let id = UUID()
    let items: [PhotoMapItem]
    let place: String
}

struct PhotoActionsScreen: View {
    let selection: PhotoActionSelection
    let store: PhotoReviewStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var currentID: String
    @State private var comment = ""
    @State private var favorite: Bool?
    @State private var isSaving = false
    @State private var message: String?
    @State private var showsExclusion = false
    @State private var destination: Destination?

    enum Destination: String, Identifiable {
        case ai, feedback
        var id: String { rawValue }
    }

    init(selection: PhotoActionSelection, store: PhotoReviewStore) {
        self.selection = selection; self.store = store
        _currentID = State(initialValue: selection.items.first?.id ?? "")
    }

    private var item: PhotoMapItem? { selection.items.first { $0.id == currentID } }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let item {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(selection.place).font(.headline)
                        if selection.items.count > 1 {
                            Text("已选 \(selection.items.count) 项。切换缩略图可逐张评论、收藏和编辑；原选择保持不变。")
                                .font(.caption).foregroundStyle(.secondary)
                            ScrollView(.horizontal) {
                                HStack {
                                    ForEach(selection.items) { photo in
                                        Button { currentID = photo.id } label: {
                                            PhotoAssetThumbnail(item: photo).frame(width: 64, height: 64)
                                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(photo.id == currentID ? BrandTheme.pine : .clear, lineWidth: 3))
                                        }.accessibilityLabel("切换到\(photo.isVideo ? "视频" : "照片")")
                                    }
                                }.padding(4)
                            }
                        }
                        PhotoReviewMedia(item: item, active: destination == nil && !showsExclusion)
                            .id("\(item.id)/\(store.libraryRevision)")
                            .frame(height: 290).clipShape(RoundedRectangle(cornerRadius: 16))
                        Text(item.date?.formatted(date: .long, time: .shortened) ?? "拍摄日期未知").font(.caption).foregroundStyle(.secondary)
                        Button {
                            guard let favorite else { return }
                            isSaving = true
                            Task {
                                do {
                                    try await PhotoReviewLibrary.setFavorite(!favorite, id: item.id)
                                    self.favorite = PhotoReviewLibrary.favorite(item.id)
                                    message = "系统 Photos 收藏已更新。"
                                } catch { message = error.localizedDescription }
                                isSaving = false
                            }
                        } label: {
                            Label(favorite == true ? "取消系统收藏" : "收藏到系统 Photos", systemImage: favorite == true ? "heart.fill" : "heart")
                        }.disabled(isSaving || favorite == nil)
                        if favorite == nil { Text("照片已移除或未获授权，无法修改收藏。").font(.caption).foregroundStyle(.secondary) }
                        Divider()
                        Text("评论 · 仅本机").font(.headline)
                        Text("评论保存在此设备，不会上传或向其他人公开。").font(.caption).foregroundStyle(.secondary)
                        ForEach(store.comments(for: item.id)) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.text)
                                Text(entry.date.formatted()).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        TextField("记录对这张照片的想法", text: $comment, axis: .vertical).textFieldStyle(.roundedBorder)
                        Button("保存本机评论") {
                            do { try store.addComment(comment, id: item.id); comment = ""; message = "评论已保存到本机。" }
                            catch { message = "评论保存失败：\(error.localizedDescription)" }
                        }.disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Divider()
                        Button { destination = .ai } label: { Label("AI 修图 / 生图", systemImage: "wand.and.stars") }
                        Button { destination = .feedback } label: { Label("向开发者反馈", systemImage: "bubble.left.and.exclamationmark.bubble.right") }
                        Button(role: .destructive) { showsExclusion = true } label: {
                            Label(selection.items.count > 1 ? "从拍摄地点剔除所选 \(selection.items.count) 项" : "从这个地点剔除", systemImage: "eye.slash")
                        }
                        Text("剔除只在知行中隐藏该拍摄位置的照片。系统原片、GPS 和相簿关系都不变，可在地图的「整理」中恢复。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding()
                }
            }
            .background(BrandTheme.rice)
            .navigationTitle("照片操作").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(isSaving) } }
            .task(id: "\(currentID)/\(store.libraryRevision)") { favorite = PhotoReviewLibrary.favorite(currentID) }
            .onChange(of: currentID) { _, _ in comment = "" }
            .onChange(of: scenePhase) { _, phase in if phase == .active { favorite = PhotoReviewLibrary.favorite(currentID) } }
            .sheet(item: $destination) { destination in
                if let item { PhotoServiceDraft(item: item, place: selection.place, kind: destination, store: store) }
            }
            .confirmationDialog("只从地点剔除，不删除系统照片", isPresented: $showsExclusion, titleVisibility: .visible) {
                Button("剔除 \(selection.items.count) 项", role: .destructive) {
                    do { try store.exclude(selection.items, place: selection.place); dismiss() }
                    catch { message = "剔除保存失败：\(error.localizedDescription)" }
                }
            }
            .alert("照片操作", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("知道了", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }.tint(BrandTheme.pine).interactiveDismissDisabled(isSaving)
    }
}

private struct PhotoServiceDraft: View {
    let item: PhotoMapItem
    let place: String
    let kind: PhotoActionsScreen.Destination
    let store: PhotoReviewStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var message: String?
    private var key: String { "\(kind.rawValue):\(item.id)" }
    private var feedback: String {
        let location = place.contains("地图坐标") ? "拍摄地点（尚未解析地名）" : place
        return "知行照片反馈\n地点：\(location)\n类型：\(item.isVideo ? "视频" : "照片")\n拍摄日期：\(item.date?.formatted() ?? "未知")\n\n\(text)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PhotoAssetThumbnail(item: item).frame(height: 180).clipped()
                    Text(place)
                }
                Section(kind == .ai ? "编辑想法" : "反馈内容") {
                    TextEditor(text: $text).frame(minHeight: 140)
                    Button("保存本机草稿") {
                        do { try store.saveDraft(text, key: key); message = "草稿已保存在本机。" }
                        catch { message = "草稿保存失败：\(error.localizedDescription)" }
                    }
                }
                if kind == .ai {
                    Section("AI 服务尚未接入") {
                        Text(item.isVideo ? "当前资源是视频。后续需先提供选帧，再将画面送入图片编辑服务。" : "当前照片将作为修图参考。工程尚未配置图片编辑/生成接口和结果保存服务，现在可以先保存提示词草稿；照片不会被上传。")
                        Label("连接 AI 服务后可生成结果", systemImage: "wand.and.stars").foregroundStyle(.secondary)
                    }
                } else {
                    Section("反馈服务尚未接入") {
                        Text("可使用系统分享，把下面的文字交给开发者。不会附带原图、精确坐标或系统相册标识；完成分享不表示开发者已收到。")
                        ShareLink(item: feedback) { Label("分享反馈文字…", systemImage: "square.and.arrow.up") }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle(kind == .ai ? "AI 修图 / 生图" : "向开发者反馈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task { text = store.draft(for: key) }
            .alert("草稿", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("知道了", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }.tint(BrandTheme.pine)
    }
}

struct PhotoReviewMedia: View {
    let item: PhotoMapItem
    var active = true
    var showsVideoPoster = false
    @Environment(\.displayScale) private var scale
    @Environment(\.scenePhase) private var scenePhase
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if let player, item.isVideo {
                    VideoPlayer(player: player)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if failed {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.exclamationmark").font(.title)
                        Text("无法读取照片或视频").font(.headline)
                        Text("请检查相册权限和网络；iCloud 原片可能需要下载。").font(.caption).multilineTextAlignment(.center)
                        Button("重试") { retry += 1 }.buttonStyle(.bordered)
                    }.padding().foregroundStyle(.white)
                } else if item.isVideo && showsVideoPoster {
                    PhotoAssetThumbnail(item: item, aspectRatio: item.galleryAspectRatio)
                        .frame(width: min(geometry.size.width, geometry.size.height * item.galleryAspectRatio),
                               height: min(geometry.size.height, geometry.size.width / item.galleryAspectRatio))
                } else {
                    VStack { ProgressView().tint(.white); Text("正在读取，iCloud 内容可能需要下载…").font(.caption).foregroundStyle(.white) }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .task(id: "\(item.id)/\(item.modifiedAt?.timeIntervalSinceReferenceDate ?? 0)/\(Int(geometry.size.width))/\(retry)/\(active)/\(scenePhase == .active)") {
                player?.pause(); player = nil; image = nil; failed = false
                guard active, scenePhase == .active else { return }
                if item.isVideo {
                    let loaded = await PhotoLibraryImages.player(id: item.id)
                    guard !Task.isCancelled else { loaded?.pause(); return }
                    player = loaded; failed = loaded == nil
                } else {
                    let size = CGSize(width: min(4096, geometry.size.width * scale), height: min(4096, geometry.size.height * scale))
                    let loaded = await PhotoLibraryImages.image(id: item.id, targetSize: size, contentMode: .aspectFit)
                    guard !Task.isCancelled else { return }
                    image = loaded; failed = loaded == nil
                }
            }
            .onChange(of: active) { _, active in
                if !active { player?.pause() }
            }
            .onDisappear { player?.pause(); player = nil }
        }
    }
}

// Cancellation and PhotoKit completion can arrive in either order; resume exactly once.
@MainActor
private final class PhotoMediaRequest<Value: Sendable> {
    private var continuation: CheckedContinuation<Value?, Never>?
    private var requestID = PHInvalidImageRequestID
    private var cancelled = false
    private var finished = false
    private let manager = PHImageManager.default()

    func start(_ continuation: CheckedContinuation<Value?, Never>, request: (PHImageManager) -> PHImageRequestID) {
        guard !cancelled else { continuation.resume(returning: nil); return }
        self.continuation = continuation
        requestID = request(manager)
    }

    func finish(_ value: Value?) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: value)
        continuation = nil
    }

    func cancel() {
        cancelled = true
        if requestID != PHInvalidImageRequestID { manager.cancelImageRequest(requestID) }
        finish(nil)
    }
}

@MainActor
enum PhotoLibraryImages {
    static func image(id: String, targetSize: CGSize, contentMode: PHImageContentMode = .aspectFill,
                      fast: Bool = false, allowsNetwork: Bool = true) async -> UIImage? {
        guard !Task.isCancelled, let asset = PhotoReviewLibrary.assets([id]).first else { return nil }
        let request = PhotoMediaRequest<UIImage>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.start(continuation) { manager in
                    let options = PHImageRequestOptions()
                    options.deliveryMode = fast ? .fastFormat : .highQualityFormat
                    options.resizeMode = fast ? .fast : .exact
                    options.isNetworkAccessAllowed = allowsNetwork && !fast
                    return manager.requestImage(for: asset, targetSize: targetSize, contentMode: contentMode, options: options) { image, info in
                        let failed = info?[PHImageCancelledKey] as? Bool == true || info?[PHImageErrorKey] != nil
                        let needsDownload = image == nil && !options.isNetworkAccessAllowed
                            && info?[PHImageResultIsInCloudKey] as? Bool == true
                        if failed || needsDownload {
                            Task { @MainActor in request.finish(nil) }
                            return
                        }
                        guard fast || info?[PHImageResultIsDegradedKey] as? Bool != true else { return }
                        Task { @MainActor in request.finish(image) }
                    }
                }
            }
        } onCancel: { Task { @MainActor in request.cancel() } }
    }

    static func thumbnail(id: String, targetSize: CGSize, isVideo: Bool) async -> UIImage? {
        await withTaskGroup(of: UIImage?.self) { group in
            group.addTask {
                if let result = await image(id: id, targetSize: targetSize) { return result }
                guard isVideo, !Task.isCancelled else { return nil }
                return await image(id: id, targetSize: targetSize, contentMode: .aspectFit)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    static func player(id: String) async -> AVPlayer? {
        guard let item = await playerItem(id: id), !Task.isCancelled else { return nil }
        return AVPlayer(playerItem: item)
    }

    static func playerItem(id: String, allowsNetwork: Bool = true) async -> AVPlayerItem? {
        guard !Task.isCancelled, let asset = PhotoReviewLibrary.assets([id]).first else { return nil }
        let request = PhotoMediaRequest<AVPlayerItem>()
        let item: AVPlayerItem? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.start(continuation) { manager in
                    let options = PHVideoRequestOptions()
                    options.deliveryMode = .automatic
                    options.isNetworkAccessAllowed = allowsNetwork
                    return manager.requestPlayerItem(forVideo: asset, options: options) { item, _ in
                        Task { @MainActor in request.finish(item) }
                    }
                }
            }
        } onCancel: { Task { @MainActor in request.cancel() } }
        guard !Task.isCancelled else { return nil }
        return item
    }
}

@MainActor
enum PhotoShareExport {
    static func resource(for item: PhotoMapItem) throws -> PHAssetResource {
        guard let asset = PhotoReviewLibrary.assets([item.id]).first else {
            throw PhotoReviewError.message("照片或视频已从图库移除。")
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let preferredTypes: [PHAssetResourceType] = item.isVideo
            ? [.video, .fullSizeVideo] : [.photo, .fullSizePhoto]
        guard let resource = preferredTypes.compactMap({ type in resources.first { $0.type == type } }).first else {
            throw PhotoReviewError.message("无法读取这项素材的原文件。")
        }
        return resource
    }

    static func file(for item: PhotoMapItem) async throws -> URL {
        let resource = try resource(for: item)
        let suffix = URL(fileURLWithPath: resource.originalFilename).pathExtension
        let fileName = "zhixing-share-\(UUID().uuidString).\(suffix.isEmpty ? (item.isVideo ? "mov" : "jpg") : suffix)"
        let url = FileManager.default.temporaryDirectory.appending(path: fileName)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

private final class PhotoByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int64 = 0

    func add(_ bytes: Int) {
        lock.lock()
        count += Int64(bytes)
        lock.unlock()
    }

    var value: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

@MainActor
private final class PhotoAssetSizeRequest {
    private let manager = PHAssetResourceManager.default()
    private var requestID: PHAssetResourceDataRequestID?
    private var continuation: CheckedContinuation<Int64?, Never>?
    private var finished = false
    private var cancelled = false

    func start(_ resource: PHAssetResource, continuation: CheckedContinuation<Int64?, Never>) {
        guard !cancelled else { continuation.resume(returning: nil); return }
        self.continuation = continuation
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let counter = PhotoByteCounter()
        requestID = manager.requestData(for: resource, options: options) { @Sendable data in
            counter.add(data.count)
        } completionHandler: { @Sendable [weak self] error in
            Task { @MainActor in self?.finish(error == nil ? counter.value : nil) }
        }
    }

    private func finish(_ bytes: Int64?) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: bytes)
        continuation = nil
    }

    func cancel() {
        cancelled = true
        if let requestID { manager.cancelDataRequest(requestID) }
        finish(nil)
    }
}

@MainActor
enum PhotoAssetFileSize {
    static func bytes(for item: PhotoMapItem) async -> Int64? {
        guard !Task.isCancelled, let resource = try? PhotoShareExport.resource(for: item) else { return nil }
        let request = PhotoAssetSizeRequest()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.start(resource, continuation: continuation)
            }
        } onCancel: { Task { @MainActor in request.cancel() } }
    }
}
