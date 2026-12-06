import AVFoundation
import SwiftUI
import UIKit
import VisionKit


enum DocumentScanError: LocalizedError {
    case unavailable, cameraDenied, invalidDocument, tooLarge, captureFailed

    var errorDescription: String? {
        switch self {
        case .unavailable: localized("Document scanning is not available on this device. Choose a file instead.")
        case .cameraDenied: localized("Allow camera access in iOS Settings to scan a document.")
        case .invalidDocument: localized("Scan 1–20 pages with ordinary page sizes.")
        case .tooLarge: localized("This scan is too large. Scan fewer pages and try again.")
        case .captureFailed: localized("The document could not be scanned. Try again or choose a file.")
        }
    }
}

final class ScannedDocument: Sendable, Identifiable {
    let url: URL
    var id: URL { url }
    private let directory: URL

    init(directory: URL, name: String = "Scanned document.pdf") throws {
        self.directory = directory.appendingPathComponent("basstok-scan-" + UUID().uuidString, isDirectory: true)
        url = self.directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
    }

    func discard() { try? FileManager.default.removeItem(at: directory) }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
enum DocumentScanPDF {
    static let maximumPages = 20
    static let maximumBytes = 8 * 1024 * 1024

    static func prepare(pageCount: Int, directory: URL = FileManager.default.temporaryDirectory,
        byteLimit: Int = maximumBytes, imageForPage: (Int) throws -> UIImage) async throws -> ScannedDocument {
        try Task.checkCancellation()
        guard (1...maximumPages).contains(pageCount), (1...maximumBytes).contains(byteLimit) else {
            throw DocumentScanError.invalidDocument
        }
        let output = try ScannedDocument(directory: directory)
        var accepted = false
        defer { if !accepted { output.discard() } }
        guard FileManager.default.createFile(atPath: output.url.path, contents: nil,
                attributes: [.posixPermissions: 0o600, .protectionKey: FileProtectionType.complete]),
              let context = CGContext(output.url as CFURL, mediaBox: nil, nil) else {
            throw DocumentScanError.captureFailed
        }
        var closed = false
        defer { if !closed { context.closePDF() } }
        var compressedBytes = 0
        for index in 0..<pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                let source = try imageForPage(index)
                let size = source.size
                guard let pixels = source.cgImage, source.scale.isFinite, source.scale > 0,
                      pixels.width > 0, pixels.height > 0, pixels.width <= 8192, pixels.height <= 8192,
                      pixels.width * pixels.height <= 16_000_000,
                      size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
                      size.width <= 12_000, size.height <= 12_000,
                      (1.0 / 3...3).contains(size.height / size.width) else {
                    throw DocumentScanError.invalidDocument
                }
                let longest = max(size.width, size.height)
                let scale = min(1, 2400 / longest)
                let raster = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1; format.opaque = true
                let image = UIGraphicsImageRenderer(size: raster, format: format).image { drawing in
                    UIColor.white.setFill()
                    drawing.fill(CGRect(origin: .zero, size: raster))
                    source.draw(in: CGRect(origin: .zero, size: raster))
                }
                guard let jpeg = image.jpegData(compressionQuality: 0.8),
                      let provider = CGDataProvider(data: jpeg as CFData),
                      let compressed = CGImage(jpegDataProviderSource: provider, decode: nil,
                        shouldInterpolate: true, intent: .defaultIntent) else { throw DocumentScanError.invalidDocument }
                guard jpeg.count <= byteLimit - compressedBytes else { throw DocumentScanError.tooLarge }
                compressedBytes += jpeg.count
                var bounds = CGRect(x: 0, y: 0, width: size.width * 792 / longest, height: size.height * 792 / longest)
                let box = Data(bytes: &bounds, count: MemoryLayout<CGRect>.size)
                context.beginPDFPage([kCGPDFContextMediaBox as String: box] as CFDictionary)
                context.draw(compressed, in: bounds)
                context.endPDFPage()
            }
            await Task.yield()
        }
        try Task.checkCancellation()
        context.closePDF(); closed = true
        let bytes = try output.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= byteLimit else { throw DocumentScanError.tooLarge }
        accepted = true
        return output
    }
}

