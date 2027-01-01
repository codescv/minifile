// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

public enum RarFormat: Sendable {
  public static let unknown = 0
  public static let rar4 = 4
  public static let rar5 = 5

  public static let rar4SigLen = 7
  public static let rar5SigLen = 8

  private static let sigRar4: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
  private static let sigRar5: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]

  public static func detect(_ head: Data) -> Int {
    let bytes = [UInt8](head.prefix(8))
    return detect(bytes)
  }

  public static func detect(_ head: [UInt8]) -> Int {
    if head.count >= rar5SigLen {
      var ok = true
      for i in 0..<rar5SigLen {
        if head[i] != sigRar5[i] {
          ok = false
          break
        }
      }
      if ok { return rar5 }
    }
    if head.count >= rar4SigLen {
      var ok = true
      for i in 0..<rar4SigLen {
        if head[i] != sigRar4[i] {
          ok = false
          break
        }
      }
      if ok { return rar4 }
    }
    return unknown
  }
}

public enum RarVolumeNaming: Sendable {
  private static let newStyleRegex = try! NSRegularExpression(
    pattern: "^(.*\\.part)(\\d+)(\\.rar)$",
    options: [.caseInsensitive]
  )
  private static let oldExtRegex = try! NSRegularExpression(
    pattern: "^(.*)\\.([r-z])(\\d\\d)$",
    options: [.caseInsensitive]
  )
  private static let rarExtRegex = try! NSRegularExpression(
    pattern: "^(.*)\\.rar$",
    options: [.caseInsensitive]
  )

  private static func groups(_ regex: NSRegularExpression, in string: String) -> [String]? {
    let ns = string as NSString
    let range = NSRange(location: 0, length: ns.length)
    guard let match = regex.firstMatch(in: string, options: [], range: range) else { return nil }
    var out: [String] = []
    for i in 0..<match.numberOfRanges {
      let r = match.range(at: i)
      if r.location != NSNotFound {
        out.append(ns.substring(with: r))
      } else {
        out.append("")
      }
    }
    return out
  }

  public static func isNewStyle(_ name: String) -> Bool {
    groups(newStyleRegex, in: name) != nil
  }

  public static func parsePartNumber(_ name: String) -> Int? {
    guard let g = groups(newStyleRegex, in: name), g.count >= 3 else { return nil }
    return Int(g[2])
  }

  public static func firstVolumeName(_ openedName: String) -> String {
    if let g = groups(newStyleRegex, in: openedName), g.count >= 4 {
      let prefix = g[1]
      let digits = g[2]
      let ext = g[3]
      let one = String(repeating: "0", count: max(0, digits.count - 1)) + "1"
      return "\(prefix)\(one)\(ext)"
    }
    if let g = groups(oldExtRegex, in: openedName), g.count >= 4 {
      let base = g[1]
      let letter = g[2]
      let isUpper = letter == letter.uppercased() && letter != letter.lowercased()
      return "\(base)\(isUpper ? ".RAR" : ".rar")"
    }
    return openedName
  }

  public static func volumeName(firstName: String, index: Int, newStyle: Bool) -> String {
    precondition(index >= 0, "Volume index must be non-negative")
    if newStyle {
      if let g = groups(newStyleRegex, in: firstName), g.count >= 4 {
        let prefix = g[1]
        let width = g[2].count
        let ext = g[3]
        let raw = String(index + 1)
        let numStr = raw.count >= width ? raw : String(repeating: "0", count: width - raw.count) + raw
        return "\(prefix)\(numStr)\(ext)"
      }
      if let g = groups(rarExtRegex, in: firstName), g.count >= 2 {
        let base = g[1]
        let ext = firstName.hasSuffix(".RAR") ? ".RAR" : ".rar"
        return "\(base).part\(index + 1)\(ext)"
      }
      return "\(firstName).part\(index + 1).rar"
    }

    if index == 0 { return firstName }
    let base: String
    if let g = groups(rarExtRegex, in: firstName), g.count >= 2 {
      base = g[1]
    } else {
      base = firstName
    }
    let upper = firstName.hasSuffix(".RAR")
    let sub = index - 1
    let letterOffset = sub / 100
    let num = sub % 100
    let scalar: UInt32
    if letterOffset < 9 {
      scalar = (upper ? UInt32(Character("R").asciiValue!) : UInt32(Character("r").asciiValue!))
        &+ UInt32(letterOffset)
    } else {
      scalar = (upper ? UInt32(Character("A").asciiValue!) : UInt32(Character("a").asciiValue!))
        &+ UInt32((letterOffset - 9) % 26)
    }
    let letter = Character(UnicodeScalar(scalar)!)
    let numStr = num < 10 ? "0\(num)" : "\(num)"
    return "\(base).\(letter)\(numStr)"
  }
}
