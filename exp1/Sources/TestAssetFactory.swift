import Photos
import UIKit
import AVFoundation

/// Creates synthetic test assets inside the "SwipeClean-Test" album and records their IDs.
enum TestAssetFactory {
    static let albumTitle = "SwipeClean-Test"
    static let defaultsKey = "SwipeCleanTestAssetIDs"

    private final class Box: @unchecked Sendable { var id: String? }

    // MARK: recorded IDs
    static func recordedIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
    }
    static func setRecordedIDs(_ ids: Set<String>) {
        UserDefaults.standard.set(Array(ids).sorted(), forKey: defaultsKey)
    }
    private static func record(_ id: String) {
        var s = recordedIDs()
        s.insert(id)
        setRecordedIDs(s)
    }

    // MARK: rendering
    private static func renderImage(size: CGSize, lines: [String], hue: CGFloat) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor(hue: hue, saturation: 0.9, brightness: 1.0, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size.width / 9, weight: .heavy),
                .foregroundColor: UIColor.white,
                .paragraphStyle: para
            ]
            let text = lines.joined(separator: "\n") as NSString
            let rect = CGRect(x: 40, y: size.height * 0.3, width: size.width - 80, height: size.height * 0.4)
            text.draw(in: rect, withAttributes: attrs)
        }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    // MARK: photo
    static func generatePhoto() async throws -> String {
        let hue = CGFloat.random(in: 0...1)
        let img = renderImage(size: CGSize(width: 1080, height: 1920),
                              lines: ["SWIPECLEAN TEST", stamp()], hue: hue)
        guard let data = img.jpegData(compressionQuality: 0.9) else {
            throw NSError(domain: "TestAssetFactory", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "JPEG encoding failed"])
        }
        return try await save { req in
            req.addResource(with: .photo, data: data, options: nil)
        }
    }

    // MARK: video
    static func generateVideo() async throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("swipeclean-test-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeVideo(to: url)
        return try await save { req in
            req.addResource(with: .video, fileURL: url, options: nil)
        }
    }

    private static func writeVideo(to url: URL) async throws {
        let width = 720, height = 1280, fps = 30, frames = 60
        let hue = CGFloat.random(in: 0...1)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ])
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "TestAssetFactory", code: 2,
                                          userInfo: [NSLocalizedDescriptionKey: "startWriting failed"])
        }
        writer.startSession(atSourceTime: .zero)
        let stampText = stamp()
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let h = (hue + CGFloat(i) / CGFloat(frames) * 0.3).truncatingRemainder(dividingBy: 1)
            let img = renderImage(size: CGSize(width: width, height: height),
                                  lines: ["SWIPECLEAN TEST VIDEO", stampText], hue: h)
            guard let pool = adaptor.pixelBufferPool else {
                throw NSError(domain: "TestAssetFactory", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "No pixel buffer pool"])
            }
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
            guard let pb = pbOut, let cg = img.cgImage else {
                throw NSError(domain: "TestAssetFactory", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "Pixel buffer creation failed"])
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb),
                                   width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                       | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            if !adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))) {
                throw writer.error ?? NSError(domain: "TestAssetFactory", code: 5,
                                              userInfo: [NSLocalizedDescriptionKey: "append failed"])
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "TestAssetFactory", code: 6,
                                          userInfo: [NSLocalizedDescriptionKey: "finishWriting status \(writer.status.rawValue)"])
        }
    }

    // MARK: save into album
    private static func fetchAlbum() -> PHAssetCollection? {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", albumTitle)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts).firstObject
    }

    private static func save(_ configure: @escaping @Sendable (PHAssetCreationRequest) -> Void) async throws -> String {
        let box = Box()
        let existing = fetchAlbum()
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            configure(req)
            guard let placeholder = req.placeholderForCreatedAsset else { return }
            box.id = placeholder.localIdentifier
            let albumReq: PHAssetCollectionChangeRequest?
            if let existing = existing {
                albumReq = PHAssetCollectionChangeRequest(for: existing)
            } else {
                albumReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumTitle)
            }
            albumReq?.addAssets([placeholder] as NSArray)
        }
        guard let id = box.id else {
            throw NSError(domain: "TestAssetFactory", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "No placeholder identifier"])
        }
        record(id)
        return id
    }
}
