import ImageIO
import UIKit

enum Pictures {
  static let folder: URL = {
    let d = appFolder.appendingPathComponent("pictures", isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
  }()

  /// Saves a photo at the size the model reads (long side 1536), upright. Returns its file name.
  static func save(_ data: Data) throws -> String {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let im = CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1536] as CFDictionary),
          let jpeg = UIImage(cgImage: im).jpegData(compressionQuality: 0.95) else { throw AppError("This photo can't be opened.") }
    let name = UUID().uuidString + ".jpg"
    try jpeg.write(to: folder.appendingPathComponent(name), options: .atomic)
    return name
  }
  static func image(_ name: String) -> UIImage? { UIImage(contentsOfFile: folder.appendingPathComponent(name).path) }
  static func delete(_ name: String) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }

  static func pixels(_ name: String) throws -> Pixels {
    guard let im = image(name)?.cgImage else { throw AppError("A photo in this chat is missing.") }
    let w = im.width, h = im.height
    var rgba = [UInt8](repeating: 255, count: w * h * 4)
    let drawn = rgba.withUnsafeMutableBytes { p -> Bool in
      guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
      c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
      c.fill(CGRect(x: 0, y: 0, width: w, height: h))
      c.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { throw AppError("This photo can't be opened.") }
    var rgb = [UInt8](repeating: 0, count: w * h * 3)
    for i in 0 ..< w * h { rgb[3 * i] = rgba[4 * i]; rgb[3 * i + 1] = rgba[4 * i + 1]; rgb[3 * i + 2] = rgba[4 * i + 2] }
    let (gh, gw) = grid(w, h)
    return Pixels(rgb: rgb, width: Int32(w), height: Int32(h), gridHeight: Int32(gh), gridWidth: Int32(gw))
  }

  /// lfm.py's picture_grid: multiples of 32 pixels, 65,536 to 16,777,216 pixels in all.
  static func grid(_ w: Int, _ h: Int) -> (Int, Int) {
    let f = 32.0, lo = 65_536.0, hi = 16_777_216.0, W = Double(w), H = Double(h)
    var hb = (H / f).rounded(.toNearestOrEven) * f, wb = (W / f).rounded(.toNearestOrEven) * f
    if hb * wb > hi {
      let b = (H * W / hi).squareRoot()
      hb = max(f, (H / b / f).rounded(.down) * f); wb = max(f, (W / b / f).rounded(.down) * f)
    } else if hb * wb < lo {
      let b = (lo / (H * W)).squareRoot()
      hb = (H * b / f).rounded(.up) * f; wb = (W * b / f).rounded(.up) * f
    }
    return (Int(hb), Int(wb))
  }
}
