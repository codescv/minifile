import Foundation

/// Pure-Swift arbitrary-precision unsigned integer with little-endian `UInt64` limbs and Montgomery
/// CIOS modular arithmetic for RFC 5054 2048-bit SRP-6a.
public struct SRPBigUInt: Equatable, Comparable, Hashable, Sendable {
  /// Little-endian 64-bit limbs, canonicalized with no trailing zero limbs (`0` is `[]`).
  public private(set) var limbs: [UInt64]

  public static let zero = SRPBigUInt(limbs: [])
  public static let one = SRPBigUInt(limbs: [1])

  public init(_ value: UInt64) {
    self.limbs = value == 0 ? [] : [value]
  }

  public init(limbs: [UInt64]) {
    var trimmed = limbs
    while trimmed.last == 0 {
      trimmed.removeLast()
    }
    self.limbs = trimmed
  }

  /// Parses an unsigned big-endian byte sequence.
  public init(bigEndianData data: Data) {
    guard !data.isEmpty else {
      self.init(limbs: [])
      return
    }
    let bytes = Array(data)
    var firstNonZero = 0
    while firstNonZero < bytes.count && bytes[firstNonZero] == 0 {
      firstNonZero += 1
    }
    guard firstNonZero < bytes.count else {
      self.init(limbs: [])
      return
    }
    let slice = bytes[firstNonZero...]
    let limbCount = (slice.count + 7) / 8
    var out = [UInt64](repeating: 0, count: limbCount)
    var byteIdx = bytes.count
    for limbIdx in 0..<limbCount {
      var word: UInt64 = 0
      let start = max(firstNonZero, byteIdx - 8)
      for i in start..<byteIdx {
        word = (word << 8) | UInt64(bytes[i])
      }
      out[limbIdx] = word
      byteIdx = start
    }
    self.init(limbs: out)
  }

  /// Parses a hexadecimal string (case-insensitive, optional whitespace ignored).
  public init?(hex: String) {
    let cleaned = hex.filter { !$0.isWhitespace }
    guard !cleaned.isEmpty else { return nil }
    let normalized = cleaned.count % 2 == 0 ? cleaned : "0" + cleaned
    var bytes = [UInt8]()
    bytes.reserveCapacity(normalized.count / 2)
    var idx = normalized.startIndex
    while idx < normalized.endIndex {
      let next = normalized.index(idx, offsetBy: 2)
      guard let byte = UInt8(normalized[idx..<next], radix: 16) else { return nil }
      bytes.append(byte)
      idx = next
    }
    self.init(bigEndianData: Data(bytes))
  }

  public var isZero: Bool { limbs.isEmpty }

  public var bitWidth: Int {
    guard let top = limbs.last else { return 0 }
    return (limbs.count - 1) * 64 + (64 - top.leadingZeroBitCount)
  }

  public func bit(at index: Int) -> Bool {
    guard index >= 0 else { return false }
    let limbIdx = index / 64
    guard limbIdx < limbs.count else { return false }
    let shift = index % 64
    return ((limbs[limbIdx] >> shift) & 1) != 0
  }

  /// Encodes as big-endian unsigned bytes, optionally left-padded with `0x00` to `paddedTo`.
  public func bigEndianData(paddedTo byteCount: Int? = nil) -> Data {
    guard !limbs.isEmpty else {
      return Data(repeating: 0, count: byteCount ?? 0)
    }
    var raw = [UInt8]()
    raw.reserveCapacity(limbs.count * 8)
    for limb in limbs.reversed() {
      for shift in stride(from: 56, through: 0, by: -8) {
        let b = UInt8((limb >> shift) & 0xFF)
        if !raw.isEmpty || b != 0 {
          raw.append(b)
        }
      }
    }
    if let target = byteCount, raw.count < target {
      var padded = [UInt8](repeating: 0, count: target - raw.count)
      padded.append(contentsOf: raw)
      return Data(padded)
    }
    return Data(raw)
  }

