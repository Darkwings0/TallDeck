import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PickedMediaTransfer: Transferable {
    let fileURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try Self.copyToStaged(received.file, defaultExt: "mp4")
        }
        FileRepresentation(importedContentType: .image) { received in
            try Self.copyToStaged(received.file, defaultExt: "img")
        }
    }

    private static func copyToStaged(_ sourceURL: URL, defaultExt: String) throws -> PickedMediaTransfer {
        let dir = MediaProcessor.stagedDirectory()
        let ext = sourceURL.pathExtension.isEmpty ? defaultExt : sourceURL.pathExtension.lowercased()
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let cleanName = baseName.isEmpty ? "slide_\(UUID().uuidString.prefix(8))" : baseName
        let dest = dir.appendingPathComponent("\(UUID().uuidString.prefix(6))_\(cleanName).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: sourceURL, to: dest)
        return PickedMediaTransfer(fileURL: dest)
    }
}

final class MediaProcessor {
    static let maxItems = 20
    static let maxImageWidth: CGFloat = 1440
    static let maxImageBytes: Int64 = Int64(7.5 * 1024 * 1024)
    static let maxVideoWidth: CGFloat = 1080
    static let carouselMinVideoSec: Double = 3.0
    static let carouselMaxVideoSec: Double = 60.0
    static let reelMaxVideoSec: Double = 900.0
    static let carouselMaxVideoBytes: Int64 = 95 * 1024 * 1024

    static func stagedDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("talldeck_staged", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func naturalCompare(_ a: String, _ b: String) -> Bool {
        a.localizedStandardCompare(b) == .orderedAscending
    }

    func deleteStagedFile(_ url: URL) {
        let stagedPath = Self.stagedDirectory().standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        if targetPath.hasPrefix(stagedPath) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func clearStagedFiles() {
        try? FileManager.default.removeItem(at: Self.stagedDirectory())
    }

    func inspectPickedItem(_ item: PhotosPickerItem, fallbackIndex: Int) async -> DeckSlide? {
        do {
            guard let transfer = try await item.loadTransferable(type: PickedMediaTransfer.self) else {
                return nil
            }
            let fileURL = transfer.fileURL
            let ext = fileURL.pathExtension.lowercased()
            let isVideo = item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) })
                || ["mp4", "mov", "m4v", "mkv", "webm"].contains(ext)

            let rawFilename = fileURL.lastPathComponent
            let displayName: String = {
                if let underscore = rawFilename.firstIndex(of: "_"), rawFilename.distance(from: rawFilename.startIndex, to: underscore) == 6 {
                    let stripped = String(rawFilename[rawFilename.index(after: underscore)...])
                    if !stripped.isEmpty { return stripped }
                }
                return rawFilename.isEmpty ? "slide_\(fallbackIndex).\(isVideo ? "mp4" : "jpg")" : rawFilename
            }()

            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
            let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

            var width = 0
            var height = 0
            var durationMs: Int64 = 0

            if isVideo {
                let asset = AVURLAsset(url: fileURL)
                if let duration = try? await asset.load(.duration), duration.isNumeric {
                    durationMs = Int64(CMTimeGetSeconds(duration) * 1000.0)
                }
                if let track = try? await asset.loadTracks(withMediaType: .video).first {
                    let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
                    let transform = (try? await track.load(.preferredTransform)) ?? .identity
                    let transformed = naturalSize.applying(transform)
                    width = Int(abs(transformed.width).rounded())
                    height = Int(abs(transformed.height).rounded())
                }
            } else {
                if let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
                   let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                    let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
                    let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
                    let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                    if [5, 6, 7, 8].contains(orientation) {
                        width = rawH
                        height = rawW
                    } else {
                        width = rawW
                        height = rawH
                    }
                } else if let img = UIImage(contentsOfFile: fileURL.path) {
                    width = Int(img.size.width * img.scale)
                    height = Int(img.size.height * img.scale)
                }
            }

