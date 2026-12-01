#!/usr/bin/env python3
"""Run the real review store/gesture logic on macOS without accessing a photo library."""
from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).resolve().parents[1]
media = (root / "apps/ios/PhotoLibraryMap.swift").read_text()
review = (root / "apps/ios/PhotoReview.swift").read_text()
item = "struct PhotoMapItem:" + media.split("struct PhotoMapItem:", 1)[1].split("@MainActor", 1)[0]
logic = review[review.index("struct PhotoLocalComment:"):review.index("struct PhotoReviewManager:")]
# iOS file protection requires iOS. Exercise the same atomic writer on macOS.
logic = logic.replace(", .completeFileProtectionUnlessOpen", "")

checks = r'''
@main
struct ReviewChecks {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = PhotoMapItem(id: "A", date: Date(), lat: 39.9, lng: 116.4, isVideo: false, duration: 0, modifiedAt: nil)
        let b = PhotoMapItem(id: "B", date: nil, lat: 31, lng: 121, isVideo: true, duration: 65, modifiedAt: nil)
        let store = PhotoReviewStore(directory: directory)
        try store.stage([a, a, b]); try store.stage([a])
        precondition(store.pending.count == 2)
        try store.undo()
        precondition(store.pending.isEmpty)
        try store.stage([a, b]); try store.unstage([a.id])
        precondition(store.pending.map(\.id) == [b.id])
        try store.exclude([a], place: "北京")
        precondition(store.isExcluded(a))
        let moved = PhotoMapItem(id: a.id, date: a.date, lat: 40.1, lng: 116.4, isVideo: false, duration: 0, modifiedAt: nil)
        precondition(!store.isExcluded(moved))
        try store.addComment("  本机评论  ", id: a.id)
        try store.saveDraft("保留原始构图", key: "ai:A")
        let restored = PhotoReviewStore(directory: directory)
        precondition(restored.pending.map(\.id) == [b.id])
        precondition(restored.isExcluded(a))
        precondition(restored.comments(for: a.id).first?.text == "本机评论")
        precondition(restored.draft(for: "ai:A") == "保留原始构图")
        try restored.restore(a.id)
        precondition(!restored.isExcluded(a))
        try FileManager.default.removeItem(at: directory)
        do { try restored.stage([a]); preconditionFailure("write failure must throw") }
        catch { precondition(restored.pending.map(\.id) == [b.id]) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = directory.appendingPathComponent("records.json")
        try Data("unreadable".utf8).write(to: corrupt)
        let damaged = PhotoReviewStore(directory: directory)
        precondition(damaged.storageError != nil)
        do { try damaged.stage([a]); preconditionFailure("corrupt records must be protected") } catch {}
        let preserved = try Data(contentsOf: corrupt)
        precondition(String(data: preserved, encoding: .utf8) == "unreadable")
        let ids = ["A", "B", "C", "D", "E"]
        precondition(PhotoSelectionRange.applying(ids: ids, from: 1, to: 3, baseline: ["A"], adding: true) == ["A", "B", "C", "D"])
        precondition(PhotoSelectionRange.applying(ids: ids, from: 3, to: 1, baseline: Set(ids), adding: false) == ["A", "E"])
        precondition(PhotoSelectionRange.applying(ids: ids, from: 0, to: 99, baseline: ["A"], adding: true) == ["A"])
        precondition(PhotoPreviewGesture.action(translation: CGSize(width: -120, height: 10), width: 390) == .stage)
        precondition(PhotoPreviewGesture.action(translation: CGSize(width: 120, height: 10), width: 390) == .actions)
        precondition(PhotoPreviewGesture.action(translation: CGSize(width: 10, height: -110), width: 390) == .info)
        precondition(PhotoPreviewGesture.action(translation: CGSize(width: 10, height: 110), width: 390) == .close)
        precondition(PhotoPreviewGesture.action(translation: CGSize(width: 110, height: 110), width: 390) == nil)
        precondition(PhotoPreviewGesture.action(translation: CGSize(width: -30, height: 0), width: 390) == nil)
        precondition(b.durationLabel == "1:05")
        print("PASS: staging/undo, persistence, scoped exclusion/restore, local comments/drafts, write rollback, corrupt-file protection, range selection, swipe directions")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="zhixing-review-check-") as temporary:
    directory = Path(temporary)
    source = directory / "ReviewChecks.swift"
    source.write_text("import Foundation\nimport Observation\nimport Photos\nimport MapKit\n" + item + logic + checks)
    executable = directory / "ReviewChecks"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "6", str(source), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