@MainActor
struct DocumentScanView: View {
    @Environment(\.scenePhase) private var scenePhase
    let isCurrent: () -> Bool
    let completed: (Result<ScannedDocument?, any Error>) -> Void
    @State private var cameraDenied: Bool = {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        return status == .denied || status == .restricted
    }()
    @State private var finished = false

    static var isSupported: Bool {
        return VNDocumentCameraViewController.isSupported
    }

    private var usesSyntheticScan: Bool {
        false
    }

    var body: some View {
        Group {
            if Self.isSupported && !cameraDenied && !usesSyntheticScan {
                // Present Apple's scanner immediately. iOS owns camera consent;
                // the app does not insert a preparation screen before it.
                DocumentCamera(isCurrent: isCurrent, completed: finish).ignoresSafeArea()
            } else {
                NavigationStack {
                    Group {
                        if cameraDenied {
                            ContentUnavailableView {
                                SwiftUI.Label(localized("Allow camera access"), systemImage: "camera")
                            } description: {
                                Text(DocumentScanError.cameraDenied.localizedDescription)
                            } actions: {
                                Button(localized("Open Settings"), action: openBasstokSettings)
                                    .accessibilityIdentifier("document-scan-open-settings")
                            }
                        } else {
                            ContentUnavailableView(localized("Scan documents"), systemImage: "doc.viewfinder")
                        }
                    }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(localized("Cancel")) { finish(.success(nil)) }
                            }
                        }
                }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active, !finished, isCurrent() else { return }
            do {
                guard Self.isSupported else { finish(.failure(DocumentScanError.unavailable)); return }
                let status = AVCaptureDevice.authorizationStatus(for: .video)
                cameraDenied = status == .denied || status == .restricted
            } catch is CancellationError { }
            catch { finish(.failure(error)) }
        }
    }

    private func finish(_ result: Result<ScannedDocument?, any Error>) {
        if case .failure(let error) = result, let scanError = error as? DocumentScanError,
           case .cameraDenied = scanError, !finished, isCurrent() {
            cameraDenied = true
            return
        }
        guard !finished, isCurrent(), !Task.isCancelled else {
            if case .success(let file) = result { file?.discard() }
            return
        }
        finished = true
        completed(result)
    }
}

@MainActor
struct DocumentCamera: UIViewControllerRepresentable {
    let isCurrent: () -> Bool
    let completed: (Result<ScannedDocument?, any Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(isCurrent: isCurrent, completed: completed) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: VNDocumentCameraViewController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.invalidate()
    }

    @MainActor final class Coordinator: NSObject, @preconcurrency VNDocumentCameraViewControllerDelegate {
        private let isCurrent: () -> Bool
        private var completed: ((Result<ScannedDocument?, any Error>) -> Void)?
        private var operation: Task<Void, Never>?

        init(isCurrent: @escaping () -> Bool, completed: @escaping (Result<ScannedDocument?, any Error>) -> Void) {
            self.isCurrent = isCurrent; self.completed = completed
        }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            receive(pageCount: scan.pageCount) { scan.imageOfPage(at: $0) }
        }
        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { cancel() }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: any Error) {
            operation?.cancel()
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            finish(.failure(status == .denied || status == .restricted ? DocumentScanError.cameraDenied : .captureFailed))
        }
        func receive(pageCount: Int, imageForPage: @escaping (Int) throws -> UIImage) {
            guard completed != nil, operation == nil, isCurrent() else { return }
            operation = Task {
                do {
                    let file = try await DocumentScanPDF.prepare(pageCount: pageCount) { index in
                        guard isCurrent() else { throw CancellationError() }
                        return try imageForPage(index)
                    }
                    finish(.success(file))
                } catch is CancellationError { }
                catch { finish(.failure(error)) }
            }
        }
        func finish(_ result: Result<ScannedDocument?, any Error>) {
            let callback = completed; completed = nil
            guard let callback, isCurrent(), !Task.isCancelled else {
                if case .success(let file) = result { file?.discard() }
                return
            }
            callback(result)
        }
        func cancel() { operation?.cancel(); finish(.success(nil)) }
        func invalidate() { operation?.cancel(); completed = nil }
    }
}
