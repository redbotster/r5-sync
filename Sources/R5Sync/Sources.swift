import Foundation
import ImageCaptureCore
import AppKit

/// One file that lives on a camera or memory card.
struct RemoteFile: Identifiable {
    let id: String          // stable key: source + path
    let name: String
    let size: Int64
    let date: Date?
    /// Where the file lives when the source is a mounted card (nil for a camera over USB).
    var localURL: URL? = nil
    /// Copies the file into `dir` as `filename`, returning the URL it was written to.
    let fetch: (_ dir: URL, _ filename: String) async throws -> URL
}

enum SourceKind { case camera, card }

/// A place to pull photos from: a USB-connected camera or a mounted memory card.
protocol PhotoSource: AnyObject {
    var id: String { get }
    var displayName: String { get }
    var kind: SourceKind { get }
    var detail: String { get }
    var isReady: Bool { get }
    func listFiles() async throws -> [RemoteFile]
}

struct SyncError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

// MARK: - Camera over USB (PTP via ImageCaptureCore)

final class CameraSource: NSObject, PhotoSource, ICCameraDeviceDelegate {
    let device: ICCameraDevice
    var onChange: (() -> Void)?
    private(set) var isReady = false
    private(set) var sessionError: String?

    init(device: ICCameraDevice) {
        self.device = device
        super.init()
        device.delegate = self
    }

    var id: String { "camera:" + (device.uuidString ?? device.name ?? "unknown") }
    var displayName: String { device.name ?? "Camera" }
    var kind: SourceKind { .camera }
    var detail: String {
        if let e = sessionError { return e }
        if !isReady { return "Connecting… (reading card catalog)" }
        var parts: [String] = []
        if device.batteryLevelAvailable { parts.append("Battery \(device.batteryLevel)%") }
        return parts.joined(separator: " · ")
    }

    func open() {
        device.requestOpenSession()
    }

    func close() {
        if device.hasOpenSession { device.requestCloseSession() }
    }

    func listFiles() async throws -> [RemoteFile] {
        guard isReady else { throw SyncError("Camera is not ready yet") }
        let files = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        return files.map { f in
            let path = Self.path(of: f)
            return RemoteFile(
                id: id + ":" + path,
                name: f.name ?? "unnamed",
                size: Int64(f.fileSize),
                date: f.exifCreationDate ?? f.fileCreationDate ?? f.creationDate,
                fetch: { [weak self] dir, filename in
                    guard self != nil else { throw SyncError("Camera disconnected") }
                    return try await Self.download(f, to: dir, as: filename)
                })
        }
    }

    private static func path(of item: ICCameraItem) -> String {
        var parts: [String] = [item.name ?? "?"]
        var p = item.parentFolder
        while let folder = p { parts.insert(folder.name ?? "?", at: 0); p = folder.parentFolder }
        return parts.joined(separator: "/")
    }

    @MainActor
    private static func download(_ file: ICCameraFile, to dir: URL, as filename: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let options: [ICDownloadOption: Any] = [
                .downloadsDirectoryURL: dir,
                .saveAsFilename: filename,
                .overwrite: true,
            ]
            var finished = false
            let progress = file.requestDownload(options: options) { savedName, error in
                DispatchQueue.main.async {
                    guard !finished else { return }
                    finished = true
                    if let error { cont.resume(throwing: error); return }
                    cont.resume(returning: dir.appendingPathComponent(savedName ?? filename))
                }
            }
            // Watchdog: if no bytes move for 30 s the USB link is wedged — cancel so we can retry.
            var last = -1.0
            var stalledFor = 0
            Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { t in
                if finished { t.invalidate(); return }
                let now = progress?.fractionCompleted ?? 0
                if now == last { stalledFor += 5 } else { stalledFor = 0; last = now }
                if stalledFor >= 30 {
                    t.invalidate()
                    progress?.cancel()
                    finished = true
                    cont.resume(throwing: SyncError("Transfer stalled (no data for 30 s)"))
                }
            }
        }
    }

    // MARK: ICCameraDeviceDelegate / ICDeviceDelegate

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error { sessionError = "Could not open camera: \(error.localizedDescription)" }
        onChange?()
    }
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        isReady = true
        onChange?()
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) { isReady = false; onChange?() }
    func didRemove(_ device: ICDevice) { isReady = false; onChange?() }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) { if isReady { onChange?() } }
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) { if isReady { onChange?() } }
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) { onChange?() }
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) { onChange?() }
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        sessionError = "Camera is locked — unlock it / check its USB mode"
        onChange?()
    }
}

// MARK: - Memory card in a card reader (mounted volume with a DCIM folder)

final class CardSource: PhotoSource {
    let volume: URL
    init(volume: URL) { self.volume = volume }

    var id: String { "card:" + volume.path }
    var displayName: String { volume.lastPathComponent }
    var kind: SourceKind { .card }
    var isReady: Bool { true }
    var detail: String { "Card reader · " + volume.path }

    static func isPhotoCard(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("DCIM").path, isDirectory: &isDir) && isDir.boolValue
    }

    func listFiles() async throws -> [RemoteFile] {
        let root = volume.appendingPathComponent("DCIM")
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
        return try await Task.detached(priority: .userInitiated) { [id] in
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                         options: [.skipsHiddenFiles]) else {
                throw SyncError("Can't read \(root.path)")
            }
            var out: [RemoteFile] = []
            for case let url as URL in e {
                let v = try url.resourceValues(forKeys: Set(keys))
                guard v.isRegularFile == true else { continue }
                out.append(RemoteFile(
                    id: id + ":" + url.path,
                    name: url.lastPathComponent,
                    size: Int64(v.fileSize ?? 0),
                    date: v.creationDate ?? v.contentModificationDate,
                    localURL: url,
                    fetch: { dir, filename in
                        try await Task.detached {
                            let dest = dir.appendingPathComponent(filename)
                            try? FileManager.default.removeItem(at: dest)
                            let hash = try ChecksumStore.copyAndHash(from: url, to: dest)
                            ChecksumStore.remember(hash, for: dest)
                            return dest
                        }.value
                    }))
            }
            return out
        }.value
    }
}