  public static func < (lhs: SRPBigUInt, rhs: SRPBigUInt) -> Bool {
    if lhs.limbs.count != rhs.limbs.count {
      return lhs.limbs.count < rhs.limbs.count
    }
    for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
      if lhs.limbs[i] != rhs.limbs[i] {
        return lhs.limbs[i] < rhs.limbs[i]
      }
    }
    return false
  }

  public static func + (lhs: SRPBigUInt, rhs: SRPBigUInt) -> SRPBigUInt {
    let n = max(lhs.limbs.count, rhs.limbs.count)
    var out = [UInt64](repeating: 0, count: n + 1)
    var carry: UInt64 = 0
    for i in 0..<n {
      let a = i < lhs.limbs.count ? lhs.limbs[i] : 0
      let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
      let (s1, o1) = a.addingReportingOverflow(b)
      let (s2, o2) = s1.addingReportingOverflow(carry)
      out[i] = s2
      carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
    }
    out[n] = carry
    return SRPBigUInt(limbs: out)
  }

  /// Unsigned subtraction. Precondition: `lhs >= rhs`.
  public static func - (lhs: SRPBigUInt, rhs: SRPBigUInt) -> SRPBigUInt {
    precondition(lhs >= rhs, "SRPBigUInt subtraction underflow")
    var out = [UInt64](repeating: 0, count: lhs.limbs.count)
    var borrow: UInt64 = 0
    for i in 0..<lhs.limbs.count {
      let a = lhs.limbs[i]
      let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
      let (d1, b1) = a.subtractingReportingOverflow(b)
      let (d2, b2) = d1.subtractingReportingOverflow(borrow)
      out[i] = d2
      borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
    }
    return SRPBigUInt(limbs: out)
  }

  public static func * (lhs: SRPBigUInt, rhs: SRPBigUInt) -> SRPBigUInt {
    guard !lhs.isZero && !rhs.isZero else { return .zero }
    var out = [UInt64](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
    for i in 0..<lhs.limbs.count {
      let ai = lhs.limbs[i]
      var carry: UInt64 = 0
      for j in 0..<rhs.limbs.count {
        let (lo, hi) = SRPBigUInt.mac(acc: out[i + j], a: ai, b: rhs.limbs[j], carry: carry)
        out[i + j] = lo
        carry = hi
      }
      var k = i + rhs.limbs.count
      while carry > 0 {
        let (s, ov) = out[k].addingReportingOverflow(carry)
        out[k] = s
        carry = ov ? 1 : 0
        k += 1
      }
    }
    return SRPBigUInt(limbs: out)
  }

  /// Doubles `self` in place (`self <<= 1`) and optionally sets bit 0 to `lsb`.
  mutating func shiftLeftOne(setLSB: Bool = false) {
    var carry: UInt64 = setLSB ? 1 : 0
    for i in 0..<limbs.count {
      let nextCarry = limbs[i] >> 63
      limbs[i] = (limbs[i] << 1) | carry
      carry = nextCarry
    }
    if carry != 0 {
      limbs.append(carry)
    }
  }

  /// Reduces `self` modulo `modulus` using bitwise shift-and-subtract (exact for any size).
  public func modulo(_ modulus: SRPBigUInt) -> SRPBigUInt {
    precondition(!modulus.isZero, "SRPBigUInt modulo by zero")
    if self < modulus { return self }
    var rem = SRPBigUInt.zero
    for bitIdx in stride(from: bitWidth - 1, through: 0, by: -1) {
      rem.shiftLeftOne(setLSB: bit(at: bitIdx))
      if rem >= modulus {
        rem = rem - modulus
      }
    }
    return rem
  }

  /// Computes `(acc + a * b + carry)` as `(lo, hi)` without overflow.
  @inline(__always)
  static func mac(acc: UInt64, a: UInt64, b: UInt64, carry: UInt64) -> (lo: UInt64, hi: UInt64) {
    let (pHi, pLo) = a.multipliedFullWidth(by: b)
    let (s1, o1) = pLo.addingReportingOverflow(acc)
    let (s2, o2) = s1.addingReportingOverflow(carry)
    let hi = pHi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
    return (s2, hi)
  }

  /// Precomputed Montgomery arithmetic context for an odd modulus `N`.
  public struct MontgomeryContext: Sendable {
    public let modulus: SRPBigUInt
    let modLimbs: [UInt64]
    let m: Int
    let n0Prime: UInt64
    let r2: [UInt64]
    let oneLimbs: [UInt64]

    public init(modulus: SRPBigUInt) {
      precondition(!modulus.isZero && (modulus.limbs[0] & 1) == 1, "Montgomery modulus must be odd")
      self.modulus = modulus
      self.modLimbs = modulus.limbs
      self.m = modulus.limbs.count

      // Newton iteration for inv = N[0]^{-1} mod 2^64, then n0' = -inv mod 2^64.
      let n0 = modulus.limbs[0]
      var inv: UInt64 = 1
      for _ in 0..<6 {
        inv = inv &* (2 &- n0 &* inv)
      }
      self.n0Prime = 0 &- inv

      // Compute R^2 mod N where R = 2^(64 * m) via 2 * 64 * m doublings.
      var r = SRPBigUInt.one
      let steps = 2 * 64 * m
      for _ in 0..<steps {
        r.shiftLeftOne()
        if r >= modulus {
          r = r - modulus
        }
      }
      self.r2 = Self.paddedLimbs(r, count: m)
      var one = [UInt64](repeating: 0, count: m)
      one[0] = 1
      self.oneLimbs = one
    }

    private static func paddedLimbs(_ x: SRPBigUInt, count: Int) -> [UInt64] {
      if x.limbs.count >= count {
        return Array(x.limbs.prefix(count))
      }
      var out = x.limbs
      out.append(contentsOf: repeatElement(0, count: count - out.count))
      return out
    }

    @inline(__always)
    private static func isLess(_ a: [UInt64], _ b: [UInt64], count: Int) -> Bool {
      for i in stride(from: count - 1, through: 0, by: -1) {
        if a[i] != b[i] {
          return a[i] < b[i]
        }
      }
      return false
    }

    /// CIOS Montgomery multiplication: returns `a * b * R^{-1} mod N` for `0 <= a, b < N`.
    func montMul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
      var t = [UInt64](repeating: 0, count: m + 2)
      for i in 0..<m {
        let ai = a[i]
        var carry: UInt64 = 0
        for j in 0..<m {
          let (lo, hi) = SRPBigUInt.mac(acc: t[j], a: ai, b: b[j], carry: carry)
          t[j] = lo
          carry = hi
        }
        let (sumM, ov1) = t[m].addingReportingOverflow(carry)
        t[m] = sumM
        t[m + 1] = t[m + 1] &+ (ov1 ? 1 : 0)

        let u = t[0] &* n0Prime
        let (_, c0) = SRPBigUInt.mac(acc: t[0], a: u, b: modLimbs[0], carry: 0)
        var c = c0
        for j in 1..<m {
          let (lo, hi) = SRPBigUInt.mac(acc: t[j], a: u, b: modLimbs[j], carry: c)
          t[j - 1] = lo
          c = hi
        }
        let (loM, ov2) = t[m].addingReportingOverflow(c)
        t[m - 1] = loM
        t[m] = t[m + 1] &+ (ov2 ? 1 : 0)
        t[m + 1] = 0
      }

      if t[m] > 0 || !Self.isLess(t, modLimbs, count: m) {
        var borrow: UInt64 = 0
        for j in 0..<m {
          let (d1, b1) = t[j].subtractingReportingOverflow(modLimbs[j])
          let (d2, b2) = d1.subtractingReportingOverflow(borrow)
          t[j] = d2
          borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
      }
      return Array(t[0..<m])
    }

    /// Computes `(a * b) mod N`.
    public func mulMod(_ a: SRPBigUInt, _ b: SRPBigUInt) -> SRPBigUInt {
      let aRed = Self.paddedLimbs(a.modulo(modulus), count: m)
      let bRed = Self.paddedLimbs(b.modulo(modulus), count: m)
      let abRInv = montMul(aRed, bRed)
      let ab = montMul(abRInv, r2)
      return SRPBigUInt(limbs: ab)
    }

    /// Computes `(base ^ exp) mod N`.
    public func modPow(_ base: SRPBigUInt, _ exp: SRPBigUInt) -> SRPBigUInt {
      if exp.isZero { return .one }
      let baseRed = base.modulo(modulus)
      if baseRed.isZero { return .zero }

      var res = montMul(oneLimbs, r2)
      var cur = montMul(Self.paddedLimbs(baseRed, count: m), r2)
      let bits = exp.bitWidth
      for bitIdx in 0..<bits {
        if exp.bit(at: bitIdx) {
          res = montMul(res, cur)
        }
        if bitIdx + 1 < bits {
          cur = montMul(cur, cur)
        }
      }
      return SRPBigUInt(limbs: montMul(res, oneLimbs))
    }
  }
}
