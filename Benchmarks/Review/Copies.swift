import CryptoKit
import Foundation
import ImageIO

struct Copy: Decodable {
  let path, authorization, sha256: String
}

func localPath(_ root: URL, _ name: String) throws -> URL {
  var url = root
  for part in name.components(separatedBy: "/") {
    guard !["", ".", ".."].contains(part), !part.contains(":"), !part.contains("\\"),
      !part.utf8.contains(0)
    else { throw Failure("相对路径无效") }
    url.appendPathComponent(part, isDirectory: false)
    if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
      throw Failure("禁止符号链接")
    }
  }
  return url
}

struct Copies {
  private let root: URL
  private var hashes: [String: String] = [:]

  init(root: URL, rows: [Copy]) throws {
    self.root = root
    for row in rows {
      let url = try localPath(root, row.path)
      guard ["owner-local-only", "synthetic-v1"].contains(row.authorization),
        ["jpg", "jpeg"].contains(url.pathExtension.lowercased()), hashes[row.path] == nil
      else { throw Failure("清单含未授权、重复或非 JPEG 条目") }
      hashes[row.path] = row.sha256
    }
  }

  func verified(_ path: String) throws -> Data {
    guard let expected = hashes[path] else { throw Failure("副本不在清单内") }
    let data = try Data(contentsOf: localPath(root, path))
    guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected
    else { throw Failure("副本 SHA-256 不匹配") }
    return data
  }

  func image(_ path: String) throws -> CGImage {
    let data = try verified(path)
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 1920,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) as String? == "public.jpeg",
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw Failure("JPEG 解码失败") }
    return image
  }
}
