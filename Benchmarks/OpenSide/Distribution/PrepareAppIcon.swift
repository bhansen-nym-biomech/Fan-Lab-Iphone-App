import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// This runs on the developer's Mac. Only the opaque composite enters the app.
func renderIcon(source: URL, output: URL) throws {
    guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
          CGImageSourceGetType(input) == UTType.png.identifier as CFString,
          CGImageSourceGetCount(input) == 1,
          let artwork = CGImageSourceCreateImageAtIndex(input, 0, nil) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    // A finished opaque Apple icon already includes its background and safe margins.
    if artwork.width == 1024, artwork.height == 1024,
       [.none, .noneSkipFirst, .noneSkipLast].contains(artwork.alphaInfo) {
        try Data(contentsOf: source).write(to: output, options: .atomic)
        return
    }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let canvas = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    // Match the project navigation surface and leave room for iOS's rounded mask.
    canvas.setFillColor(red: 249/255.0, green: 249/255.0, blue: 250/255.0, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    let scale = 824 / CGFloat(max(artwork.width, artwork.height))
    let width = CGFloat(artwork.width) * scale, height = CGFloat(artwork.height) * scale
    canvas.interpolationQuality = .high
    canvas.draw(artwork, in: CGRect(x: (1024 - width) / 2, y: (1024 - height) / 2,
                                    width: width, height: height))
    guard let image = canvas.makeImage(),
          let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("Expected a PNG input path and an output path.\n".utf8))
    exit(2)
}
try renderIcon(source: URL(fileURLWithPath: CommandLine.arguments[1]),
               output: URL(fileURLWithPath: CommandLine.arguments[2]))