            return DeckSlide(
                fileURL: fileURL,
                displayName: displayName,
                kind: isVideo ? .video : .image,
                width: width,
                height: height,
                sizeBytes: sizeBytes,
                durationMs: durationMs,
                mimeType: isVideo ? "video/mp4" : "image/jpeg"
            )
        } catch {
            return nil
        }
    }

    func prepareImage(
        slide: DeckSlide,
        slideNumber: Int,
        totalSlides: Int,
        outDir: URL,
        onLog: (String, LogLevel) -> Void
    ) throws -> URL {
        try Task.checkCancellation()

        guard let rawImage = UIImage(contentsOfFile: slide.fileURL.path) else {
            throw NSError(
                domain: "TallDeck.MediaProcessor",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not open image \(slide.displayName)"]
            )
        }

        // Compute EXIF-oriented pixel size and cap width at 1440px preserving exact 9:16 ratio
        let pixelW = rawImage.size.width * rawImage.scale
        let pixelH = rawImage.size.height * rawImage.scale
        let targetW: CGFloat
        let targetH: CGFloat
        if pixelW > Self.maxImageWidth && pixelW > 0 {
            let scaleRatio = Self.maxImageWidth / pixelW
            targetW = Self.maxImageWidth
            targetH = max(1, (pixelH * scaleRatio).rounded())
        } else {
            targetW = max(1, pixelW.rounded())
            targetH = max(1, pixelH.rounded())
        }

        try Task.checkCancellation()

        // Flatten transparency cleanly onto opaque black RGB canvas and apply EXIF orientation
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetW, height: targetH), format: format)
        let flattened = renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
            rawImage.draw(in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        }

        let outURL = outDir.appendingPathComponent(String(format: "%02d.jpg", slideNumber))
        let qualities: [CGFloat] = [0.95, 0.90, 0.85, 0.80, 0.72, 0.65]
        var writtenSize: Int64 = 0

        for q in qualities {
            try Task.checkCancellation()
            guard let jpegData = flattened.jpegData(compressionQuality: q) else { continue }
            try jpegData.write(to: outURL, options: .atomic)
            writtenSize = Int64(jpegData.count)
            if writtenSize <= Self.maxImageBytes { break }
        }

        let sizeMb = Double(writtenSize) / (1024.0 * 1024.0)
        onLog(
            String(format: "[%d/%d] IMG %@ → %@ (%d×%d, %.2f MB)", slideNumber, totalSlides, slide.displayName, outURL.lastPathComponent, Int(targetW), Int(targetH), sizeMb),
            .info
        )
        return outURL
    }

    func prepareVideo(
        slide: DeckSlide,
        slideNumber: Int,
        totalSlides: Int,
        isCarousel: Bool,
        normalizeVideo: Bool,
        outDir: URL,
        onLog: (String, LogLevel) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        let durationSec = Double(slide.durationMs) / 1000.0
        let maxSec = isCarousel ? Self.carouselMaxVideoSec : Self.reelMaxVideoSec
        if durationSec > 0 && durationSec < Self.carouselMinVideoSec {
            throw NSError(
                domain: "TallDeck.MediaProcessor",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: String(format: "%@ is %.1fs long. Instagram requires ≥ 3.0s.", slide.displayName, durationSec)]
            )
        }
        if durationSec > maxSec {
            let kindLabel = isCarousel ? "carousel video" : "Reel"
            throw NSError(
                domain: "TallDeck.MediaProcessor",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "\(slide.displayName) is \(Int(durationSec))s long. Max for \(kindLabel) is \(Int(maxSec))s."]
            )
        }

        let outURL = outDir.appendingPathComponent(String(format: "%02d.mp4", slideNumber))
        let isMP4 = slide.fileURL.pathExtension.lowercased() == "mp4"
        let needsTranscode = normalizeVideo || !isMP4 || CGFloat(slide.width) > Self.maxVideoWidth

        if needsTranscode {
            onLog("[\(slideNumber)/\(totalSlides)] Normalizing video \(slide.displayName) (\(slide.durationLabel)) to H.264/AAC…", .info)
            do {
                try await exportNormalizedMP4(sourceURL: slide.fileURL, outputURL: outURL)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: outURL)
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                onLog("[\(slideNumber)/\(totalSlides)] Hardware transcode skipped (\(error.localizedDescription.prefix(80))); staging original video…", .warn)
                try? FileManager.default.removeItem(at: outURL)
                try FileManager.default.copyItem(at: slide.fileURL, to: outURL)
            }
        } else {
            try? FileManager.default.removeItem(at: outURL)
            try FileManager.default.copyItem(at: slide.fileURL, to: outURL)
        }

        try Task.checkCancellation()
        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        let sizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if isCarousel && sizeBytes > Self.carouselMaxVideoBytes {
            let mb = Double(sizeBytes) / (1024.0 * 1024.0)
            throw NSError(
                domain: "TallDeck.MediaProcessor",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: String(format: "%@ is %.1f MB (max 100 MB for carousel videos).", slide.displayName, mb)]
            )
        }

        let sizeMb = Double(sizeBytes) / (1024.0 * 1024.0)
        onLog(String(format: "[%d/%d] VID %@ → %@ (%.2f MB)", slideNumber, totalSlides, slide.displayName, outURL.lastPathComponent, sizeMb), .info)
        return outURL
    }

    private func exportNormalizedMP4(sourceURL: URL, outputURL: URL) async throws {
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: outputURL)

        let asset = AVURLAsset(url: sourceURL)
        let preset = AVAssetExportPreset1920x1080
        let chosenPreset = AVAssetExportSession.exportPresets(compatibleWith: asset).contains(preset)
            ? preset
            : AVAssetExportPresetHighestQuality

        guard let session = AVAssetExportSession(asset: asset, presetName: chosenPreset) else {
            throw NSError(
                domain: "TallDeck.MediaProcessor",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Could not initialize AVAssetExportSession"]
            )
        }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        try await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously {
                    cont.resume()
                }
            }
            if Task.isCancelled || session.status == .cancelled {
                try? FileManager.default.removeItem(at: outputURL)
                throw CancellationError()
            }
            guard session.status == .completed else {
                throw session.error ?? NSError(
                    domain: "TallDeck.MediaProcessor",
                    code: 6,
                    userInfo: [NSLocalizedDescriptionKey: "Video export failed with status \(session.status.rawValue)"]
                )
            }
        } onCancel: {
            session.cancelExport()
        }
    }

    static func loadThumbnail(for slide: DeckSlide) async -> UIImage? {
        if slide.kind == .image {
            guard let src = CGImageSourceCreateWithURL(slide.fileURL as CFURL, nil) else {
                return UIImage(contentsOfFile: slide.fileURL.path)
            }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return UIImage(contentsOfFile: slide.fileURL.path)
        } else {
            let asset = AVURLAsset(url: slide.fileURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            let time = CMTime(seconds: 0.5, preferredTimescale: 600)
            return await withCheckedContinuation { cont in
                generator.generateCGImageAsynchronously(for: time) { cgImage, _, _ in
                    if let cgImage {
                        cont.resume(returning: UIImage(cgImage: cgImage))
                    } else {
                        cont.resume(returning: nil)
                    }
                }
            }
        }
    }
}
