// Writes the integration-test fixtures: 8 JPEGs with distinct colours and `video.mp4`.
//
// Usage: swift scripts/make-fixtures.swift <outdir>
//
//   lisbon.jpg, berlin.jpg, honolulu.jpg   GPS in EXIF (album "Trip"; Berlin is the favourite)
//   plain-a.jpg, plain-b.jpg               no GPS (plain-a gets archived)
//   portrait.jpg                           portrait orientation, no GPS
//   locked.jpg, trashed.jpg                no GPS (moved to the locked folder / the trash)
//   video.mp4                              1 s of black H.264 frames
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Photo {
    let name: String
    let width: Int
    let height: Int
    let rgb: (CGFloat, CGFloat, CGFloat)
    let gps: (lat: Double, lon: Double)?
    let taken: String
}

let photos: [Photo] = [
    Photo(name: "lisbon", width: 1200, height: 800, rgb: (0.85, 0.30, 0.20), gps: (38.7223, -9.1393), taken: "2024:05:01 10:00:00"),
    Photo(name: "berlin", width: 1200, height: 800, rgb: (0.20, 0.45, 0.85), gps: (52.5200, 13.4050), taken: "2024:06:02 11:00:00"),
    Photo(name: "honolulu", width: 1200, height: 800, rgb: (0.15, 0.70, 0.35), gps: (21.3069, -157.8583), taken: "2024:07:03 12:00:00"),
    Photo(name: "plain-a", width: 1200, height: 800, rgb: (0.90, 0.80, 0.15), gps: nil, taken: "2024:08:04 13:00:00"),
    Photo(name: "plain-b", width: 1200, height: 800, rgb: (0.60, 0.25, 0.70), gps: nil, taken: "2024:09:05 14:00:00"),
    Photo(name: "portrait", width: 800, height: 1200, rgb: (0.10, 0.65, 0.70), gps: nil, taken: "2024:10:06 15:00:00"),
    Photo(name: "locked", width: 1200, height: 800, rgb: (0.95, 0.55, 0.10), gps: nil, taken: "2024:11:07 16:00:00"),
    Photo(name: "trashed", width: 1200, height: 800, rgb: (0.45, 0.45, 0.45), gps: nil, taken: "2024:12:08 17:00:00"),
]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make-fixtures: \(message)\n".utf8))
    exit(1)
}

func makeImage(_ photo: Photo) -> CGImage {
    guard
        let context = CGContext(
            data: nil, width: photo.width, height: photo.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { fail("cannot create a bitmap context") }
    let (r, g, b) = photo.rgb
    context.setFillColor(red: r, green: g, blue: b, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
    // A lighter band so the photos are not flat, and stay distinct even after JPEG compression.
    context.setFillColor(red: min(1, r + 0.2), green: min(1, g + 0.2), blue: min(1, b + 0.2), alpha: 1)
    context.fill(CGRect(x: 0, y: photo.height / 3, width: photo.width, height: photo.height / 3))
    guard let image = context.makeImage() else { fail("cannot render \(photo.name)") }
    return image
}

func writeJPEG(_ photo: Photo, to url: URL) {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { fail("cannot create \(url.path)") }
    var properties: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 0.9,
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: photo.taken,
            kCGImagePropertyExifDateTimeDigitized: photo.taken,
        ],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFDateTime: photo.taken],
    ]
    if let gps = photo.gps {
        properties[kCGImagePropertyGPSDictionary] = [
            kCGImagePropertyGPSLatitude: abs(gps.lat),
            kCGImagePropertyGPSLatitudeRef: gps.lat >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude: abs(gps.lon),
            kCGImagePropertyGPSLongitudeRef: gps.lon >= 0 ? "E" : "W",
        ]
    }
    CGImageDestinationAddImage(destination, makeImage(photo), properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fail("cannot write \(url.path)") }
}

/// One second of black 320x240 frames at 10 fps.
func writeVideo(to url: URL) async {
    try? FileManager.default.removeItem(at: url)
    let width = 320
    let height = 240
    let fps: Int32 = 10
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { fail("cannot create \(url.path)") }
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let attributes = CVPixelBufferCreationAttributes(
        pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
        size: CVImageSize(width: width, height: height))
    let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
    do {
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<Int(fps) {
            let buffer = try CVMutablePixelBuffer(attributes)
            buffer.withUnsafeBuffer { pixels in
                CVPixelBufferLockBaseAddress(pixels, [])
                memset(CVPixelBufferGetBaseAddress(pixels), 0, CVPixelBufferGetDataSize(pixels))
                CVPixelBufferUnlockBaseAddress(pixels, [])
            }
            try await receiver.append(
                CVReadOnlyPixelBuffer(buffer), with: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
    } catch {
        fail("cannot write the video: \(error)")
    }
    receiver.finish()
    await writer.finishWriting()
    guard writer.status == .completed else { fail("video failed: \(String(describing: writer.error))") }
}

guard CommandLine.arguments.count == 2 else { fail("usage: swift scripts/make-fixtures.swift <outdir>") }
let outdir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: outdir, withIntermediateDirectories: true)
} catch {
    fail("cannot create \(outdir.path): \(error)")
}
for photo in photos {
    writeJPEG(photo, to: outdir.appendingPathComponent("\(photo.name).jpg"))
}
await writeVideo(to: outdir.appendingPathComponent("video.mp4"))
print("make-fixtures: wrote \(photos.count) photos and video.mp4 to \(outdir.path)")
